@TestOn('vm')
library;

import 'package:fnesemu_core/src/core/gc/gc.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:test/test.dart';

import '../../../tool/cdrom_drive.dart';
import '../../../tool/local_disc.dart';

void main() {
  const dir = 'test/core/gc/programs';

  test('VI, decrementer, and DI interrupts and sector-spanning DMA succeed',
      () async {
    final drive = SimpleCdromDrive();
    await drive.insert(localDisc('$dir/irqtest.iso'));
    final core = Gc();
    addTearDown(core.dispose);
    await core.setCdromDrive(drive);

    // Run 20 fields (~10 frames) so VI DI0, decrementer, and DI DMA all fire.
    for (var f = 0; f < 20; f++) {
      core.runFrame(core.scanlinesInFrame);
      await Future<void>.delayed(Duration.zero);
    }

    expect(core.cpu.stopReason, isNull);
    final magic = core.bus.read32(0x1000);
    final viCount = core.bus.read32(0x1004);
    final decCount = core.bus.read32(0x1008);
    final diMatch = core.bus.read32(0x100c);
    final piCauseSeen = core.bus.read32(0x1010);
    final diChecksum = core.bus.read32(0x1014);

    expect(magic, 0x49525131, reason: 'irqtest did not finish');
    expect(viCount, greaterThanOrEqualTo(4));
    expect(decCount, greaterThanOrEqualTo(4));
    expect(diMatch, 1, reason: 'DI DMA bytes did not match RAM code');
    expect(
      piCauseSeen & ((1 << GcIrq.vi) | (1 << GcIrq.di)),
      (1 << GcIrq.vi) | (1 << GcIrq.di),
    );
    expect(diChecksum, isNonZero);

    // Check green XFB output (pass color YUV(145, 54, 34) -> green dominant).
    final image = core.imageBuffer();
    expect((image.width, image.height), (640, 480));
    final pixel = image.buffer[240 * 640 + 320];
    final r = pixel & 0xff;
    final g = (pixel >> 8) & 0xff;
    final b = (pixel >> 16) & 0xff;
    expect(g, greaterThan(200),
        reason: 'expected green pass screen, got ($r,$g,$b)');
    expect(r, lessThan(60));
    expect(b, lessThan(60));
  });
}
