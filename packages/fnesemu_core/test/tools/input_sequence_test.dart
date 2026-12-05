// Reads the input sequences of the harnesses.
@TestOn('vm')
library;

import 'package:fnesemu_core/core_factory.dart';
import 'package:fnesemu_core/src/input_sequence.dart';
import 'package:fnesemu_core/src/pad_button.dart';
import 'package:test/test.dart';

List<(int, String, int)> presses(String text, {int origin = 0}) => [
      for (final p in parseInput(text, origin: origin))
        (p.frame, p.button, p.frames)
    ];

void main() {

  test('every button of every core can be written', () {
    for (final system in CoreFactory.systems) {
      final core = CoreFactory.of(system.id);
      addTearDown(core.dispose);
      final names = core.buttons.map((b) => b.name);
      for (final name in names.where((n) => n.isNotEmpty)) {
        expect(presses(quoteButton(name)), [(0, name, 10)],
            reason: '${system.id}: $name');
      }
    }
  });

  test('a pad script holds the buttons and the axes of its frames', () {
    const a = PadButton('A');
    final script = PadScript('( @2 A:3 | @3 ly-:2 "ly+":1 )', [a], [PadAxis.leftY]);
    final seen = <(bool, double)>[];
    for (var f = 0; f < 7; f++) {
      script.step(f);
      seen.add((script.isPressed(0, a), script.axis(0, PadAxis.leftY)));
    }
    expect(seen, [
      (false, 0.0),
      (false, 0.0),
      (true, 0.0),
      (true, -1.0),
      (true, -1.0),
      (false, 1.0),
      (false, 0.0),
    ]);
  });
}
