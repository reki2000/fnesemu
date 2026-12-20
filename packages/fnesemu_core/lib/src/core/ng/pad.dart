import '../../pad_button.dart';
import '../../pad_source.dart';

/// Arcade/console controller mapping (active-low register values).
class NgPad {
  static const buttonA = PadButton('a');
  static const buttonB = PadButton('b');
  static const buttonC = PadButton('c');
  static const buttonD = PadButton('d');
  static const buttonStart = PadButton('start');
  static const buttonSelect = PadButton('select'); // Coin in arcade mode, Select in console mode
  static const buttonService = PadButton('service');

  static const controls = [
    ...PadControl.directions,
    PadControl(buttonA, PadSlot.south),
    PadControl(buttonB, PadSlot.east),
    PadControl(buttonC, PadSlot.west),
    PadControl(buttonD, PadSlot.north),
    PadControl(buttonStart, PadSlot.start),
    PadControl(buttonSelect, PadSlot.select),
    PadControl(buttonService, PadSlot.func1),
  ];

  PadSource source = const NoPadSource();

  /// Returns active-low `REG_P1CNT` (`$300000`) byte:
  /// bit 0=Up, 1=Down, 2=Left, 3=Right, 4=A, 5=B, 6=C, 7=D.
  int readP1() => _readStick(0);

  /// Returns active-low `REG_P2CNT` (`$340000`) byte.
  int readP2() => _readStick(1);

  int _readStick(int player) {
    final s = source;
    var val = 0xff;
    if (s.isPressed(player, PadButton.up)) val &= ~0x01;
    if (s.isPressed(player, PadButton.down)) val &= ~0x02;
    if (s.isPressed(player, PadButton.left)) val &= ~0x04;
    if (s.isPressed(player, PadButton.right)) val &= ~0x08;
    if (s.isPressed(player, buttonA)) val &= ~0x10;
    if (s.isPressed(player, buttonB)) val &= ~0x20;
    if (s.isPressed(player, buttonC)) val &= ~0x40;
    if (s.isPressed(player, buttonD)) val &= ~0x80;
    return val;
  }

  /// Returns active-low coin/service bits (bits 0..4) for `REG_STATUS_A`.
  int readStatusACoins() {
    var val = 0x1f;
    if (source.isPressed(0, buttonSelect)) val &= ~0x01; // Coin 1
    if (source.isPressed(1, buttonSelect)) val &= ~0x02; // Coin 2
    if (source.isPressed(0, buttonService)) val &= ~0x04; // Service
    return val;
  }

  /// Returns active-low start/select bits (bits 0..3) for `REG_STATUS_B`.
  int readStatusBButtons() {
    var val = 0x0f;
    if (source.isPressed(0, buttonStart)) val &= ~0x01; // P1 Start
    if (source.isPressed(0, buttonSelect)) val &= ~0x02; // P1 Select
    if (source.isPressed(1, buttonStart)) val &= ~0x04; // P2 Start
    if (source.isPressed(1, buttonSelect)) val &= ~0x08; // P2 Select
    return val;
  }
}
