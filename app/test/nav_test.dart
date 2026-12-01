import 'dart:convert';
import 'dart:typed_data';

import 'package:cricket/protocol/cricket.dart';
import 'package:cricket/state/beacons.dart';
import 'package:cricket/state/locator.dart';
import 'package:cricket/state/nav.dart';
import 'package:cricket/ui/beacons_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A status payload: mode, flags, second flags; position when [gps].
Uint8List payload({int mode = 4, int flags = 0, int flags2 = 0, bool gps = false, int gpsAgeS = 0}) {
  final b = ByteData(23)
    ..setUint8(0, 2)
    ..setUint32(1, 0xE1397DBB, Endian.little)
    ..setUint8(5, mode)
    ..setUint8(6, flags | (gps ? 0x04 : 0))
    ..setUint16(7, 3900, Endian.little)
    ..setInt8(9, -59)
    ..setInt32(12, 512345678, Endian.little)
    ..setInt32(16, 712345678, Endian.little)
    ..setUint16(20, gps ? gpsAgeS : 0xFFFF, Endian.little)
    ..setUint8(22, flags2);
  return b.buffer.asUint8List();
}

BeaconRecord record(Uint8List raw, {Duration ago = Duration.zero}) => BeaconRecord(0xE1397DBB)
  ..status = CricketStatus.parse(raw)!
  ..raw = raw
  ..live = true
  ..lastSeen = DateTime.now().subtract(ago);

void main() {
  test('a heard beacon survives a restart: saved and restored', () {
    final r = record(payload(mode: 2, gps: true, gpsAgeS: 40), ago: const Duration(minutes: 10))
      ..address = 'D9:65:05:82:8A:B4'
      ..name = 'Cricket'
      ..heardAt = (lat: 51.2, lon: 71.3, accuracyM: 6)
      ..heardRssi = -88;
    final back = BeaconRecord.fromJson(jsonDecode(jsonEncode(r.toJson())) as Map)!;
    expect(back.id, r.id);
    expect(back.status.mode, BeaconMode.alarm);
    expect(back.status.hasPosition, isTrue);
    expect(back.address, 'D9:65:05:82:8A:B4');
    expect(back.name, 'Cricket');
    expect(back.heardAt!.lat, 51.2);
    expect(back.heardRssi, -88);
    expect(back.fresh, isFalse);
    // the position was 40 s old ten minutes ago
    expect(back.positionAge.inSeconds, inInclusiveRange(640, 642));
    // not heard in this run, however recent the saved record
    back.lastSeen = DateTime.now();
    expect(back.reach, isNot(Reach.online));

    // a payload saved by a build with another layout is dropped, not misread
    final old = r.toJson()..['st'] = base64Encode(Uint8List(22)..[0] = 2);
    expect(BeaconRecord.fromJson(old), isNull);
  });

  test('what the watch heard while the app was closed is taken over when newer', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final store = BeaconStore();
    await store.loaded;
    String watch(Uint8List st, DateTime t, {bool place = false}) => jsonEncode({
          '3778641339': {
            'st': base64Encode(st),
            'addr': 'D9:65:05:82:8A:B4',
            't': t.millisecondsSinceEpoch,
            'rssi': -91,
            if (place) ...{'lat': 51.4, 'lon': 71.4, 'acc': 12.0},
          },
        });
    final now = DateTime.now();

    // The watch follows own beacons only: a record of one that is no longer
    // own (removed from the list since) is not brought back.
    expect(store.mergeWatch(watch(payload(mode: 2), now)), 0);
    expect(store.beacons, isEmpty);
    store.setMine(0xE1397DBB, 'DK');

    // Unknown to the app: appears as a record that was heard, not as one on the air.
    expect(store.mergeWatch(watch(payload(mode: 2, gps: true), now.subtract(const Duration(minutes: 5)), place: true)), 1);
    final r = store.beacons[0xE1397DBB]!;
    expect(r.status.mode, BeaconMode.alarm);
    expect(r.status.hasPosition, isTrue);
    expect(r.heardAt!.lat, 51.4);
    expect(r.heardRssi, -91);
    expect(r.fresh, isFalse);

    // An older packet changes nothing; a newer one updates the same record
    // and keeps the place when the watch had no fix.
    expect(store.mergeWatch(watch(payload(mode: 4), now.subtract(const Duration(hours: 1)))), 0);
    expect(r.status.mode, BeaconMode.alarm);
    expect(store.mergeWatch(watch(payload(mode: 3), now.subtract(const Duration(minutes: 1)))), 1);
    expect(identical(store.beacons[0xE1397DBB], r), isTrue);
    expect(r.status.mode, BeaconMode.beacon);
    expect(r.heardAt!.lat, 51.4);

    expect(store.mergeWatch('not json'), 0);
    expect(store.mergeWatch(jsonEncode({'1': {'st': 'AAAA'}})), 0);
    store.dispose();
  });

  test('"flying" is not said about a record that is days old', () {
    final onDrone = payload(mode: 0, flags: 0x01);
    expect(record(onDrone, ago: const Duration(minutes: 5)).reach, Reach.flying);
    expect(record(onDrone, ago: const Duration(days: 2)).reach, Reach.silent);
    expect(record(onDrone).reach, Reach.online);
  });

  test('in search mode three silent seconds mean the signal is gone', () {
    expect(record(payload()).heardWindow, const Duration(seconds: 12)); // STANDBY
    expect(record(payload(flags2: 0x08)).heardWindow, const Duration(seconds: 3));
  });

  test('the point to walk to: tight estimate, FC position, loose estimate, last reception', () {
    Estimate est(double radius) => Estimate(const LatLng(51.0, 71.0), radius, const [], -59, 10);
    final gps = record(payload(mode: 2, gps: true, gpsAgeS: 5));
    final noGps = record(payload(mode: 2));

    expect(navTarget(gps, estimate: est(12))!.kind, NavKind.estimate);
    expect(navTarget(gps, estimate: est(80))!.kind, NavKind.fcGps);
    expect(navTarget(gps)!.point.latitude, closeTo(51.2345678, 1e-9));
    expect(navTarget(noGps, estimate: est(80))!.kind, NavKind.estimate);

    // The last place of reception leads back only once the beacon is silent.
    noGps.heardAt = (lat: 51.5, lon: 71.5, accuracyM: 8);
    expect(navTarget(noGps), isNull);
    final silent = record(payload(mode: 2), ago: const Duration(minutes: 3))
      ..heardAt = (lat: 51.5, lon: 71.5, accuracyM: 8);
    final t = navTarget(silent)!;
    expect(t.kind, NavKind.lastHeard);
    expect(t.age!.inMinutes, 3);
    expect(navTarget(record(payload(), ago: const Duration(hours: 1))), isNull);
  });

  test('distance, bearing and compass point', () {
    const here = LatLng(51.0, 71.0);
    final north = LatLng(51.0 + 100 / 111320.0, 71.0);
    final east = LatLng(51.0, 71.0 + 100 / (111320.0 * 0.6293));
    expect(distanceM(here, north), closeTo(100, 1));
    expect(bearingDeg(here, north), closeTo(0, 0.5));
    expect(bearingDeg(here, east), closeTo(90, 0.5));
    expect(bearingDeg(north, here), closeTo(180, 0.5));
    expect(bearingDeg(east, here), closeTo(270, 0.5));
    expect(compassPoint(0), 'север');
    expect(compassPoint(44), 'северо-восток');
    expect(compassPoint(200), 'юг');
    expect(compassPoint(350), 'север');
    expect(compassPoint(293), 'северо-запад');
  });

  test('the arrow turns with the walk, and points by north when standing', () {
    // Walking east, the point is to the north: turn left.
    var a = arrowAngle(0, speedMs: 1.4, courseDeg: 90);
    expect(a.byCourse, isTrue);
    expect(a.angle, 270);
    // Walking straight at it.
    expect(arrowAngle(135, speedMs: 1.0, courseDeg: 135).angle, 0);
    // Standing, or no course from GPS: north up.
    a = arrowAngle(135, speedMs: 0.2, courseDeg: 300);
    expect(a.byCourse, isFalse);
    expect(a.angle, 135);
    expect(arrowAngle(135, speedMs: 2, courseDeg: -1).byCourse, isFalse);
    expect(arrowAngle(135).byCourse, isFalse);
    // a speed inside its own error is a standing phone with poor reception
    expect(arrowAngle(135, speedMs: 0.9, courseDeg: 210, speedAccuracyMs: 1.5).byCourse, isFalse);
    expect(arrowAngle(135, speedMs: 1.4, courseDeg: 210, speedAccuracyMs: 0.4).byCourse, isTrue);
  });

  test('distance from the signal: "next to you" instead of zero metres', () {
    expect(formatNear(0.3), 'рядом');
    expect(formatNear(12.4), '≈ 12 м');
    expect(formatNear(1500), '≈ 1.5 км');
  });
}
