@TestOn('vm')
library;

import 'dart:io';

import 'package:fnesemu_core/src/core/gc/gc.dart';
import 'package:test/test.dart';

import '../../../tool/cdrom_drive.dart';
import '../../../tool/local_disc.dart';

/// The color bars of programs/colorbars.c: eight bars of 80 pixels.
const _bars = [
  (235, 235, 235),
  (235, 235, 16),
  (16, 235, 235),
  (16, 235, 16),
  (235, 16, 235),
  (235, 16, 16),
  (16, 16, 235),
  (16, 16, 16),
];

void _expectBars(Gc core) {
  final image = core.imageBuffer();
  expect((image.width, image.height), (640, 480));
  for (var i = 0; i < 8; i++) {
    for (final y in [0, 240, 479]) {
      final p = image.buffer[y * 640 + i * 80 + 40];
      final (r, g, b) = _bars[i];
      expect(
          (p & 0xff, p >> 8 & 0xff, p >> 16 & 0xff),
          predicate<(int, int, int)>((c) =>
              (c.$1 - r).abs() < 24 &&
              (c.$2 - g).abs() < 24 &&
              (c.$3 - b).abs() < 24),
          reason: 'bar $i line $y');
    }
  }
}

void main() {
  const dir = 'test/core/gc/programs';

  test('a DOL boots and shows its framebuffer', () {
    final core = Gc()..setRom(File('$dir/colorbars.dol').readAsBytesSync());
    addTearDown(core.dispose);
    core.runFrame(core.scanlinesInFrame * 4);
    expect(core.cpu.stopReason, isNull);
    _expectBars(core);
  });

  test('a disc boots its main executable', () async {
    final drive = SimpleCdromDrive();
    await drive.insert(localDisc('$dir/colorbars.iso'));
    final core = Gc();
    addTearDown(core.dispose);
    await core.setCdromDrive(drive);
    core.runFrame(core.scanlinesInFrame * 4);
    expect(core.cpu.stopReason, isNull);
    _expectBars(core);
    // the boot leaves the disc ID and the FST location in low memory
    expect(String.fromCharCodes(core.bus.ram.sublist(0, 4)), 'GFTE');
    expect(core.bus.read32(0x38) >> 24, 0x81);
  });
}
