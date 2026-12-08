import 'package:fnesemu_core/src/core/dc/fault.dart';
import 'package:test/test.dart';

import '../../support/dc_ta_scene.dart';

void main() {
  late DcTaScene t;
  setUp(() => t = DcTaScene(blocks: 0x10101));

  test(
      'punch-through selects the nearest alpha-accepted layer and bypasses blending',
      () {
    t.init();
    t.layer(4, color: 0x80ff0000, depth: 3, isp: 0, tsp: 0x00900000);
    t.layer(4, color: 0xff00ff00, depth: 1, isp: 0, tsp: 0x00900000);
    t.end();
    t.draw();
    expect(t.pixel(1, 1), 0xff00ff00);
    expect(t.bus.systemBus.normalStatus & 0x200007, 0x200007);
  });

  test('punch-through reference is inclusive and output alpha is forced opaque',
      () {
    t.init();
    t.layer(4, color: 0x80ff0000, depth: 1);
    t.layer(4, color: 0x7f00ff00, depth: 2);
    t.end();
    t.draw(reference: 128);
    expect(t.pixel(1, 1), 0xffff0000);
  });

  test('auto-sort list faults produce no false completion and reset recovers',
      () {
    t.init();
    t.layer(2);
    t.end();
    t.prepare();
    t.put(object + 36, [0xe0000000 | (object + 32)]);
    t.bus.write32(reg + 0x14, 1);
    expect(() => t.bus.tickMasterClocks(2), throwsA(isA<DcUnsupported>()));
    expect(t.bus.systemBus.normalStatus & 7, 0);
    expect(t.bus.gpu.render.clocksToEvent, greaterThan(0));
    t.put(object + 36, [0xf0000000]);
    t.bus.write32(reg + 8, 2);
    t.bus.write32(reg + 8, 0);
    t.draw();
    expect(t.pixel(1, 1), 0xffff0000);
    expect(t.bus.systemBus.normalStatus & 7, 7);
  });

}
