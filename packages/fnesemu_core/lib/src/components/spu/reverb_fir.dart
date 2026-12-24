// The 39-tap half-band filter that the PS1 SPU and the PS2 SPU2 reverb
// units apply to their input and output, as they compute the left and the
// right side on alternate samples.

import 'dart:typed_data';

import '../../util/state.dart';

class FirFilter {
  static const bufferSize = 39, _center = 19;
  // Full impulse response for inspection and tests, derived once from the
  // sparse constants used by the sample loop. Coefficient values live only
  // in _tapCoefficients, avoiding two lists that must be edited together.
  static final coefficients = _buildCoefficients();

  static List<int> _buildCoefficients() {
    final result = List<int>.filled(bufferSize, 0);
    for (var tap = 0; tap < _taps.length; tap++) {
      result[_taps[tap]] = _tapCoefficients[tap];
    }
    return List<int>.unmodifiable(result);
  }

  // The samples twice in a row, so that a filter reads the bufferSize samples
  // from _current on without a wrap.
  final _buffer = Int32List(bufferSize * 2);
  int _current = 0;

  void push(int value) {
    _buffer[_current] = value;
    _buffer[_current + bufferSize] = value;
    _current++;
    if (_current >= bufferSize) {
      _current = 0;
    }
  }

  void clear() {
    _buffer.fillRange(0, bufferSize * 2, 0);
    _current = 0;
  }

  void saveState(StateWriter w) {
    w.ints(_buffer.sublist(0, bufferSize));
    w.int32(_current);
  }

  void loadState(StateReader s) {
    final samples = List.filled(bufferSize, 0);
    s.intsInto(samples);
    _buffer.setAll(0, samples);
    _buffer.setAll(bufferSize, samples);
    _current = s.int32();
  }

  // The taps other than 0, in order. The filter is symmetric.
  static const _taps = [
    0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 19, //
    20, 22, 24, 26, 28, 30, 32, 34, 36, 38,
  ];
  static const _tapCoefficients = [
    -0x0001, 0x0002, -0x000A, 0x0023, -0x0067, 0x010A, -0x0268, 0x0534, //
    -0x0B90, 0x2806, 0x4000, 0x2806, -0x0B90, 0x0534, -0x0268, 0x010A, //
    -0x0067, 0x0023, -0x000A, 0x0002, -0x0001,
  ];

  /// [apply] when every value at an even distance from the last one is 0, as
  /// in an output filter that takes a sample and 0 in turn, after the 0. Only
  /// the center tap has an odd distance.
  @pragma('vm:prefer-inline')
  int applyCenter() => 0x4000 * _buffer[_current + _center] ~/ 0x8000;

  int apply() {
    final buffer = _buffer;
    final first = _current, last = first + bufferSize - 1;
    var filtered = _tapCoefficients[10] * buffer[first + _center];
    for (var t = 0; t < 10; t++) {
      filtered += _tapCoefficients[t] *
          (buffer[first + 2 * t] + buffer[last - 2 * t]);
    }
    return filtered ~/ 0x8000;
  }
}
