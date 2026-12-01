// Cricket protocol v2: advertising payload, GATT UUIDs, commands, settings TLV.
// Source of truth: docs/protocol.md. All multi-byte numbers are little-endian.

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

const int cricketCompanyId = 0xFFFF;
const int cricketProtocolVersion = 2;

const String serviceUuid = '2083eb8d-7651-438b-b7fb-75aff5da9c00';
const String statusUuid = '2083eb8d-7651-438b-b7fb-75aff5da9c01';
const String controlUuid = '2083eb8d-7651-438b-b7fb-75aff5da9c02';
const String settingsUuid = '2083eb8d-7651-438b-b7fb-75aff5da9c03';
const String ownerUuid = '2083eb8d-7651-438b-b7fb-75aff5da9c04';
const String diagUuid = '2083eb8d-7651-438b-b7fb-75aff5da9c05';

enum BeaconMode {
  onDrone('На дроне'),
  escalate('Тревога растёт'),
  alarm('Тревога'),
  beacon('Маяк'),
  standby('Ожидание'),
  lowBat('Батарея садится'),
  ship('Хранение'),
  unknown('?');

  const BeaconMode(this.label);
  final String label;

  static BeaconMode fromByte(int b) =>
      b < BeaconMode.values.length - 1 ? BeaconMode.values[b] : BeaconMode.unknown;

  /// Modes in which the beacon is considered lost: FIND is accepted from anyone
  /// (≤ 60 s) and the owner contact is readable.
  bool get isLost =>
      this == BeaconMode.escalate || this == BeaconMode.alarm || this == BeaconMode.beacon;
}

class BeaconFlags {
  const BeaconFlags(this.raw);
  final int raw;
  bool _bit(int n) => raw & (1 << n) != 0;
  bool get power5v => _bit(0);
  bool get charging => _bit(1);
  bool get positionValid => _bit(2);
  bool get beeping => _bit(3);
  bool get armedBeforeLoss => _bit(4);
  bool get impact => _bit(5);
  bool get dfuWindow => _bit(6);
  bool get pairingWindow => _bit(7);

  List<String> describe() => [
        if (power5v) '5 В',
        if (charging) 'заряд',
        if (positionValid) 'GPS',
        if (beeping) 'пищит',
        if (armedBeforeLoss) 'был armed',
        if (impact) 'удар',
        if (dfuWindow) 'окно DFU',
        if (pairingWindow) 'окно привязки',
      ];
}

/// Second flag byte: state the app shows but that is not a mode.
class BeaconFlags2 {
  const BeaconFlags2(this.raw);
  final int raw;
  bool _bit(int n) => raw & (1 << n) != 0;

  /// The flight controller answers MSP.
  bool get fcAnswers => _bit(0);

  /// Armed (or motors running without MSP): the radio is quiet unless the RC
  /// link is lost, so this is seen over GATT and in a flyaway only.
  bool get flying => _bit(1);

  /// No phone bonded yet: the beacon accepts the first pairing without its button.
  bool get unowned => _bit(2);

  /// Search mode: advertising every 100 ms.
  bool get searchMode => _bit(3);
  bool get trialAlarm => _bit(4);

  /// The quiet alarm was raised only by the missing RC link: unplugging the
  /// drone's battery ends it.
  bool get linkWarning => _bit(5);

  /// The beacon's battery was low when the drone was powered (three long
  /// beeps at the preflight check) and has not charged up since.
  bool get preflightLow => _bit(6);
}

/// The 23 bytes after the Company ID: advertising payload and the status
/// characteristic share the same layout.
class CricketStatus {
  CricketStatus({
    required this.id,
    required this.mode,
    required this.flags,
    this.flags2 = const BeaconFlags2(0),
    required this.batteryMv,
    required this.txAt1m,
    required this.minutesInMode,
    required this.latE7,
    required this.lonE7,
    required this.positionAgeS,
  });

  final int id;
  final BeaconMode mode;
  final BeaconFlags flags;
  final BeaconFlags2 flags2;
  final int batteryMv;
  final int txAt1m;
  final int minutesInMode;
  final int latE7;
  final int lonE7;
  final int positionAgeS;

  static const int length = 23;

  /// Parses data that starts with the version byte. Returns null for other
  /// versions or wrong length.
  static CricketStatus? parse(Uint8List d) {
    if (d.length < length || d[0] != cricketProtocolVersion) return null;
    final b = ByteData.sublistView(d);
    return CricketStatus(
      id: b.getUint32(1, Endian.little),
      mode: BeaconMode.fromByte(d[5]),
      flags: BeaconFlags(d[6]),
      flags2: BeaconFlags2(d[22]),
      batteryMv: b.getUint16(7, Endian.little),
      txAt1m: b.getInt8(9),
      minutesInMode: b.getUint16(10, Endian.little),
      latE7: b.getInt32(12, Endian.little),
      lonE7: b.getInt32(16, Endian.little),
      positionAgeS: b.getUint16(20, Endian.little),
    );
  }

  bool get hasPosition => flags.positionValid && positionAgeS != 0xFFFF;
  double get lat => latE7 / 1e7;
  double get lon => lonE7 / 1e7;
  String get idHex => formatId(id);
}

/// Charge of the beacon's 1S Li-Po by its resting voltage, per cent; null
/// when the board does not measure it (0 mV). Typical discharge curve under a
/// light load, with 0 % at the 3.3 V where the beacon is about to shut down;
/// not calibrated on the tag's own cell.
int? batteryPercent(int mv) {
  if (mv <= 0) return null;
  const curve = [
    (4200, 100), (4100, 90), (4000, 78), (3900, 62), (3800, 43), (3750, 32),
    (3700, 22), (3650, 14), (3600, 9), (3500, 4), (3300, 0), //
  ];
  if (mv >= curve.first.$1) return 100;
  for (var i = 1; i < curve.length; i++) {
    final (v1, p1) = curve[i];
    if (mv >= v1) {
      final (v0, p0) = curve[i - 1];
      return (p1 + (p0 - p1) * (mv - v1) / (v0 - v1)).round();
    }
  }
  return 0;
}

/// The battery in words: «62 %», «заряжается» while the drone charges it (the
/// voltage then says nothing about the charge), «не измеряется».
String batteryText(CricketStatus s) {
  final p = batteryPercent(s.batteryMv);
  if (p == null) return 'не измеряется';
  final volts = '${(s.batteryMv / 1000).toStringAsFixed(2)} В';
  return s.flags.charging ? 'заряжается ($volts)' : '$p % ($volts)';
}

String formatId(int id) => id.toRadixString(16).toUpperCase().padLeft(8, '0');

/// Distance from RSSI by the log-distance model; [n] is the path-loss exponent
/// (2 in free space, 2–3 over ground and grass).
double rssiToMeters(double rssi, int txAt1m, {double n = 2.2}) =>
    math.pow(10, (txAt1m - rssi) / (10 * n)).toDouble();

// ---------------------------------------------------------------- commands

class Command {
  static Uint8List find(int seconds) => Uint8List.fromList([0x01, seconds.clamp(0, 255)]);
  static Uint8List silence() => Uint8List.fromList([0x02]);
  static Uint8List dfu() => Uint8List.fromList([0x03]);
  static Uint8List forget() => Uint8List.fromList([0x04]);
  static Uint8List defaults() => Uint8List.fromList([0x05]);

  /// Search mode: the beacon advertises every 100 ms for [minutes] (it caps
  /// them at 10), 0 ends it.
  static Uint8List search(int minutes) => Uint8List.fromList([0x06, minutes.clamp(0, 255)]);

  /// Trial alarm: the real alarm burst for [seconds] (the beacon caps them at
  /// 30), 0 stops it. Bonded phone only.
  static Uint8List trialAlarm(int seconds) => Uint8List.fromList([0x07, seconds.clamp(0, 255)]);
}

/// Link to the flight controller as the beacon sees it (diagnostics
/// characteristic, bonded phone only).
class FcLink {
  FcLink({
    required this.answering,
    required this.pinsSwapped,
    required this.gpsFix,
    required this.gpsSats,
    required this.fcType,
    required this.rxBytes,
    required this.frames,
  });

  final bool answering;

  /// TX and RX are soldered the other way round; the beacon has adapted.
  final bool pinsSwapped;
  final bool gpsFix;

  /// Null: the flight controller has not answered the GPS request.
  final int? gpsSats;

  /// "BTFL", "INAV"; empty when not known.
  final String fcType;
  final int rxBytes;
  final int frames;

  static const int length = 14;

  static FcLink? decode(Uint8List d) {
    if (d.length < length) return null;
    final b = ByteData.sublistView(d);
    return FcLink(
      answering: d[0] & 1 != 0,
      pinsSwapped: d[0] & 2 != 0,
      gpsFix: d[0] & 4 != 0,
      gpsSats: d[1] == 0xFF ? null : d[1],
      fcType: String.fromCharCodes(d.sublist(2, 6).where((c) => c >= 0x20 && c < 0x7F)),
      rxBytes: b.getUint32(6, Endian.little),
      frames: b.getUint32(10, Endian.little),
    );
  }

  String get fcName => switch (fcType) {
        'BTFL' => 'Betaflight',
        'INAV' => 'INAV',
        'SIM' => 'имитация на отладочной плате',
        '' => 'полётник',
        _ => fcType,
      };

  /// What to check when the flight controller does not answer; null when it does.
  String? get problem {
    if (answering) return null;
    if (rxBytes == 0) {
      return 'От полётника не приходит ни одного байта. Проверьте, что провода TX и RX '
          'припаяны к площадкам одного UART и что этот порт включён.';
    }
    if (frames == 0) {
      return 'Байты приходят, но это не MSP. На вкладке Ports включите MSP на этом UART, '
          'скорость 115200, и уберите с него другие функции.';
    }
    return 'Полётник отвечал и замолчал. Возможно, он перезагружается.';
  }
}

// ---------------------------------------------------------------- settings TLV

class SettingsKey {
  static const name = 0x01;
  static const txCoded = 0x02;
  static const tx1m = 0x03;
  static const rssi1m = 0x04;
  static const contact = 0x05;
  static const preflightBeep = 0x06;
  static const linkLost = 0x07;
  static const intervalBase = 0x10; // + mode 0..5
}

/// Modes that have interval settings (keys 0x10…0x15).
const intervalModes = [
  BeaconMode.onDrone,
  BeaconMode.escalate,
  BeaconMode.alarm,
  BeaconMode.beacon,
  BeaconMode.standby,
  BeaconMode.lowBat,
];

class Intervals {
  const Intervals(this.codedMs, this.oneMMs);
  final int codedMs;
  final int oneMMs;
}

class BeaconSettings {
  BeaconSettings({
    this.name = 'Cricket',
    this.txCoded = 8,
    this.tx1m = 8,
    this.rssi1m = -59,
    this.contact = '',
    this.preflightBeep = true,
    this.linkLostS = 30,
    Map<BeaconMode, Intervals>? intervals,
  }) : intervals = intervals ?? {};

  String name;
  int txCoded;
  int tx1m;
  int rssi1m;
  String contact;
  bool preflightBeep;

  /// Seconds without RC link after a flight that raise the alarm; 0: never.
  int linkLostS;
  Map<BeaconMode, Intervals> intervals;

  static BeaconSettings decode(Uint8List d) {
    final s = BeaconSettings();
    var i = 0;
    while (i + 2 <= d.length) {
      final key = d[i], len = d[i + 1];
      if (i + 2 + len > d.length) break;
      final v = Uint8List.sublistView(d, i + 2, i + 2 + len);
      final b = ByteData.sublistView(v);
      switch (key) {
        case SettingsKey.name:
          s.name = utf8.decode(v, allowMalformed: true);
        case SettingsKey.txCoded when len == 1:
          s.txCoded = b.getInt8(0);
        case SettingsKey.tx1m when len == 1:
          s.tx1m = b.getInt8(0);
        case SettingsKey.rssi1m when len == 1:
          s.rssi1m = b.getInt8(0);
        case SettingsKey.contact:
          s.contact = utf8.decode(v, allowMalformed: true);
        case SettingsKey.preflightBeep when len == 1:
          s.preflightBeep = v[0] != 0;
        case SettingsKey.linkLost when len == 2:
          s.linkLostS = b.getUint16(0, Endian.little);
        default:
          final m = key - SettingsKey.intervalBase;
          if (m >= 0 && m < intervalModes.length && len == 4) {
            s.intervals[intervalModes[m]] =
                Intervals(b.getUint16(0, Endian.little), b.getUint16(2, Endian.little));
          }
      }
      i += 2 + len;
    }
    return s;
  }

  /// Encodes all settings; the beacon applies them atomically.
  Uint8List encode() {
    final out = BytesBuilder();
    void rec(int key, List<int> v) {
      out.addByte(key);
      out.addByte(v.length);
      out.add(v);
    }

    int s8(int x) => x & 0xFF;
    final nameBytes = utf8.encode(name);
    rec(SettingsKey.name, nameBytes.take(20).toList());
    rec(SettingsKey.txCoded, [s8(txCoded)]);
    rec(SettingsKey.tx1m, [s8(tx1m)]);
    rec(SettingsKey.rssi1m, [s8(rssi1m)]);
    rec(SettingsKey.contact, utf8.encode(contact).take(64).toList());
    rec(SettingsKey.preflightBeep, [preflightBeep ? 1 : 0]);
    rec(SettingsKey.linkLost, [linkLostS & 0xFF, (linkLostS >> 8) & 0xFF]);
    for (var m = 0; m < intervalModes.length; m++) {
      final iv = intervals[intervalModes[m]];
      if (iv == null) continue;
      final b = ByteData(4)
        ..setUint16(0, iv.codedMs, Endian.little)
        ..setUint16(2, iv.oneMMs, Endian.little);
      rec(SettingsKey.intervalBase + m, b.buffer.asUint8List());
    }
    return out.toBytes();
  }

  /// Local check mirroring the firmware rules, so the user sees the reason
  /// instead of a bare ATT error. Returns null if valid.
  String? validate() {
    if (utf8.encode(name).isEmpty || utf8.encode(name).length > 20) return 'Имя: от 1 до 20 байт (русская буква занимает 2)';
    if (utf8.encode(contact).length > 64) return 'Контакт: до 64 байт (русская буква занимает 2)';
    for (final p in [txCoded, tx1m]) {
      if (p < -40 || p > 8) return 'Мощность: −40…+8 дБм';
    }
    if (rssi1m > 0) return 'RSSI на 1 м должен быть ≤ 0';
    if (linkLostS != 0 && (linkLostS < 30 || linkLostS > 600)) {
      return 'Нет связи с пультом: 30…600 с или 0 (выключено)';
    }
    for (final e in intervals.entries) {
      bool ok(int ms) => ms == 0 || (ms >= 100 && ms <= 10240);
      if (!ok(e.value.codedMs) || !ok(e.value.oneMMs)) {
        return '${e.key.label}: интервал 0 или 100…10240 мс';
      }
      if (e.value.codedMs == 0 && e.value.oneMMs == 0) {
        return '${e.key.label}: хотя бы один набор должен работать';
      }
    }
    return null;
  }
}

/// iOS still holds pairing keys the beacon has erased (FORGET from another
/// phone, a fifth phone pushed this one out): only the user can drop them.
const forgottenStatus = 0x20E;
const forgottenText = 'маячок забыл этот телефон: в настройках Bluetooth iPhone '
    'выберите «Забыть это устройство» и привяжите заново';

/// Human-readable meaning of a GATT status returned by a read or a write.
String gattStatusText(int status) => switch (status) {
      0 => 'OK',
      5 || 15 => 'нужна привязка (шифрование)',
      6 => 'неизвестный ключ или команда',
      13 => 'неверная длина',
      0xFF => 'значение вне допустимого',
      133 => 'ошибка GATT (133)',
      // iOS, CoreBluetooth errors passed as 0x200 + CBError code.
      0x20E => forgottenText,
      0x20F => 'шифрование не установилось, повторите',
      0x206 || 0x207 => 'связь с маячком потеряна',
      _ => 'ошибка $status',
    };
