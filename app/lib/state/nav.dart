// Where to walk: the best point the app knows for a beacon, and the way to it
// from the phone. No compass is used: the arrow follows the direction of
// walking, which GPS gives more reliably than a phone magnetometer.

import 'package:latlong2/latlong.dart';

import 'beacons.dart';
import 'locator.dart';

enum NavKind {
  /// Fitted from the signal while walking around (locator.dart).
  estimate,

  /// Last GPS fix the flight controller gave the beacon.
  fcGps,

  /// Where the phone stood when it last heard the beacon.
  lastHeard,
}

class NavTarget {
  const NavTarget(this.kind, this.point, {this.radiusM, this.age});
  final NavKind kind;
  final LatLng point;

  /// How far off the point may be, when known.
  final double? radiusM;

  /// How old the point is, when it has an age.
  final Duration? age;
}

/// An estimate this tight is closer to the beacon than the flight
/// controller's last fix, which may be from before the fall.
const tightEstimateM = 30.0;

/// The point to lead the user to. A tight signal estimate first, then the
/// flight controller's position, then a loose estimate; the place of the last
/// reception only once the beacon has fallen silent (while it is heard the
/// signal dial is the better guide).
NavTarget? navTarget(BeaconRecord r, {Estimate? estimate}) {
  if (estimate != null && estimate.radiusM <= tightEstimateM) {
    return NavTarget(NavKind.estimate, estimate.best, radiusM: estimate.radiusM);
  }
  final s = r.status;
  if (s.hasPosition) {
    return NavTarget(NavKind.fcGps, LatLng(s.lat, s.lon), age: r.positionAge);
  }
  if (estimate != null) {
    return NavTarget(NavKind.estimate, estimate.best, radiusM: estimate.radiusM);
  }
  final h = r.heardAt;
  if (h != null && !r.fresh) {
    return NavTarget(NavKind.lastHeard, LatLng(h.lat, h.lon), radiusM: h.accuracyM, age: r.age);
  }
  return null;
}

const _distance = Distance();

double distanceM(LatLng from, LatLng to) => _distance.as(LengthUnit.Meter, from, to);

/// Bearing from [from] to [to], degrees clockwise from north, 0…360.
double bearingDeg(LatLng from, LatLng to) => (_distance.bearing(from, to) + 360) % 360;

const _points = ['север', 'северо-восток', 'восток', 'юго-восток', 'юг', 'юго-запад', 'запад', 'северо-запад'];

/// Compass point for a bearing, as in «на северо-восток».
String compassPoint(double bearing) => _points[((bearing % 360 + 22.5) ~/ 45) % 8];

/// Slower than this the GPS course is noise (standing, turning on the spot).
const walkingSpeedMs = 0.7;

/// Angle to turn the "go there" arrow by, degrees clockwise from straight
/// ahead on the screen: relative to the direction of walking when the phone
/// moves ([speedMs], [courseDeg] from GPS), otherwise relative to north.
/// A speed no larger than its own error ([speedAccuracyMs], 0 when the phone
/// does not report it) is a phone standing under poor reception.
({double angle, bool byCourse}) arrowAngle(double bearing,
    {double? speedMs, double? courseDeg, double speedAccuracyMs = 0}) {
  final moving = speedMs != null &&
      courseDeg != null &&
      speedMs >= walkingSpeedMs &&
      speedMs > speedAccuracyMs &&
      courseDeg >= 0;
  return (angle: moving ? (bearing - courseDeg + 360) % 360 : bearing, byCourse: moving);
}
