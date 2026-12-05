import '../../pad_button.dart';
import '../../pad_source.dart';

/// SS standard digital pad
///
/// data byte 0: right, left, down, up, start, A, C, B (active low)
/// data byte 1: R, X, Y, Z, L, 1, 1, 1 (active low)
class Pad {
  static const controllerNum = 2;

  /// The buttons by position: A B C are the lower row west, south, east and
  /// X Y Z the upper row north, nne, nen, with the bit of each.
  static const _buttons = [
    (PadControl(PadButton.up, PadSlot.up), 0, 0x10),
    (PadControl(PadButton.down, PadSlot.down), 0, 0x20),
    (PadControl(PadButton.left, PadSlot.left), 0, 0x40),
    (PadControl(PadButton.right, PadSlot.right), 0, 0x80),
    (PadControl(PadButton("A"), PadSlot.west), 0, 0x04),
    (PadControl(PadButton("B"), PadSlot.south), 0, 0x01),
    (PadControl(PadButton("C"), PadSlot.east), 0, 0x02),
    (PadControl(PadButton("X"), PadSlot.north), 1, 0x40),
    (PadControl(PadButton("Y"), PadSlot.nne), 1, 0x20),
    (PadControl(PadButton("Z"), PadSlot.nen), 1, 0x10),
    (PadControl(PadButton("L"), PadSlot.l1), 1, 0x08),
    (PadControl(PadButton("R"), PadSlot.r1), 1, 0x80),
    (PadControl(PadButton("Start"), PadSlot.start), 0, 0x08),
  ];

  /// where the held buttons are read from, set by the core
  PadSource source = const NoPadSource();

  List<PadControl> get controls => [for (final b in _buttons) b.$1];

  /// the two data bytes of the controller [id], active low
  (int, int) data(int id) {
    var d0 = 0xff, d1 = 0xff;
    if (id >= 0 && id < controllerNum) {
      for (final (control, byte, bit) in _buttons) {
        if (!source.isPressed(id, control.button)) continue;
        if (byte == 0) {
          d0 &= ~bit;
        } else {
          d1 &= ~bit;
        }
      }
    }
    return (d0, d1 | 0x07);
  }
}
