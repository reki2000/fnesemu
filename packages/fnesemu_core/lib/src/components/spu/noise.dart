import '../../util/int.dart';

// The noise generator shared by the PS1 SPU and the PS2 SPU2. Both chips
// select the noise clock with a 4-bit shift and a 2-bit step, as described
// in https://psx-spx.consoledev.net/soundprocessingunitspu/#spu-noise-generator

/// A noise generator: a 16-bit shift register clocked once per output
/// sample through a timer.
class SpuNoise {
  /// the current noise sample as an unsigned 16-bit value
  int level = 1;
  int timer = 0;

  void reset() {
    level = 1;
    timer = 0;
  }

  /// Advances by one sample. [shift] (0..15, low is a high frequency) and
  /// [step] (0..3) are the noise clock.
  void clock(int shift, int step) {
    timer -= step + 4;
    if (timer < 0) {
      final l = level;
      final parity = ((l >> 15) ^ (l >> 12) ^ (l >> 11) ^ (l >> 10) ^ 1).mask1;
      level = ((l << 1) | parity).mask16;
      timer += 0x20000 >> shift;
      if (timer < 0) timer += 0x20000 >> shift;
    }
  }
}
