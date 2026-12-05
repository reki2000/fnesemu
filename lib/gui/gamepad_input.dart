import 'dart:async';

import 'package:fnesemu_core/app_api.dart';
import 'package:gamepads/gamepads.dart';

import 'pad_binding.dart';
import 'pad_input.dart';

/// Feeds the connected gamepads into [PadInput], each as its own source.
///
/// The buttons of a standard gamepad are positions ([PadSlot]) and take the
/// buttons the core suggests for them ([PadBinding.gamepadButtons]). A
/// trigger holds its button while pressed beyond the half. The sticks drive
/// the axes of the core; a core without a left stick reads the left stick as
/// its directions, and one without a right stick reads the right stick as
/// the four switches of [PadSlot.rightStickUp] and the others.
class GamepadInput {
  final CoreController controller;
  final PadInput input;
  final Stream<NormalizedGamepadEvent> _events;
  StreamSubscription<NormalizedGamepadEvent>? _subscription;

  var _buttons = <PadSlot, PadButton>{};
  var _leftStick = false;
  var _rightStick = false;

  // the state of each gamepad: the held positions and the axis values
  final _held = <String, Set<PadSlot>>{};
  final _axes = <String, Map<GamepadAxis, double>>{};

  /// a stick inside this distance from the center reads neutral
  static const deadZone = 0.15;

  /// a stick or a trigger beyond this holds a button
  static const threshold = 0.5;

  static const _slots = {
    GamepadButton.a: PadSlot.south,
    GamepadButton.b: PadSlot.east,
    GamepadButton.x: PadSlot.west,
    GamepadButton.y: PadSlot.north,
    GamepadButton.leftBumper: PadSlot.l1,
    GamepadButton.rightBumper: PadSlot.r1,
    GamepadButton.leftTrigger: PadSlot.l2,
    GamepadButton.rightTrigger: PadSlot.r2,
    GamepadButton.leftStick: PadSlot.l3,
    GamepadButton.rightStick: PadSlot.r3,
    GamepadButton.back: PadSlot.select,
    GamepadButton.start: PadSlot.start,
    GamepadButton.dpadUp: PadSlot.up,
    GamepadButton.dpadDown: PadSlot.down,
    GamepadButton.dpadLeft: PadSlot.left,
    GamepadButton.dpadRight: PadSlot.right,
  };

  /// Listens to [events], the gamepads of the platform by default.
  GamepadInput(
      {required this.controller,
      required this.input,
      Stream<NormalizedGamepadEvent>? events})
      : _events = events ?? Gamepads.normalizedEvents {
    init();
  }

  /// Takes the controls of the core; call it when the core changes.
  void init() {
    _buttons = PadBinding.gamepadButtons(controller.controls);
    final axes = controller.axes;
    _leftStick = axes.contains(PadAxis.leftX) || axes.contains(PadAxis.leftY);
    _rightStick =
        axes.contains(PadAxis.rightX) || axes.contains(PadAxis.rightY);
    _held.keys.toList().forEach(_update);
  }

  void start() {
    _subscription ??= _events.listen(_onEvent,
        // a platform without gamepads has nothing to report
        onError: (Object _) {});
  }

  void stop() {
    _subscription?.cancel();
    _subscription = null;
    for (final id in _held.keys) {
      input.setSource((GamepadInput, id), {});
      input.setAxisSource((GamepadInput, id), {});
    }
    _held.clear();
    _axes.clear();
  }

  void _onEvent(NormalizedGamepadEvent e) {
    final held = _held[e.gamepadId] ??= {};
    final axes = _axes[e.gamepadId] ??= {};
    final button = e.button;
    final axis = e.axis;
    if (button != null) {
      final slot = _slots[button];
      if (slot == null) return;
      if (e.value >= threshold) {
        held.add(slot);
      } else {
        held.remove(slot);
      }
    } else if (axis != null) {
      axes[axis] = e.value;
    }
    _update(e.gamepadId);
  }

  void _update(String id) {
    final held = {...?_held[id]};
    final axes = _axes[id] ?? const {};
    double value(GamepadAxis axis) => axes[axis] ?? 0;
    if (value(GamepadAxis.leftTrigger) >= threshold) held.add(PadSlot.l2);
    if (value(GamepadAxis.rightTrigger) >= threshold) held.add(PadSlot.r2);

    // the sticks read up as positive; the core reads up as negative
    final lx = value(GamepadAxis.leftStickX);
    final ly = -value(GamepadAxis.leftStickY);
    final rx = value(GamepadAxis.rightStickX);
    final ry = -value(GamepadAxis.rightStickY);
    void switches(double x, double y, List<PadSlot> slots) {
      if (y <= -threshold) held.add(slots[0]);
      if (x >= threshold) held.add(slots[1]);
      if (y >= threshold) held.add(slots[2]);
      if (x <= -threshold) held.add(slots[3]);
    }

    if (!_leftStick) {
      switches(lx, ly, const [
        PadSlot.up,
        PadSlot.right,
        PadSlot.down,
        PadSlot.left,
      ]);
    }
    if (!_rightStick) {
      switches(rx, ry, const [
        PadSlot.rightStickUp,
        PadSlot.rightStickRight,
        PadSlot.rightStickDown,
        PadSlot.rightStickLeft,
      ]);
    }
    input.setSource((
      GamepadInput,
      id
    ), {
      for (final slot in held)
        if (_buttons[slot] != null) _buttons[slot]!
    });

    double dead(double v) => v.abs() < deadZone ? 0 : v;
    input.setAxisSource(
        (GamepadInput, id),
        {
          if (_leftStick) ...{PadAxis.leftX: dead(lx), PadAxis.leftY: dead(ly)},
          if (_rightStick) ...{
            PadAxis.rightX: dead(rx),
            PadAxis.rightY: dead(ry)
          },
        }..removeWhere((_, v) => v == 0));
  }
}
