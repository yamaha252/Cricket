// Live list of Cricket beacons heard by the scanner.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ble/ble.dart';
import '../protocol/cricket.dart';

class RssiPoint {
  RssiPoint(this.time, this.rssi, this.coded);
  final DateTime time;
  final int rssi;
  final bool coded;
}

/// In search mode (docs/protocol.md, SEARCH) packets come about ten times a
/// second: with at least [fastPackets] in the last [fastWindow] the reading is
/// their median, which follows the phone within a second.
const fastWindow = Duration(seconds: 1);
const fastPackets = 5;

/// Smoothed RSSI after packet [p], already appended to [history]. Sparse
/// packets keep the running average: a median of one or two says little.
double smoothRssiAfter(double? prev, List<RssiPoint> history, RssiPoint p) {
  final since = p.time.subtract(fastWindow);
  final v = <int>[];
  for (var i = history.length - 1; i >= 0 && history[i].time.isAfter(since); i--) {
    v.add(history[i].rssi);
  }
  if (v.length >= fastPackets) {
    v.sort();
    return v.length.isOdd ? v[v.length ~/ 2].toDouble() : (v[v.length ~/ 2 - 1] + v[v.length ~/ 2]) / 2;
  }
  return prev == null ? p.rssi.toDouble() : prev * 0.7 + p.rssi * 0.3;
}

/// Can the beacon be reached for commands and settings right now?
enum Reach {
  /// Heard: a connection will work.
  online,

  /// Last heard on a powered drone and silent since: the radio is off while
  /// the drone is armed, or the drone has gone out of range.
  flying,

  /// Not heard for another reason: far away, stored, battery flat.
  silent,
}

/// Phone position good enough to remember where a beacon was heard.
typedef PhoneFix = ({double lat, double lon, double accuracyM});

class BeaconRecord {
  BeaconRecord(this.id);
  final int id;
  late CricketStatus status;

  /// The payload [status] was parsed from: kept to restore the record after
  /// the app is restarted.
  Uint8List raw = Uint8List(0);
  String address = '';
  String? name;
  DateTime lastSeen = DateTime.fromMillisecondsSinceEpoch(0);

  /// Heard in this run of the app. A record restored from the saved list is
  /// not, however recent its [lastSeen].
  bool live = false;

  /// Where the phone was when the beacon was last heard, and how strong.
  PhoneFix? heardAt;
  int? heardRssi;

  /// Saved form: what is needed to show the beacon and walk to it after a
  /// restart. Signal history is not kept.
  Map<String, dynamic> toJson() => {
        'st': base64Encode(raw),
        'addr': address,
        if (name != null) 'name': name,
        't': lastSeen.millisecondsSinceEpoch,
        if (heardAt != null) ...{
          'lat': heardAt!.lat,
          'lon': heardAt!.lon,
          'acc': heardAt!.accuracyM,
          'rssi': heardRssi,
        },
      };

  /// Null when the saved payload is from another protocol layout.
  static BeaconRecord? fromJson(Map j) {
    final raw = base64Decode(j['st'] as String);
    final st = CricketStatus.parse(raw);
    if (st == null) return null;
    final r = BeaconRecord(st.id)
      ..status = st
      ..raw = raw
      ..address = j['addr'] as String? ?? ''
      ..name = j['name'] as String?
      ..lastSeen = DateTime.fromMillisecondsSinceEpoch(j['t'] as int);
    if (j['lat'] != null) {
      r.heardAt = (
        lat: (j['lat'] as num).toDouble(),
        lon: (j['lon'] as num).toDouble(),
        accuracyM: (j['acc'] as num?)?.toDouble() ?? 0,
      );
      r.heardRssi = (j['rssi'] as num?)?.toInt();
    }
    return r;
  }

  /// Age of the flight controller's position now: its age when the packet
  /// was sent plus the time since that packet.
  Duration get positionAge => Duration(seconds: status.positionAgeS) + age;
  int codedPackets = 0;
  int oneMPackets = 0;
  double? smoothRssi;
  final List<RssiPoint> history = [];

  Duration get age => DateTime.now().difference(lastSeen);

  /// Silence after which the beacon counts as not heard: about two default
  /// advertising intervals of its mode (STANDBY 5 s, LOW_BAT 10 s), never
  /// under 4 s, so the dial does not show «нет сигнала» between packets.
  /// In search mode packets come ten times a second: three seconds without
  /// one already mean the signal is gone.
  Duration get heardWindow => status.flags2.searchMode
      ? const Duration(seconds: 3)
      : switch (status.mode) {
          BeaconMode.standby => const Duration(seconds: 12),
          BeaconMode.lowBat => const Duration(seconds: 22),
          BeaconMode.beacon => const Duration(seconds: 6),
          _ => const Duration(seconds: 4),
        };
  bool get fresh => live && (age < const Duration(seconds: 15) || age < heardWindow);

  /// A record restored after a restart may be days old: "flying" is said
  /// only for as long as a flight can last.
  Reach get reach => fresh
      ? Reach.online
      : status.mode == BeaconMode.onDrone && status.flags.power5v && age < const Duration(hours: 2)
          ? Reach.flying
          : Reach.silent;

  /// Packets arrive often enough for the fast reading (search mode is on and
  /// the signal is good).
  bool get fast {
    final since = DateTime.now().subtract(fastWindow);
    var n = 0;
    for (var i = history.length - 1; i >= 0 && history[i].time.isAfter(since); i--) {
      n++;
    }
    return n >= fastPackets;
  }

  /// Packets a second over the last three seconds, both sets together.
  double get packetRate {
    final since = DateTime.now().subtract(const Duration(seconds: 3));
    var n = 0;
    for (var i = history.length - 1; i >= 0 && history[i].time.isAfter(since); i--) {
      n++;
    }
    return n / 3;
  }

  /// Median RSSI over the last [window]; null if nothing heard.
  double? medianRssi(Duration window) {
    final since = DateTime.now().subtract(window);
    final v = history.where((p) => p.time.isAfter(since)).map((p) => p.rssi).toList()..sort();
    if (v.isEmpty) return null;
    return v.length.isOdd ? v[v.length ~/ 2].toDouble() : (v[v.length ~/ 2 - 1] + v[v.length ~/ 2]) / 2;
  }

  double? get distanceM =>
      smoothRssi == null ? null : rssiToMeters(smoothRssi!, status.txAt1m);
}

enum ScanState { idle, noPermission, bluetoothOff, unsupported, scanning, failed }

class BeaconStore extends ChangeNotifier {
  BeaconStore() {
    loaded = _load();
  }

  /// Completes when the lists kept on the phone have been read.
  late final Future<void> loaded;

  final Map<int, BeaconRecord> beacons = {};

  /// Own beacons: id → label, kept on the phone.
  final Map<int, String> mine = {};

  ScanState state = ScanState.idle;
  String? error;
  AdapterInfo? adapter;

  /// Coded packets actually received: the support flag is unreliable
  /// (docs/app.md), so the app shows what really arrives.
  int codedTotal = 0;
  int oneMTotal = 0;

  /// Set by the app: the phone's position, if it has a recent and accurate
  /// fix. Stored with each beacon as the place where it was last heard.
  PhoneFix? Function()? phoneFix;

  /// Beacons not heard for this long are dropped from the saved list, unless
  /// they are the user's own.
  static const keepOthersFor = Duration(days: 7);

  StreamSubscription? _scanSub, _connSub;
  Timer? _notifyTimer, _rescanTimer;
  bool _dirty = false;
  bool _seenDirty = false;
  bool _restored = false;
  int _ticks = 0;
  Future<void>? _starting;

  static const _prefsMine = 'mine_beacons';
  static const _prefsSeen = 'beacons_seen';
  static const _prefsCache = 'settings_cache_';
  static const _prefsPending = 'settings_pending_';

  /// Settings as last read from each beacon, and changes made while it was
  /// out of reach that wait to be sent (both as the TLV the beacon takes).
  final Map<int, Uint8List> _settingsCache = {};
  final Map<int, Uint8List> _settingsPending = {};

  Uint8List? cachedSettings(int id) => _settingsCache[id];
  Uint8List? pendingSettings(int id) => _settingsPending[id];

  Future<void> cacheSettings(int id, Uint8List tlv) async {
    _settingsCache[id] = tlv;
    final p = await SharedPreferences.getInstance();
    await p.setString('$_prefsCache$id', base64Encode(tlv));
  }

  Future<void> setPendingSettings(int id, Uint8List? tlv) async {
    final p = await SharedPreferences.getInstance();
    if (tlv == null) {
      _settingsPending.remove(id);
      await p.remove('$_prefsPending$id');
    } else {
      _settingsPending[id] = tlv;
      await p.setString('$_prefsPending$id', base64Encode(tlv));
    }
    notifyListeners();
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    for (final k in p.getKeys()) {
      final cache = k.startsWith(_prefsCache), pending = k.startsWith(_prefsPending);
      if (!cache && !pending) continue;
      try {
        final id = int.parse(k.substring((cache ? _prefsCache : _prefsPending).length));
        (cache ? _settingsCache : _settingsPending)[id] = base64Decode(p.getString(k)!);
      } catch (e) {
        debugPrint('Stored settings $k are damaged: $e');
      }
    }
    final s = p.getString(_prefsMine);
    if (s != null) {
      try {
        (jsonDecode(s) as Map).forEach((k, v) => mine[int.parse(k as String)] = v as String);
      } catch (e) {
        debugPrint('Own beacon list is damaged: $e');
      }
    }
    _restoreSeen(p.getString(_prefsSeen));
    _restored = true;
    notifyListeners();
  }

  /// Beacons heard in earlier runs: shown as "was heard N ago" until they are
  /// heard again, with the flight controller's position and the place of the
  /// last reception still at hand.
  void _restoreSeen(String? saved) {
    if (saved == null) return;
    final List list;
    try {
      list = jsonDecode(saved) as List;
    } catch (e) {
      debugPrint('Saved beacon list is damaged: $e');
      return;
    }
    for (final j in list) {
      try {
        final r = BeaconRecord.fromJson(j as Map);
        if (r == null || beacons.containsKey(r.id)) continue; // already heard in this run
        if (!mine.containsKey(r.id) && r.age > keepOthersFor) continue;
        beacons[r.id] = r;
      } catch (e) {
        debugPrint('Saved beacon is damaged: $e'); // the others are still good
      }
    }
  }

  /// Takes over what the watch service heard while the app was closed
  /// ([json] from Ble.watchSeen): a packet newer than the record the app has
  /// replaces it, so the last position of a lost drone is not missed.
  /// Returns how many records changed.
  int mergeWatch(String json) {
    final Map all;
    try {
      all = jsonDecode(json) as Map;
    } catch (e) {
      debugPrint('Watch records are damaged: $e');
      return 0;
    }
    var n = 0;
    for (final j in all.values) {
      try {
        final w = BeaconRecord.fromJson(j as Map);
        // The watch keeps what it heard of beacons that were own then: one
        // since removed from the list must not come back from there.
        if (w == null || !mine.containsKey(w.id)) continue;
        final r = beacons[w.id];
        if (r != null && !w.lastSeen.isAfter(r.lastSeen)) continue;
        if (r == null) {
          beacons[w.id] = w;
        } else {
          // the same record object stays: pages hold on to it
          r
            ..status = w.status
            ..raw = w.raw
            ..lastSeen = w.lastSeen
            ..heardAt = w.heardAt ?? r.heardAt
            ..heardRssi = w.heardRssi ?? r.heardRssi;
          if (w.address.isNotEmpty) r.address = w.address;
        }
        n++;
      } catch (e) {
        debugPrint('Watch record is damaged: $e');
      }
    }
    if (n > 0) {
      _seenDirty = true;
      notifyListeners();
    }
    return n;
  }

  /// Writes the beacon list to the phone now (the app is going to the
  /// background); otherwise it is saved every few seconds while it changes.
  Future<void> flush() async {
    // Not before the saved list is read: it would be replaced by the few
    // beacons heard since the start.
    if (!_seenDirty || !_restored) return;
    _seenDirty = false;
    final p = await SharedPreferences.getInstance();
    await p.setString(_prefsSeen, jsonEncode([for (final r in beacons.values) r.toJson()]));
  }

  /// Takes a beacon off the list (it comes back if it is heard again).
  void forget(int id) {
    beacons.remove(id);
    _seenDirty = true;
    flush();
    notifyListeners();
  }

  Future<void> _saveMine() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_prefsMine, jsonEncode(mine.map((k, v) => MapEntry(k.toString(), v))));
  }

  void setMine(int id, String? label) {
    if (label == null) {
      mine.remove(id);
    } else {
      mine[id] = label;
    }
    _saveMine();
    notifyListeners();
  }

  String labelOf(int id) => mine[id] ?? beacons[id]?.name ?? formatId(id);

  List<BeaconRecord> get sorted {
    final l = beacons.values.toList();
    l.sort((a, b) {
      final am = mine.containsKey(a.id), bm = mine.containsKey(b.id);
      if (am != bm) return am ? -1 : 1;
      // A beacon heard now goes above one that fell silent with a strong
      // last reading.
      if (a.fresh != b.fresh) return a.fresh ? -1 : 1;
      return (b.smoothRssi ?? -200).compareTo(a.smoothRssi ?? -200);
    });
    return l;
  }

  /// Starts scanning. With [request] false the permission dialog is not
  /// shown: used on resume, where asking again right after a refusal would
  /// put the dialog up twice in a row.
  Future<void> start({bool request = true}) {
    // Calls overlap (startup, resume, adapter events): run one at a time.
    final prev = _starting;
    late final Future<void> f;
    f = () async {
      if (prev != null) await prev;
      try {
        await _start(request);
      } finally {
        if (identical(_starting, f)) _starting = null;
      }
    }();
    return _starting = f;
  }

  Future<void> _start(bool request) async {
    if (state == ScanState.scanning) return;
    if (!await _permissions(request)) {
      state = ScanState.noPermission;
      notifyListeners();
      return;
    }
    try {
      adapter = await Ble.instance.adapterInfo();
    } catch (e) {
      state = ScanState.unsupported;
      error = '$e';
      notifyListeners();
      return;
    }
    if (!adapter!.present) {
      state = ScanState.unsupported;
    } else if (!adapter!.enabled) {
      state = ScanState.bluetoothOff;
    } else {
      _scanSub ??= Ble.instance.scanStream.listen(_onPacket, onError: (e) {
        state = ScanState.failed;
        error = '$e';
        notifyListeners();
      });
      try {
        state = await Ble.instance.startScan() ? ScanState.scanning : ScanState.failed;
        error = null;
      } catch (e) {
        state = ScanState.failed;
        error = '$e';
      }
    }
    _connSub ??= Ble.instance.connStream.listen((e) {
      if (e['event'] == 'adapter') {
        if (e['enabled'] == true) {
          start(request: false);
        } else {
          state = ScanState.bluetoothOff;
          notifyListeners();
        }
      }
    });
    _notifyTimer ??= Timer.periodic(const Duration(milliseconds: 300), (_) {
      // Without packets the screen still has to age: "no signal", "seen N s
      // ago" and the signal bars depend on the clock.
      final age = ++_ticks % 4 == 0 && beacons.isNotEmpty;
      if (_ticks % 30 == 0) flush(); // every 9 s
      if (_dirty || age) {
        _dirty = false;
        notifyListeners();
      }
    });
    // Android quietly downgrades a scan that runs for 30 min; a long search
    // would stop hearing the beacon, so the scan is restarted before that.
    _rescanTimer ??= Timer.periodic(const Duration(minutes: 20), (_) async {
      if (state != ScanState.scanning) return;
      try {
        if (!await Ble.instance.startScan()) {
          state = ScanState.failed;
          notifyListeners();
        }
      } catch (e) {
        state = ScanState.failed;
        error = '$e';
        notifyListeners();
      }
    });
    notifyListeners();
  }

  Future<void> stop() async {
    if (state == ScanState.scanning) {
      await Ble.instance.stopScan();
      state = ScanState.idle;
      notifyListeners();
    }
  }

  Future<bool> _permissions(bool request) async {
    try {
      return request
          ? await Ble.instance.requestPermissions()
          : await Ble.instance.hasPermissions();
    } catch (_) {
      return false; // no native layer (iOS not done yet)
    }
  }

  void _onPacket(ScanPacket p) {
    final st = CricketStatus.parse(p.data);
    if (st == null) return;
    final r = beacons.putIfAbsent(st.id, () => BeaconRecord(st.id));
    r.status = st;
    r.live = true;
    r.raw = Uint8List.fromList(p.data.sublist(0, CricketStatus.length));
    final fix = phoneFix?.call();
    if (fix != null) {
      r.heardAt = fix;
      r.heardRssi = p.rssi;
    }
    _seenDirty = true;
    // Only a connectable set gives an address GATT can use (the sets may get
    // separate addresses, docs/protocol.md).
    if (p.connectable || r.address.isEmpty) r.address = p.address;
    if (p.name != null && p.name!.isNotEmpty) r.name = p.name;
    // After a pause the old average says nothing about where the phone is
    // now: start over instead of dragging it along.
    if (p.time.difference(r.lastSeen) > r.heardWindow + const Duration(seconds: 2)) {
      r.smoothRssi = null;
    }
    r.lastSeen = p.time;
    if (p.coded) {
      r.codedPackets++;
      codedTotal++;
    } else {
      r.oneMPackets++;
      oneMTotal++;
    }
    final point = RssiPoint(p.time, p.rssi, p.coded);
    r.history.add(point);
    r.smoothRssi = smoothRssiAfter(r.smoothRssi, r.history, point);
    final cut = p.time.subtract(const Duration(minutes: 2));
    while (r.history.isNotEmpty && r.history.first.time.isBefore(cut)) {
      r.history.removeAt(0);
    }
    _dirty = true;
  }

  @override
  void dispose() {
    _scanSub?.cancel();
    _connSub?.cancel();
    _notifyTimer?.cancel();
    _rescanTimer?.cancel();
    super.dispose();
  }
}
