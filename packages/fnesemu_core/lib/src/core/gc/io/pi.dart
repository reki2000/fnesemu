import '../../../util/int.dart';
import '../../../util/state.dart';
import '../bus.dart';

/// The interrupt sources of the processor interface, by INTSR bit.
abstract final class GcIrq {
  static const error = 0, resetSwitch = 1, di = 2, si = 3, exi = 4, ai = 5,
      dsp = 6, mem = 7, vi = 8, peToken = 9, peFinish = 10, cp = 11,
      debug = 12, hsp = 13;
}

/// The processor interface at 0x0c003000: the interrupt cause and mask
/// registers, the CPU side pointers of the graphics FIFO and the console
/// type. The cause bits are levels that the devices drive; a device clears
/// its own bit when the software acknowledges it at the device.
class GcPi extends GcWordDevice {
  /// Called with the new state of the external interrupt line of the CPU.
  final void Function(bool) onInterrupt;

  int _cause = 0, _mask = 0;

  /// The graphics FIFO as the CPU writes it: base, end and write pointer.
  int fifoBase = 0, fifoEnd = 0, fifoWrite = 0;

  /// Set while the reset button is held.
  bool resetPressed = false;

  GcPi(this.onInterrupt);

  void reset() {
    _cause = _mask = 0;
    fifoBase = fifoEnd = fifoWrite = 0;
    onInterrupt(false);
  }

  void save(StateWriter s) {
    s.section('gc-pi');
    s.ints([_cause, _mask, fifoBase, fifoEnd, fifoWrite]);
    s.boolean(resetPressed);
  }

  void load(StateReader s) {
    s.section('gc-pi');
    final f = s.fields(5, 'gc-pi');
    _cause = f[0];
    _mask = f[1];
    fifoBase = f[2];
    fifoEnd = f[3];
    fifoWrite = f[4];
    resetPressed = s.boolean();
    onInterrupt(_cause & _mask != 0);
  }

  int get cause => _cause;
  int get mask => _mask;

  /// Drives the cause bit [irq] to [level].
  void set(int irq, bool level) {
    final next = level ? _cause | 1 << irq : _cause & ~(1 << irq);
    if (next == _cause) return;
    _cause = next;
    onInterrupt(_cause & _mask != 0);
  }

  @override
  int readWord(int offset) => switch (offset) {
        0x00 => _cause | (resetPressed ? 1 << 16 : 0),
        0x04 => _mask,
        0x0c => fifoBase,
        0x10 => fifoEnd,
        0x14 => fifoWrite,
        0x2c => 0x20000000, // console type 2 (HW2) in bits 28-31
        _ => 0,
      };

  @override
  void writeWord(int offset, int value) {
    switch (offset) {
      case 0x00:
        // writing a one clears the reset switch interrupt
        if (value & 1 << GcIrq.resetSwitch != 0) set(GcIrq.resetSwitch, false);
      case 0x04:
        _mask = value.mask14;
        onInterrupt(_cause & _mask != 0);
      case 0x0c:
        fifoBase = value & 0x03ffffe0;
      case 0x10:
        fifoEnd = value & 0x03ffffe0;
      case 0x14:
        fifoWrite = value & 0x03ffffe0;
    }
  }
}
