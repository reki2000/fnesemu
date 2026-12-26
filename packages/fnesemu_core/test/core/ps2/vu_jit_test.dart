import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/ps2/jit/vu_context.dart';
import 'package:fnesemu_core/src/core/ps2/jit/vu_jit.dart';
import 'package:fnesemu_core/src/core/ps2/jit/vu_translator.dart';
import 'package:fnesemu_core/src/core/ps2/vu.dart';
import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:test/test.dart';

import '../../support/rounds.dart';

const _upperNop = 0x000002ff, _lowerNop = 0x8000033c;

/// Random micro programs: a loop over random pairs that the recompiler
/// translates, with a few that it leaves to the interpreter, and the end.
final class _Program {
  final Random rnd;
  final pairs = <(int, int)>[];

  _Program(this.rnd);

  int _reg() => rnd.nextInt(8) == 0 ? 0 : 1 + rnd.nextInt(31);
  int _vi() => rnd.nextInt(14); // vi14 is the loop counter, vi15 a base
  int _mask() => 1 + rnd.nextInt(15);

  int _upper() {
    final mask = _mask(), fd = _reg(), fs = _reg(), ft = _reg();
    final base = mask << 21 | ft << 16 | fs << 11 | fd << 6;
    switch (rnd.nextInt(10)) {
      case 0:
        return _upperNop;
      case < 5:
        return base | rnd.nextInt(0x30);
      case < 9:
        return base & ~(31 << 6) |
            (rnd.nextInt(12) << 6) |
            0x3c |
            rnd.nextInt(4);
      default:
        // an upper opcode that the recompiler leaves out
        return base | (0x30 + rnd.nextInt(12));
    }
  }

  int _special(int sub, int col, {int it = 0, int fs = 0, int mask = 0}) =>
      0x80000000 | mask << 21 | it << 16 | fs << 11 | sub << 6 | 0x3c | col;

  int _lower() {
    final mask = _mask(), it = _reg(), fs = _reg();
    final imm = rnd.nextInt(0x800);
    int op(int code, {int t = 0, int s = 0, int m = 0, int i = 0}) =>
        code << 25 | m << 21 | t << 16 | s << 11 | (i & 0x7ff);
    switch (rnd.nextInt(24)) {
      case 0:
        return _lowerNop;
      case 1:
        return op(0x00, t: it, s: 15, m: mask, i: rnd.nextInt(64)); // LQ
      case 2:
        return op(0x01, t: 15, s: fs, m: mask, i: rnd.nextInt(64)); // SQ
      case 3:
        return op(rnd.nextBool() ? 0x04 : 0x05,
            t: _vi(), s: 15, m: mask, i: rnd.nextInt(64)); // ILW, ISW
      case 4:
        return op(rnd.nextBool() ? 0x08 : 0x09,
            t: _vi(), s: _vi(), m: rnd.nextInt(16), i: imm); // IADDIU
      case 5 || 6:
        // the flag instructions
        final code = const [
          0x10,
          0x11,
          0x12,
          0x13,
          0x14,
          0x15,
          0x16,
          0x17,
          0x18,
          0x1a,
          0x1b,
          0x1c,
        ][rnd.nextInt(12)];
        final value = rnd.nextInt(1 << 21);
        return code << 25 |
            (value & ~(31 << 16 | 15 << 11)) |
            _vi() << 11 |
            _vi() << 16;
      case 7:
        // IADD, ISUB, IADDI, IAND, IOR
        final funct = const [0x30, 0x31, 0x32, 0x34, 0x35][rnd.nextInt(5)];
        return 0x40 << 25 |
            _vi() << 16 |
            _vi() << 11 |
            (funct == 0x32 ? rnd.nextInt(32) : _vi()) << 6 |
            funct;
      case 8:
        // MOVE, MR32, MTIR, MFIR
        final (sub, col) =
            const [(0x0c, 0), (0x0c, 1), (0x0f, 0), (0x0f, 1)][rnd.nextInt(4)];
        return _special(sub, col,
            it: it,
            fs: col == 1 && sub == 0x0f ? _vi() : fs,
            mask: sub == 0x0f && col == 0 ? rnd.nextInt(4) << 0 : mask);
      case 9:
        // LQI, SQI, LQD, SQD with vi15 as the address
        final col = rnd.nextInt(4);
        final load = col == 0 || col == 2;
        return _special(0x0d, col,
            it: load ? it : 15, fs: load ? 15 : fs, mask: mask);
      case 10 || 11:
        // DIV, SQRT, RSQRT, WAITQ
        final col = rnd.nextInt(4);
        return _special(0x0e, col, it: it, fs: fs, mask: rnd.nextInt(16));
      case 12:
        // ILWR, ISWR
        return _special(0x0f, 2 + rnd.nextInt(2),
            it: _vi(), fs: 15, mask: mask);
      case 13:
        // RNEXT, RGET, RINIT, RXOR
        return _special(0x10, rnd.nextInt(4), it: it, fs: fs, mask: mask);
      case 14:
        // MFP, WAITP
        return rnd.nextBool()
            ? _special(0x19, 0, it: it, mask: mask)
            : _special(0x1e, 3);
      case 15 || 16:
        // the EFU, with the operations the recompiler leaves out
        final code = 0x70 + rnd.nextInt(16);
        return _special(code >> 2, code & 3, fs: fs, mask: rnd.nextInt(4) << 0);
      case 17:
        // XTOP, XITOP
        return _special(0x1a, rnd.nextInt(2), it: _vi());
      case 18:
        // XGKICK
        return _special(0x1b, 0, fs: _vi());
      default:
        return _lowerNop;
    }
  }

  int _float() {
    switch (rnd.nextInt(8)) {
      case 0:
        return rnd.nextBool() ? 0 : 0x80000000;
      case 1:
        return rnd.nextInt(0x800000) | (rnd.nextBool() ? 0x80000000 : 0);
      case 2:
        return 0x7f000000 | rnd.nextInt(0x1000000);
      case 3:
        return rnd.nextInt(1 << 32);
      default:
        // moderate values
        return (rnd.nextBool() ? 0x80000000 : 0) |
            (120 + rnd.nextInt(16)) << 23 |
            rnd.nextInt(0x800000);
    }
  }

  void build(int body) {
    // vi14 counts the loop down from 3
    pairs.add((0x08 << 25 | 14 << 16 | 3, _upperNop));
    final start = pairs.length;
    for (var n = 0; n < body; n++) {
      final iBit = rnd.nextInt(10) == 0;
      final lower = iBit ? _float() : _lower();
      pairs.add((lower, _upper() | (iBit ? 1 << 31 : 0)));
      if (!iBit && rnd.nextInt(12) == 0) {
        // a forward branch over the next pair
        final cond = const [
          0x20,
          0x21,
          0x28,
          0x29,
          0x2c,
          0x2d,
          0x2e,
          0x2f
        ][rnd.nextInt(8)];
        final link = cond == 0x21 ? _vi() : 0;
        pairs.add((
          cond << 25 | (cond == 0x21 ? link : _vi()) << 16 | _vi() << 11 | 2,
          _upper()
        ));
        pairs.add((_lower(), _upper())); // the delay slot
        pairs.add((_lower(), _upper())); // skipped when taken
      }
    }
    // ISUBIU vi14, vi14, 1; IBNE vi14, vi0, start; delay
    pairs.add((0x09 << 25 | 14 << 16 | 14 << 11 | 1, _upperNop));
    final offset = start - (pairs.length + 1);
    pairs.add((0x29 << 25 | 14 << 16 | (offset & 0x7ff), _upperNop));
    pairs.add((_lowerNop, _upperNop));
    pairs.add((_lowerNop, _upperNop | 1 << 30));
    pairs.add((_lowerNop, _upperNop));
  }
}

/// whether the micro memory of [vu] holds an instruction that reads the
/// status flag; without one, compiled VU1 code keeps no sticky FMAC bits
bool _readsStatus(Vu vu) {
  for (var w = 0; w < vu.microWords; w += 2) {
    if (VuTranslator.readsStatus(vu.readMicro(w), vu.readMicro(w + 1))) return true;
  }
  return false;
}

/// the observable state of [vu] after a program, with the XGKICKs, by
/// name
Map<String, Object> _state(Vu vu, List<String> kicks) => {
      'pc': vu.pc,
      'cycles': vu.cycles,
      'i': vu.i,
      'q': vu.q,
      'p': vu.p,
      'r': vu.r,
      'mac': vu.mac,
      'status':
          vu.index == 0 || _readsStatus(vu) ? vu.status : vu.status & ~0x3c0,
      'clip': vu.clip,
      for (var n = 0; n < 128; n++) 'vf${n >> 2}.${'xyzw'[n & 3]}': vu.vf[n],
      for (var n = 0; n < 16; n++) 'vi$n': vu.vi[n],
      for (var n = 0; n < 4; n++) 'acc$n': vu.acc[n],
      for (var n = 0; n < vu.data.length; n++) 'data$n': vu.data[n],
      'kicks': kicks.join(','),
    };

/// The [ready] cycles that a next pair of [vu] can wait for, as compiled
/// code does not keep those that have passed.
List<int> _waiting(Vu vu, List<int> ready) =>
    [for (final cycle in ready) max(cycle, vu.cycles)];

/// the entries of [got] that differ from [expected]
List<String> _differences(
        Map<String, Object> got, Map<String, Object> expected) =>
    [
      for (final key in expected.keys)
        if (got[key] != expected[key])
          '$key ${got[key] is int ? (got[key] as int).toRadixString(16) : got[key]} '
              'instead of ${expected[key] is int ? (expected[key] as int).toRadixString(16) : expected[key]}'
    ];

void _load(Vu vu, _Program program, Uint32List data, Uint32List vf,
    List<int> vi, List<String> kicks,
    {bool clear = true}) {
  for (var w = 0; clear && w < vu.microWords; w++) {
    vu.writeMicro(w, 0);
  }
  for (var n = 0; n < program.pairs.length; n++) {
    vu.writeMicro(n * 2, program.pairs[n].$1);
    vu.writeMicro(n * 2 + 1, program.pairs[n].$2);
  }
  vu.data.setAll(0, data.sublist(0, vu.data.length));
  vu.vf.setAll(4, vf.sublist(4));
  for (var n = 1; n < 16; n++) {
    vu.vi[n] = vi[n];
  }
  vu.top = () => 0x123;
  vu.itop = () => 0x2a5;
  vu.onXgkick = (q) {
    var h = 0;
    for (var n = 0; n < 16; n++) {
      h = (h * 31 + vu.data[(q * 4 + n) & (vu.data.length - 1)]) & 0xffffffff;
    }
    kicks.add('$q:$h');
  };
}

/// Compares VU [index] compiled with the interpreter. The compiled VU0
/// keeps its registers in buffers of its own, as with the EE recompiler.
void _compare(int seed, {required bool native, int index = 1}) {
  final jit =
      VuJit.create(exact: true, index: index, native: native, compileThreshold: 1);
  if (jit == null) {
    markTestSkipped('no recompiler on this host');
    return;
  }
  final rnd = Random(seed);
  final program = _Program(rnd)..build(4 + rnd.nextInt(24));
  final data =
      Uint32List.fromList([for (var n = 0; n < 4096; n++) program._float()]);
  final vf =
      Uint32List.fromList([for (var n = 0; n < 128; n++) program._float()]);
  final vi = [for (var n = 0; n < 16; n++) rnd.nextInt(0x10000)];
  vi[15] = rnd.nextInt(1024);
  final reference = Vu(index);
  final Vu compiled;
  if (index == 1) {
    compiled = jit.newVu();
  } else {
    compiled =
        Vu(0, micro: jit.micro, data: jit.data, vfReady: jit.ready);
    jit.attach(compiled);
  }
  final referenceKicks = <String>[], compiledKicks = <String>[];
  _load(reference, program, data, vf, vi, referenceKicks);
  _load(compiled, program, data, vf, vi, compiledKicks);
  // the second run uses the blocks that the first one compiled
  for (var run = 0; run < 2; run++) {
    reference.start(0);
    compiled.start(0);
    expect(
        _differences(
            _state(compiled, compiledKicks), _state(reference, referenceKicks)),
        isEmpty,
        reason: 'seed $seed, run $run');
  }
  // Another program over the first keeps its first pair, so only the
  // guards of the changed pairs catch it.
  if (index == 1 && !_readsStatus(compiled)) {
    reference.status &= ~0x3c0;
    compiled.status &= ~0x3c0;
  }
  final other = _Program(rnd)..build(4 + rnd.nextInt(24));
  _load(reference, other, data, vf, vi, referenceKicks, clear: false);
  _load(compiled, other, data, vf, vi, compiledKicks, clear: false);
  reference.start(0);
  compiled.start(0);
  expect(
      _differences(
          _state(compiled, compiledKicks), _state(reference, referenceKicks)),
      isEmpty,
      reason: 'seed $seed, rewritten');
  jit.dispose();
}

void _writePairs(Vu vu, List<(int, int)> pairs) {
  for (final (i, (lo, hi)) in pairs.indexed) {
    vu.writeMicro(i * 2, lo);
    vu.writeMicro(i * 2 + 1, hi);
  }
}

void main() {
  group('the state that an exit leaves out', () {
    const addX = 8 << 21 | 2 << 16 | 1 << 11 | 1 << 6 | 0x28; // vf1.x
    const readX = 8 << 21 | 1 << 11 | 3 << 6 | 0x28; // vf3.x = vf1.x + 0
    const addY = 4 << 21 | 2 << 16 | 2 << 11 | 4 << 6 | 0x28; // vf4.y
    const nop = (_lowerNop, _upperNop);
    const end = [(_lowerNop, _upperNop | 1 << 30), nop];
    (int, int) fmor(int vi) => (0x1b << 25 | vi << 16, _upperNop);
    (int, int) branch(int offset, {int op = 0x20, int upper = _upperNop}) =>
        (op << 25 | (offset & 0x7ff), upper);

    /// Runs the [programs] one after another, each from [starts], on the
    /// interpreter and compiled, and compares them after each.
    void check(List<List<(int, int)>> programs, [List<int>? starts]) {
      final jit = VuJit.create(exact: true, compileThreshold: 1);
      if (jit == null) {
        markTestSkipped('no recompiler on this host');
        return;
      }
      addTearDown(jit.dispose);
      final reference = Vu(1), compiled = jit.newVu();
      for (final vu in [reference, compiled]) {
        vu.vf.setAll(4, [0x3f800000, 0x3f800000, 0x3f800000, 0x3f800000]);
        vu.vf.setAll(8, [0xbf800000, 0x40000000, 0, 0]);
      }
      for (final (n, pairs) in programs.indexed) {
        for (final vu in [reference, compiled]) {
          _writePairs(vu, pairs);
          vu.start(starts?[n] ?? 0);
        }
        expect(_differences(_state(compiled, []), _state(reference, [])),
            isEmpty,
            reason: 'program $n');
      }
    }

    test('is there after the micro memory changed many times', () {
      // the first block ends at a pair that is left to the interpreter, and
      // stays while the pairs after that one change
      List<(int, int)> program(List<(int, int)> after) => [
            (_lowerNop, addX),
            (_lowerNop, 0x30),
            ...after,
            ...end,
          ];
      check([
        for (var n = 0; n < 100; n++)
          program([
            (_lowerNop, addY),
            nop,
            nop,
            nop,
            (0x08 << 25 | 2 << 16 | n, _upperNop), // IADDIU vi2, vi0, n
          ]),
        program([nop, nop, nop, fmor(1), nop]),
        program([(_lowerNop, readX), nop, fmor(1), nop, nop]),
      ]);
    });

    test('is there after a branch with the end bit', () {
      check([
        [
          branch(1),
          (_lowerNop, addX),
          branch(8, upper: _upperNop | 1 << 30),
          nop,
          for (var n = 0; n < 12; n++) nop,
          (_lowerNop, readX),
          ...end,
        ],
        [],
      ], [0, 16]);
    });

    test('is there for a branch in a delay slot', () {
      check([
        [
          branch(1),
          (_lowerNop, addX),
          branch(3), // to 6
          branch(6), // to 10
          nop,
          nop,
          nop, // 6
          (_lowerNop, addY),
          nop,
          nop,
          nop, // 10
          fmor(1),
          (_lowerNop, readX),
          ...end,
        ],
      ]);
    });

    test('is there after a reserved branch code', () {
      check([
        [
          branch(1),
          (_lowerNop, addX),
          branch(20, op: 0x22),
          nop,
          (_lowerNop, readX),
          fmor(1),
          ...end,
          for (var n = 0; n < 15; n++) (_lowerNop, addY),
          ...end,
        ],
      ]);
    });
  });

  for (final native in [false, true]) {
    test('static branches carry link and delay slot values ($native)', () {
      final jit = VuJit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) {
        markTestSkipped('no recompiler on this host');
        return;
      }
      addTearDown(jit.dispose);
      final reference = Vu(1), compiled = jit.newVu();
      final blocks = <IrBlock>[];
      jit.driver.onInstall = blocks.add;
      const pairs = [
        (0x21 << 25 | 6 << 16 | 3, _upperNop), // BAL to pair 4
        (0x08 << 25 | 7 << 16 | 6 << 11 | 1, _upperNop),
        (_lowerNop, 0x30),
        (_lowerNop, _upperNop),
        (0x20 << 25 | 3, _upperNop), // B to pair 8
        (0x08 << 25 | 8 << 16 | 7 << 11 | 1, _upperNop),
        (_lowerNop, 0x30),
        (_lowerNop, _upperNop),
        (0x08 << 25 | 9 << 16 | 8 << 11 | 1, _upperNop | 1 << 30),
        (_lowerNop, _upperNop),
      ];
      for (final vu in [reference, compiled]) {
        _writePairs(vu, pairs);
        vu.start(0);
      }
      final block = blocks.single;
      expect(block.cost, 6);
      expect(block.term, isA<IrExitTerm>());
      expect(block.guards.map((g) => g.addr), unorderedEquals([
        for (final pair in [0, 1, 4, 5, 8, 9]) ...[
          VuJit.microBase + pair * 8,
          VuJit.microBase + pair * 8 + 4,
        ],
      ]));
      expect(compiled.vi.sublist(6, 10), [2, 3, 4, 5]);
      expect(_differences(_state(compiled, []), _state(reference, [])), isEmpty);

      // Force the old tag so only the guards can detect a changed target.
      compiled.writeMicro(8 * 2, pairs[8].$1 ^ 1);
      jit.rt.ctx[JitCtx.budget] = 1;
      expect(jit.rt.run(0, block.tag), JitReason.invalid);
      expect(jit.rt.exitPc, 0);
    });

    test('overwritten MAC flags still contribute sticky status ($native)', () {
      final jit = VuJit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) {
        markTestSkipped('no recompiler on this host');
        return;
      }
      addTearDown(jit.dispose);
      final reference = Vu(1), compiled = jit.newVu();
      int readStatus(int vi) => 0x16 << 25 | 1 << 21 | vi << 16 | 0x7ff;
      final pairs = [
        (_lowerNop, 15 << 21 | 2 << 16 | 1 << 11 | 4 << 6 | 0x2a),
        (_lowerNop, 15 << 21 | 3 << 16 | 3 << 11 | 4 << 6 | 0x28),
        (_lowerNop, _upperNop),
        (_lowerNop, _upperNop),
        (readStatus(1), _upperNop),
        (readStatus(2), _upperNop),
        (0x15 << 25, _upperNop), // Reset sticky bits after both results mature.
        (readStatus(3), _upperNop),
        (0x1a << 25 | 4 << 16 | 5 << 11, _upperNop),
        (_lowerNop, _upperNop | 1 << 30),
        (_lowerNop, _upperNop),
      ];
      for (final vu in [reference, compiled]) {
        _writePairs(vu, pairs);
        vu.vf.setAll(4, [0x00800000, 0x80800000, 0, 0x7fffffff]);
        vu.vf.setAll(8, [0x00800000, 0x00800000, 0x3f800000, 0x40000000]);
        vu.vf.fillRange(12, 16, 0x3f800000);
        vu.vi[5] = 0xffff;
        vu.start(0);
      }
      expect(_differences(_state(compiled, []), _state(reference, [])), isEmpty);
      expect(compiled.vi[1], 0x3cf);
      expect(compiled.vi[2], 0x3c0);
      expect(compiled.vi[3], 0);
      expect(compiled.vi[4], 0);
    });

    test('an internal loop preserves delayed writes and flags ($native)', () {
      final jit = VuJit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) {
        markTestSkipped('no recompiler on this host');
        return;
      }
      addTearDown(jit.dispose);
      final ready = Int64List(128);
      final reference = Vu(1, vfReady: ready);
      final compiled = jit.newVu();
      final blocks = <IrBlock>[];
      jit.driver.onInstall = blocks.add;

      const add = 15 << 21 | 1 << 16 | 2 << 11 | 2 << 6 | 0x28;
      const sub = 8 << 21 | 2 << 16 | 1 << 11 | 3 << 6 | 0x2c;
      const readMac = 0x1a << 25 | 4 << 16 | 5 << 11;
      const dec = 0x09 << 25 | 14 << 16 | 14 << 11 | 1;
      const branch = 0x29 << 25 | 14 << 16 | 0x7f8;
      const delay = 0x08 << 25 | 6 << 16 | 6 << 11 | 1;
      const pairs = [
        (_lowerNop, _upperNop), // preheader
        (_lowerNop, add), // loop header
        (_lowerNop, sub),
        (_lowerNop, _upperNop),
        (_lowerNop, _upperNop),
        (readMac, _upperNop),
        (_lowerNop, _upperNop),
        (dec, _upperNop),
        (branch, _upperNop),
        (delay, sub),
        (readMac, _upperNop | 1 << 30),
        (_lowerNop, _upperNop),
      ];
      for (final vu in [reference, compiled]) {
        vu.cycles = 1 << 33;
        _writePairs(vu, pairs);
      }
      for (final (iterations, limit) in [(3, 512), (20, 150), (20, 512)]) {
        for (final vu in [reference, compiled]) {
          vu.vf.fillRange(4, 8, 0x3f800000);
          vu.vf.fillRange(8, 16, 0);
          vu.vi[5] = 0xffff;
          vu.vi[6] = 0;
          vu.vi[14] = iterations;
          vu.start(0, maxPairs: limit);
        }
        expect(_differences(_state(compiled, []), _state(reference, [])),
            isEmpty, reason: 'iterations $iterations, limit $limit');
        expect(compiled.running, reference.running);
        expect(_waiting(compiled, jit.ready), _waiting(reference, ready));
        if (limit < 1 + 9 * iterations + 2) {
          expect(jit.lastPairs, limit);
        } else {
          expect(compiled.vi[6], iterations);
        }
      }
      final entry = blocks.first;
      expect(entry.pc, 0);
      expect(entry.exits.where((e) => e.pc == 10).map((e) => e.spent),
          containsAll([10, 19, 28]));
      expect(entry.cost, lessThanOrEqualTo(VuTranslator.defaultMaxPairs));
      expect(entry.exits.map((exit) => exit.deferStores),
          everyElement(jit.rt.supportsDeferredExitStores));
    });

    test('a conditional side exit uses the pre-delay condition ($native)', () {
      final jit = VuJit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) {
        markTestSkipped('no recompiler on this host');
        return;
      }
      addTearDown(jit.dispose);
      final reference = Vu(1), compiled = jit.newVu();
      final blocks = <IrBlock>[];
      jit.driver.onInstall = blocks.add;
      const kick = 0x80000000 | 0x6fc;
      const store = 0x05 << 25 | 8 << 21 | 2 << 16;
      const pairs = [
        (0x29 << 25 | 1 << 16 | 5, _upperNop), // IBNE to pair 6
        (0x08 << 25 | 1 << 16, _upperNop), // clears the tested register
        (kick, _upperNop),
        (store, _upperNop),
        (_lowerNop, _upperNop | 1 << 30),
        (_lowerNop, _upperNop),
        (0x08 << 25 | 3 << 16 | 1 << 11 | 7, _upperNop | 1 << 30),
        (_lowerNop, _upperNop),
      ];
      final referenceKicks = <int>[], compiledKicks = <int>[];
      reference.onXgkick = (q) => referenceKicks.add(reference.data[q * 4]);
      compiled.onXgkick = (q) => compiledKicks.add(compiled.data[q * 4]);
      for (final vu in [reference, compiled]) {
        _writePairs(vu, pairs);
        vu.vi[1] = 1;
        vu.vi[2] = 0xabcd;
      }
      compiled.exportPipeline(jit.rt.ctx);
      expect(jit.driver.runBudgeted(0, 0, 1), JitReason.budget);
      expect(jit.driver.lastClocks, 2);
      expect(jit.rt.exitPc, 6);
      expect(compiled.vi[1], 0);
      expect(compiledKicks, isEmpty);
      expect(blocks.first.exits.single.spent, 2);

      // Exercise both paths normally after clearing the synthetic entry.
      jit.driver.reset();
      for (final take in [true, false]) {
        for (final vu in [reference, compiled]) {
          vu.cycles = 0;
          vu.vi[1] = take ? 1 : 0;
          vu.vi[3] = 0;
          vu.start(0);
        }
        expect(compiled.vi[3], take ? 7 : 0);
        expect(_differences(_state(compiled, []), _state(reference, [])), isEmpty);
        expect(compiledKicks, take ? isEmpty : [0xabcd]);
        expect(compiledKicks, referenceKicks);
      }
    });

    test('indirect branches and untranslated targets keep boundaries ($native)',
        () {
      final jit = VuJit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) {
        markTestSkipped('no recompiler on this host');
        return;
      }
      addTearDown(jit.dispose);
      final reference = Vu(1), compiled = jit.newVu();
      final blocks = <IrBlock>[];
      jit.driver.onInstall = blocks.add;
      const nop = (_lowerNop, _upperNop);
      const esin = 0x80000000 | 1 << 11 | 0x1f << 6 | 0x3c;
      const waitP = 0x80000000 | 0x1e << 6 | 0x3f;
      const pairs = [
        (0x20 << 25 | 3, _upperNop), // B to pair 4
        nop, nop, nop,
        (0x25 << 25 | 1 << 16 | 1 << 11, _upperNop), // JALR via vi1
        (0x08 << 25 | 2 << 16 | 1 << 11 | 1, _upperNop),
        nop, nop, nop,
        (0x20 << 25 | 2, _upperNop), // B to the untranslated target
        nop, nop,
        (esin, _upperNop),
        (waitP, _upperNop | 1 << 30),
        nop,
      ];
      for (final vu in [reference, compiled]) {
        _writePairs(vu, pairs);
        vu.vi[1] = 9;
        vu.vf[4] = 0x3f800000;
        vu.start(0);
      }
      final entry = blocks.first;
      expect(entry.cost, 4);
      expect(entry.term, isA<IrJumpDyn>());
      final jump = blocks.singleWhere((block) => block.pc == 9);
      expect((jump.term as IrJump).pc, 12);
      expect(jump.cost, 2);
      expect(jit.driver.isFallback(12, entry.tag), isTrue);
      expect(compiled.vi.sublist(1, 3), [6, 7]);
      expect(_differences(_state(compiled, []), _state(reference, [])), isEmpty);
    });

    test('empty flag slots ignore stale MAC and CLIP payloads ($native)', () {
      final jit = VuJit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) {
        markTestSkipped('no recompiler on this host');
        return;
      }
      addTearDown(jit.dispose);
      final compiled = jit.newVu(), reference = Vu(1);
      // Indirect jumps keep the blocks separate.
      const jump1 = 0x24 << 25 | 1 << 11;
      const jump2 = 0x24 << 25 | 2 << 11;
      const clip = 2 << 16 | 1 << 11 | 7 << 6 | 0x3f;
      const sub = 8 << 21 | 1 << 16 | 1 << 11 | 3 << 6 | 0x2c;
      const add = 15 << 21 | 2 << 16 | 2 << 11 | 3 << 6 | 0x28;
      const readMac = 0x1b << 25 | 4 << 16;
      const readClip = 0x1c << 25 | 5 << 16;
      const pairs = [
        (jump1, clip),
        (_lowerNop, sub),
        (_lowerNop, add),
        (_lowerNop, _upperNop),
        (_lowerNop, _upperNop),
        (_lowerNop, _upperNop),
        (jump2, _upperNop),
        (_lowerNop, _upperNop),
        (_lowerNop, _upperNop),
        (_lowerNop, _upperNop),
        (_lowerNop, _upperNop),
        (_lowerNop, _upperNop),
        (readMac, _upperNop),
        (readClip, _upperNop),
        (_lowerNop, _upperNop | 1 << 30),
        (_lowerNop, _upperNop),
      ];
      for (final vu in [compiled, reference]) {
        vu.vf.fillRange(4, 8, 0x40000000);
        vu.vf.fillRange(8, 12, 0x3f800000);
        vu.vi[1] = 2;
        vu.vi[2] = 8;
        _writePairs(vu, pairs);
      }
      final ctx = jit.rt.ctx;
      compiled.exportPipeline(ctx);
      jit.driver.runBudgeted(0, 0, 1);
      expect(jit.rt.exitPc, 2);
      expect(ctx[VuCtx.flagMac], 8);
      expect(ctx[VuCtx.flagClip + 1], 0x15);

      jit.driver.runBudgeted(2, 0, 1);
      expect(jit.rt.exitPc, 8);
      for (final k in [0, 1]) {
        final word = VuCtx.flagReady + k * 2;
        expect(ctx[word] | ctx[word + 1] << 32, VuCtx.flagNone);
      }
      expect(ctx[VuCtx.flagMac], 8);
      expect(ctx[VuCtx.flagClip + 1], 0x15);

      expect(jit.driver.runBudgeted(8, 0, 16), VuTranslator.reasonEnd);
      compiled.importPipeline(ctx, jit.rt.exitPc);
      compiled.settlePipeline();
      reference.start(0);
      expect(compiled.vi[4], 0);
      expect(compiled.vi[5], 0x15);
      expect(_differences(_state(compiled, []), _state(reference, [])), isEmpty);
    });

    test('a masked rotate preserves raw images and decoded lanes ($native)', () {
      final jit = VuJit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) {
        markTestSkipped('no recompiler on this host');
        return;
      }
      addTearDown(jit.dispose);
      final ready = Int64List(128);
      final reference = Vu(1, vfReady: ready), compiled = jit.newVu();
      const pairs = [
        (15 << 21 | 1 << 16, _upperNop), // LQ
        (0x80000000 | 0xb << 21 | 1 << 16 | 1 << 11 | 0xc << 6 | 0x3d,
            _upperNop), // MR32 to the same register
        (1 << 25 | 15 << 21 | 1 << 11 | 1, _upperNop), // SQ
        (_lowerNop, 15 << 21 | 1 << 11 | 2 << 6 | 0x03), // ADDw
        (_lowerNop, _upperNop | 1 << 30),
        (_lowerNop, _upperNop),
      ];
      const images = [0x00000001, 0x80000000, 0x7f800000, 0x7fffffff];
      for (final vu in [reference, compiled]) {
        _writePairs(vu, pairs);
        vu.data.setAll(0, images);
        vu.start(0);
      }
      expect(jit.driver.executedClocks, greaterThan(0));
      expect(compiled.data.sublist(4, 8),
          [images[1], images[1], images[3], images[0]]);
      expect(_differences(_state(compiled, []), _state(reference, [])), isEmpty);
      expect(_waiting(compiled, jit.ready), _waiting(reference, ready));
    });

    for (final index in [0, 1]) {
      test('VU$index local memory wraps and preserves lanes (native: $native)',
          () {
        final jit =
            VuJit.create(exact: true, index: index, native: native, compileThreshold: 1);
        if (jit == null) {
          markTestSkipped('no recompiler on this host');
          return;
        }
        addTearDown(jit.dispose);
        final ready = Int64List(128);
        final reference = Vu(index, vfReady: ready);
        final compiled = index == 1
            ? jit.newVu()
            : Vu(0, micro: jit.micro, data: jit.data, vfReady: jit.ready);
        if (index == 0) jit.attach(compiled);
        final quads = reference.data.length ~/ 4;
        final program = _Program(Random(0));
        int op(int code, int t, int s, int mask, int offset) =>
            code << 25 | mask << 21 | t << 16 | s << 11 | (offset & 0x7ff);
        program.pairs.addAll([
          (op(0x00, 8, 0, 0xf, -1), _upperNop), // LQ
          (program._special(0x0d, 0, it: 9, fs: 1, mask: 0xf), _upperNop), // LQI
          (op(0x01, 0, 8, 0xf, 1), _upperNop), // SQ
          (program._special(0x0d, 1, it: 3, fs: 7, mask: 0xa), _upperNop), // SQI
          (program._special(0x0d, 2, it: 10, fs: 2, mask: 0x5), _upperNop), // LQD
          (program._special(0x0d, 3, it: 4, fs: 7, mask: 0x5), _upperNop), // SQD
          (op(0x04, 5, 0, 1, -1), _upperNop), // ILW
          (op(0x05, 5, 0, 0xa, 2), _upperNop), // ISW
          (program._special(0x0f, 2, it: 6, fs: 7, mask: 4), _upperNop), // ILWR
          (program._special(0x0f, 3, it: 6, fs: 7, mask: 5), _upperNop), // ISWR
          (program._special(0x0d, 0, fs: 1, mask: 0xf), _upperNop), // LQI vf0
          (program._special(0x0d, 1, it: 3, fs: 7), _upperNop), // SQI mask zero
          (_lowerNop, _upperNop | 1 << 30),
          (_lowerNop, _upperNop),
        ]);
        final data = Uint32List.fromList([
          for (var word = 0; word < reference.data.length; word++)
            0x80010000 | word,
        ]);
        final vf = Uint32List.fromList([
          for (var word = 0; word < 128; word++) 0x7f800100 | word,
        ]);
        final vi = List<int>.filled(16, 0);
        vi[1] = vi[3] = 0xffff;
        vi[7] = quads + 1;
        final referenceKicks = <String>[], compiledKicks = <String>[];
        _load(reference, program, data, vf, vi, referenceKicks);
        _load(compiled, program, data, vf, vi, compiledKicks);
        reference.start(0);
        compiled.start(0);
        expect(jit.driver.executedClocks, greaterThan(0));
        expect(
            _differences(_state(compiled, compiledKicks),
                _state(reference, referenceKicks)),
            isEmpty);
        expect(_waiting(compiled, jit.ready), _waiting(reference, ready));
      });
    }
  }

  test('compiled micro programs match the interpreter (reference IR)', () {
    for (var seed = 0; seed < rounds(150); seed++) {
      _compare(seed, native: false);
    }
  });

  test('compiled micro programs match the interpreter (native)', () {
    for (var seed = 0; seed < rounds(1000); seed++) {
      _compare(seed, native: true);
    }
  });

  test('compiled VU0 micro programs match the interpreter', () {
    for (var seed = 0; seed < rounds(300); seed++) {
      _compare(seed, native: seed.isOdd, index: 0);
    }
  });
}
