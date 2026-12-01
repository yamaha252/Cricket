// Bonding with a beacon: shared by the beacon page and the setup wizard.

import 'dart:async';

import '../protocol/cricket.dart';
import 'ble.dart';

/// Bonds with the beacon at [address] over the GATT link that is already
/// open; returns at once when the phone is bonded. Throws [BleException] when
/// the beacon refuses (pairing window closed) or the phone does not start.
/// [alive] stops the polling when the page that asked is gone.
///
/// [forgotten]: the beacon advertises that no phone is bonded with it. A bond
/// the phone still holds is then stale (the beacon was erased or told to
/// forget phones); [onStale] is called before the phone is asked to pair
/// again, so the page can tell the user what to confirm.
Future<void> bondWithBeacon(String address,
    {required bool Function() alive, bool forgotten = false, void Function()? onStale}) async {
  final state = await Ble.instance.bondState(address);
  if (state == 'bonded' && !forgotten) return;
  if (state != 'none' && forgotten) {
    onStale?.call();
    return _bondAgain(address, alive);
  }
  // The bond broadcast did not reach the app on a Pixel 7 Pro (DK test
  // 2026-11-30) although Android had bonded: poll the bond state too.
  var settled = false;
  final bonded = Future.any<Map>([
    Ble.instance.connStream
        .where((e) => e['event'] == 'bond' && e['address'] == address)
        .firstWhere((e) => e['bond'] != 'bonding'),
    _pollBond(address, () => settled || !alive()),
  ]).timeout(const Duration(seconds: 40)).whenComplete(() => settled = true);
  bonded.ignore(); // errors are handled by the await below
  if (!await Ble.instance.createBond(address)) {
    settled = true;
    throw BleException('Телефон не начал привязку');
  }
  final e = await bonded;
  if (e['bond'] != 'bonded') {
    throw BleException(e['status'] == forgottenStatus
        ? 'Привязка не прошла: $forgottenText'
        : 'Привязка отклонена: окно привязки закрыто?');
  }
}

const staleHintText = 'В телефоне осталась старая привязка к этому маячку. '
    'Подтвердите запрос «Pair» в уведомлениях телефона — на это 30 с';
const staleBondText = 'Привязка не обновлена. Подтвердите запрос «Pair» в уведомлениях телефона '
    'за 30 с; если запроса нет, забудьте устройство в настройках Bluetooth телефона и повторите';

/// The phone holds a bond the beacon has dropped. Android 17 on a Pixel 7 Pro
/// (DK test 2026-12-01) asks by itself to pair again, with a "Pairing
/// request" notification, as soon as the link is up; it sends no bond events
/// meanwhile and keeps the old bond when the request is not confirmed. So
/// the beacon is asked instead: its status, readable without a bond, says
/// when a phone has bonded with it.
Future<void> _bondAgain(String address, bool Function() alive) async {
  await Ble.instance.createBond(address); // false when the phone is already asking
  try {
    for (var i = 0; i < 35 && alive(); i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final st = CricketStatus.parse(await Ble.instance.read(statusUuid));
      if (st != null && !st.flags2.unowned) return;
    }
  } on BleException {
    // the beacon gives up after 30 s and drops the link
  }
  throw BleException(staleBondText);
}

/// Completes like a bond event once Android reports the bond as made, or as
/// gone again after it was in progress (pairing refused or cancelled).
/// Stops polling once [stop] says the answer came another way.
Future<Map> _pollBond(String address, bool Function() stop) async {
  var started = false;
  for (var i = 0; i < 80 && !stop(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    if (stop()) break;
    final s = await Ble.instance.bondState(address);
    if (s == 'bonded') return {'bond': s};
    if (s == 'bonding') {
      started = true;
    } else if (started) {
      return {'bond': s};
    }
  }
  return Completer<Map>().future; // leave it to the timeout
}
