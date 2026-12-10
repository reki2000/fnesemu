import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/io/dsp.dart';
import 'package:fnesemu_core/src/core/gc/io/dsp_voices.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:test/test.dart';

void main() {
  test('a pass decodes an ADPCM voice into both outputs', () {
    final bus = GcBus();
    final dsp = GcDsp(bus, GcPi((_) {}));
    void put16(int a, int v) {
      bus.ram[a] = v >> 8 & 0xff;
      bus.ram[a + 1] = v & 0xff;
    }

    int get16(int a) => (bus.ram[a] << 8 | bus.ram[a + 1]).toSigned(16);

    // voice 1 of the blocks at 0x10000; the coefficients at 0x20000 stay 0
    const block = 0x10000 + 0x180;
    put16(block, 1); // plays
    put16(block + 0x02 * 2, 0x1000); // pitch 1.0
    put16(block + 0x08 * 2, 0x0d00); // send to the first output
    put16(block + 0x09 * 2, 0x7fff);
    put16(block + 0x0a * 2, 0x7fff);
    put16(block + 0x0c * 2, 0x0d60); // and to the second at half volume
    put16(block + 0x0d * 2, 0x4000);
    put16(block + 0x0e * 2, 0x4000);
    put16(block + 0x80 * 2, 9); // 4-bit ADPCM
    put16(block + 0x8b * 2, 0x100); // end
    put16(block + 0x8d * 2, 0x400); // ARAM address
    for (var f = 0; f < 16; f++) {
      dsp.aram[0x400 + f * 9] = 0xc0; // scale 12, coefficient pair 0
      for (var i = 1; i < 9; i++) {
        dsp.aram[0x400 + f * 9 + i] = 0x1f; // 1, -1
      }
    }
    final engine = GcDspVoiceEngine()
      ..command(dsp, [0x81000002, 0x10000, 0, 0x20000, 0])
      ..command(dsp, [0x82011000, 0x30000, 0x40000]);
    // voice 1 is bit 14 of the first mail
    engine.sync(dsp, 0x40000000, 0, 1);
    // the first three samples come from the zero history
    expect(get16(0x30000), 0);
    expect(get16(0x30006), 2047);
    expect(get16(0x30008), -2048);
    expect(get16(0x40006), 1024);
    // the position advanced by 80 samples and is written back
    expect(get16(block + 0x35 * 2), 80);
    // the next pass writes after the first
    engine.sync(dsp, 0x40000000, 0, 2);
    expect(get16(0x300a0), anyOf(2047, -2048));
  });
}
