import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/io/ai.dart';
import 'package:fnesemu_core/src/core/gc/io/dsp.dart';
import 'package:fnesemu_core/src/core/gc/io/dsp_task.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:test/test.dart';

void main() {
  test('a task program follows the task protocol and switches tasks', () {
    final bus = GcBus();
    final pi = GcPi((_) {});
    final dsp = GcDsp(bus, pi);
    GcDspTaskProgram mixer() => GcDspTaskProgram(
        resumeVector: 0x30, request: 0xbabe, reply: GcDspTaskProgram.yieldMail);
    // zero length code has the CRC32 0
    dsp.programs[0] = mixer;
    dsp.write(0x0a, 2, 1 << 8); // DSPINT mask
    void send(List<int> mails) {
      for (final m in mails) {
        dsp.write(0x00, 2, m >> 16);
        dsp.write(0x02, 2, m & 0xffff);
      }
      dsp.tick(1);
    }

    int take() {
      final m = dsp.read(0x04, 2) << 16 | dsp.read(0x06, 2);
      dsp.write(0x0a, 2, 1 << 8 | 1 << 7); // acknowledge DSPINT
      return m;
    }

    // the boot ROM's reset mail
    dsp.tick(1);
    take();
    send([
      0x80F3A001, 0x1000, 0x80F3C002, 0, 0x80F3A002, 0, //
      0x80F3B002, 0, 0x80F3D001, 0x10,
    ]);
    expect(dsp.program, isA<GcDspTaskProgram>());
    expect(dsp.read(0x04, 2) & 0x8000, 0);
    dsp.tick(GcDspTaskProgram.startClocks);
    expect(pi.cause & 1 << GcIrq.dsp, isNot(0));
    expect(take(), GcDspTaskProgram.initMail);

    // a request and its reply
    send([0xbabe0040, 0x00100000]);
    dsp.tick(GcDspTaskProgram.requestClocks);
    expect(take(), GcDspTaskProgram.yieldMail);
    send([GcDspTaskProgram.continueAnswer]);
    expect(dsp.program, isA<GcDspTaskProgram>());

    // a switch back into the same task at its resume vector
    send([GcDspTaskProgram.switchAnswer]);
    expect(dsp.program, isA<GcDspTaskLoader>());
    send([0x00200000, 0x2000, 0, 0x1000, 0, 0, 0x30, 0x00200000, 0x2000, 0]);
    expect(dsp.program, isA<GcDspTaskProgram>());
    dsp.tick(GcDspTaskProgram.startClocks);
    expect(take(), GcDspTaskProgram.resumeMail);
  });

  test('a command task runs passes and stops at its switch point', () {
    final bus = GcBus();
    final pi = GcPi((_) {});
    final dsp = GcDsp(bus, pi);
    dsp.programs[0] = () => GcDspCommandTaskProgram(
        replyHigh: 0xf355,
        passCommand: 0x82,
        resumeVector: 0x10,
        startMails: const [0xf3551111]);
    dsp.write(0x0a, 2, 1 << 8); // DSPINT mask
    void send(List<int> mails) {
      for (final m in mails) {
        dsp.write(0x00, 2, m >> 16);
        dsp.write(0x02, 2, m & 0xffff);
      }
      dsp.tick(1);
    }

    int take() {
      final m = dsp.read(0x04, 2) << 16 | dsp.read(0x06, 2);
      dsp.write(0x0a, 2, 1 << 8 | 1 << 7); // acknowledge DSPINT
      return m;
    }

    dsp.tick(1);
    take();
    send([
      0x80F3A001, 0x1000, 0x80F3C002, 0, 0x80F3A002, 0, //
      0x80F3B002, 0, 0x80F3D001, 0,
    ]);
    dsp.tick(GcDspTaskProgram.startClocks);
    expect(take(), GcDspTaskProgram.initMail);
    expect(take(), 0xf3551111);

    // a plain command is acknowledged with its first word
    send([2, 0x81000040, 0x805f1c00]);
    dsp.tick(GcDspTaskProgram.requestClocks);
    expect(take(), GcDspCommandTaskProgram.requestMail);
    expect(take(), 0xf3558100);

    // two passes, each started by a sync of three mails
    send([3, 0x82020000, 0x805f0000, 0x805f0400]);
    dsp.tick(GcDspTaskProgram.requestClocks);
    expect(dsp.read(0x04, 2) & 0x8000, 0);
    for (var n = 1; n <= 2; n++) {
      send([0, 0x80000000, 0]);
      dsp.tick(GcDspTaskProgram.requestClocks);
      expect(take(), GcDspCommandTaskProgram.requestMail);
      expect(take(), 0xf355ff00 | n);
    }
    dsp.tick(GcDspTaskProgram.requestClocks);
    expect(take(), GcDspCommandTaskProgram.switchPointMail);
    send([GcDspTaskProgram.continueAnswer]);
    expect(dsp.program, isA<GcDspCommandTaskProgram>());

    // the next switch point is answered with a switch
    send([3, 0x82010000, 0x805f0000, 0x805f0400, 0, 0x80000000, 0]);
    dsp.tick(GcDspTaskProgram.requestClocks);
    take();
    take();
    dsp.tick(GcDspTaskProgram.requestClocks);
    expect(take(), GcDspCommandTaskProgram.switchPointMail);
    send([GcDspTaskProgram.switchAnswer]);
    expect(dsp.program, isA<GcDspTaskLoader>());

    // the resume vector sends the resume mail alone
    send([0, 0, 0, 0x1000, 0, 0, 0x10, 0, 0, 0]);
    dsp.tick(GcDspTaskProgram.startClocks);
    expect(take(), GcDspTaskProgram.resumeMail);
    expect(dsp.read(0x04, 2) & 0x8000, 0);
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
