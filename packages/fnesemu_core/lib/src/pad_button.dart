class PadButton {
  static const up = PadButton("up");
  static const down = PadButton("down");
  static const left = PadButton("left");
  static const right = PadButton("right");

  final String name;

  const PadButton(this.name);
}

/// A position on a generic controller. A core suggests one for each of its
/// buttons ([PadControl]); the GUI binds the keyboard, the touch pad and the
/// gamepads to these positions, so one binding table serves every core.
///
/// The face buttons are named by their position: [north], [west], [south]
/// and [east] are the diamond, and a controller with six face buttons has
/// [nne] and [nen] to the right of [north], which makes an upper row north,
/// nne, nen over a lower row west, south, east. A controller with two face
/// buttons uses [south] for the left one and [east] for the right one.
enum PadSlot {
  up,
  right,
  down,
  left,

  /// the right stick as four switches, for a group of digital buttons in a
  /// cross, such as the second cross of a handheld or the C buttons
  rightStickUp,
  rightStickRight,
  rightStickDown,
  rightStickLeft,

  north,
  east,
  south,
  west,
  nne,
  nen,

  /// the shoulder buttons
  l1,
  r1,

  /// the triggers, analog on a gamepad: a button suggested here is held
  /// while its trigger is pressed beyond the half
  l2,
  r2,

  /// the stick clicks
  l3,
  r3,

  select,
  start,

  /// buttons of the core's own, such as switching a disk side or rotating
  /// the screen; functions of the host do not use these
  func1,
  func2,
  func3,
}

/// A button of a core and the position the core suggests for it.
class PadControl {
  final PadButton button;
  final PadSlot slot;

  const PadControl(this.button, this.slot);

  /// the directional pad
  static const directions = [
    PadControl(PadButton.up, PadSlot.up),
    PadControl(PadButton.down, PadSlot.down),
    PadControl(PadButton.left, PadSlot.left),
    PadControl(PadButton.right, PadSlot.right),
  ];
}

/// An analog axis of a controller. A value is in -1.0..1.0 and 0 is neutral.
/// Screen orientation applies: -1.0 is left / up and 1.0 is right / down.
class PadAxis {
  static const leftX = PadAxis("lx");
  static const leftY = PadAxis("ly");
  static const rightX = PadAxis("rx");
  static const rightY = PadAxis("ry");

  final String name;

  const PadAxis(this.name);
}
