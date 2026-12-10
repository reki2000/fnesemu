import 'dart:math';

import 'package:fnesemu_core/src/core/gc/cpu/gekko.dart';
import 'package:test/test.dart';

import 'gekko_jit_machine.dart';

// Random integer programs run interpreted and recompiled, which must give
// the same registers, clock and memory. r1 and r2 point into the data in
// the two segments of main memory, r3 into the device registers and r4
// holds an aligned index, so that the loads and stores stay mapped; the
// other instructions do not write them.

const _terminator = 0; // unimplemented: stops both CPUs at the same clock

int _d(int op, int rd, int ra, int imm) =>
    op << 26 | rd << 21 | ra << 16 | imm & 0xffff;
int _x(int op, int rd, int ra, int rb, int xo, int rc) =>
    op << 26 | rd << 21 | ra << 16 | rb << 11 | xo << 1 | rc;

class _Generator {
  final Random rng;
  _Generator(this.rng);

  int _dest() => 5 + rng.nextInt(27);
  int _any() => rng.nextInt(32);
  int _base() => 1 + rng.nextInt(3);
  int _bit() => rng.nextInt(2);

  static const _xo = [266, 10, 138, 202, 234, 40, 8, 136, 200, 232, 104];
  static const _muldiv = [235, 491, 459];
  static const _logic = [28, 60, 124, 284, 316, 412, 444, 476, 24, 536, 792];
  static const _crOps = [33, 129, 193, 225, 257, 289, 417, 449];
  static const _loads = [32, 33, 34, 35, 40, 41, 42, 43];
  static const _stores = [36, 37, 38, 39, 44, 45];
  static const _indexed = [
    (23, 4),
    (55, 4),
    (87, 1),
    (119, 1),
    (279, 2),
    (311, 2),
    (343, 2),
    (375, 2),
    (151, 4),
    (183, 4),
    (215, 1),
    (247, 1),
    (407, 2),
    (439, 2),
    (534, 4),
    (790, 2),
    (662, 4),
    (918, 2),
  ];

  int _size(int op) => switch (op) {
        32 || 33 || 36 || 37 => 4,
        34 || 35 || 38 || 39 => 1,
        _ => 2,
      };

  /// A displacement, aligned for [size] except now and then.
  int _disp(int size) {
    final d = rng.nextInt(64) - 32;
    return rng.nextInt(16) == 0 ? d : d & -size;
  }

  int _simm() => switch (rng.nextInt(4)) {
        0 => rng.nextInt(0x10000),
        1 => rng.nextInt(16) - 8,
        2 => [0x7fff, 0x8000, 0xffff, 0][rng.nextInt(4)],
        _ => rng.nextInt(0x200),
      };

  /// One instruction at index [i] of a program of [length].
  int next(int i, int length) {
    switch (rng.nextInt(19)) {
      case 17:
        // floating point loads and stores
        if (rng.nextBool()) {
          final op = 48 + rng.nextInt(8);
          return _d(op, _any(), _base(), _disp(op & 2 != 0 ? 8 : 4));
        }
        final xo =
            const [535, 567, 599, 631, 663, 695, 727, 759, 983][rng.nextInt(9)];
        return _x(31, _any(), _base(), 4, xo, 0);
      case 18:
        // floating point moves, now and then their Rc forms and an
        // arithmetic instruction for the interpreter
        final rc = rng.nextInt(8) == 0 ? 1 : 0;
        return switch (rng.nextInt(5)) {
          0 || 1 => _x(63, _any(), 0, _any(),
              const [40, 72, 136, 264][rng.nextInt(4)], rc),
          2 || 3 => _x(4, _any(), _any(), _any(),
              const [40, 72, 136, 264, 528, 560, 592, 624][rng.nextInt(8)], rc),
          _ => 63 << 26 | _any() << 21 | _any() << 16 | _any() << 11 | 21 << 1,
        };
      case 0:
        return _x(31, _dest(), _any(), _any(), _xo[rng.nextInt(_xo.length)],
                _bit()) |
            _bit() << 10;
      case 1:
        final xo = rng.nextBool()
            ? _muldiv[rng.nextInt(_muldiv.length)]
            : [11, 75][rng.nextInt(2)];
        final oe = xo == 11 || xo == 75 ? 0 : _bit();
        return _x(31, _dest(), _any(), _any(), xo, _bit()) | oe << 10;
      case 2:
        return _x(31, _any(), _dest(), _any(),
            _logic[rng.nextInt(_logic.length)], _bit());
      case 3:
        final xo = [824, 26, 922, 954][rng.nextInt(4)];
        return _x(
            31, _any(), _dest(), xo == 824 ? rng.nextInt(32) : 0, xo, _bit());
      case 4:
        final op = [7, 8, 12, 13, 14, 15][rng.nextInt(6)];
        final ra = op >= 14 && rng.nextInt(4) == 0 ? 0 : _any();
        return _d(op, _dest(), ra, _simm());
      case 5:
        final op = [24, 25, 26, 27, 28, 29][rng.nextInt(6)];
        return _d(op, _any(), _dest(), _simm());
      case 6:
        final op = [20, 21, 23][rng.nextInt(3)];
        return op << 26 |
            _any() << 21 |
            _dest() << 16 |
            _any() << 11 |
            rng.nextInt(32) << 6 |
            rng.nextInt(32) << 1 |
            _bit();
      case 7:
        final crf = rng.nextInt(8);
        return switch (rng.nextInt(4)) {
          0 => _x(31, crf << 2 | rng.nextInt(2), _any(), _any(), 0, 0),
          1 => _x(31, crf << 2, _any(), _any(), 32, 0),
          2 => _d(11, crf << 2, _any(), _simm()),
          _ => _d(10, crf << 2, _any(), _simm()),
        };
      case 8:
        return switch (rng.nextInt(5)) {
          0 => _x(31, _dest(), 0, 0, 19, 0), // mfcr
          1 => 31 << 26 | _any() << 21 | rng.nextInt(256) << 12 | 144 << 1,
          2 => _x(31, rng.nextInt(8) << 2, 0, 0, 512, 0), // mcrxr
          3 => _x(19, rng.nextInt(8) << 2, rng.nextInt(8) << 2, 0, 0, 0),
          _ => _x(19, _any(), _any(), _any(),
              _crOps[rng.nextInt(_crOps.length)], 0),
        };
      case 9:
        final spr = [1, 8, 9][rng.nextInt(3)];
        return rng.nextBool()
            ? _x(31, _dest(), spr & 31, spr >> 5, 339, 0)
            : _x(31, _any(), spr & 31, spr >> 5, 467, 0);
      case 10 || 11:
        final load = rng.nextBool();
        final op = load
            ? _loads[rng.nextInt(_loads.length)]
            : _stores[rng.nextInt(_stores.length)];
        return _d(op, load ? _dest() : _any(), _base(), _disp(_size(op)));
      case 12:
        final (xo, _) = _indexed[rng.nextInt(_indexed.length)];
        final store =
            const [151, 183, 215, 247, 407, 439, 662, 918].contains(xo);
        return _x(31, store ? _any() : _dest(), _base(), 4, xo, 0);
      case 13:
        return switch (rng.nextInt(3)) {
          0 => _d(46, 20 + rng.nextInt(12), _base(), _disp(4)), // lmw
          1 => _d(47, 5 + rng.nextInt(27), _base(), _disp(4)), // stmw
          _ => _x(31, 0, _base(), 4, 1014, 0), // dcbz
        };
      case 14:
        // a forward conditional branch within the program
        final bo = const [4, 12, 20, 0, 2, 8, 10, 16, 18][rng.nextInt(9)];
        final skip = 1 + rng.nextInt(min(6, length - i));
        return 16 << 26 | bo << 21 | _any() << 16 | skip * 4 | _bit();
      case 15:
        // instructions left to the interpreter, and the hints
        return [
          _x(31, _dest(), 272 & 31, 272 >> 5, 339, 0), // mfspr SPRG0
          _x(31, _dest(), 0, 0, 83, 0), // mfmsr
          _x(63, 1, 0, 2, 72, 0), // fmr f1, f2
          _x(31, 0, _base(), 4, 278, 0), // dcbt
          _x(31, 0, 0, 0, 598, 0), // sync
          _x(19, 0, 0, 0, 150, 0), // isync
        ][rng.nextInt(6)];
      default:
        return switch (rng.nextInt(3)) {
          0 => _d(14, _dest(), _any(), _simm()),
          1 => _x(31, _any(), _dest(), _any(), 444, 0),
          _ => _x(31, _dest(), _any(), _any(), 266, 0),
        };
    }
  }

  int value() => switch (rng.nextInt(6)) {
        0 => [0, 1, 0xffffffff, 0x80000000, 0x7fffffff, 32, 31][rng.nextInt(7)],
        1 => rng.nextInt(64),
        _ => rng.nextInt(1 << 32),
      };
}

void _setUp(GekkoMachine m, List<int> program, Random rng, int seed) {
  m.reset();
  m.put(codeBase, program);
  final g = _Generator(Random(seed));
  final cpu = m.cpu;
  for (var i = 0; i < 32; i++) {
    cpu.r[i] = g.value();
  }
  cpu.r[1] = 0x80000000 | dataBase + 0x4000 + (g.rng.nextInt(0x100) << 4);
  cpu.r[2] = 0xc0000000 | dataBase + 0x8000 + (g.rng.nextInt(0x100) << 4);
  cpu.r[3] = 0xcc000100 + (g.rng.nextInt(0x10) << 4);
  cpu.r[4] = g.rng.nextInt(8) << 3;
  cpu.cr = g.value();
  cpu.xer = g.value() & 0xe000007f;
  cpu.lr = g.value();
  cpu.ctr = g.rng.nextInt(4);
  for (var i = Gekko.ps0Word; i < Gekko.stateWords; i += 2) {
    final (low, high) = switch (g.rng.nextInt(6)) {
      0 => (
          g.rng.nextInt(2) << 31,
          [
            0x7ff00000,
            0x7ff80000,
            0xfff00000,
            0x00000001,
            0x80000000
          ][g.rng.nextInt(5)]
        ),
      // values that a single holds
      1 || 2 => (0, 0x38000000 + g.rng.nextInt(0x0fffffff) & 0xffffe000),
      _ => (g.rng.nextInt(1 << 32), g.rng.nextInt(1 << 32)),
    };
    cpu.state[i] = low;
    cpu.state[i + 1] = high;
  }
  // now and then with the FPU unavailable
  if (seed % 8 == 7) cpu.setMsr(cpu.msr & ~0x2000);
  final data = Random(seed ^ 0x5a5a);
  for (var i = 0; i < dataSize; i++) {
    m.bus.ram[dataBase + i] = data.nextInt(256);
  }
  m.bus.unmapped.clear();
}

void _compare(GekkoMachine reference, GekkoMachine compiled, int cases,
    {int length = 48, int seed = 1}) {
  for (var n = 0; n < cases; n++) {
    final rng = Random(seed * 100003 + n);
    final g = _Generator(rng);
    final program = [
      for (var i = 0; i < length; i++) g.next(i, length),
      _terminator,
    ];
    _setUp(reference, program, rng, n);
    _setUp(compiled, program, rng, n);
    reference.run();
    compiled.run();
    final a = reference.snapshot(), b = compiled.snapshot();
    for (var i = 0; i < a.length; i++) {
      expect(b[i], a[i],
          reason: 'case $n: ${snapshotField(i)}\n'
              'program: ${program.map((w) => w.toRadixString(16)).join(' ')}');
    }
  }
}

void main() {
  final reference = GekkoMachine();

  test('reference IR matches the interpreter', () {
    final compiled = GekkoMachine.compiled(native: false)!;
    _compare(reference, compiled, 150);
    expect(compiled.jit!.driver.executedClocks, greaterThan(0));
  });

  test('native code matches the interpreter', () {
    final compiled = GekkoMachine.compiled();
    if (compiled == null) {
      markTestSkipped('no compiled backend on this host');
      return;
    }
    _compare(reference, compiled, 600, seed: 2);
    expect(compiled.jit!.compiledClocks, greaterThan(0));
    compiled.jit!.dispose();
  });
}
