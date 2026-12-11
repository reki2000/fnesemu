@TestOn('vm')
library;

import 'dart:io';

import 'package:fnesemu_core/src/core/gc/gc.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

// A state saved in the middle of a program and loaded into a fresh core
// runs on as the core that saved it: the same image and the same state.

void main() {
  for (final program in ['gxtest', 'irqtest']) {
    for (final jit in [false, true]) {
      test('$program with the JIT ${jit ? 'on' : 'off'} goes on from a state',
          () {
        final dol =
            File('test/core/gc/programs/$program.dol').readAsBytesSync();
        Gc boot() {
          final core = Gc(jit: jit)..setRom(dol);
          addTearDown(core.dispose);
          return core;
        }

        void frames(Gc core, int n) {
          for (var i = 0; i < n; i++) {
            core.runFrame(core.scanlinesInFrame);
          }
        }

        final a = boot();
        frames(a, 3);
        final saved = a.saveState();
        final b = boot()..loadState(saved);
        frames(a, 4);
        frames(b, 4);
        expect(b.imageBuffer().buffer, a.imageBuffer().buffer);
        expect(b.cpu.pc, a.cpu.pc);
        expect(b.cpu.clocks, a.cpu.clocks);
        expect(b.saveState(), a.saveState());
        // a state of another executable does not load
        final other = Gc(jit: jit)
          ..setRom(File('test/core/gc/programs/fputest.dol').readAsBytesSync());
        addTearDown(other.dispose);
        expect(() => other.loadState(saved), throwsA(isA<StateMismatch>()));
      });
    }
  }
}
