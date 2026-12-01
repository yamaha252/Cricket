import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart';

import '../app.dart';
import '../ble/ble.dart';
import '../ble/pairing.dart';
import '../protocol/cricket.dart';
import '../state/beacons.dart';
import '../state/nav.dart';
import 'beacon_settings_page.dart';
import 'beacons_page.dart';
import 'dfu_page.dart';
import 'setup_page.dart';
import 'signals_page.dart';
import 'widgets.dart';

class BeaconPage extends StatefulWidget {
  const BeaconPage({super.key, required this.id});
  final int id;

  @override
  State<BeaconPage> createState() => _BeaconPageState();
}

class _BeaconPageState extends State<BeaconPage> {
  bool _sound = false;
  Timer? _beepTimer;
  DateTime _lastBeep = DateTime.fromMillisecondsSinceEpoch(0);
  bool _busy = false;
  String? _connected; // address of the open GATT link
  String? _contact;

  // Search mode (docs/protocol.md, SEARCH): while this page is open the
  // beacon is asked to advertise every 100 ms, so the dial follows the phone.
  static const _searchMinutes = 5;
  static final _never = DateTime.fromMillisecondsSinceEpoch(0);
  bool _search = true; // wanted by the user
  bool _searchHold = false; // another page owns the GATT link
  bool _searchUnsupported = false; // older firmware
  DateTime? _searchUntil; // the beacon's search mode runs until then, by our count
  DateTime _searchTried = _never;
  int _searchFails = 0; // in a row: each next attempt waits twice as long
  String? _searchNote; // why it is not on
  DateTime _searchSentAt = _never; // the flag in the advertising follows a little later
  DateTime _pendingTried = _never; // settings changed while the beacon was out of reach
  Timer? _searchTimer;

  @override
  void initState() {
    super.initState();
    Ble.instance.keepScreenOn(true);
    _beepTimer = Timer.periodic(const Duration(milliseconds: 50), (_) => _tick());
    _searchTimer = Timer.periodic(const Duration(seconds: 1), (_) => _searchTick());
  }

  @override
  void dispose() {
    // The beacon is not told to stop: that takes a connection this page can
    // no longer own; its search mode runs out by itself within minutes.
    _searchTimer?.cancel();
    _beepTimer?.cancel();
    Ble.instance.keepScreenOn(false);
    if (_connected != null) Ble.instance.disconnect();
    super.dispose();
  }

  /// Metal-detector sound: the stronger the signal, the faster the beeps.
  void _tick() {
    if (!_sound || !mounted) return;
    final r = Services.of(context).beacons.beacons[widget.id];
    if (r == null || r.age > r.heardWindow || r.smoothRssi == null) return;
    final f = rssiFraction(r.smoothRssi!);
    final period = Duration(milliseconds: (1500 - 1400 * f).round());
    if (DateTime.now().difference(_lastBeep) >= period) {
      _lastBeep = DateTime.now();
      Ble.instance.beep(40);
    }
  }

  // ---------------------------------------------------------------- search mode

  /// Once a second while the beacon is heard: sends settings that were changed
  /// while it was out of reach, then keeps its search mode on (renewed a minute
  /// before it runs out, and again when the beacon dropped it: arming, restart).
  /// A failed attempt is repeated after 30 s, then 1, 2 and 4 min: each one
  /// takes the scanner away for a few seconds.
  Future<void> _searchTick() async {
    if (!mounted || _searchHold || _busy) return;
    final store = Services.of(context).beacons;
    final r = store.beacons[widget.id];
    if (r == null || r.age > r.heardWindow) return;
    final now = DateTime.now();

    final pending = store.pendingSettings(r.id);
    if (pending != null && now.difference(_pendingTried) >= const Duration(seconds: 30)) {
      _pendingTried = now;
      await _sendPending(pending);
      return;
    }

    if (!_search || _searchUnsupported) return;
    // The beacon says in its advertising whether search mode is on.
    final on = r.status.flags2.searchMode;
    if (!on && _searchUntil != null && now.difference(_searchSentAt) > const Duration(seconds: 10)) {
      _searchUntil = null; // dropped by the beacon
    }
    if (on && _searchUntil != null && _searchUntil!.difference(now) > const Duration(minutes: 1)) return;
    if (now.difference(_searchTried) < Duration(seconds: 30 << _searchFails.clamp(0, 3))) return;
    _searchTried = now;
    // The command is open to everyone while the beacon is lost, otherwise it
    // needs the bond. iOS never tells an app whether it is bonded: there a
    // beacon marked as own is taken as bonded.
    var allowed = r.status.mode.isLost;
    if (!allowed && store.mine.containsKey(r.id)) {
      allowed = defaultTargetPlatform != TargetPlatform.android ||
          await Ble.instance.bondState(r.address).catchError((_) => 'none') == 'bonded';
    }
    if (!mounted || _busy || !_search || _searchHold) return;
    if (!allowed) {
      setState(() => _searchNote = 'Доступен привязанному телефону или когда маячок в тревоге');
      return;
    }
    await _sendSearch(_searchMinutes);
  }

  Future<void> _sendSearch(int minutes) async {
    int? status;
    final ok = await _withLink(() async {
      status = await Ble.instance.write(controlUuid, Command.search(minutes));
    }, quiet: true);
    if (!mounted) return;
    setState(() {
      if (ok && status == 0) {
        _searchUntil = minutes == 0 ? null : DateTime.now().add(Duration(minutes: minutes));
        _searchSentAt = DateTime.now();
        _searchNote = null;
        _searchFails = 0;
      } else if (minutes == 0) {
        _searchNote = null; // it runs out by itself
      } else if (status == 6) {
        _searchUnsupported = true; // "request not supported": firmware without SEARCH
      } else {
        _searchFails++;
        _searchUntil = null;
        _searchNote = status == 5 || status == 15
            ? 'Не включён: телефон не привязан к маячку'
            : 'Не включён: маячок не ответил, попытка повторится';
      }
    });
  }

  /// Settings saved on the phone while the beacon was out of reach.
  Future<void> _sendPending(Uint8List tlv) async {
    final store = Services.of(context).beacons;
    int? status;
    final ok = await _withLink(() async {
      status = await Ble.instance.write(settingsUuid, tlv);
      if (status == 0) await store.cacheSettings(widget.id, await Ble.instance.read(settingsUuid));
    }, quiet: true);
    if (!mounted) return;
    if (ok && status == 0) {
      await store.setPendingSettings(widget.id, null);
      if (mounted) showSnack(context, 'Отложенные настройки отправлены маячку');
    } else if (ok) {
      // The beacon refused them: keeping them would repeat the refusal forever.
      await store.setPendingSettings(widget.id, null);
      if (mounted) showSnack(context, 'Маячок не принял отложенные настройки: ${gattStatusText(status ?? -1)}');
    }
  }

  void _setSearch(bool on) {
    setState(() {
      _search = on;
      _searchNote = null;
      _searchTried = _never;
      _searchFails = 0;
    });
    if (!on && _searchUntil != null && !_busy) {
      _searchUntil = null;
      _sendSearch(0);
    }
  }

  String _searchText(BeaconRecord r) {
    if (_searchUnsupported) return 'Прошивка маячка его не поддерживает';
    if (!_search) return 'Выключен: маячок шлёт пакеты редко, показания запаздывают';
    if (_searchNote != null) return _searchNote!;
    // the flag below is from the last packet: says nothing once the beacon is silent
    if (r.age > r.heardWindow) return 'Включится, когда маячок будет слышен';
    if (!r.status.flags2.searchMode) return 'Включается…';
    return r.fast
        ? 'Маячок шлёт пакеты 10 раз в секунду'
        : 'Включён, но пакеты доходят редко: сигнал слабый';
  }

  /// What is going on with the beacon, in words: shown above everything else.
  (IconData, Color, String) _headline(BeaconRecord r, bool pending) {
    final s = r.status;
    final scheme = Theme.of(context).colorScheme;
    if (r.reach == Reach.flying) {
      return (Icons.flight_takeoff, scheme.outline,
          'В полёте или вне связи ${formatAge(r.age)}. Пока дрон заармлен, радио маячка молчит: команды и настройки недоступны');
    }
    if (r.reach == Reach.silent) {
      return (Icons.sensors_off, scheme.outline, 'Не слышен ${formatAge(r.age)}: команды и настройки недоступны');
    }
    if (s.flags2.linkWarning) {
      return (Icons.settings_remote, Colors.orange,
          'Чирикает: после полёта нет связи с пультом. Отключите аккумулятор дрона — замолчит. Иначе через минуту начнётся громкая тревога');
    }
    if (s.mode.isLost) {
      return (Icons.warning_amber, scheme.error,
          '${s.mode == BeaconMode.escalate ? 'Тревога начинается' : 'Потерян'}${s.minutesInMode == 0 ? ' меньше минуты назад' : ' ${modeDuration(s)} назад'}${s.flags.beeping ? ', пищит' : ''}');
    }
    if (s.flags2.trialAlarm) return (Icons.volume_up, Colors.orange, 'Идёт пробная тревога');
    if (pending) return (Icons.schedule_send, Colors.orange, 'На связи. Отложенные настройки сейчас отправятся');
    if (s.mode == BeaconMode.onDrone) {
      // The preflight check in words: what its beeps said.
      if (s.flags2.preflightLow) {
        return (Icons.battery_alert, Colors.orange,
            'Батарея маячка разряжена. Подержите дрон включённым: она заряжается от него${s.flags2.fcAnswers ? '' : '. Полётник не отвечает'}');
      }
      if (!s.flags2.fcAnswers) {
        return (Icons.report_problem, Colors.orange,
            'На дроне, но полётник не отвечает: проверьте провода и MSP на порту');
      }
      return (Icons.check_circle, Colors.green, 'Готов к полёту: батарея маячка в порядке, полётник отвечает');
    }
    if (s.mode == BeaconMode.lowBat) return (Icons.battery_alert, Colors.orange, 'Батарея маячка садится: писк выключен');
    return (Icons.check_circle, Colors.green, 'На связи, ждёт');
  }

  // ---------------------------------------------------------------- GATT actions

  /// Runs [action] over a GATT link and drops the link. Returns false when it
  /// failed; [quiet] keeps the failure off the screen (background actions).
  Future<bool> _withLink(Future<void> Function() action, {bool quiet = false}) async {
    final r = Services.of(context).beacons.beacons[widget.id];
    if (r == null) return false;
    var ok = false;
    setState(() => _busy = true);
    try {
      if (_connected != r.address) {
        await Ble.instance.connect(r.address);
        _connected = r.address;
        Ble.instance.connStream
            .firstWhere((e) => e['event'] == 'state' && e['state'] == 'disconnected')
            .then((_) => _connected = null);
      }
      await action();
      ok = true;
    } on TimeoutException {
      // The native side may still be waiting (pairing dialog left open):
      // dropping the link frees it for the next action.
      _connected = null;
      await Ble.instance.disconnect();
      if (mounted && !quiet) showSnack(context, 'Маячок не ответил вовремя');
    } on PlatformException catch (e) {
      if (mounted && !quiet) showSnack(context, e.message ?? e.code);
    } on BleException catch (e) {
      _connected = null;
      var msg = '$e';
      if (e.message == 'Disconnected' && !quiet) {
        // The beacon drops a phone that tries to pair outside the pairing
        // window (a command needing encryption makes Android try).
        // iOS never tells an app whether it is bonded, so no hint there.
        final unbonded = defaultTargetPlatform == TargetPlatform.android &&
            await Ble.instance.bondState(r.address) != 'bonded';
        msg = unbonded
            ? 'Телефон не привязан: удержите кнопку маячка 3 с и нажмите «Привязать»'
            : 'Связь с маячком прервалась';
      }
      if (mounted && !quiet) showSnack(context, msg);
    } finally {
      // Drop the link after every action: while a GATT connection is open the
      // Pixel delivers no scan results, so the RSSI dial and the bearing
      // would freeze for as long as the page stayed open (DK test 2026-11-30).
      if (_connected != null || !mounted) {
        _connected = null;
        await Ble.instance.disconnect();
      }
      if (mounted) setState(() => _busy = false);
    }
    return ok;
  }

  Future<void> _command(Uint8List cmd, String done) => _withLink(() async {
        final st = await Ble.instance.write(controlUuid, cmd);
        if (!mounted) return;
        if (st == 0) {
          showSnack(context, done);
        } else if (st == 5 || st == 15) {
          showSnack(context, 'Команда только для привязанного телефона');
        } else {
          showSnack(context, 'Ошибка: ${gattStatusText(st)}');
        }
      });

  Future<void> _readContact() => _withLink(() async {
        final v = await Ble.instance.read(ownerUuid);
        if (!mounted) return;
        setState(() => _contact = v.isEmpty ? '' : utf8.decode(v, allowMalformed: true));
      });

  Future<void> _pair() async {
    final store = Services.of(context).beacons;
    final r = store.beacons[widget.id];
    if (r == null) return;
    await _withLink(() async {
      await bondWithBeacon(r.address,
          alive: () => mounted,
          forgotten: r.status.flags2.unowned,
          onStale: () => showSnack(context, staleHintText));
      if (!mounted) return;
      final label = await _askLabel(store.labelOf(widget.id));
      // Cancelled or left empty: keep the current name, never a blank one.
      store.setMine(
          widget.id, label == null || label.isEmpty ? store.labelOf(widget.id) : label);
      if (mounted) showSnack(context, 'Маячок привязан');
      _searchTried = _never; // the bond opens search mode: try now
      _searchFails = 0;
    });
  }

  Future<String?> _askLabel(String initial) {
    final c = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Название маячка'),
        content: TextField(controller: c, autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('OK')),
        ],
      ),
    );
  }

  Future<bool> _confirm(String text) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: Text(text),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Да')),
          ],
        ),
      ) ??
      false;

  // ---------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final services = Services.of(context);
    final store = services.beacons;
    return ListenableBuilder(
      listenable: Listenable.merge([store, services.locator, services.position]),
      builder: (context, _) {
        final r = store.beacons[widget.id];
        if (r == null) {
          return Scaffold(appBar: AppBar(), body: const Center(child: Text('Маячок не слышен')));
        }
        final mine = store.mine.containsKey(r.id);
        final s = r.status;
        return Scaffold(
          appBar: AppBar(
            title: Text(store.labelOf(r.id)),
            actions: [
              IconButton(
                tooltip: 'Что значит сигнал',
                icon: const Icon(Icons.help_outline),
                onPressed: () => Navigator.of(context)
                    .push(MaterialPageRoute(builder: (_) => const SignalsPage())),
              ),
              if (mine)
                IconButton(
                  tooltip: 'Переименовать',
                  icon: const Icon(Icons.edit),
                  onPressed: () async {
                    final l = await _askLabel(store.labelOf(r.id));
                    if (l != null && l.isNotEmpty) store.setMine(r.id, l);
                  },
                ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              if (_busy) const LinearProgressIndicator(),
              _headlineCard(r, mine, store.pendingSettings(r.id) != null),
              _navCard(services, r),
              _HotCold(
                record: r,
                sound: _sound,
                onSound: (v) => setState(() => _sound = v),
                search: _search && !_searchUnsupported,
                searchText: _searchText(r),
                onSearch: _searchUnsupported ? null : _setSearch,
              ),
              _trackCard(services, r),
              _infoCard(services, r),
              if (s.mode.isLost && !mine) _foundCard(r),
              _actionsCard(r, mine),
            ],
          ),
        );
      },
    );
  }

  Widget _headlineCard(BeaconRecord r, bool mine, bool pending) {
    final (icon, color, text) = _headline(r, pending);
    final scheme = Theme.of(context).colorScheme;
    final s = r.status;
    final online = r.reach == Reach.online;
    // The one thing to do in this situation, next to the words that name it.
    final actions = <Widget>[
      if (online && s.mode.isLost && mine)
        FilledButton(
            onPressed: _busy ? null : () => _command(Command.silence(), 'Тревога выключена'),
            child: const Text('Выключить тревогу')),
      if (online && s.mode.isLost)
        FilledButton.tonalIcon(
            icon: const Icon(Icons.volume_up),
            onPressed: _busy ? null : () => _command(Command.find(30), 'Пищит 30 с'),
            label: const Text('Пищать 30 с')),
      if (online && !mine && (s.flags2.unowned || s.flags.pairingWindow))
        FilledButton.icon(
            icon: const Icon(Icons.auto_fix_high),
            onPressed: _busy ? null : () => _openSetup(r),
            label: const Text('Настроить новый маячок')),
    ];
    return Card(
      color: s.mode.isLost && online ? scheme.errorContainer : null,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ListTile(
          leading: Icon(icon, color: color),
          title: Text(text),
          subtitle: pending && !online
              ? const Text('Изменённые настройки сохранены в телефоне и отправятся, когда маячок будет на связи')
              : null,
        ),
        if (actions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Wrap(spacing: 8, runSpacing: 4, children: actions),
          ),
      ]),
    );
  }

  /// Distance and direction to the best point known for the beacon.
  Widget _navCard(Services services, BeaconRecord r) {
    final loc = services.locator;
    final t = navTarget(r, estimate: loc.target == r.id ? loc.result : null);
    if (t == null) return const SizedBox.shrink();
    // On a drone that is not lost the flight controller's position is where
    // the user stands: nothing to walk to.
    if (t.kind == NavKind.fcGps && r.reach == Reach.online && !r.status.mode.isLost) {
      return const SizedBox.shrink();
    }
    final pos = services.position.last, fixTime = services.position.lastTime;
    final me = pos != null && fixTime != null && DateTime.now().difference(fixTime) < const Duration(seconds: 30)
        ? LatLng(pos.latitude, pos.longitude)
        : null;
    final what = switch (t.kind) {
      NavKind.estimate => 'Оценка по сигналу, ±${t.radiusM!.round()} м',
      NavKind.fcGps => 'Последние координаты полётника, ${formatAgo(t.age!)}',
      NavKind.lastHeard => 'Здесь телефон слышал маячок ${formatAgo(t.age!)}',
    };
    String title;
    String? hint;
    Widget leading = const Icon(Icons.place, size: 36);
    if (me == null) {
      title = 'Точка на карте';
      hint = 'Нет геолокации телефона: расстояние неизвестно';
    } else {
      final d = distanceM(me, t.point);
      // Closer than the point itself is known: the arrow would only spin.
      if (d < math.max(5.0, math.max(pos!.accuracy, t.radiusM ?? 0))) {
        title = 'Вы у точки (${formatDistance(d)})';
        hint = r.fresh
            ? 'Дальше — по уровню сигнала ниже'
            : t.kind == NavKind.lastHeard
                ? 'Отсюда маячок был слышен: походите вокруг, пока не появится сигнал'
                : 'Маячок не слышен: осмотритесь, проверьте деревья и крыши';
      } else {
        final bearing = bearingDeg(me, t.point);
        final a = arrowAngle(bearing,
            speedMs: pos.speed, courseDeg: pos.heading, speedAccuracyMs: pos.speedAccuracy);
        title = '${formatDistance(d)} на ${compassPoint(bearing)}';
        hint = a.byCourse ? 'Стрелка показывает, куда повернуть' : 'Стрелка: север вверху. Пойдёте — покажет, куда повернуть';
        leading = Transform.rotate(
          angle: a.angle * math.pi / 180,
          child: Icon(Icons.navigation, size: 36, color: Theme.of(context).colorScheme.primary),
        );
      }
    }
    return Card(
      child: Column(children: [
        ListTile(
          leading: leading,
          title: Text(title, style: Theme.of(context).textTheme.titleMedium),
          subtitle: Text('$what\n$hint'),
          isThreeLine: true,
        ),
        OverflowBar(alignment: MainAxisAlignment.end, children: [
          TextButton(
            onPressed: () async {
              final ok = await Ble.instance.openMap(
                  t.point.latitude, t.point.longitude, Services.of(context).beacons.labelOf(r.id));
              if (!ok && mounted) showSnack(context, 'На телефоне нет приложения карт');
            },
            child: const Text('В картах телефона'),
          ),
          TextButton(
            onPressed: () {
              loc.select(r.id);
              Navigator.of(context).pop();
              services.showMap(focus: t.point);
            },
            child: const Text('На карте'),
          ),
        ]),
      ]),
    );
  }

  Future<void> _openSetup(BeaconRecord r, {int step = 0}) async {
    if (_connected != null) {
      await Ble.instance.disconnect();
      _connected = null;
    }
    if (!mounted) return;
    _searchHold = true;
    await Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => SetupPage(id: r.id, initialStep: step)));
    _searchHold = false;
    _searchTried = _never;
  }

  Widget _trackCard(Services services, BeaconRecord r) {
    final loc = services.locator;
    final active = loc.target == r.id && loc.recording;
    final n = loc.samples[r.id]?.length ?? 0;
    return Card(
      child: Column(children: [
        SwitchListTile(
          title: const Text('Пеленг: записывать сигнал и GPS'),
          subtitle: Text(services.position.reduced
              ? 'Геолокация приблизительная: точки не записываются. Включите точную геопозицию в настройках телефона'
              : n == 0
              ? 'Ходите вокруг: приложение построит область, где лежит маячок'
              : 'Точек: $n${loc.target == r.id && loc.result != null ? ', оценка ±${loc.result!.radiusM.round()} м' : ''}'),
          value: active,
          onChanged: (v) {
            loc.select(r.id);
            loc.setRecording(v);
          },
        ),
        OverflowBar(alignment: MainAxisAlignment.end, children: [
          if (n > 0) TextButton(onPressed: () => loc..select(r.id)..clear(), child: const Text('Сбросить')),
          TextButton(
            onPressed: () {
              loc.select(r.id);
              Navigator.of(context).pop();
              services.showMap(focus: loc.result?.best ?? (r.status.hasPosition ? LatLng(r.status.lat, r.status.lon) : null));
            },
            child: const Text('Точки на карте'),
          ),
        ]),
      ]),
    );
  }

  /// Everything an engineer wants and a searcher does not: folded by default.
  Widget _infoCard(Services services, BeaconRecord r) {
    final s = r.status;
    final h = r.heardAt;
    final rows = <(String, String)>[
      ('ID', s.idHex),
      ('Режим', '${s.mode.label}, ${modeDuration(s)}'),
      ('Батарея', batteryText(s)),
      ('Радио', '${phyLabel(r)} · пакетов Coded ${r.codedPackets}, 1M ${r.oneMPackets}, сейчас ${r.packetRate.toStringAsFixed(1)} в секунду'),
      ('RSSI на 1 м', '${s.txAt1m} дБм'),
      ('Флаги', s.flags.describe().isEmpty ? '—' : s.flags.describe().join(', ')),
      ('Последний пакет', '${formatAge(r.age)} назад'),
      if (s.hasPosition)
        ('GPS полётника', '${s.lat.toStringAsFixed(6)}, ${s.lon.toStringAsFixed(6)}, ${formatAge(r.positionAge)} назад'),
      if (h != null)
        ('Слышен из точки', '${h.lat.toStringAsFixed(6)}, ${h.lon.toStringAsFixed(6)}, ${r.heardRssi ?? '?'} дБм'),
    ];
    return Card(
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        title: const Text('Подробности'),
        subtitle: Text('${s.mode.label} · батарея ${batteryText(s)}'),
        shape: const Border(),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        children: [
          for (final (k, v) in rows)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(width: 130, child: Text(k, style: Theme.of(context).textTheme.bodySmall)),
                Expanded(child: SelectableText(v)),
              ]),
            ),
        ],
      ),
    );
  }

  Widget _foundCard(BeaconRecord r) => Card(
        color: Theme.of(context).colorScheme.tertiaryContainer,
        child: ListTile(
          leading: const Icon(Icons.contact_phone),
          title: const Text('Чужой потерянный маячок'),
          subtitle: Text(_contact == null
              ? 'Прочитайте контакт владельца'
              : (_contact!.isEmpty ? 'Владелец не оставил контакт' : _contact!)),
          trailing: TextButton(onPressed: _busy ? null : _readContact, child: const Text('Контакт')),
        ),
      );

  Widget _actionsCard(BeaconRecord r, bool mine) {
    final store = Services.of(context).beacons;
    final s = r.status;
    final pairingOpen = s.flags.pairingWindow;
    // Commands need a connection: not while the beacon is silent (in flight,
    // out of range). Settings open anyway and keep the changes for later.
    final b = _busy || r.reach != Reach.online;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Пищать и мигать', style: Theme.of(context).textTheme.titleSmall),
          Wrap(spacing: 8, children: [
            for (final sec in [10, 30, 60])
              FilledButton.tonal(
                  onPressed: b ? null : () => _command(Command.find(sec), 'Пищит $sec с'), child: Text('$sec с')),
            OutlinedButton(onPressed: b ? null : () => _command(Command.find(0), 'Писк остановлен'), child: const Text('Стоп')),
          ]),
          const Divider(),
          Wrap(spacing: 8, runSpacing: 4, children: [
            // «Настроить новый маячок» is in the headline when it applies
            if (mine ? pairingOpen : !(s.flags2.unowned || pairingOpen))
              FilledButton.tonalIcon(
                icon: const Icon(Icons.link),
                onPressed: b ? null : _pair,
                label: Text(pairingOpen ? 'Привязать (окно открыто)' : 'Привязать'),
              ),
            if (mine)
              OutlinedButton.icon(
                icon: const Icon(Icons.tune),
                label: const Text('Настройки маячка'),
                onPressed: _busy
                    ? null
                    : () async {
                        // The settings page opens its own link.
                        if (_connected != null) {
                          await Ble.instance.disconnect();
                          _connected = null;
                        }
                        if (!mounted) return;
                        _searchHold = true;
                        await Navigator.of(context).push(MaterialPageRoute(
                            builder: (_) => BeaconSettingsPage(id: r.id, title: store.labelOf(r.id))));
                        _searchHold = false;
                        _searchTried = _never;
                      },
              ),
            if (mine) OutlinedButton(onPressed: b ? null : _readContact, child: const Text('Контакт')),
          ]),
          if (!mine)
            TextButton(
              onPressed: () async {
                final locator = Services.of(context).locator;
                if (await _confirm('Убрать маячок из списка? Он появится снова, когда будет слышен.')) {
                  locator.drop(r.id);
                  store.forget(r.id);
                  if (mounted) Navigator.of(context).pop();
                }
              },
              child: const Text('Убрать из списка'),
            ),
          if (mine && _contact != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text('Контакт: ${_contact!.isEmpty ? '—' : _contact}')),
          if (mine) ...[
            const Divider(),
            Text('Обслуживание', style: Theme.of(context).textTheme.titleSmall),
            Wrap(spacing: 8, children: [
              TextButton(
                onPressed: b
                    ? null
                    : () async {
                        // The update page opens its own link.
                        if (_connected != null) {
                          await Ble.instance.disconnect();
                          _connected = null;
                        }
                        if (!mounted) return;
                        _searchHold = true;
                        await Navigator.of(context)
                            .push(MaterialPageRoute(builder: (_) => DfuPage(id: r.id)));
                        _searchHold = false;
                        _searchTried = _never;
                      },
                child: const Text('Обновить прошивку'),
              ),
              TextButton(
                  onPressed: b ? null : () => _command(Command.dfu(), 'Окно обновления открыто на 5 мин'),
                  child: const Text('Окно DFU')),
              TextButton(
                onPressed: b
                    ? null
                    : () async {
                        if (await _confirm('Маячок забудет все телефоны, кроме этого. Продолжить?')) {
                          _command(Command.forget(), 'Остальные телефоны забыты');
                        }
                      },
                child: const Text('Забыть другие телефоны'),
              ),
              TextButton(
                onPressed: b
                    ? null
                    : () async {
                        if (await _confirm('Вернуть настройки Bluetooth по умолчанию?')) {
                          _command(Command.defaults(), 'Настройки сброшены');
                        }
                      },
                child: const Text('Настройки по умолчанию'),
              ),
              TextButton(
                onPressed: () async {
                  if (await _confirm('Убрать маячок из своих? Привязка в телефоне останется.')) {
                    store.setMine(r.id, null);
                  }
                },
                child: const Text('Убрать из своих'),
              ),
            ]),
          ],
        ]),
      ),
    );
  }
}

class _HotCold extends StatelessWidget {
  const _HotCold({
    required this.record,
    required this.sound,
    required this.onSound,
    required this.search,
    required this.searchText,
    required this.onSearch,
  });
  final BeaconRecord record;
  final bool sound;
  final ValueChanged<bool> onSound;
  final bool search;
  final String searchText;
  final ValueChanged<bool>? onSearch; // null: the beacon cannot do it

  @override
  Widget build(BuildContext context) {
    final heard = record.age < record.heardWindow && record.smoothRssi != null;
    final rssi = record.smoothRssi;
    final f = heard ? rssiFraction(rssi!) : 0.0;
    // With frequent packets (search mode) a second of them is enough to tell
    // warmer from colder; sparse ones need longer windows.
    final fast = record.fast;
    final now = record.medianRssi(fast ? fastWindow : const Duration(seconds: 2));
    final before = fast
        ? _medianBetween(record, const Duration(milliseconds: 3000), const Duration(milliseconds: 1500))
        : _medianBetween(record, const Duration(seconds: 6), const Duration(seconds: 3));
    String trend = '';
    if (heard && now != null && before != null) {
      final d = now - before;
      trend = d > 2 ? 'теплее ▲' : (d < -2 ? 'холоднее ▼' : 'так же');
    } else if (heard) {
      trend = 'жду ещё пакет, чтобы сравнить';
    }
    final color = heard ? heatColor(f) : Colors.grey;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(children: [
          SizedBox(
            width: 200,
            height: 200,
            child: Stack(alignment: Alignment.center, children: [
              SizedBox.expand(
                child: CircularProgressIndicator(
                  value: f,
                  strokeWidth: 18,
                  color: color,
                  backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
                ),
              ),
              Column(mainAxisSize: MainAxisSize.min, children: [
                Text(heard ? '${rssi!.round()}' : '—',
                    style: Theme.of(context).textTheme.displayMedium?.copyWith(color: color)),
                const Text('дБм'),
                if (heard && record.distanceM != null) Text(formatNear(record.distanceM!)),
              ]),
            ]),
          ),
          const SizedBox(height: 8),
          Text(heard ? trend : 'нет сигнала ${formatAge(record.age)}',
              style: Theme.of(context).textTheme.titleMedium),
          SwitchListTile(
            title: const Text('Быстрый поиск'),
            subtitle: Text(searchText),
            value: search,
            onChanged: onSearch,
          ),
          SwitchListTile(
            title: const Text('Звук как у металлоискателя'),
            value: sound,
            onChanged: onSound,
          ),
        ]),
      ),
    );
  }

  double? _medianBetween(BeaconRecord r, Duration from, Duration to) {
    final now = DateTime.now();
    final v = r.history
        .where((p) => p.time.isAfter(now.subtract(from)) && p.time.isBefore(now.subtract(to)))
        .map((p) => p.rssi)
        .toList()
      ..sort();
    return v.isEmpty ? null : v[v.length ~/ 2].toDouble();
  }
}
