import 'dart:typed_data';

import '../../util/int.dart';
import '../../util/state.dart';
import 'irq.dart';

/// GBA timers (4 channels, registers 0x4000100..0x400010F).
///
/// Each channel has a 16-bit counter that increments either every N CPU cycles
/// (prescaler) or on the previous channel's overflow (count-up cascade). On
/// overflow the counter reloads from the latched reload value and optionally
/// raises an interrupt.
///
/// [tick] only adds the elapsed cycles until the next overflow of a
/// prescaled channel is due; register accesses, [cyclesToOverflow] and the
/// state apply the pending cycles first, so counters, overflows and
/// interrupts happen at the same calls as when every tick is applied.
class Timers {
  final Irq irq;
  Timers(this.irq);

  /// invoked on each overflow with (timerId, overflowCount); used by the APU
  /// to advance the Direct Sound FIFOs.
  void Function(int timerId, int count)? onOverflow;

  final _counter = Int32List(4); // current 16-bit value
  final _reload = Int32List(4); // reload value (TMxCNT_L writes)
  final _control = Int32List(4); // TMxCNT_H
  final _sub = Int32List(4); // accumulated prescaler sub-cycles

  int _activeMask = 0; // enabled channels driven by CPU cycles

  // CPU cycles passed to tick and not applied to the channels yet
  int _pending = 0;

  // the pending cycles at which a prescaled channel overflows next
  int _due = _never;
  static const _never = 0x7fffffff;

  // prescaler shift: 1, 64, 256, 1024 cycles per tick
  static int _prescalerShift(int control) => switch (control & 3) {
        0 => 0,
        1 => 6,
        2 => 8,
        _ => 10,
      };

  bool _enabled(int ch) => _control[ch].bit7;
  bool _countUp(int ch) => ch != 0 && _control[ch].bit2;
  bool _irqEnable(int ch) => _control[ch].bit6;

  /// supply [cycles] of elapsed CPU time to the prescaler-driven channels.
  @pragma('vm:prefer-inline')
  void tick(int cycles) {
    if (_activeMask == 0) return;
    final pending = _pending + cycles;
    _pending = pending;
    if (pending >= _due) _sync();
  }

  /// Applies the pending cycles and finds the next overflow.
  void _sync() {
    final cycles = _pending;
    _pending = 0;
    var due = _never;
    for (int ch = 0; ch < 4; ch++) {
      if (_activeMask & (1 << ch) == 0) continue;
      final shift = _prescalerShift(_control[ch]);
      if (cycles > 0) {
        final sub = _sub[ch] + cycles;
        final ticks = sub.shr(shift);
        _sub[ch] = sub - ticks.shl(shift);
        if (ticks > 0) _increment(ch, ticks);
      }
    }
    // An overflow can change other channels, so the next one is found
    // after all of them are applied.
    for (int ch = 0; ch < 4; ch++) {
      if (_activeMask & (1 << ch) == 0) continue;
      final left = (0x10000 - _counter[ch]).shl(_prescalerShift(_control[ch])) -
          _sub[ch];
      if (left < due) due = left;
    }
    _due = due;
  }

  /// The CPU cycles until the next overflow of a prescaled channel
  /// that raises an interrupt or drives a count-up channel, or a large
  /// number when there is none.
  int cyclesToOverflow() {
    _sync();
    var cycles = 0x7fffffff;
    for (int ch = 0; ch < 4; ch++) {
      if (_activeMask & (1 << ch) == 0) continue;
      if (!_irqEnable(ch) && !(ch < 3 && _enabled(ch + 1) && _countUp(ch + 1))) {
        continue;
      }
      final shift = _prescalerShift(_control[ch]);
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
    if (_pending > 0) _sync();
    final ch = reg.mask4.shr2;
    return reg.bit1 ? _control[ch] : _counter[ch];
  }

  void write16(int reg, int data) {
    _sync();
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
    _sync();
  }

  void reset() {
    _activeMask = 0;
    _pending = 0;
    _due = _never;
    for (int ch = 0; ch < 4; ch++) {
      _counter[ch] = 0;
      _reload[ch] = 0;
      _control[ch] = 0;
      _sub[ch] = 0;
    }
  }

  void saveState(StateWriter w) {
    _sync();
    w.section('gba-timers');
    w.ints(_counter);
    w.ints(_reload);
    w.ints(_control);
    w.ints(_sub);
    w.int32(_activeMask);
  }

  void loadState(StateReader s) {
    s.section('gba-timers');
    s.intsInto(_counter);
    s.intsInto(_reload);
    s.intsInto(_control);
    s.intsInto(_sub);
    _activeMask = s.int32();
    _pending = 0;
    _sync();
  }
}
