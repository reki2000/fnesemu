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

  void texel(int index, int sr) => bus.write16(0xa4060000 + index * 2, sr);
  DcGpuTexture texture({int tcw = 0x2000c000, int tsp = copy}) =>
      DcGpuTexture(bus.gpu.vram, tcw: tcw, tsp: tsp);
  int sample(double u, double v,
          {int parameters = 0x0000ff00,
          int tcw = 0x2000c000,
          int tsp = copy,
          double footprint = 1}) =>
      texture(tcw: tcw, tsp: tsp)
          .sample(u, v, footprint: footprint, bumpParameters: parameters);

  test('aligned horizontal and vertical normals produce full brightness', () {
    expect(DcGpuTexture.bumpColor(0, 0x0000ff00), 0xffffffff);
    expect(DcGpuTexture.bumpColor(0xff00, 0x00ff0000), 0xffffffff);
    expect(DcGpuTexture.bumpColor(0, 0xff000000), 0xffffffff);
    expect(DcGpuTexture.bumpColor(0, 0x40000000), 0x40ffffff);
  });

  test('the hemisphere dot product handles oblique normals and light rotation',
      () {
    expect(DcGpuTexture.bumpColor(0x8000, 0x00808000), 0xb5ffffff);
    expect(DcGpuTexture.bumpColor(0x8040, 0x00808000), 0x5bffffff);
    expect(DcGpuTexture.bumpColor(0x0040, 0x0000ff40), 0xffffffff);
    expect(DcGpuTexture.bumpColor(0x0080, 0x0000ff00), 0x00ffffff);
  });








  test('rectangular twiddled bump maps use unmatched coordinate bits', () {
    texel(64, 0xff00);
    expect(sample(0.5, 0, tsp: copy | 8, parameters: 0x00ff0000), 0xffffffff);
  });
















}
