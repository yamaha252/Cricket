// The small part of CBOR (RFC 8949) that MCUmgr's SMP uses: maps with text
// keys, arrays, unsigned and negative integers, byte and text strings,
// booleans and null. Enough to talk to the beacon without a CBOR package.

import 'dart:convert';
import 'dart:typed_data';

class CborError implements Exception {
  CborError(this.message);
  final String message;
  @override
  String toString() => 'CBOR: $message';
}

/// Encodes [v]: a map with text keys, List, int, bool, null, String, Uint8List.
Uint8List cborEncode(Object? v) {
  final b = BytesBuilder();
  _write(b, v);
  return b.toBytes();
}

void _head(BytesBuilder b, int major, int n) {
  final m = major << 5;
  if (n < 24) {
    b.addByte(m | n);
  } else if (n < 0x100) {
    b.add([m | 24, n]);
  } else if (n < 0x10000) {
    b.add([m | 25, n >> 8, n & 0xFF]);
  } else if (n < 0x100000000) {
    b.add([m | 26, (n >> 24) & 0xFF, (n >> 16) & 0xFF, (n >> 8) & 0xFF, n & 0xFF]);
  } else {
    b.addByte(m | 27);
    for (var s = 56; s >= 0; s -= 8) {
      b.addByte((n >> s) & 0xFF);
    }
  }
}

void _write(BytesBuilder b, Object? v) {
  switch (v) {
    case null:
      b.addByte(0xF6);
    case bool():
      b.addByte(v ? 0xF5 : 0xF4);
    case int():
      v >= 0 ? _head(b, 0, v) : _head(b, 1, -1 - v);
    case Uint8List():
      _head(b, 2, v.length);
      b.add(v);
    case String():
      final u = utf8.encode(v);
      _head(b, 3, u.length);
      b.add(u);
    case List():
      _head(b, 4, v.length);
      for (final e in v) {
        _write(b, e);
      }
    case Map():
      _head(b, 5, v.length);
      v.forEach((k, e) {
        _write(b, k as String);
        _write(b, e);
      });
    default:
      throw CborError('cannot encode ${v.runtimeType}');
  }
}

/// Decodes one item from the start of [data]. Maps come back with text keys
/// (`Map<String, Object?>`); definite and indefinite lengths are both read
/// (Zephyr sends indefinite maps).
Object? cborDecode(Uint8List data) => _Reader(data).item();

class _Break {
  const _Break();
}

class _Reader {
  _Reader(this.d);
  final Uint8List d;
  int p = 0;

  int _byte() {
    if (p >= d.length) throw CborError('truncated');
    return d[p++];
  }

  /// Argument of a head byte; -1 for the indefinite length.
  int _arg(int info) {
    if (info < 24) return info;
    if (info == 31) return -1;
    final n = switch (info) { 24 => 1, 25 => 2, 26 => 4, 27 => 8, _ => throw CborError('bad head') };
    var v = 0;
    for (var i = 0; i < n; i++) {
      v = (v << 8) | _byte();
    }
    return v;
  }

  Uint8List _bytes(int n) {
    if (n < 0 || p + n > d.length) throw CborError('truncated');
    final r = Uint8List.sublistView(d, p, p + n);
    p += n;
    return r;
  }

  Object? item({bool allowBreak = false}) {
    final h = _byte();
    final major = h >> 5, info = h & 0x1F;
    if (major == 7) {
      return switch (info) {
        20 => false,
        21 => true,
        22 || 23 => null,
        31 => allowBreak ? const _Break() : throw CborError('stray break'),
        25 => _float(2),
        26 => _float(4),
        27 => _float(8),
        _ => throw CborError('simple value $info'),
      };
    }
    final n = _arg(info);
    switch (major) {
      case 0:
        return n;
      case 1:
        return -1 - n;
      case 2:
      case 3:
        final Uint8List raw;
        if (n < 0) {
          // indefinite string: chunks until the break
          final b = BytesBuilder();
          while (true) {
            final c = item(allowBreak: true);
            if (c is _Break) break;
            b.add(c is String ? utf8.encode(c) : c as Uint8List);
          }
          raw = b.toBytes();
        } else {
          raw = _bytes(n);
        }
        return major == 2 ? Uint8List.fromList(raw) : utf8.decode(raw, allowMalformed: true);
      case 4:
        final l = <Object?>[];
        for (var i = 0; n < 0 || i < n; i++) {
          final e = item(allowBreak: n < 0);
          if (e is _Break) break;
          l.add(e);
        }
        return l;
      case 5:
        final m = <String, Object?>{};
        for (var i = 0; n < 0 || i < n; i++) {
          final k = item(allowBreak: n < 0);
          if (k is _Break) break;
          m['$k'] = item();
        }
        return m;
      default:
        throw CborError('tag not supported');
    }
  }

  /// Floats do not occur in the answers the app reads; skipped as null.
  Object? _float(int n) {
    _bytes(n);
    return null;
  }
}
