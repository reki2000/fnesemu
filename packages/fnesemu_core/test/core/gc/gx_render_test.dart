import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/gx/efb.dart';
import 'package:fnesemu_core/src/core/gc/gx/fifo.dart';
import 'package:fnesemu_core/src/core/gc/gx/gx.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

/// Writes GX commands through the write-gather pipe.
class _Commands {
  final GcGx gx;
  final _f = ByteData(4);

  _Commands(this.gx);

  void u8(int v) => gx.pipeWrite(1, v & 0xff);
  void u16(int v) => gx.pipeWrite(2, v & 0xffff);
  void u32(int v) => gx.pipeWrite(4, v & 0xffffffff);
  void f32(double v) => u32(bits(v));

  int bits(double v) {
    _f.setFloat32(0, v);
    return _f.getUint32(0);
  }

  void bp(int v) {
    u8(0x61);
    u32(v);
  }

  void cp(int reg, int v) {
    u8(0x08);
    u8(reg);
    u32(v);
  }

  void xf(int address, List<int> words) {
    u8(0x10);
    u16(words.length - 1);
    u16(address);
    words.forEach(u32);
  }

  void xfFloats(int address, List<double> values) =>
      xf(address, [for (final v in values) bits(v)]);

  /// An orthographic setup that maps x, y to EFB pixels and z in 0..1 to
  /// the depth range, one vertex color channel and one TEV stage that
  /// passes the rasterized color.
  void flatSetup() {
    // position matrix 0: identity
    xfFloats(0, [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0]);
    // viewport: 640x528 with the 342 offset, full depth range
    xfFloats(0x101a, [320, -264, 16777215, 320 + 342, 264 + 342, 16777215]);
    // orthographic projection: x/320 - 1, 1 - y/264, z - 1
    xfFloats(0x1020, [1 / 320, -1, -1 / 264, 1, 1, -1]);
    xf(0x1026, [1]);
    xf(0x1009, [1]); // one color
    xf(0x103f, [0]); // no texture coordinates
    xf(0x100e, [1]); // color 0 from the vertex, no lighting
    xf(0x1010, [1]); // alpha 0 from the vertex
    xf(0x1012, [0]); // no dual texture transform
    // VCD: direct position and color 0
    cp(0x50, 1 << 9 | 1 << 13);
    cp(0x60, 0);
    // VAT 0: xyz f32, RGBA8888
    cp(0x70, 1 | 4 << 1 | 1 << 13 | 5 << 14 | 1 << 30);
    bp(0x00 << 24 | 1 << 4); // GEN_MODE: one color, one stage, no culling
    // stage 0: color d = RASC, alpha d = RASA, clamped
    bp(0xc0 << 24 | 1 << 19 | 15 << 12 | 15 << 8 | 15 << 4 | 10);
    bp(0xc1 << 24 | 1 << 19 | 7 << 13 | 7 << 10 | 7 << 7 | 5 << 4);
    bp(0x28 << 24 | 0); // stage 0: color channel 0, no texture
  }

  void vertex(double x, double y, double z, int rgba) {
    f32(x);
    f32(y);
    f32(z);
    u32(rgba);
  }

  void triangle(List<double> xy, double z, int rgba) {
    u8(0x90);
    u16(3);
    for (var i = 0; i < 6; i += 2) {
      vertex(xy[i], xy[i + 1], z, rgba);
    }
  }
}

void main() {
  late GcBus bus;
  late GcPi pi;
  late GcGx gx;
  late _Commands c;

  setUp(() {
    bus = GcBus();
    pi = GcPi((_) {});
    gx = GcGx(bus, pi);
    c = _Commands(gx);
  });

  int pixel(int x, int y) => gx.raster.efb.color[y * GcEfb.width + x];

  test('draws a flat triangle and copies it to the XFB', () {
    c.flatSetup();
    c.triangle([100, 100, 200, 100, 100, 200], 0.5, 0xff0000ff);
    expect(pixel(110, 110) & 0xffffff, 0x0000ff); // red, R in the low byte
    expect(pixel(190, 190), 0); // outside the hypotenuse
    expect(pixel(99, 150), 0);
    expect(pixel(150, 99), 0);

    // copy 640x480 to the XFB at 0x00c00000 and clear the EFB
    const xfb = 0x00c00000;
    c.bp(0x49 << 24 | 0);
    c.bp(0x4a << 24 | 479 << 10 | 639);
    c.bp(0x4b << 24 | xfb >> 5);
    c.bp(0x4d << 24 | 640 * 2 >> 5);
    c.bp(0x4f << 24 | 0);
    c.bp(0x50 << 24 | 0);
    c.bp(0x51 << 24 | 0xffffff);
    c.bp(0x52 << 24 | 0x4000 | 0x800);

    int word(int x, int y) {
      final a = xfb + y * 1280 + (x & ~1) * 2;
      return bus.ram[a] << 24 |
          bus.ram[a + 1] << 16 |
          bus.ram[a + 2] << 8 |
          bus.ram[a + 3];
    }

    // red: Y = 77 * 255 / 256, Cb = 128 - 44 * 255 / 256, Cr saturates
    expect(word(110, 110), 76 << 24 | 84 << 16 | 76 << 8 | 255);
    expect(word(190, 190), 0 << 24 | 128 << 16 | 0 << 8 | 128);
    // the copy cleared the EFB
    expect(pixel(110, 110), 0);
    expect(gx.raster.efb.depth[110 * GcEfb.width + 110], 0xffffff);
    expect(gx.unimplemented, isEmpty);
  });

  test('tests and updates the depth of overlapping triangles', () {
    c.flatSetup();
    // Z test LEQUAL with update (the default)
    c.triangle([0, 0, 300, 0, 0, 300], 0.25, 0xff0000ff); // red, near
    c.triangle([0, 0, 300, 0, 0, 300], 0.75, 0x00ff00ff); // green, far
    expect(pixel(50, 50) & 0xffffff, 0x0000ff);
    c.triangle([0, 0, 300, 0, 0, 300], 0.1, 0x0000ffff); // blue, nearer
    expect(pixel(50, 50) & 0xffffff, 0xff0000);
    final z = gx.raster.efb.depth[50 * GcEfb.width + 50];
    expect(z, closeTo(0.1 * 16777215, 2));
    // without the update bit the depth stays
    c.bp(0x40 << 24 | 1 | 7 << 1);
    c.triangle([0, 0, 300, 0, 0, 300], 0.9, 0xffffffff);
    expect(pixel(50, 50) & 0xffffff, 0xffffff);
    expect(gx.raster.efb.depth[50 * GcEfb.width + 50], z);
  });

  test('loads indexed positions and colors', () {
    c.flatSetup();
    const positions = 0x100000, colors = 0x100100;
    final ram = bus.ram.buffer.asByteData();
    final xy = <double>[10, 10, 60, 10, 10, 60];
    for (var i = 0; i < 3; i++) {
      ram.setFloat32(positions + i * 12, xy[i * 2]);
      ram.setFloat32(positions + i * 12 + 4, xy[i * 2 + 1]);
      ram.setFloat32(positions + i * 12 + 8, 0.5);
    }
    ram.setUint32(colors + 4, 0x00ff00ff);
    // 16-bit position index, 8-bit color index
    c.cp(0x50, 3 << 9 | 2 << 13);
    c.cp(0xa0, positions);
    c.cp(0xb0, 12);
    c.cp(0xa2, colors);
    c.cp(0xb2, 4);
    c.u8(0x90);
    c.u16(3);
    for (var i = 0; i < 3; i++) {
      c.u16(i);
      c.u8(1);
    }
    expect(pixel(20, 20) & 0xffffff, 0x00ff00);
    expect(pixel(50, 50), 0);
  });

  test('copies the EFB to an RGB565 texture', () {
    c.flatSetup();
    c.triangle([0, 0, 100, 0, 0, 100], 0.5, 0xff0000ff);
    const tex = 0x400000;
    c.bp(0x49 << 24 | 0);
    c.bp(0x4a << 24 | 7 << 10 | 7); // 8x8
    c.bp(0x4b << 24 | tex >> 5);
    c.bp(0x4d << 24 | 2); // two 4x4 tiles of 32 bytes per row
    c.bp(0x52 << 24 | 4 << 4); // RGB565 to a texture
    for (var i = 0; i < 4 * 32; i += 2) {
      expect(bus.ram[tex + i] << 8 | bus.ram[tex + i + 1], 0xf800);
    }
    expect(pixel(10, 10) & 0xffffff, 0x0000ff); // not cleared
  });

  test('culls by the winding on the screen', () {
    c.flatSetup();
    c.bp(0x00 << 24 | 1 << 4 | 1 << 14); // reject negative areas
    // clockwise on the screen (y down): positive area, drawn
    c.triangle([0, 0, 50, 0, 0, 50], 0.5, 0xffffffff);
    // counter-clockwise: rejected
    c.triangle([100, 0, 100, 50, 150, 0], 0.5, 0xffffffff);
    expect(pixel(10, 10), isNonZero);
    expect(pixel(110, 10), 0);
  });

  test('runs a display list', () {
    c.flatSetup();
    // the triangle command in main memory, padded with NOPs
    final list = <int>[0x90, 0, 3];
    final f = ByteData(4);
    for (final (x, y) in [(5.0, 5.0), (40.0, 5.0), (5.0, 40.0)]) {
      for (final v in [x, y, 0.5]) {
        f.setFloat32(0, v);
        list.addAll(f.buffer.asUint8List());
      }
      list.addAll([0xff, 0xff, 0xff, 0xff]);
    }
    while (list.length % 32 != 0) {
      list.add(0);
    }
    bus.ram.setAll(0x200000, list);
    c.u8(0x40);
    c.u32(0x200000);
    c.u32(list.length);
    expect(pixel(10, 10) & 0xffffff, 0xffffff);
  });

  group('textures', () {
    /// A quad from (16, 16) to (32, 32) with s, t from 0 to 1 that
    /// samples texture map 0 with the TEV.
    void texturedQuad(int format, int address, int w, int h) {
      c.flatSetup();
      c.xf(0x1009, [0]);
      c.xf(0x103f, [1]);
      c.xf(0x1040, [5 << 7]); // regular, from TEX0, AB11, ST
      c.cp(0x50, 1 << 9);
      c.cp(0x60, 1); // direct TEX0
      c.cp(0x70, 1 | 4 << 1 | 1 << 21 | 4 << 22 | 1 << 30);
      c.bp(0x00 << 24 | 1); // one texture coordinate, no colors
      // stage 0: color d = TEXC, alpha d = TEXA, texture map 0, coord 0
      c.bp(0xc0 << 24 | 1 << 19 | 15 << 12 | 15 << 8 | 15 << 4 | 8);
      c.bp(0xc1 << 24 | 1 << 19 | 7 << 13 | 7 << 10 | 7 << 7 | 4 << 4);
      c.bp(0x28 << 24 | 1 << 6);
      c.bp(0x80 << 24 | 0); // clamp, nearest
      c.bp(0x88 << 24 | format << 20 | (h - 1) << 10 | (w - 1));
      c.bp(0x94 << 24 | address >> 5);
      c.u8(0x80);
      c.u16(4);
      for (final (x, y) in [
        (16.0, 16.0),
        (32.0, 16.0),
        (32.0, 32.0),
        (16.0, 32.0)
      ]) {
        c.f32(x);
        c.f32(y);
        c.f32(0.5);
        c.f32((x - 16) / 16);
        c.f32((y - 16) / 16);
      }
    }

    test('samples an RGB565 texture', () {
      const address = 0x300000;
      // 8x8 texels: four 4x4 tiles of red, green, blue and white
      const tiles = [0xf800, 0x07e0, 0x001f, 0xffff];
      for (var t = 0; t < 4; t++) {
        for (var i = 0; i < 16; i++) {
          bus.ram[address + t * 32 + i * 2] = tiles[t] >> 8;
          bus.ram[address + t * 32 + i * 2 + 1] = tiles[t] & 0xff;
        }
      }
      texturedQuad(4, address, 8, 8);
      expect(pixel(18, 18) & 0xffffff, 0x0000ff);
      expect(pixel(30, 18) & 0xffffff, 0x00ff00);
      expect(pixel(18, 30) & 0xffffff, 0xff0000);
      expect(pixel(30, 30) & 0xffffff, 0xffffff);
      expect(pixel(33, 33), 0);
    });

    test('samples a CMPR texture with alpha', () {
      const address = 0x300000;
      final blocks = [
        [0xf800, 0x001f, 0x00], // red > blue, selector 0: red
        [0xf800, 0x001f, 0x55], // selector 1: blue
        [0xf800, 0x001f, 0xaa], // selector 2: 2/3 red + 1/3 blue
        [0x001f, 0xf800, 0xff], // c0 < c1, selector 3: transparent
      ];
      for (var b = 0; b < 4; b++) {
        final o = address + b * 8;
        bus.ram[o] = blocks[b][0] >> 8;
        bus.ram[o + 1] = blocks[b][0] & 0xff;
        bus.ram[o + 2] = blocks[b][1] >> 8;
        bus.ram[o + 3] = blocks[b][1] & 0xff;
        for (var r = 0; r < 4; r++) {
          bus.ram[o + 4 + r] = blocks[b][2];
        }
      }
      texturedQuad(14, address, 8, 8);
      expect(pixel(18, 18) & 0xffffff, 0x0000ff);
      expect(pixel(30, 18) & 0xffffff, 0xff0000);
      expect(pixel(18, 30) & 0xffffff, 85 << 16 | 170);
      // the alpha compare (alpha > 0) rejects the transparent block
      gx.raster.efb.reset();
      c.bp(0xf3 << 24 | 4 << 16 | 7 << 19);
      texturedQuad(14, address, 8, 8);
      expect(pixel(30, 30), 0);
      expect(pixel(18, 18) & 0xffffff, 0x0000ff);
    });
  });

  group('filters', () {
    /// A quad from (16, 16) to (32, 32) with s, t from 0 to [st] that
    /// samples texture map 0 of [format] at [address].
    void quad(int format, int address, int w, int h,
        {double st = 1, int mode0 = 0, int mode1 = 0}) {
      c.flatSetup();
      c.xf(0x1009, [0]);
      c.xf(0x103f, [1]);
      c.xf(0x1040, [5 << 7]);
      c.cp(0x50, 1 << 9);
      c.cp(0x60, 1);
      c.cp(0x70, 1 | 4 << 1 | 1 << 21 | 4 << 22 | 1 << 30);
      c.bp(0x00 << 24 | 1);
      c.bp(0xc0 << 24 | 1 << 19 | 15 << 12 | 15 << 8 | 15 << 4 | 8);
      c.bp(0xc1 << 24 | 1 << 19 | 7 << 13 | 7 << 10 | 7 << 7 | 4 << 4);
      c.bp(0x28 << 24 | 1 << 6);
      c.bp(0x80 << 24 | mode0);
      c.bp(0x84 << 24 | mode1);
      c.bp(0x88 << 24 | format << 20 | (h - 1) << 10 | (w - 1));
      c.bp(0x94 << 24 | address >> 5);
      c.u8(0x80);
      c.u16(4);
      for (final (x, y) in [
        (16.0, 16.0),
        (32.0, 16.0),
        (32.0, 32.0),
        (16.0, 32.0)
      ]) {
        c.f32(x);
        c.f32(y);
        c.f32(0.5);
        c.f32((x - 16) / 16 * st);
        c.f32((y - 16) / 16 * st);
      }
    }

    test('magnifies bilinearly', () {
      // a 2x2 I8 texture, black on the left and white on the right
      const address = 0x300000;
      bus.ram[address + 1] = 255;
      bus.ram[address + 9] = 255;
      quad(1, address, 2, 2, mode0: 0x10);
      // texel x of pixel 16 + k is (k + 0.5) / 8 - 0.5 in 1/128 steps
      expect(pixel(23, 20) & 0xff, (255 * 56 * 128 + 8192) >> 14);
      expect(pixel(20, 20) & 0xff, (255 * 8 * 128 + 8192) >> 14);
      expect(pixel(16, 20) & 0xff, 0); // clamped to texel 0
      expect(pixel(31, 20) & 0xff, 255);
      expect(gx.unimplemented, isEmpty);
    });

    /// An 8x8 RGB565 texture with its mip levels in red, green, blue and
    /// white.
    void mipmap(int address) {
      var at = address;
      for (final (bytes, color) in [
        (128, 0xf800),
        (32, 0x07e0),
        (32, 0x001f),
        (32, 0xffff)
      ]) {
        for (var i = 0; i < bytes; i += 2) {
          bus.ram[at + i] = color >> 8;
          bus.ram[at + i + 1] = color & 0xff;
        }
        at += bytes;
      }
    }

    const repeat = 1 | 1 << 2, maxLod8 = 0x80 << 8;

    test('selects the nearest mip level', () {
      const address = 0x300000;
      mipmap(address);
      // 4 texels a pixel: LOD 2
      quad(4, address, 8, 8, st: 8, mode0: repeat | 1 << 5, mode1: maxLod8);
      expect(pixel(20, 20) & 0xffffff, 0xff0000);
      // a bias of -1
      quad(4, address, 8, 8,
          st: 8, mode0: repeat | 1 << 5 | 0xe0 << 9, mode1: maxLod8);
      expect(pixel(20, 20) & 0xffffff, 0x00ff00);
      // the maximum LOD 1
      quad(4, address, 8, 8, st: 8, mode0: repeat | 1 << 5, mode1: 16 << 8);
      expect(pixel(20, 20) & 0xffffff, 0x00ff00);
      // the minimum LOD 3
      quad(4, address, 8, 8,
          st: 8, mode0: repeat | 1 << 5, mode1: maxLod8 | 48);
      expect(pixel(20, 20) & 0xffffff, 0xffffff);
      // without the mip filter, level 0
      quad(4, address, 8, 8, st: 8, mode0: repeat, mode1: maxLod8);
      expect(pixel(20, 20) & 0xffffff, 0x0000ff);
    });

    test('blends two mip levels', () {
      const address = 0x300000;
      mipmap(address);
      // 3 texels a pixel: LOD log2(3) = 50/32
      quad(4, address, 8, 8, st: 6, mode0: repeat | 2 << 5, mode1: maxLod8);
      expect(pixel(20, 20) & 0xffffff,
          ((255 * 18 + 16) >> 5) << 16 | ((255 * 14 + 16) >> 5) << 8);
    });

    test('replaces and offsets the depth with a Z texture', () {
      const address = 0x300000;
      bus.ram.fillRange(address, address + 32, 0x40);
      c.bp(0xf4 << 24 | 0x100000);
      c.bp(0xf5 << 24 | 2 << 2); // u8, replace
      quad(1, address, 8, 4);
      expect(gx.raster.efb.depth[20 * GcEfb.width + 20], 0x100040);
      // u16 from an IA8 texture, added to the depth of the quad (0.5)
      bus.ram.fillRange(address, address + 32, 0x01);
      c.bp(0x40 << 24 | 1 | 7 << 1 | 0x10); // always, with update
      c.bp(0xf4 << 24 | 0);
      c.bp(0xf5 << 24 | 1 << 2 | 1);
      quad(3, address, 4, 4);
      final z = gx.raster.efb.depth[20 * GcEfb.width + 20];
      expect(z - 0x0101, closeTo(0.5 * 16777215, 1));
      expect(gx.unimplemented, isEmpty);
    });

    test('takes CP register 0x20', () {
      c.cp(0x20, 0x1234);
      expect(gx.unimplemented, isEmpty);
    });
  });

  test('raises the draw done and token interrupts', () {
    var line = false;
    pi = GcPi((v) => line = v);
    gx = GcGx(bus, pi);
    c = _Commands(gx);
    pi.writeWord(4, 1 << GcIrq.peToken | 1 << GcIrq.peFinish);
    gx.pe.write(0x0a, 2, 3); // enable both

    c.bp(0x45000002);
    expect(pi.cause & 1 << GcIrq.peFinish, isNonZero);
    expect(line, isTrue);
    expect(gx.pe.read(0x0a, 2) & 8, 8);
    gx.pe.write(0x0a, 2, 3 | 8); // acknowledge the finish
    expect(pi.cause & 1 << GcIrq.peFinish, 0);
    expect(line, isFalse);

    c.bp(0x47001234);
    c.bp(0x48001234);
    expect(gx.pe.read(0x0e, 2), 0x1234);
    expect(pi.cause & 1 << GcIrq.peToken, isNonZero);
    gx.pe.write(0x0a, 2, 3 | 4);
    expect(pi.cause & 1 << GcIrq.peToken, 0);

    // with the enable off, the status is set but the line stays low
    gx.pe.write(0x0a, 2, 0);
    c.bp(0x45000002);
    expect(gx.pe.read(0x0a, 2) & 8, 8);
    expect(pi.cause & 1 << GcIrq.peFinish, 0);
  });

  test('saves and loads the state between commands', () {
    // an uninterrupted run against one that is saved and loaded into a
    // fresh unit in the middle of a triangle command
    void first(_Commands c) {
      c.flatSetup();
      c.triangle([100, 100, 200, 100, 100, 200], 0.4, 0xff0000ff);
      c.u8(0x90);
      c.u16(3);
      c.vertex(300, 300, 0.4, 0x00ff00ff);
      c.f32(400);
    }

    void second(_Commands c) {
      c.f32(300);
      c.f32(0.4);
      c.u32(0x00ff00ff);
      c.vertex(300, 400, 0.4, 0x00ff00ff);
      c.triangle([150, 120, 250, 160, 120, 230], 0.2, 0x3060a0ff);
    }

    first(c);
    final w = StateWriter('gc', 1, 0);
    gx.save(w);
    final restored = GcGx(bus, GcPi((_) {}))
      ..load(StateReader(w.take(), 'gc', 1, 0));
    second(c);
    second(_Commands(restored));
    expect(restored.raster.efb.color, gx.raster.efb.color);
    expect(restored.raster.efb.depth, gx.raster.efb.depth);
    expect(pixel(350, 330) & 0xffffff, 0x00ff00);
  });

  test('keeps the FIFO pointers drained and wrapping', () {
    pi.writeWord(0x0c, 0x100000);
    pi.writeWord(0x10, 0x100040 - 4); // end: the last word of 64 bytes
    pi.writeWord(0x14, 0x100000);
    void cpPointer(int offset, int v) {
      gx.cp.write(offset, 2, v & 0xffff);
      gx.cp.write(offset + 2, 2, v >> 16);
    }

    int read(int offset) =>
        gx.cp.read(offset, 2) | gx.cp.read(offset + 2, 2) << 16;

    cpPointer(GcCp.base, 0x100000);
    cpPointer(GcCp.end, 0x100040 - 4);
    cpPointer(GcCp.writePointer, 0x100000);
    for (var i = 0; i < 8; i++) {
      c.u32(0); // NOPs
    }
    expect(pi.fifoWrite, 0x100020);
    expect(read(GcCp.writePointer), 0x100020);
    expect(read(GcCp.readPointer), 0x100020);
    expect(read(GcCp.distance), 0);
    for (var i = 0; i < 16; i++) {
      c.u32(0);
    }
    expect(pi.fifoWrite, 0x100020);
    expect(read(GcCp.writePointer), 0x100020);
    expect(gx.cp.read(0, 2) & 0x0c, 0x0c);
  });
}
