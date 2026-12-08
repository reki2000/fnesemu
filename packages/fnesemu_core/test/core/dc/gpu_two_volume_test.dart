import 'package:fnesemu_core/src/util/uint8list.dart';
import 'package:test/test.dart';

import '../../support/dc_ta_scene.dart';

void main() {
  late DcTaScene t;
  setUp(() => t = DcTaScene());

  int vertexFormat = 0;

  bool vertexTextured = false, vertexUV16 = false;

  void global(int list,
      {int colorType = 0,
      bool textured = false,
      bool offset = false,
      bool uv16 = false,
      bool gouraud = false,
      int tsp0 = copy,
      int tsp1 = copy,
      int tcw0 = 0x0800c000,
      int tcw1 = 0x0800e000,
      List<double> face0 = const [1, 1, 0, 0],
      List<double> face1 = const [1, 0, 1, 0],
      int strip = 0}) {
    t.lists.add(list);
    vertexFormat = colorType;
    vertexTextured = textured;
    vertexUV16 = uv16;
    t.packet([
      0x808000c0 |
          (list << 24) |
          (colorType << 4) |
          (textured ? 8 : 0) |
          (offset ? 4 : 0) |
          (gouraud ? 2 : 0) |
          (uv16 ? 1 : 0) |
          (strip << 18),
      0xe0000000,
      tsp0,
      tcw0,
      tsp1,
      tcw1,
      0,
      0
    ]);
    if (colorType == 2) {
      t.packet([
        for (final value in [...face0, ...face1]) bits(value)
      ]);
    }
  }

  void vertex(double x, double y,
      {bool end = false,
      double z = 1,
      int color0 = 0xffff0000,
      int color1 = 0xff00ff00,
      int offset0 = 0,
      int offset1 = 0,
      double intensity0 = 1,
      double intensity1 = 1,
      double offIntensity0 = 1,
      double offIntensity1 = 1,
      double u0 = 0,
      double v0 = 0,
      double u1 = 0,
      double v1 = 0}) {
    final packed = vertexFormat == 0;
    int uv(double u, double v) => (bits(u) & 0xffff0000) | (bits(v) >> 16);
    final words = [
      end ? 0xf0000000 : 0xe0000000,
      bits(x),
      bits(y),
      bits(z),
      if (vertexTextured) ...[
        vertexUV16 ? uv(u0, v0) : bits(u0),
        vertexUV16 ? 0 : bits(v0),
        packed ? color0 : bits(intensity0),
        packed ? offset0 : bits(offIntensity0),
        vertexUV16 ? uv(u1, v1) : bits(u1),
        vertexUV16 ? 0 : bits(v1),
        packed ? color1 : bits(intensity1),
        packed ? offset1 : bits(offIntensity1),
        0,
        0,
        0,
        0
      ] else ...[
        packed ? color0 : bits(intensity0),
        packed ? color1 : bits(intensity1),
        0,
        0
      ]
    ];
    t.packet(words.sublist(0, 8));
    if (vertexTextured) t.packet(words.sublist(8, 16));
  }

  void triangle(
      {double z = 1,
      int color0 = 0xffff0000,
      int color1 = 0xff00ff00,
      double u0 = 0,
      double u1 = 0,
      double intensity0 = 1,
      double intensity1 = 1,
      int offset0 = 0,
      int offset1 = 0}) {
    for (final (i, xy) in [(0.0, 0.0), (32.0, 0.0), (0.0, 32.0)].indexed) {
      vertex(xy.$1, xy.$2,
          end: i == 2,
          z: z,
          color0: color0,
          color1: color1,
          u0: u0,
          u1: u1,
          intensity0: intensity0,
          intensity1: intensity1,
          offset0: offset0,
          offset1: offset1);
    }
  }

  void volume([int list = 1, double extent = 16]) {
    t.modifier(list, 1, extent: extent);
    t.end();
  }

  test('TA stores both global pairs, both colors and single-material skip', () {
    t.init();
    global(0, tsp0: copy, tsp1: copy | 0x100000);
    triangle();
    t.end();
    expect(t.bus.read32(reg + 0x138), 0x200050);
    expect(t.bus.gpu.vram.getUint32LE(0x200004), copy);
    expect(t.bus.gpu.vram.getUint32LE(0x20000c), copy | 0x100000);
    expect(t.bus.gpu.vram.getUint32LE(0x200020), 0xffff0000);
    expect(t.bus.gpu.vram.getUint32LE(0x200024), 0xff00ff00);
    expect(t.bus.gpu.vram.getUint32LE(object) & 0x01e00000, 0x01200000);
  });

  test('parameter selection chooses color 0 outside and color 1 inside', () {
    t.init();
    global(0);
    triangle();
    t.end();
    volume();
    t.draw();
    expect(t.pixel(1, 1), 0xff00ff00);
    expect(t.pixel(20, 1), 0xffff0000);
  });

  test('absence of a modifier volume selects parameter 0', () {
    t.init();
    global(0);
    triangle();
    t.end();
    t.draw();
    expect(t.pixel(1, 1), 0xffff0000);
  });

}
