import '../../pad_button.dart';
import '../../pad_source.dart';
import '../../util/int.dart';

/// GBA keypad. Produces the KEYINPUT register value where a 0 bit = pressed.
class Pad {
  static const _btnA = PadButton("A");
  static const _btnB = PadButton("B");
  static const _btnSelect = PadButton("Select");
  static const _btnStart = PadButton("Start");
  static const _btnL = PadButton("L");
  static const _btnR = PadButton("R");

  static const controls = [
    ...PadControl.directions,
    PadControl(_btnB, PadSlot.south),
    PadControl(_btnA, PadSlot.east),
    PadControl(_btnL, PadSlot.l1),
    PadControl(_btnR, PadSlot.r1),
    PadControl(_btnStart, PadSlot.start),
    PadControl(_btnSelect, PadSlot.select),
  ];

  // KEYINPUT bit position per button
  static const _bits = [
    (_btnA, 0),
    (_btnB, 1),
    (_btnSelect, 2),
    (_btnStart, 3),
    (PadButton.right, 4),
    (PadButton.left, 5),
    (PadButton.up, 6),
    (PadButton.down, 7),
    (_btnR, 8),
    (_btnL, 9),
  ];

  /// where the held buttons are read from, set by the core
  PadSource source = const NoPadSource();

  /// KEYINPUT: bits 0..9, 0=pressed. unused high bits read as 0.
  int get keyInput {
    var pressed = 0;
    for (final (button, bit) in _bits) {
      if (source.isPressed(0, button)) pressed |= 1 << bit;
    }
    return (~pressed).mask10;
  }

}
