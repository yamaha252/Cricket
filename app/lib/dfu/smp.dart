// MCUmgr SMP over one GATT characteristic: the part needed to update the
// beacon's firmware (image list, upload, test, reset). The beacon answers it
// only inside its DFU window and over an encrypted link (firmware/README.md).

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'cbor.dart';

const smpServiceUuid = '8d53dc1d-1db7-4cd3-868b-8a527460aa84';
const smpCharUuid = 'da2e7828-fbce-4e01-ae9e-261174997c48';

const smpRead = 0, smpReadRsp = 1, smpWrite = 2, smpWriteRsp = 3;
const groupOs = 0, groupImage = 1;
const osReset = 5, imageState = 0, imageUpload = 1;

const smpHeaderLength = 8;

/// MCUmgr return codes worth a text of their own.
const rcAccessDenied = 11;

/// Not from the beacon: the exchange itself went wrong.
const rcLocal = -1;

/// Fewer image bytes per packet than this means the link has no usable MTU:
/// the upload would take hours.
const minChunk = 16;

class SmpError implements Exception {
  SmpError(this.rc, [this.what]);
  final int rc;
  final String? what;

  @override
  String toString() => switch (rc) {
        rcLocal => 'Обмен с маячком не удался: ${what ?? 'неизвестная причина'}',
        rcAccessDenied => 'Маячок не принимает обновление: окно обновления закрыто',
        2 => 'Маячку не хватило памяти на этот запрос',
        3 => 'Маячок отклонил запрос как неверный',
        6 => 'Маячок сейчас не может это выполнить',
        9 => 'Маячок счёл образ повреждённым',
        10 => 'Маячок занят, повторите позже',
        _ => 'Маячок ответил ошибкой $rc${what == null ? '' : ' ($what)'}',
      };
}

/// One SMP message: 8-byte header (op, flags, length, group, sequence, id)
/// and a CBOR map.
Uint8List smpEncode(int op, int group, int id, int seq, Map<String, Object?> payload) {
  final body = cborEncode(payload);
  final b = BytesBuilder()
    ..add([op, 0, body.length >> 8, body.length & 0xFF, group >> 8, group & 0xFF, seq & 0xFF, id])
    ..add(body);
  return b.toBytes();
}

class SmpMessage {
  SmpMessage(this.op, this.group, this.id, this.seq, this.payload);
  final int op, group, id, seq;
  final Map<String, Object?> payload;
}

/// Collects notifications into whole messages: an answer longer than the MTU
/// comes in several pieces.
class SmpAssembler {
  final _buf = BytesBuilder();

  /// Adds a piece; returns the message once it is complete.
  SmpMessage? add(Uint8List piece) {
    _buf.add(piece);
    final d = _buf.toBytes();
    if (d.length < smpHeaderLength) {
      _keep(d);
      return null;
    }
    final len = (d[2] << 8) | d[3];
    if (d.length < smpHeaderLength + len) {
      _keep(d);
      return null;
    }
    final rest = d.sublist(smpHeaderLength + len);
    _keep(rest);
    final body = cborDecode(Uint8List.sublistView(d, smpHeaderLength, smpHeaderLength + len));
    return SmpMessage(d[0] & 0x07, (d[4] << 8) | d[5], d[7], d[6],
        body is Map<String, Object?> ? body : const {});
  }

  void _keep(Uint8List d) {
    _buf.clear();
    _buf.add(d);
  }

  void reset() => _buf.clear();
}

/// How packets reach the beacon; the app's BLE layer in real use, a fake in tests.
abstract class SmpTransport {
  /// Largest packet one write may carry (ATT MTU − 3).
  int get maxPacket;
  Future<void> send(Uint8List packet);
  Stream<Uint8List> get incoming;
}

class SlotInfo {
  SlotInfo(Map<String, Object?> m)
      : slot = m['slot'] as int? ?? 0,
        version = m['version'] as String? ?? '',
        hash = m['hash'] as Uint8List? ?? Uint8List(0),
        active = m['active'] == true,
        confirmed = m['confirmed'] == true,
        pending = m['pending'] == true;
  final int slot;
  final String version;
  final Uint8List hash;
  final bool active, confirmed, pending;
}

bool sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

class SmpClient {
  /// [answerTimeout]: how long the beacon may take to answer an ordinary
  /// request (the first upload packet gets four times as long).
  SmpClient(this.transport, {this.answerTimeout = const Duration(seconds: 5)}) {
    _sub = transport.incoming.listen((piece) {
      try {
        final m = _assembler.add(piece);
        if (m != null && m.seq == _seq && _waiting != null && !_waiting!.isCompleted) {
          _waiting!.complete(m);
        }
      } catch (e) {
        _assembler.reset();
      }
    });
  }

  final SmpTransport transport;
  final Duration answerTimeout;
  final _assembler = SmpAssembler();
  late final StreamSubscription<Uint8List> _sub;
  Completer<SmpMessage>? _waiting;
  int _seq = 0;

  void close() => _sub.cancel();

  /// Sends a request and returns the answer's map. Throws [SmpError] when the
  /// beacon reports an error, [TimeoutException] when it stays silent.
  Future<Map<String, Object?>> request(int op, int group, int id, Map<String, Object?> payload,
      {Duration? timeout}) async {
    _seq = (_seq + 1) & 0xFF;
    _assembler.reset();
    final done = _waiting = Completer<SmpMessage>();
    await transport.send(smpEncode(op, group, id, _seq, payload));
    final m = await done.future.timeout(timeout ?? answerTimeout);
    final p = m.payload;
    // SMP version 1 reports "rc", version 2 a group and its own code
    final rc = p['rc'];
    if (rc is int && rc != 0) throw SmpError(rc);
    final err = p['err'];
    if (err is Map && err['rc'] is int && err['rc'] != 0) throw SmpError(err['rc'] as int, 'группа ${err['group']}');
    return p;
  }

  Future<List<SlotInfo>> images() async {
    final p = await request(smpRead, groupImage, imageState, const {});
    return [for (final i in (p['images'] as List? ?? const [])) SlotInfo((i as Map).cast<String, Object?>())];
  }

  /// Bytes of image data that fit into one packet at offset [off].
  int chunkSize(int off, int total) {
    final overhead = smpEncode(smpWrite, groupImage, imageUpload, 0, _chunk(off, total, Uint8List(0))).length;
    // the byte string's own length prefix grows from 1 to 3 bytes
    return math.max(1, transport.maxPacket - overhead - 2);
  }

  Map<String, Object?> _chunk(int off, int total, Uint8List data) => {
        if (off == 0) 'image': 0,
        if (off == 0) 'len': total,
        'off': off,
        'data': data,
      };

  /// Uploads [image] into the second slot. [onProgress] gets the bytes the
  /// beacon has confirmed; [cancelled] is asked between packets. A packet
  /// that gets no answer is sent again, up to three times in a row.
  Future<void> upload(Uint8List image,
      {void Function(int sent, int total)? onProgress, bool Function()? cancelled}) async {
    var off = 0, failures = 0;
    if (chunkSize(image.length, image.length) < minChunk) {
      throw SmpError(rcLocal, 'связь не пропускает большие пакеты, подключитесь заново');
    }
    while (off < image.length) {
      if (cancelled?.call() ?? false) throw const UploadCancelled();
      final n = math.min(chunkSize(off, image.length), image.length - off);
      final data = Uint8List.sublistView(image, off, off + n);
      try {
        final p = await request(smpWrite, groupImage, imageUpload, _chunk(off, image.length, data),
            // the first packet makes the beacon prepare the slot
            timeout: off == 0 ? answerTimeout * 4 : answerTimeout);
        final next = p['off'];
        if (next is! int || next < 0 || next > image.length) throw SmpError(rcLocal, 'нет смещения в ответе');
        if (next <= off && ++failures > 3) throw SmpError(rcLocal, 'маячок не продвигается дальше $off');
        if (next > off) failures = 0;
        off = next; // the beacon says where it wants to go on
        onProgress?.call(off, image.length);
      } on TimeoutException {
        if (++failures > 3) rethrow;
      }
    }
  }

  /// Marks the uploaded image to be tried at the next start: the beacon
  /// confirms it by itself once it runs, and goes back to the old one if not.
  Future<void> test(Uint8List hash) =>
      request(smpWrite, groupImage, imageState, {'hash': hash, 'confirm': false});

  /// Restarts the beacon; the link drops, an answer may not come.
  Future<void> reset() async {
    try {
      await request(smpWrite, groupOs, osReset, const {});
    } on TimeoutException {
      // gone before it answered
    }
  }
}

class UploadCancelled implements Exception {
  const UploadCancelled();
}
