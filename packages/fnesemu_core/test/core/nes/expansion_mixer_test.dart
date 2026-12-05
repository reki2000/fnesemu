import 'dart:typed_data';

import 'package:fnesemu_core/src/core/nes/expansion_mixer.dart';
import 'package:test/test.dart';

void main() {
  const rate = 1000;

  Float32List filled(int length, double value) =>
      Float32List(length)..fillRange(0, length, value);

  test('a sum within 1.0 passes unchanged', () {
    final mixer = ExpansionMixer(rate);
    final out = mixer.mix(filled(8, 0.25), filled(8, 0.5));
    expect(out, everyElement(0.75));
    expect(mixer.gain, 1.0);
  });

  test('a louder sum is limited at once and recovers smoothly', () {
    final mixer = ExpansionMixer(rate);
    final loud = mixer.mix(filled(4, 0.6), filled(4, 0.9));
    expect(loud.every((v) => v <= 1.0 + 1e-6), isTrue);
    expect(loud.first, closeTo(1.0, 1e-6));
    final limited = mixer.gain;
    expect(limited, closeTo(1 / 1.5, 1e-3));

    // The gain does not jump back at the next buffer.
    final quiet = mixer.mix(filled(rate ~/ 10, 0.1), filled(rate ~/ 10, 0.1));
    expect(quiet.first, closeTo(0.2 * limited, 1e-3));
    expect(quiet.last, greaterThan(quiet.first));
    expect(quiet.last, lessThan(0.2));

    // After several release time constants the gain is back to about 1.0.
    mixer.mix(filled(rate * 2, 0.1), filled(rate * 2, 0.1));
    expect(mixer.gain, closeTo(1.0, 1e-3));
  });

  test('reset restores the unity gain', () {
    final mixer = ExpansionMixer(rate);
    mixer.mix(filled(2, 1.0), filled(2, 1.0));
    expect(mixer.gain, lessThan(1.0));
    mixer.reset();
    expect(mixer.gain, 1.0);
  });
}
