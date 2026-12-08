import 'package:fnesemu_core/src/core/dc/fault.dart';
import 'package:fnesemu_core/src/util/uint8list.dart';
import 'package:test/test.dart';

import '../../support/dc_ta_scene.dart';

void main() {
  late DcTaScene t;
  setUp(() => t = DcTaScene());

  void intensity([int scale = 128]) => t.bus.write32(reg + 0x74, 0x100 | scale);

  test('shadow control defaults, masks and register width', () {
    expect(t.bus.read32(reg + 0x74), 0);
    t.bus.write32(reg + 0x74, 0xffffffff);
    expect(t.bus.read32(reg + 0x74), 0x1ff);
    expect(() => t.bus.write16(reg + 0x74, 0), throwsA(isA<DcUnsupported>()));
  });

  test('TA consumes two modifier bursts and stores an XYZ-only Triangle Array',
      () {
    t.init();
    t.modifier(1, 1, sq: true);
    t.end();
    expect(t.bus.gpu.vram.getUint32LE(object + 32), 0x80000000);
    expect(t.bus.gpu.vram.getUint32LE(0x200000), 0x20000000);
    expect(t.bus.gpu.vram.getUint32LE(0x200004), 0);
    expect(t.bus.gpu.vram.getUint32LE(0x200008), 0);
    expect(t.bus.gpu.vram.getUint32LE(0x200024), bits(0));
    expect(t.bus.read32(reg + 0x138), 0x200030);
    expect(t.bus.systemBus.normalStatus & 0x100, 0x100);
    expect(t.bus.systemBus.errorStatus, 0);
  });

  test('alternate terminal modifier opcodes convert to CORE instructions', () {
    for (final instruction in [1, 2]) {
      t = DcTaScene();
      t.init();
      t.packet([0x81800040, instruction << 24]);
      t.packet([0xf0000000, 0, 0, bits(2), bits(32), 0, bits(2), 0]);
      t.packet([bits(32), bits(2), 0, 0, 0, 0, 0, 0]);
      expect(t.bus.gpu.vram.getUint32LE(0x200000), instruction << 29);
    }
  });

  for (final (near, shadowed) in [(3.0, false), (1.5, true)]) {
    test(
        'auto-sorted translucent layers test the volume at their own depth '
        '(near layer ${shadowed ? 'inside' : 'outside'})', () {
      t.init();
      // The far layer at 0.5 is inside the volume at 2 and the near layer
      // is drawn first; only the near layer carries the intensity shadow.
      t.layer(2, color: 0xff00ff00, depth: near, shadow: true);
      t.layer(2, color: 0xffff0000, depth: 0.5);
      t.end();
      t.modifier(3, 1);
      t.end();
      intensity();
      t.draw();
      expect(t.pixel(4, 4) & 0xffffff, shadowed ? 0x007f00 : 0x00ff00);
    });
  }

  test('an intensity shadow keeps the alpha of the punch-through test', () {
    t.init();
    // alpha 0x80 passes the reference 0x60; scaled by half it would not
    t.layer(4, color: 0x80ff0000, shadow: true);
    t.end();
    t.modifier(1, 1);
    t.end();
    intensity();
    t.draw(reference: 0x60);
    expect(t.pixel(4, 4) & 0xffffff, 0x7f0000);
  });
}
