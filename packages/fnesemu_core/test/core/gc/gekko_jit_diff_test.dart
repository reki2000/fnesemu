import 'dart:math';
import 'dart:typed_data';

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

  /// The rest of a sequence that [next] has begun.
  final _queue = <int>[];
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
    if (_queue.isNotEmpty) return _queue.removeAt(0);
    switch (rng.nextInt(20)) {
      case 19 when i + 7 <= length && rng.nextBool():
        // rfi to the next instruction, with an MSR in SRR1 that changes
        // EE and RI (compiled) or FP too (left to the interpreter)
        final rd = _dest(), target = codeBase + (i + 7) * 4;
        _queue.addAll([
          _d(26, rd, rd, rng.nextInt(4) == 0 ? 0x2002 : 0x8002), // xori
          _x(31, rd, 27, 0, 467, 0), // mtspr srr1
          _d(15, rd, 0, target >> 16), // lis
          _d(24, rd, rd, target & 0xffff), // ori
          _x(31, rd, 26, 0, 467, 0), // mtspr srr0
          0x4c000064, // rfi
        ]);
        return _x(31, rd, 0, 0, 83, 0); // mfmsr
      case 19:
        // mfmsr, a change of MSR[EE] (compiled) or of MSR[FP] (left to the
        // interpreter) and mtmsr
        final rd = _dest();
        _queue.addAll([
          _d(26, rd, rd, const [0x2000, 0x8000, 0x8002, 0x0002][rng.nextInt(4)]),
          _x(31, rd, 0, 0, 146, 0), // mtmsr
        ]);
        return _x(31, rd, 0, 0, 83, 0); // mfmsr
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
        final spr = [1, 8, 9, 26, 27][rng.nextInt(5)];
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
          _x(31, _dest(), 0, 0, 83, 0), // mfmsr (compiled)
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
  // the device registers, or the write-gather pipe
  cpu.r[3] = (g.rng.nextBool() ? 0xcc000100 : 0xcc008040) +
      (g.rng.nextInt(0x10) << 4);
  cpu.r[4] = g.rng.nextInt(8) << 3;
  cpu.cr = g.value();
  cpu.xer = g.value() & 0xe000007f;
  cpu.lr = g.value();
  cpu.ctr = g.rng.nextInt(4);
  cpu.state[Gekko.srr0Word] = g.value();
  cpu.state[Gekko.srr1Word] = g.value();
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
    {int length = 48, int seed = 1, bool pipeSites = false}) {
  for (var n = 0; n < cases; n++) {
    final rng = Random(seed * 100003 + n);
    final g = _Generator(rng);
    final program = [
      for (var i = 0; i < length; i++) g.next(i, length),
      _terminator,
    ];
    _setUp(reference, program, rng, n);
    _setUp(compiled, program, rng, n);
    if (pipeSites) {
      // every store takes the path of a store to the pipe,
      compiled.jit!.pipeSites
          .addAll([for (var i = 0; i < program.length; i++) codeBase + i * 4]);
      // and every load one of a device register, of the page of the
      // command processor or of the pipe
      compiled.jit!.deviceLoadSites.addAll({
        for (var i = 0; i < program.length; i++)
          codeBase + i * 4: i.isEven ? 0x8c000000 : 0x8c008000,
      });
    }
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

// Random floating point and paired-single programs: the operands are
// finite doubles, singles, integers, zeros and denormals, now and then an
// infinity or a NaN, and the GQRs hold random types and scales, so that
// the compiled arithmetic, the FPSCR updates and the quantization meet
// the interpreter, and the blocks leave where they must.

int _a(int op, int d, int a, int b, int c, int xo, int rc) =>
    op << 26 | d << 21 | a << 16 | b << 11 | c << 6 | xo << 1 | rc;

class _FloatGenerator {
  final Random rng;
  _FloatGenerator(this.rng);

  int _f() => rng.nextInt(32);
  int _rc() => rng.nextInt(4) == 0 ? 1 : 0;

  static const _single = [18, 20, 21, 24, 25, 28, 29, 30, 31];
  static const _double = [18, 20, 21, 23, 25, 26, 28, 29, 30, 31];
  static const _paired = [
    10, 11, 12, 13, 14, 15, 18, 20, 21, 23, 24, 25, 26, 28, 29, 30, 31 //
  ];
  static const _pairedX = [
    0, 32, 64, 96, 40, 72, 136, 264, 528, 560, 592, 624 //
  ];
  static const _doubleX = [0, 32, 12, 14, 15, 40, 72, 136, 264, 583];

  /// A 12-bit displacement from r1 or r2, aligned to words mostly.
  int _psq(int op, {bool indexed = false}) {
    final w = rng.nextInt(3) == 0 ? 1 : 0, i = rng.nextInt(8);
    final ra = 1 + rng.nextInt(2);
    if (indexed) {
      final xo = op == 0 ? 6 : 7;
      final update = rng.nextInt(4) == 0 ? 32 : 0;
      return 4 << 26 |
          _f() << 21 |
          ra << 16 |
          4 << 11 |
          w << 10 |
          i << 7 |
          (xo | update) << 1;
    }
    final d = (rng.nextInt(64) - 32) & (rng.nextInt(8) == 0 ? -1 : -4);
    return op << 26 | _f() << 21 | ra << 16 | w << 15 | i << 12 | d & 0xfff;
  }

  int next() {
    switch (rng.nextInt(16)) {
      case 0 || 1:
        return _a(59, _f(), _f(), _f(), _f(),
            _single[rng.nextInt(_single.length)], _rc());
      case 2 || 3:
        return _a(63, _f(), _f(), _f(), _f(),
            _double[rng.nextInt(_double.length)], _rc());
      case 4:
        final xo = _doubleX[rng.nextInt(_doubleX.length)];
        final rc = xo == 0 || xo == 32 ? 0 : _rc();
        final d = xo == 0 || xo == 32 ? rng.nextInt(8) << 2 : _f();
        return _x(63, d, _f(), _f(), xo, rc);
      case 5 || 6 || 7:
        return _a(4, _f(), _f(), _f(), _f(),
            _paired[rng.nextInt(_paired.length)], _rc());
      case 8:
        final xo = _pairedX[rng.nextInt(_pairedX.length)];
        final compare = xo & 0x1f == 0 && xo < 128;
        final d = compare ? rng.nextInt(8) << 2 : _f();
        return _x(4, d, _f(), _f(), xo, compare ? 0 : _rc());
      case 9 || 10:
        return _psq(rng.nextBool() ? 56 : 60);
      case 11:
        return _psq(rng.nextBool() ? 57 : 61);
      case 12:
        return _psq(rng.nextInt(2) * 1, indexed: true);
      case 13:
        // a GQR from a register, now and then
        if (rng.nextInt(3) == 0) {
          final spr = 912 + rng.nextInt(8);
          return _x(31, 20 + rng.nextInt(4), spr & 31, spr >> 5, 467, 0);
        }
        return _x(31, 5 + rng.nextInt(10), 0, 0, 19, 0); // mfcr
      case 14:
        // the loads and stores of floating point
        final op = 48 + rng.nextInt(8);
        return _d(op, _f(), 1 + rng.nextInt(2), (rng.nextInt(64) - 32) & -8);
      default:
        // a forward conditional branch on a CR bit
        final bo = const [4, 12][rng.nextInt(2)];
        return 16 << 26 | bo << 21 | rng.nextInt(32) << 16 | 8;
    }
  }

  /// The bits of a double operand.
  (int, int) operand() {
    switch (rng.nextInt(16)) {
      case 0:
        // an infinity, a NaN or a denormal
        return (
          [0, 1, 0, rng.nextInt(1 << 32)][rng.nextInt(4)],
          [0x7ff00000, 0xfff00000, 0x7ff80000, 0x00000001, 0x800fffff]
              [rng.nextInt(5)]
        );
      case 1:
        return (0, [0, 0x80000000][rng.nextInt(2)]);
      case 2 || 3 || 4:
        // an integer value
        final v = rng.nextInt(512) - 256;
        final d = ByteData(8)..setFloat64(0, v.toDouble());
        return (d.getUint32(4), d.getUint32(0));
      case 5:
        // large or small, to overflow or underflow a single
        final e = rng.nextBool() ? 0x47e00000 : 0x36a00000;
        return (
          rng.nextInt(1 << 32),
          (e + (rng.nextInt(0x40) << 20)) | rng.nextInt(0x100000) |
              rng.nextInt(2) << 31
        );
      case 6 || 7 || 8 || 9 || 10:
        // a single in a double
        final f = ByteData(8)
          ..setFloat32(
              0, (rng.nextDouble() - 0.5) * pow(2, rng.nextInt(40) - 20));
        final d = ByteData(8)..setFloat64(0, f.getFloat32(0));
        return (d.getUint32(4), d.getUint32(0));
      default:
        final d = ByteData(8)
          ..setFloat64(
              0, (rng.nextDouble() - 0.5) * pow(2, rng.nextInt(80) - 40));
        return (d.getUint32(4), d.getUint32(0));
    }
  }

  /// A GQR with a random load and store type and scale; 1 in 16 types is
  /// one that stops the interpreter.
  int gqr() {
    int type() => rng.nextInt(16) == 0
        ? 1 + rng.nextInt(3)
        : const [0, 4, 5, 6, 7][rng.nextInt(5)];
    return rng.nextInt(64) << 24 |
        type() << 16 |
        rng.nextInt(64) << 8 |
        type();
  }
}

void _setUpFloat(GekkoMachine m, List<int> program, int seed) {
  m.reset();
  m.put(codeBase, program);
  final g = _FloatGenerator(Random(seed));
  final cpu = m.cpu;
  for (var i = 0; i < 32; i++) {
    cpu.r[i] = g.rng.nextInt(1 << 32);
  }
  cpu.r[1] = 0x80000000 | dataBase + 0x4000 + (g.rng.nextInt(0x100) << 4);
  cpu.r[2] = 0xc0000000 | dataBase + 0x8000 + (g.rng.nextInt(0x100) << 4);
  cpu.r[4] = g.rng.nextInt(8) << 2;
  for (var i = 20; i < 24; i++) {
    cpu.r[i] = g.gqr();
  }
  cpu.cr = g.rng.nextInt(1 << 32);
  // the rounding mode is nearest mostly; the exception bits are random
  cpu.fpscr = g.rng.nextInt(1 << 32) & 0xfffff7f8 |
      (g.rng.nextInt(4) == 0 ? g.rng.nextInt(4) : 0);
  for (var i = 0; i < 8; i++) {
    cpu.gqr[i] = g.gqr();
  }
  for (var i = Gekko.ps0Word; i < Gekko.gqrWord; i += 2) {
    final (low, high) = g.operand();
    cpu.state[i] = low;
    cpu.state[i + 1] = high;
  }
  final data = Random(seed ^ 0x3c3c);
  final ram = m.bus.ram;
  for (var i = 0; i < dataSize; i += 4) {
    // singles and small integers mostly, as the quantized loads read them
    final (low, high) = g.operand();
    final word = switch (data.nextInt(4)) {
      0 => data.nextInt(1 << 32),
      1 => data.nextInt(0x100) * 0x01010101,
      _ => (ByteData(8)
            ..setUint32(0, high)
            ..setUint32(4, low)
            ..setFloat32(0, (ByteData(8)
                  ..setUint32(0, high)
                  ..setUint32(4, low))
                .getFloat64(0)))
          .getUint32(0),
    };
    ram[dataBase + i] = word >> 24;
    ram[dataBase + i + 1] = word >> 16 & 0xff;
    ram[dataBase + i + 2] = word >> 8 & 0xff;
    ram[dataBase + i + 3] = word & 0xff;
  }
  m.bus.unmapped.clear();
}

/// Returns the clocks of all cases and the part of them that compiled
/// code ran.
(int, int) _compareFloat(
    GekkoMachine reference, GekkoMachine compiled, int cases,
    {int length = 40, int seed = 1}) {
  var clocks = 0, compiledClocks = 0;
  for (var n = 0; n < cases; n++) {
    final g = _FloatGenerator(Random(seed * 100019 + n));
    final program = [
      for (var i = 0; i < length; i++) g.next(),
      for (var i = 0; i < 16; i++) _terminator,
    ];
    _setUpFloat(reference, program, n);
    _setUpFloat(compiled, program, n);
    reference.run();
    compiled.run();
    clocks += compiled.cpu.clocks;
    compiledClocks += compiled.jit!.driver.executedClocks;
    final a = reference.snapshot(), b = compiled.snapshot();
    for (var i = 0; i < a.length; i++) {
      expect(b[i], a[i],
          reason: 'case $n: ${snapshotField(i)}\n'
              'program: ${program.map((w) => w.toRadixString(16)).join(' ')}');
    }
  }
  return (clocks, compiledClocks);
}

void main() {
  final reference = GekkoMachine();

  test('reference IR matches the interpreter', () {
    final compiled = GekkoMachine.compiled(native: false)!;
    _compare(reference, compiled, 150);
    expect(compiled.jit!.driver.executedClocks, greaterThan(0));
  });

  test('pipe stores of reference IR match the interpreter', () {
    final compiled = GekkoMachine.compiled(native: false)!;
    _compare(reference, compiled, 150, seed: 5, pipeSites: true);
  });

  test('pipe stores of native code match the interpreter', () {
    final compiled = GekkoMachine.compiled();
    if (compiled == null) {
      markTestSkipped('no compiled backend on this host');
      return;
    }
    _compare(reference, compiled, 600, seed: 6, pipeSites: true);
    compiled.jit!.dispose();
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

  test('reference IR matches the interpreter in floating point', () {
    final compiled = GekkoMachine.compiled(native: false)!;
    final (clocks, compiledClocks) =
        _compareFloat(reference, compiled, 200, seed: 3);
    expect(compiledClocks, greaterThan(clocks ~/ 2));
  });

  test('native code matches the interpreter in floating point', () {
    final compiled = GekkoMachine.compiled();
    if (compiled == null) {
      markTestSkipped('no compiled backend on this host');
      return;
    }
    final (clocks, compiledClocks) =
        _compareFloat(reference, compiled, 1000, seed: 4);
    // most of the instructions run compiled
    expect(compiledClocks, greaterThan(clocks ~/ 2));
    compiled.jit!.dispose();
  });
}
