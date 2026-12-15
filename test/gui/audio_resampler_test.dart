import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fnesemu/gui/audio_resampler.dart';

/// a second of a sine of [hz] at [rate], in [channels] channels; the right
/// channel is inverted
Float32List sine(double hz, int rate, int channels, {double seconds = 1}) {
  final n = (rate * seconds).round();
  final out = Float32List(n * channels);
  for (var i = 0; i < n; i++) {
    final v = sin(2 * pi * hz * i / rate);
    out[i * channels] = v;
    if (channels == 2) out[i * 2 + 1] = -v;
  }
  return out;
}

/// converts [input] in calls of [splits] frames, cycled
List<double> convert(AudioResampler r, Float32List input,
    {List<int> splits = const [4096]}) {
  final out = <double>[];
  var at = 0;
  for (var k = 0; at < input.length; k++) {
    final end = min(input.length, at + splits[k % splits.length] * r.channels);
    final n = r.process(Float32List.sublistView(input, at, end));
    out.addAll(Float32List.sublistView(r.output, 0, n * 2));
    at = end;
  }
  return out;
}

/// the RMS of the left channel, skipping the start of the filter
double rms(List<double> stereo) {
  var sum = 0.0, n = 0;
  for (var i = 2000; i < stereo.length ~/ 2 - 200; i++) {
    sum += stereo[i * 2] * stereo[i * 2];
    n++;
  }
  return sqrt(sum / n);
}

/// the frequency of the left channel by its zero crossings
double frequency(List<double> stereo, int rate) {
  var crossings = 0, first = -1, last = -1;
  for (var i = 2001; i < stereo.length ~/ 2 - 200; i++) {
    if (stereo[i * 2 - 2] < 0 && stereo[i * 2] >= 0) {
      if (first < 0) first = i;
      last = i;
      crossings++;
    }
  }
  return (crossings - 1) * rate / (last - first);
}

void main() {
  for (final rate in [32000, 32768, 44100, 53267, 447443, 894886]) {
    test('a 1kHz sine at $rate Hz keeps its level and pitch at 48kHz', () {
      final channels = rate > 100000 ? 1 : 2;
      final out = convert(
          AudioResampler(rate, 48000, channels), sine(1000, rate, channels));
      expect(out.length ~/ 2, closeTo(48000, 40));
      expect(rms(out), closeTo(sqrt1_2, 0.01));
      expect(frequency(out, 48000), closeTo(1000, 0.5));
      if (channels == 2) {
        for (var i = 1000; i < 1100; i++) {
          expect(out[i * 2 + 1], closeTo(-out[i * 2], 1e-6));
        }
      } else {
        for (var i = 1000; i < 1100; i++) {
          expect(out[i * 2 + 1], out[i * 2]);
        }
      }
    });
  }

  test('a tone above half the output rate does not fold into the output', () {
    // at the NES APU clock, 30kHz would fold to 18kHz at 48kHz output, and
    // 90kHz to 6kHz; at 53267Hz, 26kHz would fold to 22kHz
    for (final (rate, hz) in [
      (894886, 30000.0),
      (894886, 90000.0),
      (53267, 26000.0)
    ]) {
      final out = convert(AudioResampler(rate, 48000, 1), sine(hz, rate, 1));
      expect(rms(out), lessThan(sqrt1_2 * 0.03), reason: '$hz Hz at $rate');
    }
  });

  test('the output does not depend on how the input is split', () {
    for (final (rate, channels) in [(32000, 2), (894886, 1)]) {
      final input = Float32List(rate ~/ 10 * channels);
      for (var i = 0; i < input.length; i++) {
        input[i] = ((i * 7919) % 2001 - 1000) / 1000;
      }
      final whole = convert(AudioResampler(rate, 48000, channels), input,
          splits: [input.length]);
      final split = convert(AudioResampler(rate, 48000, channels), input,
          splits: [1, 7, 533, 2, 1024]);
      expect(split.length, whole.length);
      for (var i = 0; i < whole.length; i++) {
        expect(split[i], closeTo(whole[i], 1e-6), reason: 'sample $i');
      }
    }
  });
}
