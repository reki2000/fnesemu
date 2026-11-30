import 'package:fnesemu_core/src/core/dc/gpu_fog.dart';
import 'package:test/test.dart';

void main() {
  late DcGpuFog fog;
  setUp(() => fog = DcGpuFog());
  int apply(int color,
          {double depth = 1,
          int offset = 0,
          int mode = 0,
          bool hasOffset = false,
          bool clamp = false}) =>
      fog.apply(color, depth, offset, (mode << 22) | (clamp ? 0x200000 : 0),
          hasOffset: hasOffset);

  test('register masks and documented reset colors, density and clamp bounds',
      () {
    for (final address in [0xb0, 0xb4, 0xb8, 0xbc, 0xc0]) {
      expect(fog.read(address), 0);
      fog.write(address, 0xffffffff);
    }
    expect(fog.read(0xb0), 0xffffff);
    expect(fog.read(0xb4), 0xffffff);
    expect(fog.read(0xb8), 0xffff);
    expect(fog.read(0xbc), 0xffffffff);
    expect(fog.read(0xc0), 0xffffffff);
    fog.write(0x200, 0x12345678);
    fog.write(0x3fc, 0xabcdef01);
    expect(fog.read(0x200), 0x5678);
    expect(fog.read(0x3fc), 0xef01);
    fog.reset();
    expect(fog.read(0x200), 0);
    expect(fog.read(0x3fc), 0);
    expect(fog.read(0xbc), 0);
  });

  test(
      'table entries contain both endpoints rather than fetching the next word',
      () {
    fog.write(0xb8, 0x8000); // Scale 1.
    fog.write(0xb0, 0xffffff);
    fog.write(0x200, 0x00fe);
    fog.write(0x204, 0);
    expect(apply(0x80000000), 0x80000000);
    expect(apply(0x80000000, depth: 1 + 1 / 32), 0x807f7f7f);
    expect(apply(0x80000000, depth: 1 + 1 / 16), 0x80000000);
  });

  test('table addresses use three exponent bits followed by four mantissa bits',
      () {
    fog.write(0xb8, 0x8000);
    fog.write(0xb0, 0x0000ff);
    fog.write(0x200 + 17 * 4, 0xffff); // 2 * (1 + 1/16).
    expect(apply(0xffff0000, depth: 2.125), 0xff0000ff);
    expect(apply(0xffff0000, depth: 2), 0xffff0000);
  });







  test('the depth scale follows every change of the density register', () {
    fog.write(0xb0, 0xffffff);
    fog.write(0x200 + 16 * 4, 0xff00); // Depth 2 to 2 + 1/8: full fog.
    // Scale 1 maps depth 2 to table entry 16; scale 2 maps it to entry 32.
    fog.write(0xb8, 0x8000);
    final one = apply(0x80000000, depth: 2);
    fog.write(0xb8, 0x8001);
    final two = apply(0x80000000, depth: 2);
    expect(one, isNot(two));
    fog.write(0xb8, 0x8000);
    expect(apply(0x80000000, depth: 2), one);
    fog.write(0xb8, 0x80ff); // Exponent -1.
    final half = apply(0x80000000, depth: 2);
    fog.write(0xb8, 0x8000);
    fog.write(0xb8, 0x80ff);
    expect(apply(0x80000000, depth: 2), half);
    fog.reset();
    fog.write(0xb0, 0xffffff);
    fog.write(0x200 + 16 * 4, 0xff00);
    fog.write(0xb8, 0x8000);
    expect(apply(0x80000000, depth: 2), one);
  });
}
