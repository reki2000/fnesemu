import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fnesemu/gui/key_handler.dart';
import 'package:fnesemu/gui/pad_input.dart';
import 'package:fnesemu/gui/virtual_pad.dart';
import 'package:fnesemu_core/app_api.dart';

// what the core does with the button is tested in the core (fds_test)
const flipDisk = PadButton('Flip Disk');

/// a core with [flipDisk] as its own function (the R key), and nothing on
/// the east slot (the C key)
class _Controller extends CoreController {
  _Controller() : super((_) {}, (_) {}, (_) {}, Sram());
  @override
  List<PadControl> get controls => const [
        ...PadControl.directions,
        PadControl(PadButton('A'), PadSlot.north),
        PadControl(PadButton('B'), PadSlot.nen),
        PadControl(flipDisk, PadSlot.func1),
        PadControl(PadButton('Start'), PadSlot.start),
        PadControl(PadButton('Select'), PadSlot.select),
      ];
}

void main() {
  testWidgets('R keyboard and touch share the button of the R key',
      (tester) async {
    final controller = _Controller();
    final input = PadInput();
    addTearDown(input.dispose);
    // the core reads the flip key through the input; record its changes
    final events = <String>[];
    input.addListener(() => events
        .add(input.isPressed(0, flipDisk) ? 'down Flip Disk' : 'up Flip Disk'));
    final keys = KeyHandler(controller: controller, input: input);
    HardwareKeyboard.instance.addHandler(keys.handle);
    addTearDown(() => HardwareKeyboard.instance.removeHandler(keys.handle));
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Center(
                child:
                    VirtualPadWidget(controller: controller, input: input)))));
    expect(find.text('Flip Disk'), findsOneWidget);
    expect(find.byKey(const ValueKey('action-key-C')), findsNothing);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyR);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyR);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyR);
    expect(events, ['down Flip Disk', 'up Flip Disk']);

    events.clear();
    await tester.tap(find.byKey(const ValueKey('action-key-R')));
    expect(events, ['down Flip Disk', 'up Flip Disk']);
    await tester.pumpWidget(const SizedBox());
  });
}
