import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fnesemu/gui/gamepad_input.dart';
import 'package:fnesemu/gui/pad_binding.dart';
import 'package:fnesemu/gui/pad_input.dart';
import 'package:fnesemu_core/app_api.dart';
import 'package:gamepads/gamepads.dart';

class _Controller extends CoreController {
  _Controller(this.controls, this.axes) : super((_) {}, (_) {}, (_) {}, Sram());
  @override
  final List<PadControl> controls;
  @override
  final List<PadAxis> axes;
}

NormalizedGamepadEvent _event(
        {GamepadButton? button, GamepadAxis? axis, required double value}) =>
    NormalizedGamepadEvent(
        gamepadId: 'pad',
        timestamp: 0,
        button: button,
        axis: axis,
        value: value,
        rawEvent: GamepadEvent(
            gamepadId: 'pad',
            timestamp: 0,
            type: KeyType.button,
            key: '',
            value: value));

void main() {
  const a = PadButton('A'), y = PadButton('Y'), z = PadButton('Z');
  const cUp = PadButton('C-up');

  test('nne and nen go to the free shoulders and triggers', () {
    final buttons = PadBinding.gamepadButtons(const [
      PadControl(a, PadSlot.west),
      PadControl(y, PadSlot.nne),
      PadControl(z, PadSlot.nen),
    ]);
    expect(buttons[PadSlot.r1], y);
    expect(buttons[PadSlot.r2], z);
    expect(buttons[PadSlot.nne], isNull);
  });

  test('buttons, triggers and sticks reach the core by position', () async {
    final events = StreamController<NormalizedGamepadEvent>();
    final input = PadInput()..enabled = true;
    addTearDown(input.dispose);
    final gamepad = GamepadInput(
        controller: _Controller(const [
          ...PadControl.directions,
          PadControl(a, PadSlot.south),
          PadControl(z, PadSlot.l2),
          PadControl(cUp, PadSlot.rightStickUp),
        ], const [
          PadAxis.leftX,
          PadAxis.leftY
        ]),
        input: input,
        events: events.stream)
      ..start();
    Future<void> send(NormalizedGamepadEvent e) async {
      events.add(e);
      await Future<void>.delayed(Duration.zero);
    }

    await send(_event(button: GamepadButton.a, value: 1));
    expect(input.pressed, {a});
    await send(_event(axis: GamepadAxis.leftTrigger, value: 0.8));
    expect(input.pressed, {a, z});
    await send(_event(axis: GamepadAxis.rightStickY, value: 0.9));
    expect(input.pressed, {a, z, cUp});
    // the left stick is the core's stick: up is negative for the core
    await send(_event(axis: GamepadAxis.leftStickY, value: 0.6));
    expect(input.axes, {PadAxis.leftY: -0.6});
    await send(_event(axis: GamepadAxis.leftStickY, value: 0.1));
    expect(input.axes, isEmpty);
    expect(input.pressed.contains(PadButton.up), isFalse);

    gamepad.stop();
    expect(input.pressed, isEmpty);
    await events.close();
  });

  test('a core without a stick reads the left stick as its directions',
      () async {
    final events = StreamController<NormalizedGamepadEvent>();
    final input = PadInput()..enabled = true;
    addTearDown(input.dispose);
    final gamepad = GamepadInput(
        controller: _Controller(PadControl.directions, const []),
        input: input,
        events: events.stream)
      ..start();
    events.add(_event(axis: GamepadAxis.leftStickX, value: -0.7));
    await Future<void>.delayed(Duration.zero);
    expect(input.pressed, {PadButton.left});
    expect(input.axes, isEmpty);
    gamepad.stop();
    await events.close();
  });
}
