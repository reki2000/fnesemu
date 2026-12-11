import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/io/dsp_mixer.dart';
import 'package:test/test.dart';

void main() {
  late GcBus bus;
  late Uint8List aram;
  late GcDspListMixer mixer;

  void put16(int a, int v) {
    bus.ram[a] = v >> 8 & 0xff;
    bus.ram[a + 1] = v & 0xff;
  }

  int get16(int a) => (bus.ram[a] << 8 | bus.ram[a + 1]).toSigned(16);

  void list(int a, List<int> words) {
    for (var i = 0; i < words.length; i++) {
      put16(a + i * 2, words[i]);
    }
  }

  setUp(() {
    bus = GcBus();
    aram = Uint8List(0x1000000);
    mixer = GcDspListMixer(bus, aram);
  });

  // A PCM16 voice of constant samples, routed to the main channels 0 and 1
  // at half and full volume, without resampling.
  void voice(int pb, {required int sample, required bool loop}) {
    for (var i = 0; i < 0x10; i++) {
      aram[0x2000 + i * 2] = sample >> 8 & 0xff;
      aram[0x2000 + i * 2 + 1] = sample & 0xff;
    }
    final w = List.filled(0x62, 0);
    w[2] = pb >> 16;
    w[3] = pb & 0xffff;
    w[4] = 2; // no resampling
    w[6] = 3; // main channels 0 and 1
    w[7] = 1; // playing
    w[0x09] = 0x4000;
    w[0x0b] = 0x7fff;
    w[0x32] = 0x7fff;
    w[0x37] = loop ? 1 : 0;
    w[0x38] = 0x0a; // PCM16
    w[0x3a] = 0x1000; // loop at word 0x1000 (byte 0x2000)
    w[0x3c] = 0x100f; // end
    w[0x3e] = 0x1000; // current
    list(pb, w);
  }

  test('mixes a PCM voice into the output frames, right sample first', () {
    voice(0x10000, sample: 0x4000, loop: true);
    list(0x20000, [
      0x00, 0x0003, 0x0000, // init from a zero table
      0x02, 0x0001, 0x0000, 0x03, //
      0x0e, 0x0004, 0x0000, 0x0005, 0x0000, 0x0f,
    ]);
    mixer.run(0x20000, 0x40);
    // channel 0 (left) at half volume, channel 1 (right) at full volume
    for (var i = 0; i < 160; i += 37) {
      expect(get16(0x50000 + i * 4), 0x3ffe, reason: 'right $i');
      expect(get16(0x50000 + i * 4 + 2), 0x1fff, reason: 'left $i');
    }
    // the looping voice keeps playing and its address stays in the loop
    expect(get16(0x10000 + 0x07 * 2), 1);
    final cur = get16(0x10000 + 0x3e * 2) & 0xffff;
    expect(cur, inInclusiveRange(0x1000, 0x100f));
  });

  test('a voice without a loop stops at its end address', () {
    voice(0x10000, sample: 0x4000, loop: false);
    list(0x20000, [
      0x02, 0x0001, 0x0000, 0x03, //
      0x0e, 0x0004, 0x0000, 0x0005, 0x0000, 0x0f,
    ]);
    mixer.run(0x20000, 0x20);
    expect(get16(0x10000 + 0x07 * 2), 0);
    expect(get16(0x50000 + 15 * 4), 0x3ffe);
    expect(get16(0x50000 + 16 * 4), 0);
  });

  test('decodes an ADPCM frame with the header scale', () {
    final w = List.filled(0x62, 0);
    w[2] = 1;
    w[4] = 2;
    w[6] = 2; // main channel 1 only
    w[7] = 1;
    w[0x0b] = 0x7fff;
    w[0x32] = 0x7fff;
    w[0x37] = 1;
    w[0x3a] = 0x2; // nibble address of the first sample after the header
    w[0x3c] = 0xf;
    w[0x3e] = 0x0;
    list(0x10000, w);
    aram[0] = 0x02; // coefficient pair 0 (zero), scale 1 << 2
    for (var i = 1; i < 8; i++) {
      aram[i] = 0x1f; // nibbles of 1 and -1
    }
    list(0x20000, [0x02, 0x0001, 0x0000, 0x03, 0x0e, 0, 0x4000, 5, 0, 0x0f]);
    mixer.run(0x20000, 0x20);
    // 1 << 2 and -1 << 2 through two volumes just under 1.0
    expect(get16(0x50000), 2);
    expect(get16(0x50004), -4);
  });
}
