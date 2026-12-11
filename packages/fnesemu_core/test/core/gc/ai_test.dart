import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/io/ai.dart';
import 'package:fnesemu_core/src/core/gc/io/dsp.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:fnesemu_core/src/types.dart';
import 'package:test/test.dart';

void main() {
  late GcBus bus;
  late GcPi pi;
  late GcDsp dsp;
  late GcAi ai;
  final out = <AudioBuffer>[];

  bool line() => pi.cause & 1 << GcIrq.ai != 0;

  setUp(() {
    bus = GcBus();
    pi = GcPi((_) {});
    dsp = GcDsp(bus, pi);
    ai = GcAi(pi, dsp)..onAudio = out.add;
    out.clear();
  });

  test('emits silence in 1/60 s blocks while the DMA is off', () {
    ai.tick(GcAi.cpuClock ~/ 60);
    expect(out, hasLength(1));
    expect(out[0].sampleRate, 48000);
    expect(out[0].channels, 2);
    expect(out[0].buffer, hasLength(1600));
    expect(out[0].buffer.every((s) => s == 0), isTrue);
    ai.write(0, 4, 1 << 6); // 32 kHz DMA
    ai.tick(GcAi.cpuClock ~/ 60);
    expect(out.last.sampleRate, 32000);
    expect(out.last.buffer, hasLength(1066));
  });

  test('plays the DMA buffer and raises AIDINT when it ends', () {
    for (var i = 0; i < 8; i++) {
      bus.write32(0x1000 + i * 4, 0x40000000 | 0xc000);
    }
    dsp.write(0x0a, 2, 1 << 4);
    dsp.write(0x30, 4, 0x1000);
    dsp.write(0x36, 2, 0x8000 | 1);
    ai.tick(GcAi.cpuClock ~/ 48000 * 7);
    expect(pi.cause & 1 << GcIrq.dsp, 0);
    ai.tick(GcAi.cpuClock ~/ 48000);
    expect(pi.cause & 1 << GcIrq.dsp, isNot(0));
    ai.tick(GcAi.cpuClock ~/ 60);
    // the first halfword is the right sample
    final b = out.first.buffer;
    expect(b[0], -0.5);
    expect(b[1], 0.5);
    expect(b[17], 0.5); // the buffer loops after the reload
  });

  test('sample counter raises AIINT at AIIT', () {
    ai.write(0x0c, 4, 100);
    ai.write(0, 4, 1 << 2 | 1 << 1 | 1); // mask on, AFR 48 kHz, PSTAT
    ai.tick(GcAi.cpuClock ~/ 48000 * 99);
    expect(ai.read(0x08, 4), 99);
    expect(line(), isFalse);
    ai.tick(GcAi.cpuClock ~/ 48000);
    expect(ai.read(0x08, 4), 100);
    expect(line(), isTrue);
    expect(ai.read(0, 4) & 1 << 3, 1 << 3);
    ai.write(0, 4, 1 << 2 | 1 << 3 | 1 << 1 | 1);
    expect(line(), isFalse);
    // SCRESET clears the counter; AIINTVLD holds AIINT
    ai.write(0, 4, 1 << 5 | 1 << 4 | 1 << 2 | 1 << 1 | 1);
    expect(ai.read(0x08, 4), 0);
    ai.tick(GcAi.cpuClock ~/ 48000 * 100);
    expect(line(), isFalse);
    // the counter stops without PSTAT
    ai.write(0, 4, 0);
    ai.tick(GcAi.cpuClock ~/ 1000);
    expect(ai.read(0x08, 4), 100);
  });
}
