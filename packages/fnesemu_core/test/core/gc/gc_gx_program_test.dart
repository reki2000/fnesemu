import 'dart:io';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gc/gc.dart';
import 'package:test/test.dart';

/// The expected pixels of programs/gxtest.expected.md: (x, y) and RGB.
const _scenes = {
  'scene 1, vertex-colored triangle': [
    (320, 100, (255, 0, 0)),
    (240, 120, (255, 0, 0)),
    (400, 120, (255, 0, 0)),
    (100, 80, (0, 0, 0)),
    (540, 80, (0, 0, 0)),
  ],
  'scene 2, depth test': [
    (220, 260, (0, 255, 0)),
    (320, 280, (0, 255, 0)),
    (420, 260, (0, 0, 255)),
    (80, 240, (0, 0, 0)),
    (560, 240, (0, 0, 0)),
  ],
  'scene 3, background': [
    (100, 400, (0, 0, 0)),
    (500, 400, (0, 0, 0)),
  ],
};

/// The checker of scene 3. The program does not set up the texture
/// coordinate it means, so the quad shows texel (0, 0) everywhere: XF 0x1040
/// is written as 0x200, whose SOURCE_ROW (bits 7-11) 4 is BINORMAL_B_INROW
/// where TEX0_INROW is 5 (0x280), and XF 0x1012 DualTexTrans keeps its
/// reset value 1 (YAGCD 5.11.4), so the coordinates also go through the
/// dual matrix DUALTEX0 = 0 at XF 0x500, which the program never loads.
const _checker = [
  (260, 352, (255, 255, 0)),
  (300, 352, (0, 255, 255)),
  (260, 384, (0, 255, 255)),
  (300, 384, (255, 255, 0)),
  (380, 448, (255, 255, 0)),
];

void main() {
  late Gc core;

  setUpAll(() {
    core = Gc()
      ..setRom(File('test/core/gc/programs/gxtest.dol').readAsBytesSync());
    core.runFrame(core.scanlinesInFrame * 6);
  });

  void expectPixels(List<(int, int, (int, int, int))> points) {
    final image = core.imageBuffer();
    expect((image.width, image.height), (640, 480));
    for (final (x, y, (r, g, b)) in points) {
      final p = image.buffer[y * 640 + x];
      expect(
          (p & 0xff, p >> 8 & 0xff, p >> 16 & 0xff),
          predicate<(int, int, int)>((c) =>
              (c.$1 - r).abs() <= 24 &&
              (c.$2 - g).abs() <= 24 &&
              (c.$3 - b).abs() <= 24),
          reason: '($x, $y) expected ($r, $g, $b)');
    }
  }

  test('the program runs to its idle loop', () {
    expect(core.cpu.stopReason, isNull);
  });

  for (final MapEntry(key: name, value: points) in _scenes.entries) {
    test(name, () => expectPixels(points));
  }

  test('scene 3, checker texture', () => expectPixels(_checker),
      skip: 'gxtest.c sets XF 0x1040 = 0x200 (source row 4, not TEX0 = 5) '
          'and leaves XF 0x1012 DualTexTrans enabled');

  test('scene 3 replayed with TEX0_INROW and no dual transform', () {
    // the program's quad again, through the pipe, with XF 0x1040 = 0x280
    // and XF 0x1012 = 0; the rest of the state is what the program left
    final gx = core.gx, f = ByteData(4);
    void u8(int v) => gx.pipeWrite(1, v);
    void u16(int v) => gx.pipeWrite(2, v);
    void u32(int v) => gx.pipeWrite(4, v);
    void f32(double v) => u32((f..setFloat32(0, v)).getUint32(0));
    void xf(int reg, int v) {
      u8(0x10);
      u16(0);
      u16(reg);
      u32(v);
    }

    xf(0x1040, 0x280);
    xf(0x1012, 0);
    u8(0x80);
    u16(4);
    for (final (x, y, s, t) in [
      (240.0, 336.0, 0.0, 0.0),
      (400.0, 336.0, 1.0, 0.0),
      (400.0, 464.0, 1.0, 1.0),
      (240.0, 464.0, 0.0, 1.0),
    ]) {
      f32(x);
      f32(y);
      f32(-0.5);
      u32(0xffffffff);
      f32(s);
      f32(t);
    }
    u8(0x61);
    u32(0x52004800); // copy to the XFB again
    core.runFrame(core.scanlinesInFrame * 2);
    expectPixels(_checker);
  });
}
