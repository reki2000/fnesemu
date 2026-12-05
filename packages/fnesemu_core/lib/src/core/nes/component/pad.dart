import '../../../pad_button.dart';
import '../../../pad_source.dart';
import '../../../util/int.dart';
import '../../../util/state.dart';

class Joypad {
  final PadSource pad;

  static const _a = PadButton("A");
  static const _b = PadButton("B");
  static const _select = PadButton("Select");
  static const _start = PadButton("Start");

  final controls = const [
    ...PadControl.directions,
    PadControl(_b, PadSlot.south),
    PadControl(_a, PadSlot.east),
    PadControl(_start, PadSlot.start),
    PadControl(_select, PadSlot.select),
  ];

  /// the buttons in the order the shift register reads them
  static const scanOrder = [
    _a,
    _b,
    _select,
    _start,
    PadButton.up,
    PadButton.down,
    PadButton.left,
    PadButton.right,
  ];

  var counter = 0;

  // the strobe (bit 0 of $4016) holds the shift register at the first button
  bool _strobe = false;

  Joypad([this.pad = const NoPadSource()]);

  /// Saves the shift register position and the strobe level.
  void saveState(StateWriter w) {
    w.section('nes-pad');
    w.int32(counter);
    w.boolean(_strobe);
  }

  /// Restores the state written by [saveState].
  void loadState(StateReader s) {
    s.section('nes-pad');
    counter = s.int32();
    _strobe = s.boolean();
  }

  void write(int addr, int data) {
    if (addr != 0x4016) return;
    _strobe = data.bit0;
    if (_strobe) counter = 0;
  }

  int read(int addr) {
    switch (addr) {
      case 0x4016:
        return _read1();
      case 0x4017:
        return _read2();
      default:
        return 0x00;
    }
  }

  // a standard pad reads 1 after its 8 buttons
  int _read1() {
    if (counter >= 8) return 0x41;
    final result = pad.isPressed(0, scanOrder[counter]) ? 0x41 : 0x40;
    if (!_strobe) counter++;
    return result;
  }

  int _read2() {
    return 0x40;
  }

  String dump() {
    final joys =
        scanOrder.map((j) => "${j.name}:${pad.isPressed(0, j) ? "*" : "-"}");
    return "$joys";
  }
}
