import 'dart:collection';

import '../../../util/int.dart';
import '../../../util/state.dart';

/// Three-entry PWM FIFOs, clocked by the SH-2 clock divider.
class ExpansionPwm {
  final left = Queue<int>(), right = Queue<int>();
  final void Function() interrupt;
  ExpansionPwm(this.interrupt);
  int control = 0, cycle = 0, _phase = 0, _irqCounter = 0;
  int _left = 0, _right = 0;

  /// Saves logical state while the owning core identifies external media.
  void saveState(StateWriter w) {
    w.section('32x-pwm');
    w.int64(control);
    w.int64(cycle);
    w.int64(_phase);
    w.int64(_irqCounter);
    w.int64(_left);
    w.int64(_right);
    w.ints(left.toList());
    w.ints(right.toList());
  }

  /// Restores existing buffers and keeps callback and bus wiring.
  void loadState(StateReader s) {
    s.section('32x-pwm');
    control = s.int64();
    cycle = s.int64();
    _phase = s.int64();
    _irqCounter = s.int64();
    _left = s.int64();
    _right = s.int64();
    left
      ..clear()
      ..addAll(s.ints());
    right
      ..clear()
      ..addAll(s.ints());
  }

  void reset() {
    left.clear();
    right.clear();
    control = cycle = _phase = _irqCounter = _left = _right = 0;
  }

  int _status(Queue<int> fifo) =>
      (fifo.length == 3 ? 0x8000 : 0) | (fifo.isEmpty ? 0x4000 : 0);
  int read(int offset) => switch (offset) {
        0 => control,
        2 => cycle,
        4 => _status(left),
        6 => _status(right),
        8 => _status(left) | _status(right),
        _ => 0,
      };
  void write(int offset, int value) {
    value &= 0xfff;
    void enqueue(Queue<int> fifo) {
      if (fifo.length < 3) fifo.addLast(value);
    }

    switch (offset) {
      case 0:
        control = value & 0xf8f;
      case 2:
        cycle = value;
        _phase = 0;
      case 4:
        enqueue(left);
      case 6:
        enqueue(right);
      case 8:
        enqueue(left);
        enqueue(right);
    }
  }

  void tick(int clocks) {
    final period = (cycle - 1).mask12;
    if (period == 0) return;
    _phase += clocks;
    while (_phase >= period) {
      _phase -= period;
      if (left.isNotEmpty) _left = left.removeFirst();
      if (right.isNotEmpty) _right = right.removeFirst();
      _irqCounter++;
      final interval = control.shr8.mask4;
      if (_irqCounter >= (interval == 0 ? 16 : interval)) {
        _irqCounter = 0;
        interrupt();
      }
    }
  }

  /// the output of the last [sample] call
  double sampleLeft = 0, sampleRight = 0;

  /// computes the current output into [sampleLeft] and [sampleRight]
  void sample() {
    final period = (cycle - 1).mask12;
    if (period == 0) {
      sampleLeft = sampleRight = 0;
      return;
    }
    sampleLeft = _route(control.mask2, _left, _right, period);
    sampleRight = _route(control.shr2.mask2, _right, _left, period);
  }

  static double _route(int mode, int a, int b, int period) => switch (mode) {
        1 => _convert(a, period),
        2 => _convert(b, period),
        _ => 0,
      };

  static double _convert(int value, int period) {
    final v = (value * 2 / period) - 1;
    return v < -1.0 ? -1.0 : (v > 1.0 ? 1.0 : v);
  }
}
