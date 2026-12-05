import 'package:fnesemu_core/src/core/ss/pad.dart';
import 'package:fnesemu_core/src/pad_button.dart';
import 'package:test/test.dart';

void main() {
  test('the buttons are by position: A B C under X Y Z', () {
    final slots = {for (final c in Pad().controls) c.button.name: c.slot};
    expect(slots['A'], PadSlot.west);
    expect(slots['B'], PadSlot.south);
    expect(slots['C'], PadSlot.east);
    expect(slots['X'], PadSlot.north);
    expect(slots['Y'], PadSlot.nne);
    expect(slots['Z'], PadSlot.nen);
    expect(slots['L'], PadSlot.l1);
    expect(slots['R'], PadSlot.r1);
    expect(slots['Start'], PadSlot.start);
  });

}
