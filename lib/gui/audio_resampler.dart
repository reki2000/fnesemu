import 'dart:math';
import 'dart:typed_data';

/// Converts a stream of audio frames to a fixed output rate, with a
/// band-limited (windowed sinc) interpolation that removes what is above half
/// the lower of the two rates. The state is kept between [process] calls, so
/// a stream split into calls of any length gives the same output.
///
/// An input above 4 times the output rate (the clock-rate output of the NES
/// and PCE sound chips) is first decimated by an integer factor with
/// triangular weights, which costs 2 multiply-adds per input sample and
/// suppresses what would fold into the audible band, and then converted by
/// the sinc filter.
///
/// The sinc filter reads its coefficients from a table of [_phases] phases,
/// taking the phase nearest to the position of each output, so an output
/// costs one dot product of the taps.
class AudioResampler {
  final int outputRate;
  final int inputRate;

  /// 1 (mono) or 2 (stereo); the output is always stereo
  final int channels;

  /// zero crossings of the sinc on each side of its center
  static const _zeroCrossings = 12;

  /// the passband edge, as a fraction of half the lower rate
  static const _passband = 0.92;

  static const _phases = 512;

  static const _kaiserBeta = 8.0;

  // the decimation: the factor, the position in the current block, and the
  // sums of the current block for this output and the next one
  late final int _decimation;
  int _blockAt = 0;
  double _sumL = 0, _sumR = 0, _carryL = 0, _carryR = 0;

  // the sinc filter at the decimated rate: input frames per output frame,
  // the taps of an output and the coefficients of each phase
  late final double _step;
  late final int _taps;
  late final Float32List _coefficients;

  // the input frames of the filter
  Float32List _history = Float32List(0);
  int _historyFrames = 0;

  // the position of the next output, in frames of [_history]
  double _position = 0;

  /// the output of the last [process], [outputFrames] stereo frames
  Float32List output = Float32List(0);

  AudioResampler(this.inputRate, this.outputRate, this.channels) {
    _decimation =
        inputRate > outputRate * 4 ? inputRate ~/ (outputRate * 2) : 1;

    final rate = inputRate / _decimation;
    _step = rate / outputRate;
    // the cutoff in cycles per (decimated) input frame
    final cutoff = _passband * min(rate, outputRate.toDouble()) / 2 / rate;
    final halfTaps = (_zeroCrossings / (2 * cutoff)).ceil();
    _taps = 2 * halfTaps;

    // the coefficient of tap m of phase p weighs the frame at
    // floor(position) - halfTaps + 1 + m, for position = floor + p / phases
    _coefficients = Float32List((_phases + 1) * _taps);
    final i0Beta = _besselI0(_kaiserBeta);
    for (var p = 0; p <= _phases; p++) {
      var sum = 0.0;
      final row = Float64List(_taps);
      for (var m = 0; m < _taps; m++) {
        final t = (m - halfTaps + 1 - p / _phases).abs();
        final x = t / halfTaps;
        if (x >= 1) continue;
        final window = _besselI0(_kaiserBeta * sqrt(1 - x * x)) / i0Beta;
        final arg = 2 * cutoff * t;
        final sinc = arg == 0 ? 1.0 : sin(pi * arg) / (pi * arg);
        row[m] = sinc * window;
        sum += row[m];
      }
      // a gain of exactly 1 at 0Hz in every phase
      for (var m = 0; m < _taps; m++) {
        _coefficients[p * _taps + m] = row[m] / sum;
      }
    }

    // the filter starts on silence, its first output on the first frame
    _history = Float32List(4096 * channels);
    _historyFrames = halfTaps - 1;
    _position = (halfTaps - 1).toDouble();
  }

  /// the stereo frames of the last [process] in [output]
  int outputFrames = 0;

  /// Converts [input] (interleaved by [channels]) into [output] and returns
  /// the frames written, also kept in [outputFrames].
  int process(Float32List input) {
    final frames = input.length ~/ channels;
    if (_decimation == 1) {
      _reserve(frames);
      _history.setRange(_historyFrames * channels,
          (_historyFrames + frames) * channels, input);
      _historyFrames += frames;
    } else {
      _reserve(frames ~/ _decimation + 1);
      if (channels == 2) {
        _decimateStereo(input, frames);
      } else {
        _decimateMono(input, frames);
      }
    }
    return outputFrames = _filter();
  }

  void _reserve(int frames) {
    final need = (_historyFrames + frames) * channels;
    if (need <= _history.length) return;
    final grown = Float32List(max(_history.length * 2, need));
    grown.setRange(0, _historyFrames * channels, _history);
    _history = grown;
  }

  // The triangular window of 2d - 1 frames moves by d frames per output: a
  // frame at index i of its block weighs (d - 1 - i) / d^2 in the output at
  // the end of the block and (i + 1) / d^2 in the next one.
  void _decimateMono(Float32List input, int frames) {
    final d = _decimation, scale = 1 / (d * d);
    final history = _history;
    var at = _blockAt, h = _historyFrames;
    var sum = _sumL, carry = _carryL;
    for (var i = 0; i < frames; i++) {
      final x = input[i];
      sum += x * (d - 1 - at);
      carry += x * (at + 1);
      if (++at == d) {
        history[h++] = sum * scale;
        sum = carry;
        carry = 0;
        at = 0;
      }
    }
    _blockAt = at;
    _historyFrames = h;
    _sumL = sum;
    _carryL = carry;
  }

  void _decimateStereo(Float32List input, int frames) {
    final d = _decimation, scale = 1 / (d * d);
    final history = _history;
    var at = _blockAt, h = _historyFrames;
    var sumL = _sumL, sumR = _sumR, carryL = _carryL, carryR = _carryR;
    for (var i = 0; i < frames; i++) {
      final l = input[i * 2], r = input[i * 2 + 1];
      final down = (d - 1 - at).toDouble(), up = (at + 1).toDouble();
      sumL += l * down;
      sumR += r * down;
      carryL += l * up;
      carryR += r * up;
      if (++at == d) {
        history[h * 2] = sumL * scale;
        history[h * 2 + 1] = sumR * scale;
        h++;
        sumL = carryL;
        sumR = carryR;
        carryL = carryR = 0;
        at = 0;
      }
    }
    _blockAt = at;
    _historyFrames = h;
    _sumL = sumL;
    _sumR = sumR;
    _carryL = carryL;
    _carryR = carryR;
  }

  int _filter() {
    final taps = _taps, history = _history, coefficients = _coefficients;
    final halfTaps = taps >> 1;
    // an output at position t reads the frames up to floor(t) + halfTaps
    final available = _historyFrames - halfTaps;
    var position = _position;
    final count = max(0, ((available - position) / _step).ceil());
    if (output.length < count * 2) output = Float32List(count * 2 + 64);
    final out = output;
    var n = 0;
    while (position < available) {
      final center = position.floor();
      final phase = ((position - center) * _phases).round();
      final c = phase * taps;
      final first = center - halfTaps + 1;
      var l = 0.0, r = 0.0;
      if (channels == 2) {
        var at = first * 2;
        for (var m = 0; m < taps; m++) {
          final w = coefficients[c + m];
          l += history[at] * w;
          r += history[at + 1] * w;
          at += 2;
        }
      } else {
        for (var m = 0; m < taps; m++) {
          l += history[first + m] * coefficients[c + m];
        }
        r = l;
      }
      out[n * 2] = l;
      out[n * 2 + 1] = r;
      n++;
      position += _step;
    }

    // drop the frames no later output reads
    final keep = position.floor() - halfTaps + 1;
    if (keep > 0) {
      history.setRange(
          0, (_historyFrames - keep) * channels, history, keep * channels);
      _historyFrames -= keep;
      position -= keep;
    }
    _position = position;
    return n;
  }

  static double _besselI0(double x) {
    var sum = 1.0, term = 1.0;
    final q = x * x / 4;
    for (var k = 1; k < 50; k++) {
      term *= q / (k * k);
      sum += term;
      if (term < sum * 1e-12) break;
    }
    return sum;
  }
}
