import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/cpu/gekko.dart';
import 'package:fnesemu_core/src/core/gc/cpu/gekko_float.dart';
import 'package:fnesemu_core/src/core/gc/cpu/mmu.dart';
import 'package:test/test.dart';

int _dForm(int op, int d, int a, int disp) =>
    (op << 26) | (d << 21) | (a << 16) | (disp & 0xffff);

int _xForm(int op, int d, int a, int b, int xo, {int rc = 0}) =>
    (op << 26) | (d << 21) | (a << 16) | (b << 11) | (xo << 1) | rc;

int _aForm(int op, int d, int a, int b, int c, int xo, {int rc = 0}) =>
    (op << 26) | (d << 21) | (a << 16) | (b << 11) | (c << 6) | (xo << 1) | rc;

int _psqForm(int op, int d, int a, int w, int i, int disp) =>
    (op << 26) |
    (d << 21) |
    (a << 16) |
    ((w & 1) << 15) |
    ((i & 7) << 12) |
    (disp & 0xfff);

int _psqXForm(int d, int a, int b, int w, int i, int xo6) =>
    (4 << 26) |
    (d << 21) |
    (a << 16) |
    (b << 11) |
    ((w & 1) << 10) |
    ((i & 7) << 7) |
    (xo6 << 1);

int _gqr({int ldScale = 0, int ldType = 0, int stScale = 0, int stType = 0}) =>
    ((ldScale & 0x3f) << 24) |
    ((ldType & 7) << 16) |
    ((stScale & 0x3f) << 8) |
    (stType & 7);

int _lowWord(double v) {
  final bd = ByteData(8)..setFloat64(0, v, Endian.big);
  return bd.getUint32(4, Endian.big);
}

int _crField(int cr, int field) => (cr >>> (28 - field * 4)) & 0xf;

Gekko _newCpu() {
  final bus = GcBus();
  final mmu = GekkoMmu();
  final cpu = Gekko(bus, mmu);
  cpu.reset(0x1000);
  cpu.setMsr(0x2000); // MSR[FP] = 1
  return cpu;
}

void main() {
  test('MSR[FP]=0 raises floating-point unavailable exception', () {
    final c = _newCpu();
    c.setMsr(0);
    executeFloat(c, _aForm(63, 1, 2, 3, 0, 21)); // fadd f1, f2, f3
    expect(c.pc, Gekko.fpUnavailableVector);
    expect(c.spr[Gekko.srr0Spr], 0x1000);
    expect(c.stopReason, isNull);
  });

  test('lfs/stfs/lfd/stfd and update forms round-trip without advancing PC',
      () {
    final c = _newCpu();
    c.r[3] = 0x200;
    c.ps0[1] = 3.25;
    c.ps1[1] = -9.0;

    // stfs f1, 8(r3)
    executeFloat(c, _dForm(52, 1, 3, 8));
    expect(c.pc, 0x1000);

    // lfs f2, 8(r3) duplicates single value into both ps0 and ps1
    executeFloat(c, _dForm(48, 2, 3, 8));
    expect(c.ps0[2], 3.25);
    expect(c.ps1[2], 3.25);

    // stfdu f4, -8(r3) / lfdu f5, 0(r3)
    c.ps0[4] = 1.2345678901234567;
    c.ps1[5] = 42.0;
    executeFloat(c, _dForm(55, 4, 3, -8));
    expect(c.r[3], 0x1f8);
    executeFloat(c, _dForm(51, 5, 3, 0));
    expect(c.ps0[5], 1.2345678901234567);
    expect(c.ps1[5], 42.0); // lfd does not modify ps1

    // Indexed lfsx / stfsx / lfdx / stfdx / stfiwx
    c.r[4] = 0x300;
    c.r[5] = 16;
    executeFloat(c, _xForm(31, 4, 4, 5, 727)); // stfdx f4, r4, r5
    executeFloat(c, _xForm(31, 6, 4, 5, 599)); // lfdx f6, r4, r5
    expect(c.ps0[6], 1.2345678901234567);

    // fctiwz + stfiwx
    c.ps0[7] = -123.75;
    executeFloat(c, _xForm(63, 8, 0, 7, 15)); // fctiwz f8, f7
    expect(_lowWord(c.ps0[8]).toSigned(32), -123);
    executeFloat(c, _xForm(31, 8, 4, 5, 983)); // stfiwx f8, r4, r5
    expect(c.load32(0x310).toSigned(32), -123);
  });

  test('quantized psq_st / psq_l cover all GQR types, scales, clamping and W',
      () {
    final c = _newCpu();
    c.r[3] = 0x400;

    // Type 0: float32 pair
    c.spr[Gekko.gqr0Spr + 0] = _gqr(ldType: 0, stType: 0);
    c.ps0[1] = 1.5;
    c.ps1[1] = -2.25;
    executeFloat(c, _psqForm(60, 1, 3, 0, 0, 0)); // psq_st f1, 0(r3), 0, 0
    executeFloat(c, _psqForm(56, 2, 3, 0, 0, 0)); // psq_l f2, 0(r3), 0, 0
    expect(c.ps0[2], 1.5);
    expect(c.ps1[2], -2.25);

    // W=1 loads ps0 and sets ps1 = 1.0
    executeFloat(c, _psqForm(56, 3, 3, 1, 0, 0));
    expect(c.ps0[3], 1.5);
    expect(c.ps1[3], 1.0);

    // Type 4: u8 with positive scale +4 (multiply by 16 on store, /16 on load)
    c.spr[Gekko.gqr0Spr + 1] =
        _gqr(ldScale: 4, ldType: 4, stScale: 4, stType: 4);
    c.ps0[1] = 1.5; // -> 24
    c.ps1[1] = 20.0; // -> clamped to 255 -> 255/16 = 15.9375
    executeFloat(c, _psqForm(60, 1, 3, 0, 1, 16));
    expect(c.load8(0x410), 24);
    expect(c.load8(0x411), 255);
    executeFloat(c, _psqForm(56, 2, 3, 0, 1, 16));
    expect(c.ps0[2], 1.5);
    expect(c.ps1[2], 255.0 / 16.0);

    // Type 5: u16 with negative scale -2 (divide by 4 on store, *4 on load)
    c.spr[Gekko.gqr0Spr + 2] =
        _gqr(ldScale: -2, ldType: 5, stScale: -2, stType: 5);
    c.ps0[1] = 400.0; // -> 100
    c.ps1[1] = -5.0; // -> clamped to 0
    executeFloat(c, _psqForm(60, 1, 3, 0, 2, 32));
    expect(c.load16(0x420), 100);
    expect(c.load16(0x422), 0);
    executeFloat(c, _psqForm(56, 2, 3, 0, 2, 32));
    expect(c.ps0[2], 400.0);
    expect(c.ps1[2], 0.0);

    // Type 6: s8 with scale +1
    c.spr[Gekko.gqr0Spr + 3] =
        _gqr(ldScale: 1, ldType: 6, stScale: 1, stType: 6);
    c.ps0[1] = -10.5; // -> -21
    c.ps1[1] = 100.0; // -> clamped to 127 -> 63.5
    executeFloat(c, _psqForm(60, 1, 3, 0, 3, 48));
    executeFloat(c, _psqForm(56, 2, 3, 0, 3, 48));
    expect(c.ps0[2], -10.5);
    expect(c.ps1[2], 63.5);

    // Type 7: s16 with indexed psq_stux / psq_lux
    c.spr[Gekko.gqr0Spr + 4] =
        _gqr(ldScale: 3, ldType: 7, stScale: 3, stType: 7);
    c.r[6] = 0x500;
    c.r[7] = 8;
    c.ps0[1] = -12.25; // -> -98
    c.ps1[1] = 5000.0; // -> clamped to 32767 -> 32767 / 8
    executeFloat(c, _psqXForm(1, 6, 7, 0, 4, 39)); // psq_stux
    expect(c.r[6], 0x508);
    c.r[6] = 0x500;
    executeFloat(c, _psqXForm(2, 6, 7, 0, 4, 38)); // psq_lux
    expect(c.r[6], 0x508);
    expect(c.ps0[2], -12.25);
    expect(c.ps1[2], 32767.0 / 8.0);
  });

  test('paired-single arithmetic, merge, sum, muls, madds and dcbz_l', () {
    final c = _newCpu();
    c.ps0[1] = 2.0;
    c.ps1[1] = 3.0;
    c.ps0[2] = 4.0;
    c.ps1[2] = 5.0;
    c.ps0[3] = 10.0;
    c.ps1[3] = 20.0;

    // ps_madd f4, f1, f3, f2 => f1*f3 + f2
    executeFloat(c, _aForm(4, 4, 1, 2, 3, 29));
    expect(c.ps0[4], 24.0);
    expect(c.ps1[4], 65.0);

    // ps_muls0 f5, f1, f3 => f1 * f3.ps0
    executeFloat(c, _aForm(4, 5, 1, 0, 3, 12));
    expect(c.ps0[5], 20.0);
    expect(c.ps1[5], 30.0);

    // ps_madds1 f6, f1, f3, f2 => f1 * f3.ps1 + f2
    executeFloat(c, _aForm(4, 6, 1, 2, 3, 15));
    expect(c.ps0[6], 44.0);
    expect(c.ps1[6], 65.0);

    // ps_sum0 f7, f1, f3, f2 => ps0 = f1.ps0 + f2.ps1, ps1 = f3.ps1
    executeFloat(c, _aForm(4, 7, 1, 2, 3, 10));
    expect(c.ps0[7], 7.0);
    expect(c.ps1[7], 20.0);

    // ps_sum1 f8, f1, f3, f2 => ps0 = f3.ps0, ps1 = f1.ps0 + f2.ps1
    executeFloat(c, _aForm(4, 8, 1, 2, 3, 11));
    expect(c.ps0[8], 10.0);
    expect(c.ps1[8], 7.0);

    // ps_merge01 f9, f1, f2 => (f1.ps0, f2.ps1)
    executeFloat(c, _xForm(4, 9, 1, 2, 560));
    expect(c.ps0[9], 2.0);
    expect(c.ps1[9], 5.0);

    // ps_merge10 f10, f1, f2 => (f1.ps1, f2.ps0)
    executeFloat(c, _xForm(4, 10, 1, 2, 592));
    expect(c.ps0[10], 3.0);
    expect(c.ps1[10], 4.0);

    // dcbz_l sets stopReason
    executeFloat(c, _xForm(4, 0, 1, 2, 1014));
    expect(c.stopReason, isNotNull);
  });

  test('frsp, fsel, fctiw/fctiwz, fcmpu and FPSCR/CR1 operations', () {
    final c = _newCpu();

    // frsp rounds double to single and writes both ps0 and ps1
    c.ps0[1] = 1.0 / 3.0;
    executeFloat(c, _xForm(63, 2, 0, 1, 12));
    final f32 = Float32List.fromList([1.0 / 3.0])[0];
    expect(c.ps0[2], f32);
    expect(c.ps1[2], f32);

    // fsel: >= 0 (including -0.0) picks frC; < 0 or NaN picks frB
    c.ps0[3] = 100.0;
    c.ps0[4] = 200.0;
    c.ps0[1] = -0.0;
    executeFloat(c, _aForm(63, 5, 1, 4, 3, 23));
    expect(c.ps0[5], 100.0);
    c.ps0[1] = double.nan;
    executeFloat(c, _aForm(63, 5, 1, 4, 3, 23));
    expect(c.ps0[5], 200.0);

    // fctiwz saturation and NaN
    c.ps0[1] = 1e20;
    executeFloat(c, _xForm(63, 6, 0, 1, 15));
    expect(_lowWord(c.ps0[6]), 0x7fffffff);
    c.ps0[1] = double.nan;
    executeFloat(c, _xForm(63, 6, 0, 1, 15));
    expect(_lowWord(c.ps0[6]), 0x80000000);

    // fcmpu sets CR field and FPSCR[FPCC]
    c.ps0[1] = 1.0;
    c.ps0[2] = 2.0;
    executeFloat(c, _xForm(63, 3 << 2, 1, 2, 0)); // crfD = 3
    expect(_crField(c.cr, 3), 8); // LT
    expect((c.fpscr >> 12) & 0xf, 8);

    c.ps0[1] = double.nan;
    executeFloat(c, _xForm(63, 2 << 2, 1, 2, 0)); // crfD = 2
    expect(_crField(c.cr, 2), 1); // UN

    // fdivs by zero sets ZX and FX, and Rc=1 mirrors FX into CR1
    c.fpscr = 0;
    c.ps0[1] = 1.0;
    c.ps0[2] = 0.0;
    executeFloat(c, _aForm(59, 7, 1, 2, 0, 18, rc: 1));
    expect(c.ps0[7], double.infinity);
    expect(c.ps1[7], double.infinity);
    expect(c.fpscr & 0x84000000, 0x84000000); // FX | ZX
    expect(_crField(c.cr, 1) & 8, 8); // CR1[FX]

    // mffs / mtfsf / mcrfs
    executeFloat(c, _xForm(63, 10, 0, 0, 583)); // mffs f10
    expect(_lowWord(c.ps0[10]), c.fpscr);
    executeFloat(c, _xForm(63, 4 << 2, 0, 0, 64)); // mcrfs cr4, 0
    expect(_crField(c.cr, 4) & 8, 8);
    expect(c.fpscr & 0x80000000, 0); // FX cleared by mcrfs
  });
}
