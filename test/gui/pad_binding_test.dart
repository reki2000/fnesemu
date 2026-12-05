import 'package:flutter_test/flutter_test.dart';
import 'package:fnesemu/gui/pad_binding.dart';
import 'package:fnesemu_core/app_api.dart';

void main() {
  const cUp = PadButton('C-up');
  const controls = [
    ...PadControl.directions,
    PadControl(PadButton('A'), PadSlot.south),
    PadControl(cUp, PadSlot.rightStickUp),
    PadControl(PadButton('Z'), PadSlot.l2),
  ];

  test('keys take the buttons of their positions', () {
    final keys = PadBinding.buttonsByKey(controls, const []);
    expect(keys['X']?.name, 'A');
    expect(keys['1']?.name, 'Z');
    expect(keys['C'], isNull);
  });

  test('TFGH are switches only for a core without a right stick', () {
    expect(PadBinding.buttonsByKey(controls, const [])['T'], cUp);
    expect(
        PadBinding.buttonsByKey(
            controls, const [PadAxis.rightX, PadAxis.rightY])['T'],
        isNull);
  });

  test('every key position is distinct', () {
    expect(
        PadBinding.keySlots.values.toSet().length, PadBinding.keySlots.length);
  });
}
