// Setup wizard: pairing, link to the flight controller, owner contact,
// mounting check with RSSI calibration, trial alarm. Opens by itself for a new
// beacon; every step can be opened again later from the beacon's settings.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app.dart';
import '../ble/ble.dart';
import '../ble/pairing.dart';
import '../protocol/cricket.dart';
import '../state/beacons.dart';
import 'signals_page.dart';
import 'widgets.dart';

class SetupPage extends StatefulWidget {
  const SetupPage({super.key, required this.id, this.initialStep = 0});
  final int id;
  final int initialStep;

  static const stepPair = 0;
  static const stepFc = 1;
  static const stepContact = 2;
  static const stepMount = 3;
  static const stepTest = 4;

  @override
  State<SetupPage> createState() => _SetupPageState();
}

class _SetupPageState extends State<SetupPage> {
  late int _step = widget.initialStep;
  bool _busy = false;
  bool _linked = false;
  bool _polling = false;
  Timer? _poll;

  final _label = TextEditingController();
  final _contact = TextEditingController();
  bool _contactLoaded = false;

  FcLink? _fc;
  CricketStatus? _live; // status read over the link: no scan results while connected
  String? _fcError;

  double? _measured; // median RSSI at 1 m, dBm
  bool _measuring = false;
  bool _calibrated = false;

  @override
  void initState() {
    super.initState();
    Ble.instance.keepScreenOn(true);
    _poll = Timer.periodic(const Duration(seconds: 1), (_) => _pollFc());
    if (widget.initialStep == SetupPage.stepContact) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadContact());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_label.text.isEmpty) _label.text = Services.of(context).beacons.labelOf(widget.id);
  }

  @override
  void dispose() {
    _poll?.cancel();
    Ble.instance.keepScreenOn(false);
    Ble.instance.disconnect();
    _label.dispose();
    _contact.dispose();
    super.dispose();
  }

  BeaconStore get _store => Services.of(context).beacons;
  BeaconRecord? get _record => _store.beacons[widget.id];

  // ---------------------------------------------------------------- link

  Future<void> _link() async {
    if (_linked) return;
    final r = _record;
    if (r == null) throw BleException('Маячок не слышен');
    await Ble.instance.connect(r.address);
    _linked = true;
    Ble.instance.connStream
        .firstWhere((e) => e['event'] == 'state' && e['state'] == 'disconnected')
        .then((_) => _linked = false);
  }

  Future<void> _unlink() async {
    _linked = false;
    await Ble.instance.disconnect();
  }

  /// Runs [action] over the link, which stays open for the next step. Returns
  /// false and shows the reason when it failed.
  Future<bool> _run(Future<void> Function() action) async {
    if (_busy) return false;
    setState(() => _busy = true);
    try {
      await _link();
      await action();
      return true;
    } on TimeoutException {
      await _unlink();
      if (mounted) showSnack(context, 'Маячок не ответил вовремя');
    } on BleException catch (e) {
      _linked = false;
      if (mounted) {
        showSnack(
            context,
            e.message == 'Disconnected'
                ? 'Связь с маячком прервалась. Если телефон не привязан, начните с первого шага'
                : '$e');
      }
    } catch (e) {
      if (mounted) showSnack(context, '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    return false;
  }

  Future<int> _write(String uuid, List<int> value) async {
    final st = await Ble.instance.write(uuid, Uint8List.fromList(value));
    if (st != 0) throw BleException(gattStatusText(st), status: st);
    return st;
  }

  // ---------------------------------------------------------------- steps

  Future<void> _pair() async {
    final r = _record;
    if (r == null) return;
    final ok = await _run(() => bondWithBeacon(r.address,
        alive: () => mounted,
        forgotten: r.status.flags2.unowned,
        onStale: () => showSnack(context, staleHintText)));
    if (!ok || !mounted) return;
    final label = _label.text.trim();
    _store.setMine(widget.id, label.isEmpty ? _store.labelOf(widget.id) : label);
    setState(() => _step = SetupPage.stepFc);
  }

  /// Once a second on the flight-controller step: what the beacon hears.
  Future<void> _pollFc() async {
    if (!mounted || _step != SetupPage.stepFc || _busy || _polling) return;
    _polling = true;
    try {
      await _link();
      final fc = FcLink.decode(await Ble.instance.read(diagUuid));
      final st = CricketStatus.parse(await Ble.instance.read(statusUuid));
      if (mounted) {
        setState(() {
          _fc = fc;
          _live = st;
          _fcError = null;
        });
      }
    } on BleException catch (e) {
      _linked = false;
      if (mounted) {
        setState(() => _fcError = const [5, 8, 15].contains(e.status) || e.message == 'Disconnected'
            ? 'Нет доступа: сначала привяжите телефон (первый шаг)'
            : '$e');
      }
    } catch (e) {
      if (mounted) setState(() => _fcError = '$e');
    } finally {
      _polling = false;
    }
  }

  Future<void> _loadContact() async {
    if (_contactLoaded) return;
    await _run(() async {
      final s = BeaconSettings.decode(await Ble.instance.read(settingsUuid));
      _contact.text = s.contact;
      _contactLoaded = true;
    });
  }

  Future<void> _saveContact() async {
    final text = _contact.text.trim();
    final ok = await _run(() async {
      final s = BeaconSettings.decode(await Ble.instance.read(settingsUuid));
      if (s.contact != text) {
        s.contact = text;
        final err = s.validate();
        if (err != null) throw BleException(err);
        await _write(settingsUuid, s.encode());
      }
    });
    if (ok && mounted) setState(() => _step = SetupPage.stepMount);
  }

  /// The phone lies one metre from the drone: the median over a few seconds
  /// is both the calibration value and a check that the antenna is in the open.
  Future<void> _measure() async {
    setState(() {
      _measuring = true;
      _measured = null;
      _calibrated = false;
    });
    // Frequent packets for the measurement; then the link has to go, the
    // Pixel delivers no scan results while it is open.
    await _run(() => _write(controlUuid, Command.search(1)));
    await _unlink();
    await Future<void>.delayed(const Duration(seconds: 7));
    if (!mounted) return;
    setState(() {
      _measured = _record?.medianRssi(const Duration(seconds: 5));
      _measuring = false;
    });
    if (_measured == null) showSnack(context, 'Маячок не слышен: поднесите телефон ближе и повторите');
  }

  Future<void> _calibrate() async {
    final v = _measured?.round();
    if (v == null) return;
    final ok = await _run(() async {
      final s = BeaconSettings.decode(await Ble.instance.read(settingsUuid));
      s.rssi1m = v.clamp(-100, 0);
      await _write(settingsUuid, s.encode());
    });
    if (ok && mounted) {
      setState(() => _calibrated = true);
      showSnack(context, 'Калибровка сохранена: $v дБм на 1 м');
    }
  }

  Future<void> _command(Uint8List cmd, String done) async {
    final ok = await _run(() => _write(controlUuid, cmd));
    if (ok && mounted) showSnack(context, done);
  }

  void _goTo(int step) {
    setState(() => _step = step);
    if (step == SetupPage.stepContact) _loadContact();
    // Measuring needs the scanner: drop the link when coming to that step.
    if (step == SetupPage.stepMount) _unlink();
  }

  // ---------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final store = _store;
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final r = store.beacons[widget.id];
        return Scaffold(
          appBar: AppBar(title: Text('Настройка: ${store.labelOf(widget.id)}')),
          body: r == null
              ? const Center(child: Text('Маячок не слышен'))
              : Column(children: [
                  if (_busy || _measuring) const LinearProgressIndicator(),
                  Expanded(
                    child: Stepper(
                      currentStep: _step,
                      onStepTapped: _busy ? null : _goTo,
                      controlsBuilder: (context, _) => const SizedBox.shrink(),
                      steps: [
                        Step(title: const Text('Привязка'), isActive: _step == 0, content: _pairStep(store, r)),
                        Step(title: const Text('Связь с полётником'), isActive: _step == 1, content: _fcStep(r)),
                        Step(title: const Text('Контакт для нашедшего'), isActive: _step == 2, content: _contactStep()),
                        Step(title: const Text('Установка и калибровка'), isActive: _step == 3, content: _mountStep(r)),
                        Step(title: const Text('Проверка'), isActive: _step == 4, content: _testStep(r)),
                      ],
                    ),
                  ),
                ]),
        );
      },
    );
  }

  Widget _next(String label, VoidCallback? onPressed) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Align(
          alignment: Alignment.centerLeft,
          child: FilledButton(onPressed: _busy ? null : onPressed, child: Text(label)),
        ),
      );

  Widget _note(String text) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Align(alignment: Alignment.centerLeft, child: Text(text)),
      );

  Widget _state(IconData icon, Color color, String text) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, color: color),
          const SizedBox(width: 12),
          Expanded(child: Text(text, style: Theme.of(context).textTheme.titleSmall)),
        ]),
      );

  Widget _pairStep(BeaconStore store, BeaconRecord r) {
    final mine = store.mine.containsKey(r.id);
    final open = r.status.flags.pairingWindow;
    return Column(children: [
      _note('После привязки управлять маячком и менять его настройки сможет только этот телефон.'),
      if (mine)
        _state(Icons.check_circle, Colors.green, 'Телефон уже привязан')
      else if (open)
        _state(Icons.lock_open, Colors.green,
            r.status.flags2.unowned ? 'Новый маячок: готов к привязке' : 'Окно привязки открыто')
      else
        _state(Icons.lock, Colors.orange,
            'Окно привязки закрыто. Удержите кнопку маячка 3 с (два коротких писка) или отключите и снова подайте питание дрона'),
      TextField(
        controller: _label,
        decoration: const InputDecoration(labelText: 'Название в приложении', helperText: 'Например, имя дрона'),
      ),
      if (mine)
        _next('Далее', () {
          final l = _label.text.trim();
          if (l.isNotEmpty) store.setMine(r.id, l);
          _goTo(SetupPage.stepFc);
        })
      else
        _next('Привязать', _pair),
    ]);
  }

  Widget _fcStep(BeaconRecord r) {
    final fc = _fc;
    final powered = (_live ?? r.status).flags.power5v;
    final scheme = Theme.of(context).colorScheme;
    return Column(children: [
      if (_fcError != null)
        _state(Icons.error_outline, scheme.error, _fcError!)
      else if (fc == null)
        _state(Icons.hourglass_empty, scheme.outline, 'Подключаюсь к маячку…')
      else if (!powered)
        _state(Icons.power_off, Colors.orange,
            'Дрон не под питанием. Подключите аккумулятор дрона: маячок опрашивает полётник, только пока есть 5 В')
      else if (fc.answering)
        _state(Icons.check_circle, Colors.green, 'Полётник отвечает (${fc.fcName})')
      else
        _state(Icons.cancel, scheme.error, 'Полётник не отвечает'),
      if (fc != null && powered && fc.problem != null) _note(fc.problem!),
      if (fc != null && powered && !fc.answering)
        _note('Betaflight или INAV, вкладка Ports: у UART, к которому припаян маячок, включите MSP, '
            'скорость 115200. Сохраните — полётник перезагрузится. Какой провод TX, а какой RX, '
            'маячок определяет сам.'),
      if (fc != null && fc.answering && fc.pinsSwapped)
        _note('Провода TX и RX припаяны наоборот — маячок это учёл, перепаивать не нужно.'),
      if (fc != null && fc.answering)
        _note(fc.gpsSats == null
            ? 'GPS: полётник о нём не сообщает. Без GPS маячок не передаст последние координаты.'
            : fc.gpsFix
                ? 'GPS: ${fc.gpsSats} спутников, координаты есть.'
                : 'GPS: ${fc.gpsSats} спутников, координат пока нет (на улице появятся).'),
      if (fc != null && fc.answering)
        _note('Чтобы включать писк с пульта, назначьте режим BEEPER на тумблер (вкладка Modes).'),
      if (fc != null && powered) _note('Принято байтов: ${fc.rxBytes}, ответов MSP: ${fc.frames}'),
      _next(fc?.answering == true ? 'Далее' : 'Пропустить', () => _goTo(SetupPage.stepContact)),
    ]);
  }

  Widget _contactStep() => Column(children: [
        _note('Если дрон найдёт посторонний, он увидит этот контакт в приложении. '
            'Контакт виден всем, пока маячок в тревоге, в остальное время — только вам.'),
        TextField(
          controller: _contact,
          maxLength: 64,
          decoration: const InputDecoration(labelText: 'Телефон или ник'),
        ),
        _next('Сохранить и далее', _saveContact),
      ]);

  Widget _mountStep(BeaconRecord r) {
    final m = _measured;
    final scheme = Theme.of(context).colorScheme;
    return Column(children: [
      _note('Конец маячка с антенной должен выступать за карбон и не лежать на полётнике. '
          'Положите телефон в одном метре от дрона и нажмите «Измерить».'),
      if (m != null && m >= -70)
        _state(Icons.check_circle, Colors.green, 'Сигнал на 1 м: ${m.round()} дБм — хороший')
      else if (m != null && m >= -78)
        _state(Icons.info_outline, Colors.orange, 'Сигнал на 1 м: ${m.round()} дБм — слабее обычного')
      else if (m != null)
        _state(Icons.warning_amber, scheme.error,
            'Сигнал на 1 м: ${m.round()} дБм — слабый. Антенна, скорее всего, закрыта карбоном '
            'или аккумулятором: передвиньте маячок и измерьте ещё раз'),
      if (_measuring) _note('Измеряю… не двигайте телефон.'),
      Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Wrap(spacing: 8, runSpacing: 4, children: [
          FilledButton.tonal(onPressed: _busy || _measuring ? null : _measure, child: const Text('Измерить')),
          if (m != null && !_calibrated)
            FilledButton.tonal(
                onPressed: _busy || _measuring ? null : _calibrate,
                child: const Text('Сохранить как калибровку')),
          FilledButton(
              onPressed: _busy || _measuring ? null : () => _goTo(SetupPage.stepTest),
              child: const Text('Далее')),
        ]),
      ),
      if (m != null)
        _note('Калибровка нужна для оценки расстояния: приложение пересчитывает уровень сигнала в метры '
            'от значения на 1 м (сейчас ${r.status.txAt1m} дБм).'),
    ]);
  }

  Widget _testStep(BeaconRecord r) => Column(children: [
        _note('Пробная тревога звучит так же, как настоящая после падения. '
            'Пока маячок заряжается от полётника, громкость ниже полной.'),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: const Icon(Icons.help_outline),
            label: const Text('Что значит каждый сигнал'),
            onPressed: () =>
                Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SignalsPage())),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Wrap(spacing: 8, runSpacing: 4, children: [
            FilledButton.tonal(
                onPressed: _busy ? null : () => _command(Command.trialAlarm(10), 'Пробная тревога 10 с'),
                child: const Text('Пробная тревога')),
            FilledButton.tonal(
                onPressed: _busy ? null : () => _command(Command.find(5), 'Пищит 5 с'),
                child: const Text('Писк поиска')),
            OutlinedButton(
                onPressed: _busy
                    ? null
                    : () async {
                        await _command(Command.trialAlarm(0), 'Остановлено');
                        await _command(Command.find(0), 'Остановлено');
                      },
                child: const Text('Стоп')),
          ]),
        ),
        _next('Готово', () => Navigator.of(context).pop()),
      ]);
}
