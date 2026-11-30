import 'package:fnesemu_core/core_factory.dart';
import 'package:test/test.dart';

void main() {
  test('every system has its core', () {
    for (final s in CoreFactory.systems) {
      final core = CoreFactory.of(s.id);
      addTearDown(core.dispose);
      expect(core, isNotNull, reason: s.id);
      expect(core.clocksPerFrame, greaterThan(0), reason: s.id);
      expect(core.clocksPerFrame, core.clocksInScanline * core.scanlinesInFrame,
          reason: s.id);
    }
  });
}
