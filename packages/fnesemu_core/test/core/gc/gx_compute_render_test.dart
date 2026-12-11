// Replays GX command streams through the CPU renderer and the compute
// renderer and compares the EFB colors and depths and the guest RAM. Needs a
// compute GPU; FNESEMU_GPU_ADAPTER picks the adapter, and the tests skip
// when there is none. They also skip on the WARP software adapter of the
// Windows CI runners, whose driver crashes on the raster shader.
@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/gx/efb.dart';
import 'package:fnesemu_core/src/core/gc/gx/gx.dart';
import 'package:fnesemu_core/src/core/gc/gx/gx_compute.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

import '../../../tool/headless/gpu_sink.dart';

/// Two GX units, one on the CPU and one on the GPU, that take the same
/// commands.
class _Pair {
  final GcBus cpuBus, gpuBus;
  late final cpu = GcGx(cpuBus, GcPi((_) {}));
  late final gpu = GcGx(gpuBus, GcPi((_) {}));
  late final GxComputeSink sink;
  final _f = ByteData(4);

  _Pair(WgpuComputeSink device, [GcBus? cpuBus, GcBus? gpuBus])
      : cpuBus = cpuBus ?? GcBus(),
        gpuBus = gpuBus ?? GcBus() {
    sink = GxComputeSink(this.gpuBus.ram, gpu.textures.tlutMemory, device)
      ..attach(gpu.raster.efb);
    gpu.sink = sink;
  }

  void dispose() => sink.dispose();

  void u8(int v) {
    cpu.pipeWrite(1, v & 0xff);
    gpu.pipeWrite(1, v & 0xff);
  }

  void u16(int v) {
    cpu.pipeWrite(2, v & 0xffff);
    gpu.pipeWrite(2, v & 0xffff);
  }

  void u32(int v) {
    cpu.pipeWrite(4, v & 0xffffffff);
    gpu.pipeWrite(4, v & 0xffffffff);
  }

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

  void ram(int address, List<int> bytes) {
    cpuBus.ram.setAll(address, bytes);
    gpuBus.ram.setAll(address, bytes);
  }

  void ram16(int address, int v) => ram(address, [v >> 8 & 0xff, v & 0xff]);

  /// The orthographic setup of gx_render_test.dart: x, y in EFB pixels, z
  /// in 0..1 to the depth range, color 0 from the vertex and one stage
  /// that passes it.
  void flatSetup() {
    xfFloats(0, [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0]);
    xfFloats(0x101a, [320, -264, 16777215, 320 + 342, 264 + 342, 16777215]);
    xfFloats(0x1020, [1 / 320, -1, -1 / 264, 1, 1, -1]);
    xf(0x1026, [1]);
    xf(0x1009, [1]);
    xf(0x103f, [0]);
    xf(0x100e, [1]);
    xf(0x1010, [1]);
    xf(0x1012, [0]);
    cp(0x50, 1 << 9 | 1 << 13);
    cp(0x60, 0);
    cp(0x70, 1 | 4 << 1 | 1 << 13 | 5 << 14 | 1 << 30);
    bp(0x00 << 24 | 1 << 4);
    bp(0xc0 << 24 | 1 << 19 | 15 << 12 | 15 << 8 | 15 << 4 | 10);
    bp(0xc1 << 24 | 1 << 19 | 7 << 13 | 7 << 10 | 7 << 7 | 5 << 4);
    bp(0x28 << 24 | 0);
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

  /// A triangle with a color and a depth per vertex.
  void shaded(List<(double, double, double, int)> vertices) {
    u8(0x90);
    u16(vertices.length);
    for (final (x, y, z, rgba) in vertices) {
      vertex(x, y, z, rgba);
    }
  }

  /// A quad from ([x0], [y0]) to ([x1], [y1]) with s, t from 0 to [st]
  /// that samples texture map 0 of [format] at [address] with the TEV
  /// (color and alpha of the texture), TX_SETMODE0 [wrap] (BP 0x80) and
  /// TX_SETMODE1 [mode1] (BP 0x84).
  void texturedQuad(int format, int address, int w, int h,
      {double x0 = 16,
      double y0 = 16,
      double x1 = 32,
      double y1 = 32,
      double st = 1,
      int wrap = 0,
      int mode1 = 0,
      int tlut = 0,
      void Function()? registers}) {
    flatSetup();
    xf(0x1009, [0]);
    xf(0x103f, [1]);
    xf(0x1040, [5 << 7]);
    cp(0x50, 1 << 9);
    cp(0x60, 1);
    cp(0x70, 1 | 4 << 1 | 1 << 21 | 4 << 22 | 1 << 30);
    bp(0x00 << 24 | 1);
    bp(0xc0 << 24 | 1 << 19 | 15 << 12 | 15 << 8 | 15 << 4 | 8);
    bp(0xc1 << 24 | 1 << 19 | 7 << 13 | 7 << 10 | 7 << 7 | 4 << 4);
    bp(0x28 << 24 | 1 << 6);
    bp(0x80 << 24 | wrap);
    bp(0x84 << 24 | mode1);
    bp(0x88 << 24 | format << 20 | (h - 1) << 10 | (w - 1));
    bp(0x94 << 24 | address >> 5);
    bp(0x98 << 24 | tlut);
    registers?.call();
    u8(0x80);
    u16(4);
    for (final (x, y) in [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]) {
      f32(x);
      f32(y);
      f32(0.4);
      f32((x - x0) / (x1 - x0) * st);
      f32((y - y0) / (y1 - y0) * st);
    }
  }

  /// An EFB copy (BP 0x49..0x52) of the rectangle to [address].
  void copy(int x, int y, int w, int h, int address, int stride, int bp52) {
    bp(0x49 << 24 | y << 10 | x);
    bp(0x4a << 24 | (h - 1) << 10 | (w - 1));
    bp(0x4b << 24 | address >> 5);
    bp(0x4d << 24 | stride >> 5);
    bp(0x52 << 24 | bp52);
  }

  /// Compares the EFB and the RAM of the two renderers; returns the
  /// differences as text, empty when they match.
  String compare({int tolerance = 0}) {
    final color = Uint32List(GcEfb.width * GcEfb.height);
    final depth = Uint32List(GcEfb.width * GcEfb.height);
    sink.readEfb(color, depth);
    final efb = cpu.raster.efb;
    final out = StringBuffer();
    var colors = 0, depths = 0;
    for (var i = 0; i < color.length; i++) {
      final a = efb.color[i], b = color[i];
      if (a != b) {
        var far = false;
        for (var s = 0; s < 32; s += 8) {
          if (((a >> s & 0xff) - (b >> s & 0xff)).abs() > tolerance) {
            far = true;
          }
        }
        if (far && colors++ < 8) {
          out.writeln('color at ${i % GcEfb.width},${i ~/ GcEfb.width}: '
              'cpu ${a.toRadixString(16)} gpu ${b.toRadixString(16)}');
        }
      }
      if ((efb.depth[i] - depth[i]).abs() > tolerance && depths++ < 8) {
        out.writeln('depth at ${i % GcEfb.width},${i ~/ GcEfb.width}: '
            'cpu ${efb.depth[i]} gpu ${depth[i]}');
      }
    }
    var bytes = 0;
    final ra = cpuBus.ram, rb = gpuBus.ram;
    for (var i = 0; i < ra.length; i++) {
      if (ra[i] != rb[i] && bytes++ < 8) {
        out.writeln('ram at ${i.toRadixString(16)}: '
            'cpu ${ra[i].toRadixString(16)} gpu ${rb[i].toRadixString(16)}');
      }
    }
    if (colors + depths + bytes > 0) {
      out.writeln('$colors colors, $depths depths, $bytes bytes differ');
    }
    return out.toString();
  }
}

void main() {
  final device = WgpuComputeSink.open(
      adapter: Platform.environment['FNESEMU_GPU_ADAPTER'] ?? '');
  final skip = device == null
      ? 'no compute GPU'
      : device.name.contains('Microsoft Basic Render Driver')
          ? 'the WARP driver crashes on the raster shader'
          : null;
  late _Pair c;

  setUp(() {
    if (device == null) return;
    // a program that the device cannot build fails the test here alone
    c = _Pair(device);
    addTearDown(c.dispose);
  });

  group('compute GX', skip: skip, () {
    test('draws a flat triangle and copies it to the XFB with a clear', () {
      c.flatSetup();
      c.triangle([100, 100, 200, 100, 100, 200], 0.4, 0xff0000ff);
      c.triangle([300.5, 10.25, 420, 90.75, 250.0625, 130], 0.3, 0x30c050ff);
      expect(c.compare(), isEmpty);
      c.bp(0x4f << 24 | 0x40 << 8 | 0x10);
      c.bp(0x50 << 24 | 0x20 << 8 | 0x30);
      c.bp(0x51 << 24 | 0x123456);
      c.copy(0, 0, 640, 480, 0xc00000, 1280, 0x4000 | 0x800);
      expect(c.compare(), isEmpty);
      // a scaled copy of a part
      c.triangle([0, 0, 640, 0, 0, 480], 0.4, 0x11aa66ff);
      c.bp(0x4e << 24 | 128);
      c.copy(32, 16, 320, 200, 0xd00000, 640, 0x4000 | 0x400);
      expect(c.compare(), isEmpty);
    });

    test('delivers a deferred XFB copy when the RAM is synced', () {
      c.sink.deferXfb = true;
      c.flatSetup();
      c.triangle([100, 100, 200, 100, 100, 200], 0.4, 0xff0000ff);
      c.copy(0, 0, 640, 480, 0xc00000, 1280, 0x4000);
      // the bytes stay on the GPU until a sync of their range
      final before = Uint8List.fromList(c.gpuBus.ram);
      c.gpu.syncRam(0, 0xc00000);
      expect(c.gpuBus.ram, before);
      expect(c.gpuBus.ram[0xc00000 + 110 * 1280 + 220],
          isNot(c.cpuBus.ram[0xc00000 + 110 * 1280 + 220]));
      c.gpu.syncRam(0xc00000 + 1280, 0xc00000 + 1281);
      expect(c.compare(), isEmpty);
      // a second copy delivers the first one before it runs
      c.triangle([300, 100, 400, 100, 300, 200], 0.4, 0x00ff00ff);
      c.copy(0, 0, 640, 480, 0xc00000, 1280, 0x4000);
      c.copy(0, 0, 320, 240, 0xd00000, 640, 0x4000);
      c.gpu.syncRam();
      expect(c.compare(), isEmpty);
    });

    test('tests and updates the depth', () {
      c.flatSetup();
      c.triangle([0, 0, 300, 0, 0, 300], 0.25, 0xff0000ff);
      c.triangle([0, 0, 300, 0, 0, 300], 0.75, 0x00ff00ff);
      c.triangle([0, 0, 300, 0, 0, 300], 0.1, 0x0000ffff);
      c.bp(0x40 << 24 | 1 | 7 << 1);
      c.triangle([0, 0, 300, 0, 0, 300], 0.9, 0xffffffff);
      // GREATER with update, then EQUAL, with sloped depths
      c.bp(0x40 << 24 | 1 | 4 << 1 | 0x10);
      c.shaded([
        (50, 40, 0.0, 0xff00ffff),
        (400, 60, 1.0, 0xff00ffff),
        (100, 400, 0.4, 0xff00ffff)
      ]);
      c.bp(0x40 << 24 | 1 | 2 << 1);
      c.triangle([0, 0, 640, 0, 0, 528], 0.1, 0x808080ff);
      expect(c.compare(), isEmpty);
    });

    // The cross product of the edges in 1/16 pixels is odd, so that no
    // interpolated color is exactly halfway between two integers.
    test('interpolates the colors', () {
      c.flatSetup();
      c.shaded([
        (10, 10, 0.4, 0xff0000ff),
        (600.0625, 30, 0.4, 0x00ff0080),
        (200, 500.0625, 0.4, 0x0000ff00)
      ]);
      expect(c.compare(), isEmpty);
    });

    // Where a value is exactly halfway, the double arithmetic of GcRaster
    // rounds it either way from pixel to pixel; the GPU rounds it up.
    test('rounds the halfway colors and depths within one step', () {
      c.flatSetup();
      c.shaded([
        (10, 10, 0.5, 0xff0000ff),
        (600, 30, 0.5, 0x00ff0080),
        (200, 500, 0.5, 0x0000ff00)
      ]);
      expect(c.compare(tolerance: 1), isEmpty);
    });

    test('blends, applies logic operations and masks', () {
      c.flatSetup();
      c.triangle([0, 0, 640, 0, 0, 528], 0.4, 0x406080ff);
      // PE_CONTROL RGBA6 so that alpha is kept
      c.bp(0x43 << 24 | 1);
      // blend: source alpha, inverse source alpha
      c.bp(0x41 << 24 | 0x18 | 1 | 4 << 8 | 5 << 5);
      c.triangle([50, 50, 300, 60, 80, 300], 0.4, 0xc0302080);
      // subtract
      c.bp(0x41 << 24 | 0x18 | 0x800);
      c.triangle([300, 50, 500, 60, 350, 300], 0.4, 0x10203040);
      // logic XOR, color only
      c.bp(0x41 << 24 | 0x08 | 2 | 6 << 12);
      c.triangle([100, 300, 500, 320, 200, 520], 0.4, 0xff00ff00);
      // constant alpha
      c.bp(0x42 << 24 | 0x100 | 0x5a);
      c.bp(0x41 << 24 | 0x18);
      c.triangle([500, 300, 630, 320, 600, 520], 0.4, 0x123456ff);
      // RGB565
      c.bp(0x43 << 24 | 2);
      c.triangle([10, 400, 90, 400, 50, 520], 0.4, 0x8f7f6fff);
      expect(c.compare(), isEmpty);
    });

    test('runs several TEV stages with konstant colors and compares', () {
      c.flatSetup();
      // three stages
      c.bp(0x00 << 24 | 1 << 4 | 2 << 10);
      // K0 = (200, 40, 90, 160)
      c.bp(0xe0 << 24 | 1 << 23 | 160 << 12 | 200);
      c.bp(0xe1 << 24 | 1 << 23 | 40 << 12 | 90);
      // C0 = (-100, 300, 20, 64)
      c.bp(0xe2 << 24 | (64 << 12) | (-100 & 0x7ff));
      c.bp(0xe3 << 24 | (300 << 12) | 20);
      // ksel 0: stage 0 konst color K0 (12), alpha 1/2 (4); stage 1 K0_A
      c.bp(0xf6 << 24 | 12 << 4 | 4 << 9 | 28 << 14 | 31 << 19);
      // stage 0: PREV = RASC * KONST + C0 (bias +128 ... no: d = C0)
      c.bp(0xc0 << 24 | 1 << 19 | 15 << 12 | 10 << 8 | 14 << 4 | 2);
      c.bp(0xc1 << 24 | 1 << 19 | 7 << 13 | 5 << 10 | 6 << 7 | 1 << 4);
      // stage 1: PREV = (PREV - lerp(C0, KONST, 1/2) - 128) * 2, unclamped
      c.bp(0xc2 << 24 |
          2 << 16 |
          1 << 18 |
          1 << 20 |
          2 << 12 |
          14 << 8 |
          13 << 4 |
          0);
      c.bp(0xc3 << 24 | 1 << 19 | 1 << 13 | 6 << 10 | 5 << 7 | 0 << 4);
      // stage 2: compare RGB24 greater: d = RASC + (PREV > C0 ? KONST : 0)
      c.bp(0xc4 << 24 |
          1 << 19 |
          3 << 16 |
          2 << 20 |
          0 << 12 |
          2 << 8 |
          14 << 4 |
          10);
      c.bp(0xc5 << 24 |
          1 << 19 |
          3 << 16 |
          3 << 20 |
          1 << 18 |
          0 << 13 |
          1 << 10 |
          5 << 7 |
          0 << 4);
      c.shaded([
        (20, 20, 0.4, 0xff8040ff),
        (620.0625, 40, 0.4, 0x2080ff40),
        (100, 500.0625, 0.4, 0x80ff20c0)
      ]);
      expect(c.compare(), isEmpty);
    });

    group('textures', () {
      void fill(int address, int bytes, int seed) {
        var x = seed;
        final list = <int>[];
        for (var i = 0; i < bytes; i++) {
          x = (x * 1103515245 + 12345) & 0x7fffffff;
          list.add(x >> 16 & 0xff);
        }
        c.ram(address, list);
      }

      test('samples an RGB565 texture', () {
        const address = 0x300000;
        const tiles = [0xf800, 0x07e0, 0x001f, 0xffff];
        for (var t = 0; t < 4; t++) {
          for (var i = 0; i < 16; i++) {
            c.ram16(address + t * 32 + i * 2, tiles[t]);
          }
        }
        c.texturedQuad(4, address, 8, 8);
        expect(c.compare(), isEmpty);
      });

      test('samples a CMPR texture with the alpha compare', () {
        const address = 0x300000;
        final blocks = [
          [0xf800, 0x001f, 0x00],
          [0xf800, 0x001f, 0x55],
          [0xf800, 0x001f, 0xaa],
          [0x001f, 0xf800, 0xff],
        ];
        for (var b = 0; b < 4; b++) {
          final o = address + b * 8;
          c.ram16(o, blocks[b][0]);
          c.ram16(o + 2, blocks[b][1]);
          c.ram(o + 4, List.filled(4, blocks[b][2]));
        }
        c.texturedQuad(14, address, 8, 8);
        expect(c.compare(), isEmpty);
        c.bp(0xf3 << 24 | 4 << 16 | 7 << 19);
        c.texturedQuad(14, address, 8, 8, x0: 100, y0: 200, x1: 116, y1: 216);
        // a random 32x32 CMPR texture, repeated
        fill(0x310000, 512, 7);
        c.texturedQuad(14, 0x310000, 32, 32,
            x0: 200, y0: 100, x1: 400, y1: 300, st: 2.34375, wrap: 1 | 2 << 2);
        expect(c.compare(), isEmpty);
      });

      test('samples the direct formats with the wrap modes', () {
        var x = 0.0;
        for (final format in [0, 1, 2, 3, 4, 5, 6]) {
          final address = 0x320000 + format * 0x1000;
          fill(address, 0x1000, format + 1);
          c.texturedQuad(format, address, 16, 16,
              x0: x, y0: 0, x1: x + 80, y1: 90, st: 1.7, wrap: 2 | 1 << 2);
          c.texturedQuad(format, address, 16, 16,
              x0: x, y0: 100, x1: x + 80, y1: 190, st: 1.3);
          x += 85;
        }
        expect(c.compare(), isEmpty);
      });

      test('filters bilinearly and between mip levels', () {
        // 256 RGB565 TLUT entries for C8
        fill(0x380000, 512, 5);
        c.bp(0x64 << 24 | 0x380000 >> 5);
        c.bp(0x65 << 24 | 0 | 16 << 10);
        const repeat = 1 | 1 << 2, mirror = 2 | 2 << 2, maxLod = 0xa0 << 8;
        var y = 0.0;
        for (final format in [1, 4, 6, 14, 9]) {
          // a 32x32 texture and its mip levels of random bytes
          final address = 0x600000 + format * 0x10000;
          fill(address, 0x3000, format + 31);
          var x = 0.0;
          // The texels a pixel are binary fractions, so that the
          // coordinates are exact on both renderers.
          for (final (mode0, mode1, st, size) in [
            (0x10, 0, 0.5, 64.0), // bilinear magnification
            (repeat | 4 << 5, maxLod, 3.0, 64.0), // bilinear minification
            (repeat | 6 << 5, maxLod, 3.0, 32.0), // between levels
            (mirror | 5 << 5, maxLod, 5.0, 32.0), // nearest level
            (repeat | 2 << 5 | 16 << 9, maxLod, 2.0, 16.0), // bias +0.5
            (repeat | 6 << 5 | 1 << 8, maxLod | 16, 1.5, 32.0), // diagonal
          ]) {
            c.texturedQuad(format, address, 32, 32,
                x0: x,
                y0: y,
                x1: x + size,
                y1: y + size,
                st: st,
                wrap: mode0,
                mode1: mode1,
                tlut: 1 << 10);
            x += size + 4;
          }
          y += 68;
        }
        expect(c.compare(), isEmpty);
        expect(c.cpu.unimplemented, isEmpty);
      });

      test('offsets and replaces the depth with Z textures', () {
        c.flatSetup();
        c.triangle([0, 0, 640, 0, 0, 528], 0.4, 0x404040ff);
        var x = 0.0;
        for (final (format, type) in [(1, 0), (3, 1), (6, 2)]) {
          final address = 0x700000 + format * 0x1000;
          fill(address, 0x1000, format + 77);
          for (final (op, bias) in [(2, 0x001234), (1, 0x000100)]) {
            c.bp(0xf4 << 24 | bias);
            c.bp(0xf5 << 24 | op << 2 | type);
            c.bp(0x40 << 24 | 1 | 7 << 1 | 0x10); // always, with update
            c.texturedQuad(format, address, 16, 16,
                x0: x, y0: 0, x1: x + 64, y1: 64, st: 1);
            x += 70;
          }
        }
        c.bp(0xf5 << 24 | 0);
        expect(c.compare(), isEmpty);
      });

      test('samples the indexed formats through a TLUT', () {
        // two TLUTs: 256 RGB5A3 entries at TMEM 0, 16 IA8 at 0x2000
        fill(0x380000, 512, 3);
        fill(0x381000, 32, 4);
        c.bp(0x64 << 24 | 0x380000 >> 5);
        c.bp(0x65 << 24 | 0 | 16 << 10);
        c.bp(0x64 << 24 | 0x381000 >> 5);
        c.bp(0x65 << 24 | (0x2000 >> 9) | 1 << 10);
        var x = 0.0;
        for (final (format, tlut) in [
          (8, (0x2000 >> 9) | 0 << 10),
          (9, 0 | 2 << 10),
          (10, 0 | 1 << 10),
          (9, 0 | 0 << 10),
        ]) {
          final address = 0x390000 + format * 0x1000;
          fill(address, 0x1000, format + 9);
          if (format == 10) {
            // keep the indices inside the 256 loaded entries
            for (var i = 0; i < 0x1000; i += 2) {
              c.ram(address + i, [0, c.cpuBus.ram[address + i + 1]]);
            }
          }
          c.texturedQuad(format, address, 16, 16,
              x0: x, y0: 200, x1: x + 128, y1: 328, st: 1, tlut: tlut);
          x += 130;
        }
        expect(c.compare(), isEmpty);
        // a new TLUT for the same texture
        fill(0x380000, 512, 99);
        c.bp(0x64 << 24 | 0x380000 >> 5);
        c.bp(0x65 << 24 | 0 | 16 << 10);
        c.texturedQuad(9, 0x399000, 16, 16,
            x0: 0, y0: 340, x1: 256, y1: 468, tlut: 2 << 10);
        expect(c.compare(), isEmpty);
      });
    });

    test('copies to every texture format', () {
      c.flatSetup();
      c.shaded([
        (0, 0, 0.4, 0xff2040ff),
        (100.0625, 0, 0.4, 0x10f0a060),
        (0, 100.0625, 0.4, 0x4060f0e0)
      ]);
      c.shaded([
        (100.0625, 0, 0.4, 0x10f0a060),
        (100.0625, 100.0625, 0.4, 0xa0a0a0a0),
        (0, 100.0625, 0.4, 0x4060f0e0)
      ]);
      // RGBA6 keeps alpha
      c.bp(0x43 << 24 | 1);
      c.shaded([
        (0, 0, 0.4, 0xff2040ff),
        (100.0625, 0, 0.4, 0x10f0a060),
        (0, 100.0625, 0.4, 0x4060f0e0)
      ]);
      var address = 0x400000;
      for (final format in [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]) {
        for (final intensity in [false, true]) {
          if (intensity && format > 3) continue;
          for (final half in [false, true]) {
            final bp52 = (format & 7) << 4 |
                (format >> 3) << 3 |
                (intensity ? 0x8000 : 0) |
                (half ? 0x200 : 0);
            // 37x29 leaves partial tiles; the stride leaves gaps
            c.copy(3, 5, 37, 29, address, 1024, bp52);
            address += 0x8000;
          }
        }
      }
      expect(c.compare(), isEmpty);
    });

    test('resamples an EFB copy as a texture', () {
      c.flatSetup();
      c.triangle([0, 0, 64, 0, 0, 64], 0.4, 0xff0000ff);
      c.triangle([64, 0, 64, 64, 0, 64], 0.4, 0x00ff80ff);
      // 64x64 RGB565 with a clear, then draw it scaled
      c.bp(0x4f << 24 | 0);
      c.bp(0x50 << 24 | 0);
      c.bp(0x51 << 24 | 0xffffff);
      c.copy(0, 0, 64, 64, 0x500000, 16 * 32, 4 << 4 | 0x800);
      c.texturedQuad(4, 0x500000, 64, 64,
          x0: 100, y0: 100, x1: 356, y1: 356, st: 1);
      expect(c.compare(), isEmpty);
      // and again as an RGBA8 half-size copy of the result
      c.copy(100, 100, 256, 256, 0x520000, 32 * 64, 6 << 4 | 0x200);
      c.texturedQuad(6, 0x520000, 128, 128,
          x0: 380, y0: 260, x1: 636, y1: 516, st: 1);
      c.copy(0, 0, 640, 480, 0xc00000, 1280, 0x4000);
      expect(c.compare(), isEmpty);
    });

    test('applies the fog functions and the range adjustment', () {
      c.flatSetup();
      // A = 1.0 (20-bit float), C = 0.0625; B_MAG 0.75, B_SHF 1
      c.bp(0xee << 24 | 127 << 11);
      c.bp(0xef << 24 | 0xc00000);
      c.bp(0xf0 << 24 | 1);
      c.bp(0xf2 << 24 | 0x2080c0);
      c.bp(0xe8 << 24 | 1 << 10 | 300);
      c.bp(0xe9 << 24 | 0x100 | 0x120 << 12);
      c.bp(0xea << 24 | 0x140 | 0x180 << 12);
      c.bp(0xeb << 24 | 0x1c0 | 0x200 << 12);
      c.bp(0xec << 24 | 0x280 | 0x300 << 12);
      c.bp(0xed << 24 | 0x380 | 0xfff << 12);
      var y = 0.0;
      for (final ortho in [0, 1]) {
        for (final fsel in [2, 4, 5, 6, 7]) {
          for (final range in [0, 1]) {
            c.bp(0xe8 << 24 | range << 10 | 300);
            c.bp(0xf1 << 24 | fsel << 21 | ortho << 20 | 123 << 11);
            c.shaded([
              (0, y, 0.0625, 0xff8040ff),
              (640, y, 0.9375, 0x2040ffff),
              (0, y + 25, 0.3125, 0x80ff80ff),
            ]);
            y += 26;
          }
        }
      }
      expect(c.compare(), isEmpty);
    });

    test('fogs linearly with the orthographic depth', () {
      c.flatSetup();
      c.bp(0xee << 24 | 127 << 11);
      c.bp(0xf2 << 24 | 0xffffff);
      c.bp(0xf1 << 24 | 2 << 21 | 1 << 20);
      c.triangle([0, 0, 64, 0, 0, 64], 0.4, 0x000000ff);
      // z = 6710886, F = z >> 16 = 102
      expect(c.cpu.raster.efb.color[10 * GcEfb.width + 10] & 0xffffff,
          0x666666);
      expect(c.compare(), isEmpty);
    });

    test('offsets the texture coordinates with indirect textures', () {
      // texture map 0 RGBA8 32x32, map 1 (the indirect texture) RGBA8 16x16
      var seed = 11;
      final list = <int>[];
      for (var i = 0; i < 0x2000; i++) {
        seed = (seed * 1103515245 + 12345) & 0x7fffffff;
        list.add(seed >> 16 & 0xff);
      }
      c.ram(0x400000, list);
      var x = 0.0;
      // IND_CMD: bias S T, matrix 0, alpha from S, then variants
      for (final cmd in [
        0 | 3 << 4 | 1 << 9 | 1 << 7,
        1 << 2 | 3 << 4 | 1 << 9 | 2 << 7,
        2 << 2 | 7 << 4 | 1 << 9 | 3 << 7 | 2 << 13 | 4 << 16,
        3 << 2 | 1 << 4 | 1 << 9 | 6 << 13,
        0 | 3 << 4 | 1 << 9 | 1 << 20,
        0 | 3 << 4,
      ]) {
        for (final channel in [0, 5, 6]) {
          c.texturedQuad(6, 0x400000, 32, 32,
              x0: x, y0: 100, x1: x + 64, y1: 164, registers: () {
            c.bp(0x00 << 24 | 2 | 1 << 16);
            c.bp(0x81 << 24 | 1);
            c.bp(0x89 << 24 | 6 << 20 | 15 << 10 | 15);
            c.bp(0x95 << 24 | 0x401000 >> 5);
            c.bp(0x27 << 24 | 1);
            c.bp(0x25 << 24 | 1 | 1 << 4);
            // scale 17: S bits 1, 0, 1; MA 0.5, MB -0.25, MC 0.125, ...
            c.bp(0x06 << 24 | 1 << 22 | 0x100 << 11 | 0x200);
            c.bp(0x07 << 24 | 0 << 22 | 0x200 << 11 | 0x700);
            c.bp(0x08 << 24 | 1 << 22 | 0x7c0 << 11 | 0x080);
            c.bp(0x10 << 24 | cmd);
            c.bp(0x28 << 24 | 1 << 6 | channel << 7);
            // alpha = the rasterized alpha (the bump alpha for 5 and 6)
            c.bp(0xc1 << 24 | 1 << 19 | 7 << 13 | 7 << 10 | 7 << 7 | 5 << 4);
          });
          x += 70;
          if (x > 560) x = 0;
        }
      }
      c.bp(0x10 << 24 | 0);
      expect(c.compare(), isEmpty);
    });

    test('saves and loads the GX state across the renderers', () {
      final ram = Uint8List(0x4000);
      for (var i = 0; i < ram.length; i++) {
        ram[i] = i * 37 >> 3 & 0xff;
      }
      void scene(_Pair p, bool second) {
        if (!second) {
          p.ram(0x300000, ram);
          p.texturedQuad(6, 0x300000, 16, 16, x0: 0, y0: 0, x1: 64, y1: 64);
          p.flatSetup();
          p.triangle([100, 100, 200, 100, 100, 200], 0.4, 0xff0000ff);
          p.bp(0xf1 << 24 | 2 << 21 | 1 << 20);
          p.bp(0xee << 24 | 127 << 11);
          // the start of a triangle: the rest comes after the load
          p.u8(0x90);
          p.u16(3);
          p.vertex(300, 300, 0.4, 0x00ff00ff);
          p.f32(400);
        } else {
          p.f32(300);
          p.f32(0.4);
          p.u32(0x00ff00ff);
          p.vertex(300, 400, 0.4, 0x00ff00ff);
          p.triangle([150, 120, 250, 160, 120, 230], 0.2, 0x3060a0ff);
          p.copy(0, 0, 64, 64, 0x500000, 1024, 1 << 14 | 1 << 11);
        }
      }

      scene(c, false);
      Uint8List save(GcGx gx) {
        final w = StateWriter('gc', 1, 0);
        gx.save(w);
        return w.take();
      }

      final cpuState = save(c.cpu), gpuState = save(c.gpu);
      // the restored units take the RAM as it is now
      final d = _Pair(
          device!,
          GcBus()..ram.setAll(0, c.cpuBus.ram),
          GcBus()..ram.setAll(0, c.gpuBus.ram));
      try {
        // the state of each renderer goes into the other one
        d.cpu.load(StateReader(gpuState, 'gc', 1, 0));
        d.gpu.load(StateReader(cpuState, 'gc', 1, 0));
        scene(c, true);
        scene(d, true);
        expect(c.compare(), isEmpty);
        expect(d.compare(), isEmpty);
        expect(d.cpu.raster.efb.color, c.cpu.raster.efb.color);
        expect(d.cpu.raster.efb.depth, c.cpu.raster.efb.depth);
        expect(d.cpuBus.ram, c.cpuBus.ram);
      } finally {
        d.dispose();
      }
    });

    test('peeks and pokes the EFB', () {
      c.flatSetup();
      c.triangle([0, 0, 64, 0, 0, 64], 0.4, 0xff3366ff);
      expect(
          c.gpu.efbRead(10 << 2 | 10 << 12), c.cpu.efbRead(10 << 2 | 10 << 12));
      expect(c.gpu.efbRead(10 << 2 | 10 << 12 | 0x400000),
          c.cpu.efbRead(10 << 2 | 10 << 12 | 0x400000));
      for (final gx in [c.cpu, c.gpu]) {
        gx.efbWrite(20 << 2 | 30 << 12, 0x80112233);
        gx.efbWrite(21 << 2 | 30 << 12 | 0x400000, 0x123);
      }
      c.triangle([0, 0, 64, 0, 0, 64], 0.4, 0x0000ffff);
      expect(c.compare(), isEmpty);
    });
  });
}
