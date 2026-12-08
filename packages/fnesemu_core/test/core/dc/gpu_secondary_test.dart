import 'package:test/test.dart';

import '../../support/dc_ta_scene.dart';

void main() {
  const secondaryDestination = 0x01000000, secondarySource = 0x02000000;
  late DcTaScene t;
  setUp(() => t = DcTaScene(region: 0x20000, blocks: 0x10101));

  test('secondary-only rendering leaves the primary framebuffer intact', () {
    t.init();
    t.layer(0, tsp: copy | secondaryDestination);
    t.end();
    t.draw();
    expect(t.pixel(1, 1), 0xff000000);
    expect(t.bus.systemBus.normalStatus & 7, 7);
  });

  test('flush copies stored RGBA and ignores its own base alpha and Use Alpha',
      () {
    t.init();
    t.layer(0, color: 0x80ff0000, tsp: copy | secondaryDestination | 0x100000);
    t.layer(0, color: 0x0000ff00, tsp: copy | secondarySource);
    t.end();
    t.draw();
    expect(t.pixel(1, 1), 0x80ff0000);
    expect(t.pixel(31, 31), 0xff000000);
  });

  test('multiple secondary draws accumulate all ARGB channels before a flush',
      () {
    t.init();
    t.layer(0, color: 0x40800000, tsp: copy | secondaryDestination | 0x100000);
    t.layer(0,
        color: 0x20004000,
        tsp: copy | 0x04000000 | secondaryDestination | 0x100000);
    t.layer(0, tsp: copy | secondarySource);
    t.end();
    t.draw();
    expect(t.pixel(1, 1), 0x60804000);
  });

  test('both selectors blend stored source and destination in place', () {
    t.init();
    t.layer(0, color: 0x80402010, tsp: copy | secondaryDestination | 0x100000);
    t.layer(0, tsp: 0x80800000 | secondarySource | secondaryDestination);
    t.layer(0, tsp: copy | secondarySource);
    t.end();
    t.draw();
    expect(t.pixel(1, 1), 0x40201008);
  });

}
