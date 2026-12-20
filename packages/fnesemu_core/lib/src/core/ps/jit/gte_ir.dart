import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../../util/int.dart';

/// Builds the GTE commands as IR functions, see [JitRuntime.addFunction],
/// which the blocks call directly.
///
/// A function computes as [Cop2] does on the 64 registers in the context
/// words from [ctx], the data registers then the control registers. Values
/// are 64-bit, as the integers of [Cop2] are. The command word is a
/// constant of the function, so its fields select the code.
final class GteIr {
  final int ctx;

  GteIr({required this.ctx});

  /// the function of the command word [inst]
  IrBlock build(int inst) {
    final lm = inst.bit10;
    final shift = inst.bit19 ? 12 : 0;
    final g = _Gte(IrBuilder(0), ctx, lm, shift);
    switch (inst.mask6) {
      case 0x01:
        g.rtps(0, last: true);
      case 0x06:
        g.nclip();
      case 0x0c:
        g.op();
      case 0x10:
        g.dpcs(useRgbc: true);
      case 0x11:
        g.intpl();
      case 0x12:
        g.mvmva(inst);
      case 0x13:
        g.ncds(0);
      case 0x14:
        g.cdp();
      case 0x16:
        for (var n = 0; n < 3; n++) {
          g.ncds(n);
        }
      case 0x1b:
        g.nccs(0);
      case 0x1c:
        g.cc();
      case 0x1e:
        g.ncs(0);
      case 0x20:
        for (var n = 0; n < 3; n++) {
          g.ncs(n);
        }
      case 0x28:
        g.sqr();
      case 0x29:
        g.dcpl();
      case 0x2a:
        for (var n = 0; n < 3; n++) {
          g.dpcs(useRgbc: false);
        }
      case 0x2d:
        g.avsz(3);
      case 0x2e:
        g.avsz(4);
      case 0x30:
        g.rtps(0, last: false);
        g.rtps(1, last: false);
        g.rtps(2, last: true);
      case 0x3d:
        g.gpf();
      case 0x3e:
        g.gpl();
      case 0x3f:
        for (var n = 0; n < 3; n++) {
          g.nccs(n);
        }
      default:
      // an undefined command only clears FLAG
    }
    return g.finish();
  }
}

typedef _Vector = List<IrValue>;

final class _Gte {
  final IrBuilder b;
  final int ctx;
  final bool lm;
  final int shift;

  _Gte(this.b, this.ctx, this.lm, this.shift) {
    _flag = b.c32(0);
  }

  /// the 32-bit register values known, by register
  final _regs = <int, IrValue>{};
  final _written = <int>{};
  late IrValue _flag;

  IrValue k(int v) => b.c64Parts(v.mask32, (v >> 32).mask32);

  IrValue word(int r) => _regs[r] ??= b.ctxLoad(ctx + r);
  void setWord(int r, IrValue v32) {
    _regs[r] = v32;
    _written.add(r);
  }

  IrValue s32(int r) => b.sext32(word(r));
  IrValue u32(int r) => b.zext32(word(r));
  IrValue lo16(int r) => b.sext16(s32(r));
  IrValue hi16(int r) => b.sext16(b.shrS(s32(r), b.c32(16)));
  IrValue u16(int r) => b.zext16(s32(r));

  IrValue add(IrValue x, IrValue y) => b.add(x, y);
  IrValue sub(IrValue x, IrValue y) => b.sub(x, y);
  IrValue mul(IrValue x, IrValue y) => b.mul(x, y);
  IrValue sar(IrValue x, int n) => n == 0 ? x : b.shrS(x, b.c32(n));
  IrValue shl(IrValue x, int n) => n == 0 ? x : b.shl(x, b.c32(n));
  IrValue lt(IrValue x, IrValue y) => b.ltS(x, y);

  /// the low 32 bits as a signed value
  IrValue rel32(IrValue x) => b.sext32(b.trunc32(x));
  IrValue rel44(IrValue x) => sar(shl(x, 20), 20);

  // the vector operations of [VectorMath]
  _Vector addV(_Vector x, _Vector y) =>
      [for (var i = 0; i < 3; i++) add(x[i], y[i])];
  _Vector subV(_Vector x, _Vector y) =>
      [for (var i = 0; i < 3; i++) sub(x[i], y[i])];
  _Vector dot(_Vector x, _Vector y) =>
      [for (var i = 0; i < 3; i++) mul(x[i], y[i])];
  _Vector scale(_Vector x, IrValue s) => [for (final v in x) mul(v, s)];
  _Vector shlV(_Vector x, int n) => [for (final v in x) shl(v, n)];

  void flagIf(IrValue cond, int bit) {
    _flag = b.or(_flag, b.select(cond, b.c32(1 << bit), b.c32(0)));
  }

  /// [Cop2.checkOverflow]
  IrValue check(IrValue v, int min, int max, int over, int under) {
    flagIf(lt(k(max), v), over);
    flagIf(lt(v, k(min)), under);
    return v;
  }

  /// [Cop2.clipOverflow]
  IrValue clip(IrValue v, int min, int max, int bit) {
    final under = lt(v, k(min)), over = lt(k(max), v);
    flagIf(b.or(under, over), bit);
    return b.select(under, k(min), b.select(over, k(max), v));
  }

  /// [Cop2.co44]
  IrValue co44(int no, IrValue v) =>
      rel44(check(v, -0x80000000000, 0x7ffffffffff, 31 - no, 28 - no));

  // register fields, as the getters of [Cop2] read them
  _Vector v(int n) => [lo16(2 * n), hi16(2 * n), s32(2 * n + 1)];
  IrValue ir0() => s32(8);
  _Vector ir() => [s32(9), s32(10), s32(11)];
  _Vector mac() => [s32(25), s32(26), s32(27)];

  /// the bytes of RGBC
  IrValue rgbc(int byte) => b.zext8(sar(u32(6), 8 * byte));
  _Vector rgb() => [for (var i = 0; i < 3; i++) shl(rgbc(i), 4)];

  /// the matrix of 4.12 values in the control registers from [base]
  List<IrValue> matrix(int base) => [
        lo16(base), hi16(base), lo16(base + 1), //
        hi16(base + 1), lo16(base + 2), hi16(base + 2), //
        lo16(base + 3), hi16(base + 3), s32(base + 4),
      ];

  /// the vector of three control registers from [base]: TR, BK or FC
  _Vector vector(int base) => [s32(base), s32(base + 1), s32(base + 2)];
  _Vector fc() => vector(53);

  // register writes, as the setters of [Cop2] store them
  void setRel16(int r, IrValue v) => setWord(r, b.sext16(b.trunc32(v)));
  void setMask16(int r, IrValue v) => setWord(r, b.zext16(b.trunc32(v)));
  void setMask32(int r, IrValue v) => setWord(r, b.trunc32(v));

  /// [Cop2.mac0]
  void setMac0(IrValue v) =>
      setMask32(24, check(v, -0x80000000, 0x7fffffff, 16, 15));

  /// [Cop2.mac1] to mac3
  void setMac(int n, IrValue v) {
    check(v, -0x80000000000, 0x7ffffffffff, 31 - n, 28 - n);
    setMask32(24 + n, sar(v, shift));
  }

  /// [Cop2.ir1] to ir3, or their lm0 forms
  void setIr(int n, IrValue v, {bool lm0 = false}) =>
      setRel16(8 + n, clip(rel32(v), lm && !lm0 ? 0 : -0x8000, 0x7fff, 25 - n));

  /// [Cop2Command.multiplyMatrixT], without a translation for null [t]
  _Vector multiplyMatrixT(List<IrValue> m, _Vector v, _Vector? t) => [
        for (var row = 0; row < 3; row++)
          co44(
              row + 1,
              add(
                  co44(
                      row + 1,
                      add(
                          co44(
                              row + 1,
                              add(t == null ? k(0) : shl(t[row], 12),
                                  mul(m[3 * row], v[0]))),
                          mul(m[3 * row + 1], v[1]))),
                  mul(m[3 * row + 2], v[2])))
      ];

  /// [Cop2Command.setMacAndIrV]
  void setMacAndIr(_Vector v, {bool lm0 = false}) {
    for (var n = 1; n <= 3; n++) {
      setMac(n, v[n - 1]);
      setIr(n, sar(v[n - 1], shift), lm0: lm0);
    }
  }

  /// [Cop2Command.pushColor]
  void pushColor() {
    setWord(20, word(21));
    setWord(21, word(22));
    final m = mac();
    IrValue channel(int i, int bit) =>
        b.trunc32(clip(sar(m[i], 4), 0, 0xff, bit));
    setWord(
        22,
        b.or(
            b.or(b.and(word(6), b.c32(0xff000000)),
                b.shl(channel(2, 19), b.c32(16))),
            b.or(b.shl(channel(1, 20), b.c32(8)), channel(0, 21))));
  }

  /// [Cop2.divUnr] of the unsigned 16-bit values [h] and [sz] (i64)
  IrValue divUnr(IrValue h, IrValue sz) {
    final overflow = lt(shl(sz, 1), add(h, k(1)));
    flagIf(overflow, 17);
    // normalizes the divisor to bit 15; it is not 0 unless it overflows
    var d = b.trunc32(sz);
    var z = b.c32(0);
    for (final (mask, n) in [
      (0xff00, 8),
      (0xf000, 4),
      (0xc000, 2),
      (0x8000, 1)
    ]) {
      final zero = b.eq(b.and(d, b.c32(mask)), b.c32(0));
      d = b.select(zero, b.shl(d, b.c32(n)), d);
      z = b.select(zero, b.add(z, b.c32(n)), z);
    }
    final n = b.shl(h, z);
    // the table entry plus 0x101: max(0x101, (0x40000 / (i + 0x100) + 1) / 2)
    final i = b.shrU(b.sub(d, b.c32(0x7fc0)), b.c32(7));
    final q = b.shrU(
        b.add(b.divU(b.c32(0x40000), b.add(i, b.c32(0x100))), b.c32(1)),
        b.c32(1));
    final u = b.select(b.ltU(q, b.c32(0x101)), b.c32(0x101), q);
    var e = b.shrU(b.sub(b.c32(0x2000080), b.mul(d, u)), b.c32(8));
    e = b.shrU(b.add(b.c32(0x80), b.mul(e, u)), b.c32(8));
    final r = sar(add(mul(n, b.zext32(e)), k(0x8000)), 16);
    final limited = b.select(lt(k(0x1ffff), r), k(0x1ffff), r);
    return b.select(overflow, k(0x1ffff), limited);
  }

  /// [Cop2Command.rtps] of vector [n]; [last] sets MAC0 and IR0
  void rtps(int n, {required bool last}) {
    final s = multiplyMatrixT(matrix(32), v(n), vector(37));
    final ssz = s[2];
    setMac(1, s[0]);
    setIr(1, sar(s[0], shift));
    setMac(2, s[1]);
    setIr(2, sar(s[1], shift));
    setMac(3, ssz);
    check(sar(ssz, 12), -0x8000, 0x7fff, 22, 22);
    // IR3 saturates without a flag
    final m3 = mac()[2], min3 = k(lm ? 0 : -0x8000);
    setRel16(
        11,
        b.select(
            lt(m3, min3), min3, b.select(lt(k(0x7fff), m3), k(0x7fff), m3)));
    // the screen Z FIFO
    setWord(16, word(17));
    setWord(17, word(18));
    setWord(18, word(19));
    setMask16(19, clip(rel32(sar(ssz, 12)), 0, 0xffff, 18));

    final hsz = divUnr(u16(58), u16(19));
    final sx = add(mul(hsz, s32(9)), s32(56));
    setMac0(sx);
    final sy = add(mul(hsz, s32(10)), s32(57));
    setMac0(sy);
    final x = clip(sar(sx, 16), -0x400, 0x3ff, 14);
    final y = clip(sar(sy, 16), -0x400, 0x3ff, 13);
    // the screen XY FIFO
    setWord(12, word(13));
    setWord(13, word(14));
    setWord(14, b.or(b.zext16(b.trunc32(x)), b.shl(b.trunc32(y), b.c32(16))));
    if (last) {
      final p = add(mul(hsz, s32(59)), s32(60));
      setMac0(p);
      setRel16(8, clip(sar(p, 12), 0, 0x1000, 12));
    }
  }

  /// [Cop2Command.nclip]
  void nclip() {
    final x0 = lo16(12), y0 = hi16(12), x1 = lo16(13), y1 = hi16(13);
    final x2 = lo16(14), y2 = hi16(14);
    setMac0(sub(
        sub(sub(add(add(mul(x0, y1), mul(x1, y2)), mul(x2, y0)), mul(x0, y2)),
            mul(x1, y0)),
        mul(x2, y1)));
  }

  /// [Cop2Command.avsz3] and avsz4
  void avsz(int count) {
    var sum = add(add(u32(17), u32(18)), u32(19));
    if (count == 4) sum = add(u32(16), sum);
    final z = mul(s32(count == 3 ? 61 : 62), sum);
    setMac0(z);
    setMask16(7, clip(sar(z, 12), 0, 0xffff, 18));
  }

  /// [Cop2Command.mvmva]
  void mvmva(int inst) {
    final matrixSel = (inst >> 17).mask2;
    final vectorSel = (inst >> 15).mask2;
    final transSel = (inst >> 13).mask2;
    final vec = vectorSel == 3 ? ir() : v(vectorSel);
    final m = matrixSel == 3
        ? [
            sub(k(0), shl(rgbc(0), 4)), shl(rgbc(0), 4), ir0(), //
            lo16(33), lo16(33), lo16(33), //
            lo16(34), lo16(34), lo16(34),
          ]
        : matrix(const [32, 40, 48][matrixSel]);
    if (transSel == 2) {
      // flags of the first column with FC, and a result without it
      final f = fc();
      for (var n = 1; n <= 3; n++) {
        setIr(
            n,
            sar(co44(n, add(shl(f[n - 1], 12), mul(m[3 * n - 3], vec[0]))),
                shift));
      }
      setMacAndIr([
        for (var row = 0; row < 3; row++)
          add(mul(m[3 * row + 1], vec[1]), mul(m[3 * row + 2], vec[2]))
      ]);
      return;
    }
    final t = switch (transSel) { 0 => vector(37), 1 => vector(45), _ => null };
    setMacAndIr(multiplyMatrixT(m, vec, t));
  }

  /// [Cop2Command.op]
  void op() {
    final rt11 = lo16(32), rt22 = lo16(34), rt33 = s32(36);
    final i = ir();
    setMacAndIr([
      sub(mul(rt22, i[2]), mul(rt33, i[1])),
      sub(mul(rt33, i[0]), mul(rt11, i[2])),
      sub(mul(rt11, i[1]), mul(rt22, i[0])),
    ]);
  }

  /// the depth cue of [Cop2Command.ncds], cdp and dcpl from IR as it was
  /// before the light: [color] times it, moved toward FC by IR0
  void depthCue(_Vector color) {
    final before = ir();
    setMacAndIr(subV(shlV(fc(), 12), dot(rgb(), ir())), lm0: true);
    setMacAndIr(addV(dot(color, before), scale(ir(), ir0())));
  }

  /// [Cop2Command.ncds] of vector [n]
  void ncds(int n) {
    setMacAndIr(multiplyMatrixT(matrix(40), v(n), null));
    setMacAndIr(multiplyMatrixT(matrix(48), ir(), vector(45)));
    depthCue(rgb());
    pushColor();
  }

  /// [Cop2Command.cdp]
  void cdp() {
    setMacAndIr(multiplyMatrixT(matrix(48), ir(), vector(45)));
    depthCue(rgb());
    pushColor();
  }

  /// [Cop2Command.dcpl]
  void dcpl() {
    depthCue(rgb());
    pushColor();
  }

  /// [Cop2Command.ncs] of vector [n]
  void ncs(int n) {
    setMacAndIr(multiplyMatrixT(matrix(40), v(n), null));
    setMacAndIr(multiplyMatrixT(matrix(48), ir(), vector(45)));
    pushColor();
  }

  /// [Cop2Command.nccs] of vector [n]
  void nccs(int n) {
    setMacAndIr(multiplyMatrixT(matrix(40), v(n), null));
    setMacAndIr(multiplyMatrixT(matrix(48), ir(), vector(45)));
    setMacAndIr(dot(rgb(), ir()));
    pushColor();
  }

  /// [Cop2Command.cc]
  void cc() {
    setMacAndIr(multiplyMatrixT(matrix(48), ir(), vector(45)));
    setMacAndIr(dot(rgb(), ir()));
    pushColor();
  }

  /// [Cop2Command.sqr]
  void sqr() {
    final i = ir();
    setMacAndIr(dot(i, i));
  }

  /// [Cop2Command.dpcs]
  void dpcs({required bool useRgbc}) {
    final IrValue rgb0 = u32(20);
    final color = useRgbc
        ? shlV(rgb(), 12)
        : [
            b.and(shl(rgb0, 16), k(0xff0000)),
            b.and(shl(rgb0, 8), k(0xff0000)),
            b.and(rgb0, k(0xff0000)),
          ];
    setMacAndIr(subV(shlV(fc(), 12), color), lm0: true);
    setMacAndIr(addV(color, scale(ir(), ir0())));
    pushColor();
  }

  /// [Cop2Command.intpl]
  void intpl() {
    final irs = shlV(ir(), 12);
    setMacAndIr(subV(shlV(fc(), 12), irs), lm0: true);
    setMacAndIr(addV(irs, scale(ir(), ir0())));
    pushColor();
  }

  /// [Cop2Command.gpf]
  void gpf() {
    setMacAndIr(scale(ir(), ir0()));
    pushColor();
  }

  /// [Cop2Command.gpl]
  void gpl() {
    setMacAndIr(addV(shlV(mac(), shift), scale(ir(), ir0())));
    pushColor();
  }

  /// stores the written registers and FLAG
  IrBlock finish() {
    final f = _flag;
    final error = b.ne(b.and(f, b.c32(0x7f87e000)), b.c32(0));
    setWord(
        63,
        b.or(b.select(error, b.c32(0x80000000), b.c32(0)),
            b.and(f, b.c32(0x7ffff000))));
    for (final r in _written) {
      b.ctxStore(ctx + r, _regs[r]!);
    }
    return b.finish(const IrExitTerm(IrExit(0, 0)), cost: 0);
  }
}
