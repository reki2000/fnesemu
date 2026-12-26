@TestOn('vm')
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:test/test.dart';

/// every arithmetic operation with and without a use of its flags, then the
/// conversions and the comparisons
IrBlock _block() {
  final b = IrBuilder(0x100);
  final x = b.ctxLoad(16, type: IrType.v128);
  final y = b.ctxLoad(20, type: IrType.v128);
  final acc = b.ctxLoad(24, type: IrType.v128);
  var out = 32;
  final flags = <IrValue>[];
  for (final op in const [
    IrOp.vuAdd,
    IrOp.vuSub,
    IrOp.vuMul,
    IrOp.vuMadd,
    IrOp.vuMsub
  ]) {
    final c = op.index >= IrOp.vuMadd.index ? acc : null;
    for (final lanes in const [0xe4, 0x1b, 0x00]) {
      b.ctxStore(out, b.vuArithmetic(op, x, y, c: c, bLanes: lanes));
      out += 4;
    }
    final flagged = b.vuArithmetic(op, x, y, c: c);
    flags.add(b.vuMac(flagged));
    b.ctxStore(out, flagged);
    out += 4;
  }
  for (final shift in const [0, 4, 15]) {
    b.ctxStore(out, b.vuFtoi(x, shift));
    b.ctxStore(out + 4, b.vuItof(x, shift));
    out += 8;
  }
  b.ctxStore(out, b.vuMax(x, y));
  b.ctxStore(out + 4, b.vuMin(x, y));
  out += 8;
  for (final f in flags) {
    b.ctxStore(out++, f);
  }
  return b.finish(const IrExitTerm(IrExit(JitReason.user, 0x104)), cost: 1);
}

const _edges = [
  0, 0x80000000, 1, 0x007fffff, 0x00800000, 0x80800000, 0x3f800000,
  0xbf800000, 0x3f7fffff, 0x3f800001, 0x4b000000, 0x4f000000, 0xcf000000,
  0x7f7fffff, 0xff7fffff, 0x7f800000, 0xff800000, 0x7fffffff, 0xffffffff //
];

/// whether an image of the single precision result may stand for [exact]
bool _close(int single, int exact) {
  if (single == exact) return true;
  int magnitude(int x) {
    final m = x & 0x7fffffff;
    return m < 0x00800000 ? 0 : m;
  }

  // zeros of either sign, and one unit toward zero
  final s = magnitude(single), e = magnitude(exact);
  // the unit below the smallest number is zero
  if (s == 0 || e == 0) return s | e == 0 || s | e == 0x00800000;
  return (single ^ exact) & 0x80000000 == 0 && (e - s == 1 || s - e == 1);
}

void main() {
  JitRuntime? runtime(bool single) => JitRuntime.native(
      ctxWords: 256,
      addrMask: 0xffff,
      read: (_, __) => 0,
      write: (_, __, ___) {},
      singleVectors: single);

  test('Single precision vector results stay within a unit of the exact ones',
      () {
    final exact = runtime(false), single = runtime(true);
    if (exact == null || single == null) return;
    addTearDown(exact.dispose);
    addTearDown(single.dispose);
    for (final rt in [exact, single]) {
      rt.install(_block());
    }
    final random = Random(7);
    // operands of every exponent, and operands close to each other
    int image(int round) => switch (round % 3) {
          0 => _edges[random.nextInt(_edges.length)],
          1 => random.nextInt(1 << 32),
          _ => (0x3e000000 + random.nextInt(0x04000000)) |
              random.nextInt(2) << 31,
        };
    var units = 0;
    for (var round = 0; round < 30000; round++) {
      final input = [for (var i = 0; i < 12; i++) image(round)];
      for (final rt in [exact, single]) {
        rt.ctx.setAll(16, input);
        rt.ctx[JitCtx.budget] = 100;
        expect(rt.run(0x100, 0), JitReason.user);
      }
      final e = Uint32List.sublistView(exact.ctx, 32, 149);
      final s = Uint32List.sublistView(single.ctx, 32, 149);
      for (var i = 0; i < 80; i++) {
        final same = _close(s[i], e[i]);
        if (round % 3 == 2 && s[i] != e[i] && e[i] & 0x7fffffff != 0) {
          units++;
        }
        expect(same, isTrue,
            reason: 'round $round word $i: ${s[i].toRadixString(16)} for '
                '${e[i].toRadixString(16)} of '
                '${[for (final v in input) v.toRadixString(16)]}');
      }
      for (var i = 80; i < 112; i++) {
        final zeros = i >= 104 && s[i] & 0x7f800000 == 0 &&
            e[i] & 0x7f800000 == 0;
        expect(zeros || s[i] == e[i], isTrue,
            reason: 'round $round word $i: ${s[i].toRadixString(16)} for '
                '${e[i].toRadixString(16)} of '
                '${[for (final v in input) v.toRadixString(16)]}');
      }
      for (var i = 112; i < 117; i++) {
        // the signs of zeros may differ, and the smallest number is a unit
        // from an underflow
        var skipped = (e[i] & 15) << 4;
        for (var lane = 0; lane < 4; lane++) {
          final at = 12 + 16 * (i - 112) + lane;
          if ((s[at] | e[at]) & 0x7fffffff == 0x00800000) {
            skipped |= 0x1111 << 3 - lane;
          }
        }
        expect(s[i] & ~skipped, e[i] & ~skipped,
            reason: 'round $round flags ${i - 112} of '
                '${[for (final v in input) v.toRadixString(16)]}');
      }
    }
    // binary64 holds the sums of operands of similar size exactly
    expect(units, 0);
  });
}
