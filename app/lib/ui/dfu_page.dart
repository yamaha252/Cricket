// Firmware update of a beacon from a file (zephyr.signed.bin): upload over
// SMP into the second slot, restart, check that the new image runs. The
// beacon keeps the old firmware and returns to it if the new one fails to
// start (MCUboot test mode, firmware/README.md).

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../app.dart';
import '../ble/ble.dart';
import '../dfu/image.dart';
import '../dfu/smp.dart';
import '../protocol/cricket.dart';
import '../state/beacons.dart';
import 'widgets.dart';

class _BleSmp implements SmpTransport {
  _BleSmp(this.maxPacket);

  @override
  final int maxPacket;

  @override
  Future<void> send(Uint8List packet) async {
    final st = await Ble.instance.write(smpCharUuid, packet, noResponse: true);
    if (st != 0) throw BleException(gattStatusText(st), status: st);
  }

  @override
  Stream<Uint8List> get incoming => Ble.instance.connStream
      .where((e) => e['event'] == 'notify' && '${e['uuid']}'.toLowerCase() == smpCharUuid)
      .map((e) => e['value'] as Uint8List);
}

/// No firmware is larger than this: the beacon's image slot is 696 KB.
const maxFirmwareBytes = 1024 * 1024;

enum _Phase { connecting, ready, uploading, restarting, done, failed }

/// What stands in the way of installing [file] on a beacon that runs
/// [device]; null when nothing does. [blocks] tells a refusal from a warning.
({String text, bool blocks})? firmwareObstacle(
    {required FirmwareVersion? device, required Uint8List deviceHash, required FirmwareImage file}) {
  if (sameBytes(deviceHash, file.hash)) {
    return (text: 'Эта прошивка уже стоит в маячке', blocks: true);
  }
  final d = device;
  if (d != null && d.board != 0 && file.version.board != 0 && d.board != file.version.board) {
    return (
      text: 'Файл собран для другой платы (${boardName(file.version.board)}), '
          'а маячок — ${boardName(d.board)}. Такая прошивка его не запустит',
      blocks: true
    );
  }
  if (d == null || d.board == 0 || file.version.board == 0) {
    return (
      text: 'Не удалось сверить плату: маячок или файл её не называют. '
          'Убедитесь, что файл собран именно для этого маячка',
      blocks: false
    );
  }
  if (file.version.compareTo(d) < 0) {
    return (text: 'В файле версия старше той, что стоит (${d.number})', blocks: false);
  }
  return null;
}

class DfuPage extends StatefulWidget {
  const DfuPage({super.key, required this.id});
  final int id;

  @override
  State<DfuPage> createState() => _DfuPageState();
}

class _DfuPageState extends State<DfuPage> {
  _Phase _phase = _Phase.connecting;
  String? _error;
  SmpClient? _smp;
  FirmwareVersion? _device;
  Uint8List _deviceHash = Uint8List(0);
  FirmwareImage? _file;
  String? _fileName;
  String? _fileProblem;
  int _sent = 0;
  DateTime _started = DateTime.now();
  bool _cancel = false;
  String _stage = '';

  BeaconStore get _store => Services.of(context).beacons;
  BeaconRecord? get _record => _store.beacons[widget.id];
  bool get _working => _phase == _Phase.uploading || _phase == _Phase.restarting;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  @override
  void dispose() {
    _smp?.close();
    Ble.instance.keepScreenOn(false);
    Ble.instance.disconnect();
    super.dispose();
  }

  /// Link, DFU window, SMP: returns the slots, or throws with a text.
  Future<List<SlotInfo>> _connect() async {
    final r = _record;
    if (r == null) throw BleException('Маячок не слышен');
    await Ble.instance.connect(r.address);
    final st = await Ble.instance.write(controlUuid, Command.dfu());
    if (st == 5 || st == 15) throw BleException('Обновлять может только привязанный телефон');
    if (st != 0) throw BleException(gattStatusText(st), status: st);
    final nst = await Ble.instance.enableNotify(smpCharUuid);
    if (nst != 0) throw BleException(gattStatusText(nst), status: nst);
    _smp?.close();
    final smp = _smp = SmpClient(_BleSmp(await Ble.instance.mtu() - 3));
    return smp.images();
  }

  Future<void> _open() async {
    setState(() {
      _phase = _Phase.connecting;
      _error = null;
    });
    try {
      final slots = await _connect();
      if (!mounted) {
        _smp?.close(); // the page was left while connecting: nobody listens any more
        return;
      }
      final active = _activeOf(slots);
      setState(() {
        _device = FirmwareVersion.parse(active.version);
        _deviceHash = active.hash;
        _phase = _Phase.ready;
        _check();
      });
    } catch (e) {
      if (mounted) _fail('$e');
    }
  }

  /// The slot the beacon runs from.
  SlotInfo _activeOf(List<SlotInfo> slots) {
    if (slots.isEmpty) throw BleException('Маячок не сообщил, какая прошивка в нём стоит');
    return slots.firstWhere((s) => s.active, orElse: () => slots.first);
  }

  void _fail(String text) => setState(() {
        _phase = _Phase.failed;
        _error = text;
      });

  void _check() {
    final f = _file;
    _fileProblem = null;
    if (f == null) return;
    _fileProblem = firmwareObstacle(device: _device, deviceHash: _deviceHash, file: f)?.text;
  }

  bool get _blocked {
    final f = _file;
    return f == null || (firmwareObstacle(device: _device, deviceHash: _deviceHash, file: f)?.blocks ?? false);
  }

  Future<void> _pick() async {
    final f = await FilePicker.pickFile(dialogTitle: 'Файл прошивки zephyr.signed.bin');
    final path = f?.path;
    if (path == null) return;
    try {
      if (await File(path).length() > maxFirmwareBytes) {
        // the picker shows every file on the phone: do not read a video into memory
        throw const FormatException('Файл слишком велик для прошивки маячка');
      }
      final image = FirmwareImage.parse(await File(path).readAsBytes());
      if (!mounted) return;
      setState(() {
        _file = image;
        _fileName = f!.name;
        if (_phase == _Phase.done) _phase = _Phase.ready;
        _check();
      });
    } on FormatException catch (e) {
      if (mounted) showSnack(context, e.message);
    } catch (e) {
      if (mounted) showSnack(context, 'Файл не прочитан: $e');
    } finally {
      FilePicker.clearTemporaryFiles().catchError((_) => false);
    }
  }

  Future<void> _update() async {
    final file = _file, smp = _smp;
    if (file == null || smp == null) return;
    setState(() {
      _phase = _Phase.uploading;
      _sent = 0;
      _cancel = false;
      _started = DateTime.now();
      _stage = 'Передаю прошивку';
    });
    var restarted = false;
    Ble.instance.keepScreenOn(true);
    try {
      await Ble.instance.fastLink(true);
      await smp.upload(file.bytes,
          cancelled: () => _cancel,
          onProgress: (sent, total) {
            if (mounted) setState(() => _sent = sent);
          });
      if (!mounted) return;
      setState(() {
        _phase = _Phase.restarting;
        _stage = 'Проверяю, что образ записан';
      });
      final slots = await smp.images();
      if (!slots.any((s) => sameBytes(s.hash, file.hash))) {
        throw BleException('Маячок записал не тот образ, что был отправлен. Повторите обновление');
      }
      await smp.test(file.hash);
      restarted = true;
      var after = await _restartAndRead(smp);
      if (!mounted) return;
      var active = _activeOf(after);
      if (!sameBytes(active.hash, file.hash) && after.any((s) => s.pending && sameBytes(s.hash, file.hash))) {
        // The restart command did not reach the beacon: the old firmware never
        // stopped and the new image still waits for a restart. Ask once more.
        after = await _restartAndRead(_smp!);
        if (!mounted) return;
        active = _activeOf(after);
      }
      if (sameBytes(active.hash, file.hash)) {
        setState(() {
          _device = FirmwareVersion.parse(active.version);
          _deviceHash = active.hash;
          _phase = _Phase.done;
          // the file is in the beacon now: showing it again would only earn
          // the "already installed" warning next to the success
          _file = null;
          _fileName = null;
          _check();
        });
      } else if (after.any((s) => s.pending && sameBytes(s.hash, file.hash))) {
        _fail('Маячок не перезагрузился: новая прошивка записана и запустится после '
            'следующего включения. Пока работает прежняя');
      } else {
        _fail('Маячок вернулся на прежнюю прошивку: новая не запустилась. Маячок работает как раньше');
      }
    } on UploadCancelled {
      if (mounted) setState(() => _phase = _Phase.ready);
    } on TimeoutException {
      if (mounted) {
        _fail(restarted
            ? _unknownAfterRestart('маячок не ответил')
            : 'Маячок перестал отвечать. Прежняя прошивка на месте; подойдите ближе и повторите');
      }
    } catch (e) {
      // once the restart is asked for, which firmware runs is not known
      // until the beacon is read again
      if (mounted) _fail(restarted ? _unknownAfterRestart('$e') : '$e');
    } finally {
      Ble.instance.fastLink(false);
      Ble.instance.keepScreenOn(false);
    }
  }

  static String _unknownAfterRestart(String why) =>
      'Не удалось проверить, какая прошивка запустилась ($why). Нажмите «Повторить»: версия покажется сверху';

  /// Restarts the beacon, waits for it on the air and reads its slots again.
  Future<List<SlotInfo>> _restartAndRead(SmpClient smp) async {
    final resetAt = DateTime.now();
    setState(() => _stage = 'Маячок перезагружается на новую прошивку');
    try {
      await smp.reset();
    } on BleException {
      // the link dropped under the command: what the beacon did shows below
    }
    await Ble.instance.disconnect();
    await _waitForBeacon(resetAt);
    if (!mounted) return const [];
    setState(() => _stage = 'Проверяю, какая прошивка запустилась');
    return _connect();
  }

  /// MCUboot swaps the two images, which takes a while, then the beacon
  /// advertises again: wait for a packet that is newer than the restart.
  Future<void> _waitForBeacon(DateTime since) async {
    // the last packets before the restart may still be on their way
    final after = since.add(const Duration(seconds: 3));
    for (var i = 0; i < 180; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!mounted) return;
      final r = _record;
      if (r != null && r.live && r.lastSeen.isAfter(after)) return;
    }
    throw BleException('Маячок не появился в эфире за три минуты после перезагрузки');
  }

  @override
  Widget build(BuildContext context) {
    final store = Services.of(context).beacons;
    return PopScope(
      canPop: !_working,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) showSnack(context, 'Идёт обновление: дождитесь конца или нажмите «Отмена»');
      },
      child: Scaffold(
        appBar: AppBar(title: Text('Прошивка: ${store.labelOf(widget.id)}')),
        body: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            _deviceCard(),
            if (_phase == _Phase.done)
              const Card(
                child: ListTile(
                  leading: Icon(Icons.check_circle, color: Colors.green),
                  title: Text('Прошивка обновлена'),
                  subtitle: Text('Привязка и настройки маячка сохранились'),
                ),
              ),
            if (_phase == _Phase.ready || _phase == _Phase.done) _fileCard(),
            if (_working) _progressCard(),
            if (_phase == _Phase.failed)
              Card(
                color: Theme.of(context).colorScheme.errorContainer,
                child: Column(children: [
                  ListTile(leading: const Icon(Icons.error_outline), title: Text(_error ?? 'Ошибка')),
                  OverflowBar(alignment: MainAxisAlignment.end, children: [
                    TextButton(onPressed: _open, child: const Text('Повторить')),
                  ]),
                ]),
              ),
          ],
        ),
      ),
    );
  }

  Widget _deviceCard() {
    final d = _device;
    return Card(
      child: ListTile(
        leading: _phase == _Phase.connecting
            ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 3))
            : const Icon(Icons.memory),
        title: Text(_phase == _Phase.connecting
            ? 'Подключаюсь к маячку…'
            : d == null
                ? 'В маячке: версия неизвестна'
                : 'В маячке: версия ${d.number}'),
        subtitle: Text(_phase == _Phase.connecting
            ? 'Маячок должен быть рядом и не в полёте'
            : d == null || d.board == 0
                ? 'Плата не указана (прошивка собрана до версии 0.1.0)'
                : 'Плата: ${boardName(d.board)}'),
      ),
    );
  }

  Widget _fileCard() {
    final f = _file;
    return Card(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ListTile(
          leading: const Icon(Icons.insert_drive_file_outlined),
          title: Text(f == null ? 'Файл прошивки не выбран' : 'Файл: версия ${f.version.number}'),
          subtitle: Text(f == null
              ? 'Нужен zephyr.signed.bin, собранный для этой платы и подписанный вашим ключом'
              : '${_fileName ?? ''}\n${f.version.board == 0 ? 'Плата не указана' : 'Плата: ${boardName(f.version.board)}'} · ${(f.bytes.length / 1024).round()} КБ'),
          isThreeLine: f != null,
        ),
        if (_fileProblem != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(Icons.warning_amber, color: _blocked ? Theme.of(context).colorScheme.error : Colors.orange),
              const SizedBox(width: 8),
              Expanded(child: Text(_fileProblem!)),
            ]),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Wrap(spacing: 8, children: [
            OutlinedButton(onPressed: _pick, child: Text(f == null ? 'Выбрать файл' : 'Другой файл')),
            FilledButton(onPressed: _blocked ? null : _update, child: const Text('Обновить')),
          ]),
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Text(
              'Обновление занимает одну-две минуты. Держите телефон рядом с маячком. '
              'Если новая прошивка не запустится, маячок сам вернётся на прежнюю.'),
        ),
      ]),
    );
  }

  Widget _progressCard() {
    final total = _file?.bytes.length ?? 1;
    final uploading = _phase == _Phase.uploading;
    final elapsed = DateTime.now().difference(_started).inMilliseconds / 1000;
    final rate = elapsed > 1 ? _sent / elapsed : 0.0;
    final left = rate > 0 ? ((total - _sent) / rate).round() : null;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(_stage, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          LinearProgressIndicator(value: uploading ? _sent / total : null),
          const SizedBox(height: 8),
          if (uploading)
            Text('${(_sent * 100 / total).round()} % · ${(rate / 1024).toStringAsFixed(1)} КБ/с'
                '${left == null ? '' : ' · осталось ${left < 60 ? '$left с' : '${(left / 60).ceil()} мин'}'}'),
          if (!uploading) const Text('Не отходите от маячка: это занимает до минуты'),
          if (uploading)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(onPressed: () => setState(() => _cancel = true), child: const Text('Отмена')),
            ),
        ]),
      ),
    );
  }
}
