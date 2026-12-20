import 'dart:typed_data';

import 'package:fnesemu_core/src/util/bytedata.dart';
import 'package:fnesemu_core/src/util/uint32list.dart';
import 'package:fnesemu_core/src/util/uint8list.dart';
import 'package:test/test.dart';

void main() {
  test('Uint8ListEx, Uint32ListEx, and ByteDataEx agree on LE/BE reads', () {
    final bytes = Uint8List.fromList([
      0x12, 0x34, 0x56, 0x78,
      0x9a, 0xbc, 0xde, 0xf0,
    ]);
    final u32 = bytes.buffer.asUint32List();
    final bd = bytes.buffer.asByteData();

    for (final off in [0, 2, 4, 6]) {
      expect(bytes.getUint16LE(off), bd.getUint16(off, Endian.little));
      expect(u32.getUint16LE(off), bd.getUint16(off, Endian.little));
      expect(bd.getUint16LE(off), bd.getUint16(off, Endian.little));

      expect(bytes.getUint16BE(off), bd.getUint16(off, Endian.big));
      expect(u32.getUint16BE(off), bd.getUint16(off, Endian.big));
      expect(bd.getUint16BE(off), bd.getUint16(off, Endian.big));
    }

    for (final off in [0, 4]) {
      expect(bytes.getUint32LE(off), bd.getUint32(off, Endian.little));
      expect(u32.getUint32LE(off), bd.getUint32(off, Endian.little));
      expect(bd.getUint32LE(off), bd.getUint32(off, Endian.little));

      expect(bytes.getUint32BE(off), bd.getUint32(off, Endian.big));
      expect(u32.getUint32BE(off), bd.getUint32(off, Endian.big));
      expect(bd.getUint32BE(off), bd.getUint32(off, Endian.big));
    }
  });

  test('Uint8ListEx, Uint32ListEx, and ByteDataEx agree on LE/BE writes', () {
    void checkWrite(void Function(Uint8List, Uint32List, ByteData) run) {
      final a = Uint8List(8);
      final b = Uint8List(8);
      final c = Uint8List(8);
      run(a, b.buffer.asUint32List(), c.buffer.asByteData());
      expect(a, equals(c));
      expect(b, equals(c));
    }

    checkWrite((u8, u32, bd) {
      u8.setUint16LE(0, 0x1234);
      u32.setUint16LE(0, 0x1234);
      bd.setUint16LE(0, 0x1234);
      u8.setUint16LE(2, 0xabcd);
      u32.setUint16LE(2, 0xabcd);
      bd.setUint16LE(2, 0xabcd);
      u8.setUint32LE(4, 0xdeadbeef);
      u32.setUint32LE(4, 0xdeadbeef);
      bd.setUint32LE(4, 0xdeadbeef);
    });

    checkWrite((u8, u32, bd) {
      u8.setUint16BE(0, 0x1234);
      u32.setUint16BE(0, 0x1234);
      bd.setUint16BE(0, 0x1234);
      u8.setUint16BE(2, 0xabcd);
      u32.setUint16BE(2, 0xabcd);
      bd.setUint16BE(2, 0xabcd);
      u8.setUint32BE(4, 0xdeadbeef);
      u32.setUint32BE(4, 0xdeadbeef);
      bd.setUint32BE(4, 0xdeadbeef);
    });
  });

  test('ByteDataEx supports signed and floating-point LE/BE access', () {
    final bd = ByteData(16);
    bd.setInt16LE(0, -12345);
    expect(bd.getInt16LE(0), -12345);
    bd.setInt16BE(2, -23456);
    expect(bd.getInt16BE(2), -23456);
    bd.setInt32LE(4, -0x12345678);
    expect(bd.getInt32LE(4), -0x12345678);
    bd.setInt32BE(8, -0x23456789);
    expect(bd.getInt32BE(8), -0x23456789);
    bd.setFloat32LE(0, 1.5);
    expect(bd.getFloat32LE(0), 1.5);
    bd.setFloat32BE(4, -2.25);
    expect(bd.getFloat32BE(4), -2.25);
    bd.setFloat64LE(0, 3.141592653589793);
    expect(bd.getFloat64LE(0), 3.141592653589793);
    bd.setFloat64BE(8, -2.718281828459045);
    expect(bd.getFloat64BE(8), -2.718281828459045);
    bd.setInt64LE(0, -0x0102030405060708);
    expect(bd.getInt64LE(0), -0x0102030405060708);
    bd.setInt64BE(8, 0x0102030405060708);
    expect(bd.getInt64BE(8), 0x0102030405060708);
  });
}
