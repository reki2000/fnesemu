import 'package:flutter/services.dart';

import 'package:fnesemu_core/app_api.dart';

/// The default binding of the keyboard to the positions of a generic
/// controller ([PadSlot]). The touch pad shows the same keys with their
/// captions. The face buttons are the rows A S D (north, nne, nen) over
/// Z X C (west, south, east). The analog sticks are not here: IJKL and TFGH
/// drive the axes of the core; a core without a right stick gets TFGH as
/// the four switches of [PadSlot.rightStickUp] and the others.
class PadBinding {
  /// the caption of each bound key and its position
  static const keySlots = <String, PadSlot>{
    '1': PadSlot.l2,
    '2': PadSlot.l3,
    '3': PadSlot.r2,
    '4': PadSlot.r3,
    '5': PadSlot.func3,
    'Q': PadSlot.l1,
    'W': PadSlot.func2,
    'E': PadSlot.r1,
    'R': PadSlot.func1,
    'T': PadSlot.rightStickUp,
    'A': PadSlot.north,
    'S': PadSlot.nne,
    'D': PadSlot.nen,
    'F': PadSlot.rightStickLeft,
    'G': PadSlot.rightStickDown,
    'H': PadSlot.rightStickRight,
    'Z': PadSlot.west,
    'X': PadSlot.south,
    'C': PadSlot.east,
    'Enter': PadSlot.start,
    'Shift': PadSlot.select,
  };

  /// the keys of each caption of [keySlots], and the arrow keys
  static final keys = <PhysicalKeyboardKey, String>{
    PhysicalKeyboardKey.digit1: '1',
    PhysicalKeyboardKey.digit2: '2',
    PhysicalKeyboardKey.digit3: '3',
    PhysicalKeyboardKey.digit4: '4',
    PhysicalKeyboardKey.digit5: '5',
    PhysicalKeyboardKey.keyQ: 'Q',
    PhysicalKeyboardKey.keyW: 'W',
    PhysicalKeyboardKey.keyE: 'E',
    PhysicalKeyboardKey.keyR: 'R',
    PhysicalKeyboardKey.keyT: 'T',
    PhysicalKeyboardKey.keyA: 'A',
    PhysicalKeyboardKey.keyS: 'S',
    PhysicalKeyboardKey.keyD: 'D',
    PhysicalKeyboardKey.keyF: 'F',
    PhysicalKeyboardKey.keyG: 'G',
    PhysicalKeyboardKey.keyH: 'H',
    PhysicalKeyboardKey.keyZ: 'Z',
    PhysicalKeyboardKey.keyX: 'X',
    PhysicalKeyboardKey.keyC: 'C',
    PhysicalKeyboardKey.enter: 'Enter',
    PhysicalKeyboardKey.numpadEnter: 'Enter',
    PhysicalKeyboardKey.shiftLeft: 'Shift',
    PhysicalKeyboardKey.shiftRight: 'Shift',
  };

  static final arrows = <PhysicalKeyboardKey, PadButton>{
    PhysicalKeyboardKey.arrowUp: PadButton.up,
    PhysicalKeyboardKey.arrowDown: PadButton.down,
    PhysicalKeyboardKey.arrowLeft: PadButton.left,
    PhysicalKeyboardKey.arrowRight: PadButton.right,
  };

  /// the right stick keys, which are switches only for a core without a
  /// right stick
  static const rightStickKeys = {'T', 'F', 'G', 'H'};

  /// The button of the core on each key caption.
  static Map<String, PadButton> buttonsByKey(
      List<PadControl> controls, List<PadAxis> axes) {
    final bySlot = {for (final c in controls) c.slot: c.button};
    final rightStick =
        axes.contains(PadAxis.rightX) || axes.contains(PadAxis.rightY);
    return {
      for (final e in keySlots.entries)
        if (bySlot[e.value] != null &&
            !(rightStick && rightStickKeys.contains(e.key)))
          e.key: bySlot[e.value]!,
    };
  }

  /// The button of the core on each position of a standard gamepad, which
  /// has no [PadSlot.nne] and [PadSlot.nen]: those go to the shoulders and
  /// triggers the core leaves free, in the order R1, R2, L1, L2.
  static Map<PadSlot, PadButton> gamepadButtons(List<PadControl> controls) {
    final bySlot = {for (final c in controls) c.slot: c.button};
    final free = [PadSlot.r1, PadSlot.r2, PadSlot.l1, PadSlot.l2]
        .where((slot) => bySlot[slot] == null)
        .iterator;
    for (final extra in [PadSlot.nne, PadSlot.nen]) {
      final button = bySlot.remove(extra);
      if (button != null && free.moveNext()) bySlot[free.current] = button;
    }
    return bySlot;
  }
}
