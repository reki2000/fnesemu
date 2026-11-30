import 'dart:typed_data';

import 'package:fnesemu_core/src/components/ym2413/opll.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

void write(Opll opll, int register, int value) {
  opll.writeAddress(register);
  opll.writeData(value);
}

Float32List render(Opll opll, int samples) {
  final out = Float32List(samples);
  opll.renderTo(out, 0, samples);
  return out;
}

double peak(Float32List samples) =>
    samples.fold(0.0, (m, v) => v.abs() > m ? v.abs() : m);

void main() {
  test('a keyed melody channel sounds and mute silences it', () {
    final opll = Opll(OpllVariant.vrc7, clocksPerSample: 4);
    write(opll, 0x30, 0x30); // flute, full volume
    write(opll, 0x10, 0xac);
    write(opll, 0x20, 0x18); // key on, block 4
    expect(peak(render(opll, 20000)), greaterThan(0.05));
    opll.muted = true;
    expect(peak(render(opll, 2000)), 0);
  });

  test('the VRC7 makes a chip sample every 18 output samples', () {
    final opll = Opll(OpllVariant.vrc7, clocksPerSample: 4);
    write(opll, 0x30, 0x30);
    write(opll, 0x10, 0xac);
    write(opll, 0x20, 0x18);
    final out = render(opll, 18 * 100);
    for (var i = 0; i < out.length; i += 18) {
      for (var k = 1; k < 18; k++) {
        expect(out[i + k], out[i]);
      }
    }
  });

  test('the YM2413 plays the five rhythm sounds', () {
    final opll = Opll(OpllVariant.ym2413, clocksPerSample: 80);
    for (var c = 6; c < 9; c++) {
      write(opll, 0x10 + c, 0x50);
      write(opll, 0x20 + c, 0x05);
    }
    write(opll, 0x36, 0x00);
    write(opll, 0x37, 0x00);
    write(opll, 0x38, 0x00);
    for (final bit in [0x10, 0x08, 0x04, 0x02, 0x01]) {
      write(opll, 0x0e, 0x20);
      render(opll, 4000);
      write(opll, 0x0e, 0x20 | bit);
      expect(peak(render(opll, 2000)), greaterThan(0.01), reason: 'bit $bit');
    }
  });

  test('nine loud channels stay within the output range', () {
    final opll = Opll(OpllVariant.ym2413, clocksPerSample: 80);
    for (var c = 0; c < 9; c++) {
      write(opll, 0x30 + c, 0x80); // organ, full volume
      write(opll, 0x10 + c, 0x80 + c * 9);
      write(opll, 0x20 + c, 0x1a);
    }
    final p = peak(render(opll, 40000));
    expect(p, greaterThan(0.1));
    expect(p, lessThanOrEqualTo(1.0));
  });

  for (final variant in OpllVariant.values) {
    test('a restored ${variant.name} state continues the same output', () {
      final clocks = variant == OpllVariant.vrc7 ? 4 : 80;
      final a = Opll(variant, clocksPerSample: clocks);
      for (var r = 0; r < 8; r++) {
        write(a, r, const [0x21, 0x61, 0x12, 0x05, 0xf3, 0xa2, 0x24, 0x35][r]);
      }
      for (var c = 0; c < 6; c++) {
        write(a, 0x30 + c, c * 3 << 4 | c);
        write(a, 0x10 + c, 0x40 + c * 30);
        write(a, 0x20 + c, 0x14 | c << 1 & 0x0e);
      }
      if (variant == OpllVariant.ym2413) write(a, 0x0e, 0x3f);
      render(a, 5000);

      final w = StateWriter('opll-test', 1, 0);
      a.saveState(w);
      final b = Opll(variant, clocksPerSample: clocks);
      final s = StateReader(w.take(), 'opll-test', 1, 0);
      b.loadState(s);
      s.end();
      expect(render(b, 5000), render(a, 5000));
    });
  }
}
