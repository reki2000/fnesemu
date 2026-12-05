import 'package:flutter/services.dart';

import 'package:fnesemu_core/app_api.dart';
import 'pad_binding.dart';
import 'pad_input.dart';

/// Maps the keyboard to the controller of the running core.
///
/// The keys are bound to the positions of a generic controller
/// ([PadBinding]), and each core suggests a position for each of its
/// buttons. The analog sticks are driven by IJKL (left) and TFGH (right);
/// for a core without a right stick, TFGH are switches of its buttons.
class KeyHandler {
  final CoreController controller;
  final PadInput input;
  late Map<PhysicalKeyboardKey, PadButton?> _keys;
  late Map<PhysicalKeyboardKey, Map<PadAxis, double>> _axisKeys;

  KeyHandler({required this.controller, required this.input}) {
    init();
  }

  init() {
    final byKey =
        PadBinding.buttonsByKey(controller.controls, controller.axes);
    _keys = {
      ...PadBinding.arrows,
      for (final e in PadBinding.keys.entries)
        if (byKey[e.value] != null) e.key: byKey[e.value],
    };

    // The stick keys, one axis value per key. Only the axes the core
    // exposes are bound.
    _axisKeys = {};
    void bind(PhysicalKeyboardKey key, PadAxis axis, double value) {
      if (controller.axes.contains(axis)) _axisKeys[key] = {axis: value};
    }

    bind(PhysicalKeyboardKey.keyI, PadAxis.leftY, -1);
    bind(PhysicalKeyboardKey.keyK, PadAxis.leftY, 1);
    bind(PhysicalKeyboardKey.keyJ, PadAxis.leftX, -1);
    bind(PhysicalKeyboardKey.keyL, PadAxis.leftX, 1);
    bind(PhysicalKeyboardKey.keyT, PadAxis.rightY, -1);
    bind(PhysicalKeyboardKey.keyG, PadAxis.rightY, 1);
    bind(PhysicalKeyboardKey.keyF, PadAxis.rightX, -1);
    bind(PhysicalKeyboardKey.keyH, PadAxis.rightX, 1);
  }

  bool handle(KeyEvent e) {
    final button = _keys[e.physicalKey];

    if (button != null) {
      if (e is KeyDownEvent) {
        input.setSource(e.physicalKey, {button});
      } else if (e is KeyUpEvent) {
        input.setSource(e.physicalKey, {});
      }
      return true;
    }

    final axisValues = _axisKeys[e.physicalKey];
    if (axisValues != null) {
      if (e is KeyDownEvent) {
        input.setAxisSource(e.physicalKey, axisValues);
      } else if (e is KeyUpEvent) {
        input.setAxisSource(e.physicalKey, {});
      }
      return true;
    }

    return false;
  }
}
