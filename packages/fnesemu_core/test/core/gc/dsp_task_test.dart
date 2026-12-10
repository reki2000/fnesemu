import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/io/ai.dart';
import 'package:fnesemu_core/src/core/gc/io/dsp.dart';
import 'package:fnesemu_core/src/core/gc/io/dsp_task.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:test/test.dart';

void main() {
  test('a task program announces its start with a mail and DSPINT', () {
    final bus = GcBus();
    final pi = GcPi((_) {});
    final dsp = GcDsp(bus, pi);
    dsp.programs[0] = GcDspTaskProgram.new;
    dsp.write(0x0a, 2, 1 << 8); // DSPINT mask
    // the boot ROM's reset mail
    dsp.tick(1);
    dsp.read(0x04, 2);
    dsp.read(0x06, 2);
    // start a task over zero length code, whose CRC32 is 0
    for (final m in [
      0x80F3A001, 0x1000, 0x80F3C002, 0, 0x80F3A002, 0, //
      0x80F3B002, 0, 0x80F3D001, 0x10,
    ]) {
      dsp.write(0x00, 2, m >> 16);
      dsp.write(0x02, 2, m & 0xffff);
    }
    dsp.tick(1);
    expect(dsp.program, isA<GcDspTaskProgram>());
    expect(dsp.read(0x04, 2) & 0x8000, 0);
    dsp.tick(GcDspTaskProgram.startClocks);
    expect(dsp.read(0x04, 2), 0xdcd1 | 0x8000);
    expect(dsp.read(0x06, 2), 0x0000);
    expect(pi.cause & 1 << GcIrq.dsp, isNot(0));
  });

  test('AISCNT steps at the clock between ticks', () {
    final bus = GcBus();
    final pi = GcPi((_) {});
    var clock = 0;
    final ai = GcAi(pi, GcDsp(bus, pi), () => clock);
    ai.write(0, 4, 1 << 1 | 1); // AFR 48 kHz, PSTAT
    clock += GcAi.cpuClock ~/ 48000 * 3 + 1;
    // no tick: the read brings the counter up to the clock
    expect(ai.read(0x08, 4), 3);
    ai.tick(0);
    expect(ai.read(0x08, 4), 3);
  });
}
