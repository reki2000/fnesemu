import 'dart:typed_data';

import 'package:fnesemu_core/src/core/dc/bus.dart';
import 'package:fnesemu_core/src/core/dc/gpu_texture.dart';
import 'package:test/test.dart';

void main() {
  const reg = 0xa05f8000;
  const copy = 0x20800000;
  late DcBus bus;
  setUp(() {
    bus = DcBus();
    bus.write32(reg + 8, 0);
  });
  void texel(int index, int value) =>
      bus.write16(0xa4060000 + index * 2, value);
  DcGpuTexture texture(
          {int tcw = 0x0800c000, int tsp = copy, int control = 0}) =>
      DcGpuTexture(bus.gpu.vram, tcw: tcw, tsp: tsp, control: control);

  test('twiddled texels follow V0 U0 V1 U1 ordering in the hardware table', () {
    texel(0, 0xf800);
    texel(1, 0x07e0);
    texel(2, 0x001f);
    texel(3, 0xffff);
    final view = texture();
    expect(view.sample(0, 0), 0xffff0000);
    expect(view.sample(0, 1 / 8), 0xff00ff00);
    expect(view.sample(1 / 8, 0), 0xff0000ff);
    expect(view.sample(1 / 8, 1 / 8), 0xffffffff);
  });

  test(
      'rectangular twiddled textures put the unmatched coordinate bits at the top',
      () {
    texel(64, 0xf800);
    texel(65, 0x07e0);
    expect(texture(tsp: copy | 8).sample(0.5, 0), 0xffff0000); // 16 by 8, U=8.
    expect(texture(tsp: copy | 1).sample(0, 0.5), 0xffff0000); // 8 by 16, V=8.
    expect(texture(tsp: copy | 8).sample(0.5, 1 / 8), 0xff00ff00);
  });





  test('MIP bilinear fast samples match the general sampler', () {
    for (var i = 0; i < 128; i++) {
      texel(i, (i * 0x9e37) & 0xffff);
    }
    // MIP-mapped, bilinear, D-adjust 1.0.
    final tex = texture(tcw: 0x8800c000, tsp: copy | 0x2000 | 0x400);
    var size = 0;
    final offsets = Uint32List(tex.maxLevel + 1);
    for (var level = 0; level <= tex.maxLevel; level++) {
      offsets[level] = size;
      size += (tex.width >> level) * (tex.height >> level);
    }
    tex.cache = DcTextureCache(size, offsets);
    expect(tex.mipBilinear, isTrue);
    // Level 0 decoded up front must not stand in for smaller levels.
    tex.decodeAll();
    for (final footprint in [0.5, 1.5, 3.0]) {
      for (final (u, v) in [(0.3, 0.6), (0.07, 0.81), (0.5, 0.5)]) {
        // The second call reads the texels the first one decoded.
        final expected = tex.sample(u, v, footprint: footprint);
        expect(tex.sampleMip(u, v, footprint), expected);
        expect(tex.sampleMip(u, v, footprint), expected);
      }
    }
  });



  test('fixed-point bilinear samples match floating-point positions', () {
    for (var i = 0; i < 64; i++) {
      texel(i, (i ^ i >> 1) & 1 == 0 ? 0 : 0xffff); // A checkerboard.
    }
    final tex = texture(tsp: copy | 0x2000);
    final size = tex.width * tex.height;
    tex.cache = DcTextureCache(size, Uint32List(1));
    expect(tex.sampleBilinearFixed(0x8000, 0x8000), -1);
    tex.decodeAll();
    for (final (su, sv) in [
      (0x18000, 0x24000),
      (0x6ff80, 0x10080),
      (0, 0),
      (0x28000, 0x30000),
      (0x30000, 0x28000)
    ]) {
      expect(tex.sampleBilinearFixed(su, sv),
          tex.sampleBilinear(su / (tex.width << 16), sv / (tex.height << 16)));
    }
    expect(tex.sampleBilinearFixed((tex.width - 1) << 16, 0), -1);
    expect(tex.sampleBilinearFixed(-1, 0), -1);
    expect(tex.fixedSpanReady(0, 0, (tex.width - 2) << 16, 0x10000), isTrue);
    expect(tex.fixedSpanReady(0, 0, (tex.width - 1) << 16, 0), isFalse);
  });










}
