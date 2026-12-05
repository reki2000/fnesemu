import 'dart:math';
import 'dart:typed_data';

/// Mixes the APU output with the expansion audio of a cartridge.
///
/// A limiter keeps the sum within 1.0: the gain drops at once to the level a
/// louder sample needs and returns to 1.0 over [releaseSeconds], so the
/// volume does not jump between buffers. The gain is not part of a saved
/// state and restarts at 1.0 after [reset].
final class ExpansionMixer {
  static const releaseSeconds = 0.2;

  ExpansionMixer(int sampleRate)
      : _release = 1.0 - exp(-1.0 / (releaseSeconds * sampleRate));

  // the fraction of the gain reduction released per sample
  final double _release;

  double _gain = 1.0;

  // reused by every call; the receiver of the audio reads it at once
  Float32List _buffer = Float32List(0);

  /// the current limiter gain
  double get gain => _gain;

  void reset() => _gain = 1.0;

  /// Returns the mix of [apu] and [aux], which have the same length.
  Float32List mix(Float32List apu, Float32List aux) {
    var buffer = _buffer;
    if (buffer.length != aux.length) buffer = _buffer = Float32List(aux.length);
    final release = _release;
    var gain = _gain;
    for (var i = 0; i < buffer.length; i++) {
      final v = aux[i] + apu[i];
      gain += (1.0 - gain) * release;
      final level = v.abs() * gain;
      if (level > 1.0) gain /= level;
      buffer[i] = v * gain;
    }
    _gain = gain;
    return buffer;
  }
}
