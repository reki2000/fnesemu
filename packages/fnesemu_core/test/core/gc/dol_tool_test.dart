@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

/// Checks the DOL and the disc image that tool/gc_make_dol.dart produced
/// from the test program by re-reading their headers.
const _dir = 'test/core/gc/programs';

void main() {
  test('colorbars.dol has the entry point and its sections in memory', () {
    final dol = File('$_dir/colorbars.dol').readAsBytesSync();
    final h = ByteData.sublistView(dol);
    expect(h.getUint32(0xe0), 0x80003100);
    var sections = 0;
    // 7 text then 11 data slots: offset, address and size tables
    for (final (offsets, addresses, sizes, count) in [
      (0x00, 0x48, 0x90, 7),
      (0x1c, 0x64, 0xac, 11),
    ]) {
      for (var i = 0; i < count; i++) {
        final offset = h.getUint32(offsets + i * 4);
        final address = h.getUint32(addresses + i * 4);
        final size = h.getUint32(sizes + i * 4);
        if (size == 0) continue;
        sections++;
        expect(offset % 32, 0, reason: 'section $offsets/$i offset');
        expect(offset >= 0x100 && offset + size <= dol.length, isTrue);
        expect(address >= 0x80000000 && address + size <= 0x81800000, isTrue,
            reason: 'section $offsets/$i at ${address.toRadixString(16)}');
      }
    }
    expect(sections, greaterThanOrEqualTo(1));
    final text = h.getUint32(0x48);
    expect(text, 0x80003100);
    final bss = h.getUint32(0xd8), bssSize = h.getUint32(0xdc);
    if (bssSize != 0) {
      expect(bss >= 0x80000000 && bss + bssSize <= 0x81800000, isTrue);
    }
  });

  test('colorbars.iso holds the DOL and an FST with the root only', () {
    final dol = File('$_dir/colorbars.dol').readAsBytesSync();
    final iso = File('$_dir/colorbars.iso').readAsBytesSync();
    final h = ByteData.sublistView(iso);
    expect(iso.length % 2048, 0);
    expect(String.fromCharCodes(iso.sublist(0, 4)), 'GFTE');
    expect(h.getUint32(0x1c), 0xc2339f3d);
    final dolOffset = h.getUint32(0x420);
    expect(dolOffset >= 0x2440, isTrue);
    expect(iso.sublist(dolOffset, dolOffset + dol.length), dol);
    final fst = h.getUint32(0x424), fstSize = h.getUint32(0x428);
    expect(fst >= dolOffset + dol.length, isTrue);
    expect(fstSize >= 12 && fst + fstSize <= iso.length, isTrue);
    expect(h.getUint32(0x42c), greaterThanOrEqualTo(fstSize));
    expect(iso[fst], 1); // directory
    expect(h.getUint32(fst + 8), 1); // entry count
  });
}
