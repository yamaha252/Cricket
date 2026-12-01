// MCUboot image file (zephyr.signed.bin): the header says which firmware
// version it is and which board it was built for, the trailer has its hash.

import 'dart:typed_data';

/// Board codes carried in the "build" part of the image version
/// (firmware/app/Kconfig, MCUBOOT_IMGTOOL_SIGN_VERSION).
const boardNames = {1: 'cricket-tag rev A', 100: 'nRF54L15 DK'};

String boardName(int code) => boardNames[code] ?? 'плата $code';

class FirmwareVersion {
  const FirmwareVersion(this.major, this.minor, this.revision, this.board);
  final int major, minor, revision;

  /// Board code; 0 for builds made before the code was introduced.
  final int board;

  /// From the string MCUmgr reports: "0.1.0.100", or "0.1.0" when the build
  /// number is zero.
  static FirmwareVersion? parse(String s) {
    final p = s.split('.').map(int.tryParse).toList();
    if (p.length < 3 || p.length > 4 || p.contains(null)) return null;
    return FirmwareVersion(p[0]!, p[1]!, p[2]!, p.length == 4 ? p[3]! : 0);
  }

  String get number => '$major.$minor.$revision';

  /// Newer, older or the same firmware, the board aside.
  int compareTo(FirmwareVersion o) => major != o.major
      ? major.compareTo(o.major)
      : minor != o.minor
          ? minor.compareTo(o.minor)
          : revision.compareTo(o.revision);

  @override
  String toString() => board == 0 ? number : '$number, ${boardName(board)}';
}

class FirmwareImage {
  FirmwareImage._(this.bytes, this.version, this.hash);
  final Uint8List bytes;
  final FirmwareVersion version;

  /// Hash from the image trailer: what MCUmgr reports as the image hash.
  final Uint8List hash;

  static const _magic = 0x96f3b83d;
  static const _tlvInfo = 0x6907;

  /// Hash entries of the trailer: SHA-256, SHA-384 and SHA-512 (the one an
  /// ed25519-signed image carries).
  static const _hashLength = {0x10: 32, 0x11: 48, 0x12: 64};

  /// Reads a signed MCUboot image; throws [FormatException] with a text for
  /// the user when the file is something else.
  static FirmwareImage parse(Uint8List bytes) {
    if (bytes.length < 32) throw const FormatException('Файл слишком мал для прошивки');
    final b = ByteData.sublistView(bytes);
    if (b.getUint32(0, Endian.little) != _magic) {
      throw const FormatException('Это не образ прошивки маячка: нужен файл zephyr.signed.bin');
    }
    final hdrSize = b.getUint16(8, Endian.little);
    final protSize = b.getUint16(10, Endian.little);
    final imgSize = b.getUint32(12, Endian.little);
    final version = FirmwareVersion(
        b.getUint8(20), b.getUint8(21), b.getUint16(22, Endian.little), b.getUint32(24, Endian.little));
    // Trailer: the protected TLV area if any, then the plain one with the hash.
    var p = hdrSize + imgSize + protSize;
    if (p + 4 > bytes.length || b.getUint16(p, Endian.little) != _tlvInfo) {
      throw const FormatException('Файл прошивки обрезан или повреждён');
    }
    final end = p + b.getUint16(p + 2, Endian.little);
    if (end > bytes.length) throw const FormatException('Файл прошивки обрезан');
    p += 4;
    while (p + 4 <= end) {
      final type = b.getUint16(p, Endian.little), len = b.getUint16(p + 2, Endian.little);
      p += 4;
      if (p + len > end) break;
      if (_hashLength[type] == len) {
        return FirmwareImage._(bytes, version, Uint8List.fromList(bytes.sublist(p, p + len)));
      }
      p += len;
    }
    throw const FormatException('В файле прошивки нет контрольной суммы: он не подписан');
  }
}
