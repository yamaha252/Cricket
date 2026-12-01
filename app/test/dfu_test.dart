import 'dart:async';
import 'dart:typed_data';

import 'package:cricket/dfu/cbor.dart';
import 'package:cricket/dfu/image.dart';
import 'package:cricket/dfu/smp.dart';
import 'package:cricket/ui/dfu_page.dart';
import 'package:flutter_test/flutter_test.dart';

/// A beacon's SMP server in a few lines: keeps the uploaded image, answers
/// the image list, test and reset. Packets are split into notifications of
/// [mtu] − 3 bytes like on a real link.
class FakeBeacon implements SmpTransport {
  FakeBeacon({this.mtu = 498, this.dropEvery = 0, this.deny = false});
  final int mtu;

  /// Every n-th upload answer is lost (0: none).
  final int dropEvery;

  /// The DFU window is closed.
  final bool deny;

  final _out = StreamController<Uint8List>.broadcast();
  final received = BytesBuilder();
  int total = 0, uploads = 0, largest = 0;
  Uint8List? tested;
  bool wasReset = false;

  @override
  int get maxPacket => mtu - 3;

  @override
  Stream<Uint8List> get incoming => _out.stream;

  @override
  Future<void> send(Uint8List packet) async {
    largest = packet.length > largest ? packet.length : largest;
    expect(packet.length, lessThanOrEqualTo(maxPacket));
    final m = SmpAssembler().add(packet)!;
    Map<String, Object?> answer;
    if (deny) {
      answer = {'rc': 11};
    } else if (m.group == groupImage && m.id == imageUpload) {
      final off = m.payload['off'] as int;
      if (off == 0) {
        received.clear();
        total = m.payload['len'] as int;
      }
      if (off == received.length) received.add(m.payload['data'] as Uint8List);
      answer = {'rc': 0, 'off': received.length};
      if (dropEvery > 0 && ++uploads % dropEvery == 0) return;
    } else if (m.group == groupImage && m.id == imageState && m.op == smpRead) {
      answer = {
        'images': [
          {'slot': 0, 'version': '0.1.0.100', 'hash': Uint8List.fromList([1, 2, 3]), 'active': true, 'confirmed': true},
          {'slot': 1, 'version': '0.2.0.100', 'hash': Uint8List.fromList([4, 5, 6]), 'pending': tested != null},
        ],
        'splitStatus': 0,
      };
    } else if (m.group == groupImage && m.id == imageState) {
      tested = m.payload['hash'] as Uint8List;
      answer = {'rc': 0};
    } else if (m.group == groupOs && m.id == osReset) {
      wasReset = true;
      return; // restarts before it answers
    } else {
      answer = {'rc': 8};
    }
    final rsp = smpEncode(m.op + 1, m.group, m.id, m.seq, answer);
    for (var i = 0; i < rsp.length; i += maxPacket) {
      _out.add(Uint8List.sublistView(rsp, i, i + maxPacket > rsp.length ? rsp.length : i + maxPacket));
    }
  }
}

/// A signed image as imgtool makes it: header, body, trailer with a SHA-512.
Uint8List makeImage({int body = 1000, int board = 100, int hashType = 0x12}) {
  final hash = List<int>.generate(hashType == 0x12 ? 64 : 32, (i) => i + 1);
  final b = ByteData(32 + body + 4 + 4 + hash.length + 4 + 8)
    ..setUint32(0, 0x96f3b83d, Endian.little)
    ..setUint16(8, 32, Endian.little)
    ..setUint32(12, body, Endian.little)
    ..setUint8(20, 0)
    ..setUint8(21, 2)
    ..setUint16(22, 7, Endian.little)
    ..setUint32(24, board, Endian.little);
  var p = 32 + body;
  b
    ..setUint16(p, 0x6907, Endian.little)
    ..setUint16(p + 2, 4 + 4 + hash.length + 4 + 8, Endian.little)
    ..setUint16(p + 4, hashType, Endian.little)
    ..setUint16(p + 6, hash.length, Endian.little);
  p += 8;
  for (final h in hash) {
    b.setUint8(p++, h);
  }
  b
    ..setUint16(p, 0x24, Endian.little) // signature, shortened
    ..setUint16(p + 2, 8, Endian.little);
  final bytes = b.buffer.asUint8List();
  for (var i = 32; i < 32 + body; i++) {
    bytes[i] = i * 7 & 0xFF;
  }
  return bytes;
}

void main() {
  test('CBOR: what goes out is what MCUmgr reads, and its answers are read back', () {
    // {"off": 0, "data": h'0102'} by RFC 8949
    expect(cborEncode({'off': 0, 'data': Uint8List.fromList([1, 2])}),
        [0xA2, 0x63, 0x6F, 0x66, 0x66, 0x00, 0x64, 0x64, 0x61, 0x74, 0x61, 0x42, 0x01, 0x02]);
    expect(cborEncode(1000), [0x19, 0x03, 0xE8]);
    expect(cborEncode(282044), [0x1A, 0x00, 0x04, 0x4D, 0xBC]);
    expect(cborEncode(false), [0xF4]);
    final v = {
      'images': [
        {'slot': 1, 'version': '0.1.0.100', 'hash': Uint8List.fromList([9, 8]), 'active': true, 'n': -5}
      ],
      'rc': 0,
      'none': null,
    };
    expect(cborDecode(cborEncode(v)), v);
    // Zephyr sends maps and arrays of indefinite length: {_ "rc": 0, "l": [_ 1, 2]}
    expect(
        cborDecode(Uint8List.fromList(
            [0xBF, 0x62, 0x72, 0x63, 0x00, 0x61, 0x6C, 0x9F, 0x01, 0x02, 0xFF, 0xFF])),
        {'rc': 0, 'l': [1, 2]});
    expect(() => cborDecode(Uint8List.fromList([0xA1, 0x62, 0x72])), throwsA(isA<CborError>()));
  });

  test('SMP header and answers that come in pieces', () {
    final p = smpEncode(smpWrite, groupImage, imageUpload, 7, {'off': 0});
    expect(p.sublist(0, 8), [2, 0, 0, 6, 0, 1, 7, 1]);
    final a = SmpAssembler();
    expect(a.add(Uint8List.sublistView(p, 0, 5)), isNull);
    expect(a.add(Uint8List.sublistView(p, 5, 10)), isNull);
    final m = a.add(Uint8List.sublistView(p, 10))!;
    expect([m.op, m.group, m.id, m.seq], [2, 1, 1, 7]);
    expect(m.payload, {'off': 0});
  });

  test('the image file tells its version, board and hash', () {
    final img = FirmwareImage.parse(makeImage());
    expect(img.version.number, '0.2.7');
    expect(img.version.board, 100);
    expect('${img.version}', '0.2.7, nRF54L15 DK');
    expect(img.hash.length, 64);
    expect(img.hash.first, 1);
    expect(FirmwareImage.parse(makeImage(hashType: 0x10)).hash.length, 32);

    expect(() => FirmwareImage.parse(Uint8List(100)), throwsFormatException); // not an image
    final cut = makeImage();
    expect(() => FirmwareImage.parse(Uint8List.sublistView(cut, 0, cut.length - 40)), throwsFormatException);

    final dev = FirmwareVersion.parse('0.1.0.100')!;
    expect(dev.board, 100);
    expect(img.version.compareTo(dev), greaterThan(0));
    expect(FirmwareVersion.parse('0.0.0')!.board, 0); // built before board codes
    expect(FirmwareVersion.parse('garbage'), isNull);
    expect(boardName(1), 'cricket-tag rev A');
  });

  test('upload: every packet fits the MTU and the image arrives whole', () async {
    for (final mtu in [498, 185, 23 + 60]) {
      final beacon = FakeBeacon(mtu: mtu);
      final client = SmpClient(beacon);
      final image = makeImage(body: 20000);
      final progress = <int>[];
      await client.upload(image, onProgress: (sent, total) => progress.add(sent));
      expect(beacon.received.toBytes(), image, reason: 'mtu $mtu');
      expect(beacon.total, image.length);
      expect(beacon.largest, greaterThan(mtu - 3 - 4), reason: 'packets are filled');
      expect(progress.last, image.length);
      client.close();
    }
  });

  test('upload: a lost answer is repeated, the beacon says where to go on', () async {
    final beacon = FakeBeacon(dropEvery: 4);
    final client = SmpClient(beacon, answerTimeout: const Duration(milliseconds: 100));
    final image = makeImage(body: 6000);
    await client.upload(image);
    expect(beacon.received.toBytes(), image);
    client.close();
  });

  test('upload can be cancelled; a closed DFU window is an error with a text', () async {
    final beacon = FakeBeacon();
    final client = SmpClient(beacon);
    var packets = 0;
    await expectLater(
        client.upload(makeImage(body: 5000), cancelled: () => ++packets > 3), throwsA(isA<UploadCancelled>()));
    client.close();

    final closed = SmpClient(FakeBeacon(deny: true));
    await expectLater(
        closed.images(),
        throwsA(isA<SmpError>()
            .having((e) => e.rc, 'rc', rcAccessDenied)
            .having((e) => '$e', 'text', contains('окно обновления закрыто'))));
    closed.close();
  });

  test('image list, test and reset', () async {
    final beacon = FakeBeacon();
    final client = SmpClient(beacon, answerTimeout: const Duration(milliseconds: 100));
    var slots = await client.images();
    expect(slots.length, 2);
    expect(slots[0].active, isTrue);
    expect(slots[0].version, '0.1.0.100');
    expect(slots[1].pending, isFalse);
    await client.test(slots[1].hash);
    expect(beacon.tested, [4, 5, 6]);
    slots = await client.images();
    expect(slots[1].pending, isTrue);
    expect(sameBytes(slots[1].hash, Uint8List.fromList([4, 5, 6])), isTrue);
    await client.reset(); // no answer: the beacon is gone
    expect(beacon.wasReset, isTrue);
    client.close();
  });

  test('what stands in the way of a file: same image, other board, unknown board, older version', () {
    final file = FirmwareImage.parse(makeImage(board: 100));
    final other = Uint8List(64);
    const dk = FirmwareVersion(0, 1, 0, 100);
    ({String text, bool blocks})? check(FirmwareVersion? device, {Uint8List? hash}) =>
        firmwareObstacle(device: device, deviceHash: hash ?? other, file: file);

    expect(check(file.version), isNull); // same version, another build
    expect(check(dk, hash: file.hash)!.blocks, isTrue);
    final tag = check(const FirmwareVersion(0, 1, 0, 1))!;
    expect(tag.blocks, isTrue);
    expect(tag.text, contains('cricket-tag rev A'));
    expect(check(null)!.blocks, isFalse); // the beacon gave no version
    expect(check(const FirmwareVersion(0, 0, 0, 0))!.blocks, isFalse); // built before board codes
    final newer = FirmwareVersion(file.version.major, file.version.minor, file.version.revision + 1, 100);
    expect(check(newer)!.blocks, isFalse);
    expect(check(newer)!.text, contains('старше'));
  });

  test('upload refuses a link that carries almost nothing per packet', () async {
    final beacon = FakeBeacon(mtu: 23);
    final smp = SmpClient(beacon);
    await expectLater(smp.upload(makeImage()), throwsA(isA<SmpError>()));
    expect(beacon.received, isEmpty);
    expect('${SmpError(rcLocal, 'причина')}', contains('причина'));
  });
}
