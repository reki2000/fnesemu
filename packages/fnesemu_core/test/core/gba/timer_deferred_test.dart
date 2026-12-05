import 'dart:math';

import 'package:fnesemu_core/src/core/gba/irq.dart';
import 'package:fnesemu_core/src/core/gba/timer.dart';
import 'package:fnesemu_core/src/util/int.dart';
import 'package:test/test.dart';

// The timers as they ticked every channel at every call, the reference for
// the deferred implementation.
class _ReferenceTimers {
  final Irq irq;
  _ReferenceTimers(this.irq);

  // invoked on each overflow with (timerId, overflowCount); used by the APU
  // to advance the Direct Sound FIFOs.
  void Function(int timerId, int count)? onOverflow;

  final _counter = List<int>.filled(4, 0); // current 16-bit value
  final _reload = List<int>.filled(4, 0); // reload value (TMxCNT_L writes)
  final _control = List<int>.filled(4, 0); // TMxCNT_H
  final _sub = List<int>.filled(4, 0); // accumulated prescaler sub-cycles

  int _activeMask = 0; // enabled channels driven by CPU cycles

  // prescaler shift: 1, 64, 256, 1024 cycles per tick
  static const _prescalerShift = [0, 6, 8, 10];

  bool _enabled(int ch) => _control[ch].bit7;
  bool _countUp(int ch) => ch != 0 && _control[ch].bit2;
  bool _irqEnable(int ch) => _control[ch].bit6;

  // supply [cycles] of elapsed CPU time to the prescaler-driven channels.
  @pragma('vm:prefer-inline')
  void tick(int cycles) {
    if (_activeMask == 0) return;
    for (int ch = 0; ch < 4; ch++) {
      if (_activeMask & (1 << ch) == 0) continue;
      final shift = _prescalerShift[_control[ch].mask2];
      _sub[ch] += cycles;
      final ticks = _sub[ch].shr(shift);
      if (ticks > 0) {
        _sub[ch] -= ticks.shl(shift);
        _increment(ch, ticks);
      }
    }
  }

  // The CPU cycles until the next overflow of a prescaled channel
  // that raises an interrupt or drives a count-up channel, or a large
  // number when there is none.
  int cyclesToOverflow() {
    var cycles = 0x7fffffff;
    for (int ch = 0; ch < 4; ch++) {
      if (_activeMask & (1 << ch) == 0) continue;
      if (!_irqEnable(ch) &&
          !(ch < 3 && _enabled(ch + 1) && _countUp(ch + 1))) {
        continue;
      }
      final shift = _prescalerShift[_control[ch].mask2];
      final left = (0x10000 - _counter[ch]).shl(shift) - _sub[ch];
      if (left < cycles) cycles = left;
    }
    return cycles;
  }

  void _increment(int ch, int amount) {
    int c = _counter[ch] + amount;
    if (c <= 0xffff) {
      _counter[ch] = c;
      return;
    }
    final reload = _reload[ch];
    final period = 0x10000 - reload;
    final excess = c - 0x10000;
    final overflows = 1 + excess ~/ period;
    _counter[ch] = reload + excess % period;
    _onOverflow(ch, overflows);
  }

  void _onOverflow(int ch, int count) {
    if (_irqEnable(ch)) irq.raise(IrqBit.timer0 + ch);
    onOverflow?.call(ch, count);
    // cascade into the next channel if it is in count-up mode
    if (ch < 3 && _enabled(ch + 1) && _countUp(ch + 1)) {
      _increment(ch + 1, count);
    }
  }

  // --- register access (offset is reg & 0xf within 0x100..0x10f) ------------

  int read16(int reg) {
    final ch = reg.mask4.shr2;
    return reg.bit1 ? _control[ch] : _counter[ch];
  }

  void write16(int reg, int data) {
    final ch = reg.mask4.shr2;
    if (!reg.bit1) {
      _reload[ch] = data.mask16;
      return;
    }
    final wasEnabled = _enabled(ch);
    _control[ch] = data.mask16;
    if (_enabled(ch) && !_countUp(ch)) {
      _activeMask |= 1 << ch;
    } else {
      _activeMask &= ~(1 << ch);
    }
    if (!wasEnabled && _enabled(ch)) {
      _counter[ch] = _reload[ch];
      _sub[ch] = 0;
    }
  }

  void reset() {
    _activeMask = 0;
    for (int ch = 0; ch < 4; ch++) {
      _counter[ch] = 0;
      _reload[ch] = 0;
      _control[ch] = 0;
      _sub[ch] = 0;
    }
  }
}

void main() {
  test('deferred ticks match ticking every call', () {
    for (var seed = 0; seed < 200; seed++) {
      final random = Random(seed);
      final irqA = Irq(), irqB = Irq();
      final reference = _ReferenceTimers(irqA);
      final timers = Timers(irqB);
      final overflowsA = <String>[], overflowsB = <String>[];
      var step = 0;
      reference.onOverflow = (ch, n) => overflowsA.add('$step:$ch:$n');
      timers.onOverflow = (ch, n) => overflowsB.add('$step:$ch:$n');

      for (step = 0; step < 3000; step++) {
        final op = random.nextInt(100);
        if (op < 80) {
          final cycles = 1 + random.nextInt(random.nextBool() ? 8 : 3000);
          reference.tick(cycles);
          timers.tick(cycles);
        } else if (op < 90) {
          final reg = random.nextInt(4) * 4 + random.nextInt(2) * 2;
          expect(timers.read16(reg), reference.read16(reg),
              reason: 'seed $seed step $step reg $reg');
        } else if (op < 97) {
          final reg = random.nextInt(4) * 4 + random.nextInt(2) * 2;
          final value = reg.bit1
              ? (random.nextBool() ? 0x80 : 0) |
                  (random.nextBool() ? 0x40 : 0) |
                  (random.nextInt(8) == 0 ? 0x04 : 0) |
                  random.nextInt(4)
              : 0xff00 + random.nextInt(0x100);
          reference.write16(reg, value);
          timers.write16(reg, value);
        } else {
          expect(timers.cyclesToOverflow(), reference.cyclesToOverflow(),
              reason: 'seed $seed step $step');
        }
        expect(irqB.if_, irqA.if_, reason: 'seed $seed step $step');
      }
      expect(overflowsB, overflowsA, reason: 'seed $seed');
      for (var reg = 0; reg < 16; reg += 2) {
        expect(timers.read16(reg), reference.read16(reg));
      }
    }
  });
}
