import '../../../util/int.dart';

// https://www.nesdev.org/wiki/VRC_IRQ
/// The IRQ counter of the VRC4, VRC6 and VRC7. In scanline mode a prescaler
/// counts 341 PPU dots per tick; in cycle mode the counter ticks every CPU
/// cycle, which only the VRC7 implements here.
class VrcIrq {
  VrcIrq(this._hold, {this.countsCycles = false});

  final void Function(bool) _hold;
  final bool countsCycles;

  int latch = 0;
  int counter = 0;
  bool enabled = false;
  bool enabledAfterAcknowledge = false;
  bool modeCycle = false;
  int prescaledClock = 0;
  int prevCycle = 0;

  static const cyclesToTick = 341;

  void setLatch(int data) {
    latch = data;
    _hold(false);
  }

  void control(int data) {
    enabledAfterAcknowledge = data.bit0;
    enabled = data.bit1;
    if (enabled) {
      counter = latch;
    }
    prescaledClock = 0;
    modeCycle = data.bit2;
    _hold(false);
  }

  void acknowledge() {
    enabled = enabledAfterAcknowledge;
    _hold(false);
  }

  void _tick() {
    counter += 1;
    if (counter == 0x100) {
      counter = latch;
      _hold(true);
    }
  }

  void clock(int cycles) {
    final elapsed = cycles - prevCycle;
    prevCycle = cycles;
    if (!enabled) {
      return;
    }
    if (modeCycle) {
      if (countsCycles) {
        for (var i = 0; i < elapsed; i++) {
          _tick();
        }
      }
      return;
    }
    prescaledClock += elapsed * 3;
    while (prescaledClock >= cyclesToTick) {
      prescaledClock -= cyclesToTick;
      _tick();
    }
  }

  String dump() => "irq:${enabled ? '*' : '-'}${modeCycle ? 'c' : 's'} "
      "@${counter.d3z}/${latch.d3z} ";
}
