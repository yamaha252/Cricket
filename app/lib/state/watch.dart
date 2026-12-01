// The watch: Android keeps listening for the user's own beacons while the app
// is closed and raises a notification when one is in trouble (D-51). The
// native service does the work (WatchService.kt); this is its switch.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../ble/ble.dart';
import 'beacons.dart';

class WatchState extends ChangeNotifier {
  WatchState(this.beacons) {
    beacons.addListener(_onBeacons);
    // the service started or stopped: its notification has a "switch off" button
    _sub = Ble.instance.connStream.where((e) => e['event'] == 'watch').listen((_) => sync(restart: false));
  }

  StreamSubscription? _sub;

  final BeaconStore beacons;

  /// Switched on by the user.
  bool on = false;

  /// The service is alive. False with [on] true: Android stopped it and it
  /// could not be started again (the app was not on screen).
  bool running = false;

  /// Android only: iOS gives a closed app no scan that would find a beacon by
  /// its manufacturer data.
  bool get available => defaultTargetPlatform == TargetPlatform.android;

  String _sentMine = '';

  String _key(Map<int, String> m) => (m.entries.map((e) => '${e.key}=${e.value}').toList()..sort()).join(';');

  /// On start and every time the app comes to the screen: picks up what the
  /// service heard, and starts it again if the system had stopped it.
  Future<void> sync({bool restart = true}) async {
    if (!available) return;
    final st = await Ble.instance.watchState();
    if (st == null) return;
    beacons.mergeWatch(await Ble.instance.watchSeen());
    on = st.wanted;
    running = st.running;
    if (on && beacons.mine.isEmpty) {
      // the last own beacon was removed: nothing left to watch
      await Ble.instance.watchStop();
      on = running = false;
    }
    if (restart && on && !running && beacons.mine.isNotEmpty) {
      running = await Ble.instance.watchStart(beacons.mine);
      if (running) _sentMine = _key(beacons.mine);
    }
    notifyListeners();
  }

  /// Returns why it could not be switched on, null when done.
  Future<String?> setOn(bool value) async {
    if (!value) {
      await Ble.instance.watchStop();
      on = running = false;
      notifyListeners();
      return null;
    }
    if (beacons.mine.isEmpty) return 'Сторож следит за своими маячками: сначала привяжите маячок';
    if (!await Ble.instance.requestNotifications()) {
      return 'Без разрешения на уведомления сторож не сможет сообщить о тревоге';
    }
    if (!await Ble.instance.watchStart(beacons.mine)) {
      return 'Сторож не запустился: проверьте разрешения Bluetooth и геолокации';
    }
    _sentMine = _key(beacons.mine);
    on = running = true;
    notifyListeners();
    return null;
  }

  /// A beacon was bonded, renamed or removed: the service needs the new list.
  void _onBeacons() {
    if (!on || !running) return;
    final k = _key(beacons.mine);
    if (k == _sentMine) return;
    _sentMine = k;
    if (beacons.mine.isEmpty) {
      setOn(false);
    } else {
      Ble.instance.watchStart(beacons.mine);
    }
  }

  @override
  void dispose() {
    beacons.removeListener(_onBeacons);
    _sub?.cancel();
    super.dispose();
  }
}
