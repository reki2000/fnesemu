import 'package:fnesemu_core/src/core/gc/gc.dart';
import 'package:test/test.dart';

void main() {
  test('the CPU reads and writes the EFB through its window', () {
    final core = Gc(jit: false);
    const pixel = 0x08000000 | 20 << 2 | 30 << 12;
    core.bus.write32(pixel, 0x80112233);
    core.bus.write32(pixel | 0x400000, 0x123);
    expect(core.bus.read32(pixel), 0x80112233);
    expect(core.bus.read32(pixel | 0x400000), 0x123);
    expect(core.bus.read16(pixel + 2), 0x2233);
    expect(core.bus.unmapped, isEmpty);
  });
}
