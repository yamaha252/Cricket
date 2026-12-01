import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app.dart';
import '../ble/ble.dart';
import '../protocol/cricket.dart';
import '../state/beacons.dart';
import 'setup_page.dart';
import 'widgets.dart';

/// Advertising intervals for all modes at once: what most owners need instead
/// of twelve numbers. Values are provisional until the current is measured
/// (docs/concept.md, energy budget); "balance" is the firmware default.
class IntervalProfile {
  const IntervalProfile(this.name, this.hint, this.ms);
  final String name;
  final String hint;

  /// {coded, 1M} per mode, in the order of [intervalModes].
  final List<(int, int)> ms;

  Map<BeaconMode, Intervals> get intervals => {
        for (var i = 0; i < intervalModes.length; i++) intervalModes[i]: Intervals(ms[i].$1, ms[i].$2),
      };

  bool matches(Map<BeaconMode, Intervals> other) {
    for (var i = 0; i < intervalModes.length; i++) {
      final v = other[intervalModes[i]];
      if (v == null || v.codedMs != ms[i].$1 || v.oneMMs != ms[i].$2) return false;
    }
    return true;
  }
}

const intervalProfiles = [
  IntervalProfile('Дольше живёт', 'пакеты примерно вдвое реже: батареи хватает дольше, приложение находит маячок медленнее', [
    (2000, 2000),
    (2000, 4000),
    (2000, 4000),
    (5000, 10000),
    (10000, 10000),
    (10240, 10240),
  ]),
  IntervalProfile('Баланс', 'заводские значения', [
    (1000, 1000),
    (1000, 2000),
    (1000, 2000),
    (2000, 4000),
    (5000, 5000),
    (10000, 10000),
  ]),
  IntervalProfile('Быстрее находится', 'пакеты примерно вдвое чаще: приложение видит маячок быстрее, батарея садится раньше', [
    (500, 500),
    (500, 1000),
    (500, 1000),
    (1000, 2000),
    (2000, 2000),
    (5000, 5000),
  ]),
];

/// Settings of a bonded beacon (D-34, docs/protocol.md «Настройки»). Opens
/// also while the beacon is out of reach (in flight, far away): it then shows
/// the settings as last read, and changes wait on the phone until the beacon
/// can be reached.
class BeaconSettingsPage extends StatefulWidget {
  const BeaconSettingsPage({super.key, required this.id, required this.title});
  final int id;
  final String title;

  @override
  State<BeaconSettingsPage> createState() => _BeaconSettingsPageState();
}

class _BeaconSettingsPageState extends State<BeaconSettingsPage> {
  BeaconSettings? _s;
  String? _error;
  bool _saving = false;
  bool _offline = false; // editing a copy kept on the phone
  bool _linked = false;
  final _name = TextEditingController();
  final _contact = TextEditingController();
  final Map<BeaconMode, (TextEditingController, TextEditingController)> _iv = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    Ble.instance.disconnect();
    _name.dispose();
    _contact.dispose();
    for (final (c, o) in _iv.values) {
      c.dispose();
      o.dispose();
    }
    super.dispose();
  }

  BeaconStore get _store => Services.of(context).beacons;

  void _show(BeaconSettings s, {required bool offline}) {
    _name.text = s.name;
    _contact.text = s.contact;
    for (final m in intervalModes) {
      final v = s.intervals[m];
      final (c, o) = _iv[m] ??= (TextEditingController(), TextEditingController());
      c.text = '${v?.codedMs ?? ''}';
      o.text = '${v?.oneMMs ?? ''}';
    }
    setState(() {
      _s = s;
      _offline = offline;
      _error = null;
    });
  }

  /// The copy on the phone: changes that wait to be sent, else the last read.
  bool _loadOffline(String why) {
    final tlv = _store.pendingSettings(widget.id) ?? _store.cachedSettings(widget.id);
    if (tlv == null) {
      setState(() => _error = '$why Настройки этого маячка ещё ни разу не читались: '
          'откройте их, когда маячок будет на связи.');
      return false;
    }
    _show(BeaconSettings.decode(tlv), offline: true);
    return true;
  }

  Future<void> _load() async {
    setState(() => _error = null);
    final store = _store;
    final r = store.beacons[widget.id];
    if (r == null || r.reach != Reach.online) {
      _loadOffline('Маячок сейчас не на связи.');
      return;
    }
    try {
      await Ble.instance.connect(r.address);
      _linked = true;
      Ble.instance.connStream
          .firstWhere((e) => e['event'] == 'state' && e['state'] == 'disconnected')
          .then((_) {
        _linked = false;
        if (mounted) setState(() {});
      });
      // Changes made while the beacon was away go first.
      final pending = store.pendingSettings(widget.id);
      if (pending != null) {
        final st = await Ble.instance.write(settingsUuid, pending);
        await store.setPendingSettings(widget.id, null);
        if (mounted) {
          showSnack(context,
              st == 0 ? 'Отложенные настройки отправлены' : 'Маячок не принял отложенные настройки: ${gattStatusText(st)}');
        }
      }
      final tlv = await Ble.instance.read(settingsUuid);
      await store.cacheSettings(widget.id, tlv);
      if (mounted) _show(BeaconSettings.decode(tlv), offline: false);
    } on BleException catch (e) {
      _linked = false;
      if (!mounted) return;
      // 5, 8, 15: insufficient authentication, authorization, encryption.
      if (const [5, 8, 15].contains(e.status)) {
        setState(() => _error = 'Нет доступа: телефон не привязан к маячку');
      } else {
        _loadOffline('Не удалось подключиться (${e.message}).');
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  /// Form → settings object; null (with a message shown) when something is wrong.
  BeaconSettings? _collect() {
    final s = _s!;
    s.name = _name.text.trim();
    s.contact = _contact.text.trim();
    for (final m in intervalModes) {
      final (c, o) = _iv[m]!;
      final ct = c.text.trim(), ot = o.text.trim();
      if (ct.isEmpty && ot.isEmpty && s.intervals[m] == null) continue;
      final cv = int.tryParse(ct), ov = int.tryParse(ot);
      if (cv == null || ov == null) {
        // Do not report "saved" while silently keeping the old value.
        showSnack(context, '${m.label}: интервалы должны быть целыми числами, мс');
        return null;
      }
      s.intervals[m] = Intervals(cv, ov);
    }
    final err = s.validate();
    if (err != null) {
      showSnack(context, err);
      return null;
    }
    return s;
  }

  Future<void> _keepForLater(Uint8List tlv) async {
    await _store.setPendingSettings(widget.id, tlv);
    if (!mounted) return;
    setState(() => _offline = true);
    showSnack(context, 'Сохранено в телефоне: отправится, когда маячок будет на связи');
  }

  Future<void> _save() async {
    final s = _collect();
    if (s == null) return;
    final tlv = s.encode();
    final store = _store;
    final r = store.beacons[widget.id];
    setState(() => _saving = true);
    try {
      if (r == null || r.reach != Reach.online && !_linked) {
        await _keepForLater(tlv);
        return;
      }
      int st;
      try {
        if (!_linked) {
          await Ble.instance.connect(r.address);
          _linked = true;
        }
        st = await Ble.instance.write(settingsUuid, tlv);
      } on BleException {
        // The link dropped while the form was being edited: open it again
        // rather than make the user retype everything.
        try {
          await Ble.instance.connect(r.address);
          _linked = true;
          st = await Ble.instance.write(settingsUuid, tlv);
        } on BleException {
          _linked = false;
          await _keepForLater(tlv);
          return;
        }
      }
      if (st == 0) {
        await store.cacheSettings(widget.id, tlv);
        await store.setPendingSettings(widget.id, null);
        if (mounted) setState(() => _offline = false);
      }
      if (mounted) showSnack(context, st == 0 ? 'Сохранено' : 'Не сохранено: ${gattStatusText(st)}');
    } catch (e) {
      if (mounted) showSnack(context, '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// The wizard owns the link while it is open.
  Future<void> _openSetup(int step) async {
    await Ble.instance.disconnect();
    _linked = false;
    if (!mounted) return;
    await Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => SetupPage(id: widget.id, initialStep: step)));
    if (mounted) _load(); // the wizard may have changed the contact or the calibration
  }

  void _applyProfile(IntervalProfile p) {
    final s = _s!;
    s.intervals = p.intervals;
    for (final m in intervalModes) {
      final v = s.intervals[m]!;
      _iv[m]!.$1.text = '${v.codedMs}';
      _iv[m]!.$2.text = '${v.oneMMs}';
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    return Scaffold(
      appBar: AppBar(
        title: Text('Настройки: ${widget.title}'),
        actions: [
          if (s != null)
            IconButton(onPressed: _saving ? null : _save, icon: const Icon(Icons.save), tooltip: 'Сохранить'),
        ],
      ),
      body: _error != null
          ? Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
              Padding(padding: const EdgeInsets.all(16), child: Text(_error!, textAlign: TextAlign.center)),
              FilledButton(onPressed: _load, child: const Text('Повторить')),
            ]))
          : s == null
              ? const Center(child: CircularProgressIndicator())
              : ListenableBuilder(listenable: _store, builder: (context, _) => _form(s)),
    );
  }

  Widget _title(String text) => Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 4),
        child: Text(text, style: Theme.of(context).textTheme.titleSmall),
      );

  Widget _form(BeaconSettings s) {
    final r = _store.beacons[widget.id];
    // While the link is open a Pixel hears no advertising: the link itself is the proof.
    final online = _linked || (r != null && r.reach == Reach.online);
    final profile = intervalProfiles.where((p) => p.matches(_formIntervals(s))).firstOrNull;
    return ListView(padding: const EdgeInsets.all(16), children: [
      if (_saving) const LinearProgressIndicator(),
      if (_offline)
        Card(
          color: Theme.of(context).colorScheme.secondaryContainer,
          child: ListTile(
            leading: const Icon(Icons.schedule_send),
            title: Text(online ? 'Маячок снова на связи' : 'Маячок не на связи'),
            subtitle: Text(_store.pendingSettings(widget.id) != null
                ? 'Изменения сохранены в телефоне и отправятся, когда маячок будет слышен: в полёте его радио молчит.'
                : 'Показаны настройки, прочитанные в прошлый раз. Изменения сохранятся в телефоне и отправятся позже.'),
            trailing: online ? TextButton(onPressed: _load, child: const Text('Подключиться')) : null,
          ),
        ),
      _title('Основное'),
      TextField(controller: _name, maxLength: 20, decoration: const InputDecoration(labelText: 'Имя устройства')),
      TextField(
        controller: _contact,
        maxLength: 64,
        decoration: const InputDecoration(
            labelText: 'Контакт для нашедшего', helperText: 'Виден всем, пока маячок потерян'),
      ),
      _title('Поведение'),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Предполётный писк при подаче 5 В'),
        subtitle: const Text('Один короткий — порядок; два длинных — полётник молчит; три — батарея маячка'),
        value: s.preflightBeep,
        onChanged: (v) => setState(() => s.preflightBeep = v),
      ),
      DropdownButtonFormField<int>(
        initialValue: s.linkLostS,
        isExpanded: true,
        decoration: const InputDecoration(
            labelText: 'Тревога, если после полёта нет связи с пультом',
            helperText: 'Отключили аккумулятор, пока маячок тихо чирикает, — он замолчит',
            helperMaxLines: 2),
        items: [
          for (final v in {0, 30, 60, 120, 300, 600, s.linkLostS}.toList()..sort())
            DropdownMenuItem(value: v, child: Text(_linkLostLabel(v))),
        ],
        onChanged: (v) => setState(() => s.linkLostS = v ?? s.linkLostS),
      ),
      const SizedBox(height: 12),
      DropdownButtonFormField<IntervalProfile?>(
        key: ValueKey(profile),
        initialValue: profile,
        isExpanded: true,
        decoration: InputDecoration(
            labelText: 'Как часто маячок выходит на связь',
            helperText: profile?.hint ?? 'свои значения, см. «Радио»',
            helperMaxLines: 2),
        items: [
          if (profile == null) const DropdownMenuItem(value: null, child: Text('Свои значения')),
          for (final p in intervalProfiles) DropdownMenuItem(value: p, child: Text(p.name)),
        ],
        onChanged: (p) {
          if (p != null) _applyProfile(p);
        },
      ),
      _title('Проверка'),
      Wrap(spacing: 8, runSpacing: 4, children: [
        OutlinedButton(
            onPressed: online ? () => _openSetup(SetupPage.stepFc) : null, child: const Text('Связь с полётником')),
        OutlinedButton(
            onPressed: online ? () => _openSetup(SetupPage.stepMount) : null,
            child: const Text('Установка и калибровка')),
        OutlinedButton(
            onPressed: online ? () => _openSetup(SetupPage.stepTest) : null, child: const Text('Пробная тревога')),
      ]),
      if (!online)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text('Проверки работают, только пока маячок на связи',
              style: Theme.of(context).textTheme.bodySmall),
        ),
      ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: const Text('Радио (для опытных)'),
        subtitle: const Text('Мощность, калибровка, интервалы по режимам'),
        children: [
          _slider('Мощность Coded, дБм', s.txCoded, -40, 8, (v) => s.txCoded = v),
          _slider('Мощность 1M, дБм', s.tx1m, -40, 8, (v) => s.tx1m = v),
          _slider('RSSI на 1 м, дБм', s.rssi1m, -100, 0, (v) => s.rssi1m = v),
          Align(
            alignment: Alignment.centerLeft,
            child: Text('Интервалы рекламы, мс (0 — набор выключен, 100…10240)',
                style: Theme.of(context).textTheme.bodySmall),
          ),
          for (final m in intervalModes)
            Row(children: [
              SizedBox(width: 130, child: Text(m.label)),
              Expanded(child: _num(_iv[m]!.$1, 'Coded')),
              const SizedBox(width: 8),
              Expanded(child: _num(_iv[m]!.$2, '1M')),
            ]),
        ],
      ),
      const SizedBox(height: 16),
      FilledButton(
          onPressed: _saving ? null : _save,
          child: Text(online || _linked ? 'Сохранить' : 'Сохранить в телефоне')),
    ]);
  }

  /// Intervals as typed in the form right now, to tell which profile they are.
  Map<BeaconMode, Intervals> _formIntervals(BeaconSettings s) => {
        for (final m in intervalModes)
          m: Intervals(int.tryParse(_iv[m]!.$1.text.trim()) ?? -1, int.tryParse(_iv[m]!.$2.text.trim()) ?? -1),
      };

  static String _linkLostLabel(int s) => s == 0
      ? 'никогда'
      : s % 60 == 0
          ? 'через ${s ~/ 60} мин'
          : 'через $s с';

  Widget _num(TextEditingController c, String label) => TextField(
        controller: c,
        keyboardType: TextInputType.number,
        decoration: InputDecoration(labelText: label, isDense: true),
        onChanged: (_) => setState(() {}), // the profile shown above follows the numbers
      );

  Widget _slider(String label, int value, int min, int max, ValueChanged<int> set) =>
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('$label: $value'),
        Slider(
          value: value.toDouble().clamp(min.toDouble(), max.toDouble()),
          min: min.toDouble(),
          max: max.toDouble(),
          divisions: max - min,
          label: '$value',
          onChanged: (v) => setState(() => set(v.round())),
        ),
      ]);
}
