import 'package:fnesemu_core/src/core/dc/bus.dart';
import 'package:fnesemu_core/src/core/dc/gpu_texture.dart';
import 'package:test/test.dart';

void main() {
  const reg = 0xa05f8000, copy = 0x20800000;
  late DcBus bus;
  setUp(() {
    bus = DcBus();
    bus.write32(reg + 8, 0);
  });

  void word(int offset, int color) => bus.write16(0xa4060000 + offset, color);

  const rgbOffsets = [6, 8, 0x10, 0x30];
  void rgbPyramid() {
    for (final (exponent, color) in [0xffff, 0x001f, 0x07e0, 0xf800].indexed) {
      for (var i = 0; i < 1 << (2 * exponent); i++) {
        word(rgbOffsets[exponent] + 2 * i, color);
      }
    }
  }

  DcGpuTexture view(int pass, {int tcw = 0x8800c000, int adjust = 4}) =>
      DcGpuTexture(bus.gpu.vram,
          tcw: tcw,
          tsp: copy | (adjust << 8) | (pass << 13),
          palette: bus.gpu.palette);
  int weighted(int pass, double footprint, {int tcw = 0x8800c000}) {
    final texture = view(pass, tcw: tcw);
    return texture.applyPassWeight(
        texture.sample(0, 0, footprint: footprint), footprint);
  }

  int sum(int a, int b) {
    var color = 0;
    for (var shift = 0; shift < 32; shift += 8) {
      color |=
          (((a >> shift) & 255) + ((b >> shift) & 255)).clamp(0, 255) << shift;
    }
    return color & 0xffffffff;
  }

  test(
      'passes sample adjacent levels and apply complementary binary-interval weights',
      () {
    rgbPyramid();
    expect(view(2).selectLevel(1.5), 0);
    expect(view(3).selectLevel(1.5), 1);
    expect(view(2).passWeight(1.5), 0.5);
    expect(view(3).passWeight(1.5), 0.5);
    expect(weighted(2, 1.5), 0x80800000);
    expect(weighted(3, 1.5), 0x80008000);
    expect(sum(weighted(2, 1.5), weighted(3, 1.5)), 0xff808000);
    expect(sum(weighted(2, 2.5), weighted(3, 2.5)), 0xff00bf40);
  });

  test('both passes use bilinear samples at their own resolution', () {
    rgbPyramid();
    for (final (i, color) in [0xf800, 0x07e0, 0x001f, 0xffff].indexed) {
      word(0x10 + i * 2, color);
    }
    expect(view(3).sample(1 / 8, 1 / 8, footprint: 1.5), 0xff808080);
    expect(view(3).applyPassWeight(0xff808080, 1.5), 0x80404040);
    expect(view(2).sample(1 / 8, 1 / 8, footprint: 1.5), 0xffff0000);
  });

  test('the pass multiplier scales alpha as well as RGB', () {
    expect(view(2).applyPassWeight(0x80402010, 1.5), 0x40201008);
    expect(view(3).applyPassWeight(0x80402010, 1.5), 0x40201008);
    expect(view(2).applyPassWeight(0x80402010, 1), 0x80402010);
    expect(view(3).applyPassWeight(0x80402010, 1), 0);
  });












}
