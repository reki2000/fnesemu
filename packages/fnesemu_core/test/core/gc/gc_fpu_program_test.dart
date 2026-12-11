@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gc/gc.dart';
import 'package:test/test.dart';

/// Expected 32-bit result words at physical 0x00001000 + index * 4,
/// derived from the PowerPC 32-bit Programming Environments Manual (PEM)
/// and IBM PowerPC 750CL User's Manual.
const _expectedWords = <(int, String, int)>[
  // Completion magic ('FPU1').
  (0, 'magic', 0x46505531),

  // Double-precision arithmetic (PEM Ch. 8).
  (1, 'fadd(1.5, 2.25) hi', 0x400e0000),
  (2, 'fadd(1.5, 2.25) lo', 0x00000000),
  (3, 'fsub(1.5, 2.25) hi', 0xbfe80000),
  (4, 'fsub(1.5, 2.25) lo', 0x00000000),
  (5, 'fmul(1.5, 2.25) hi', 0x400b0000),
  (6, 'fmul(1.5, 2.25) lo', 0x00000000),
  (7, 'fdiv(1.0, 3.0) hi', 0x3fd55555),
  (8, 'fdiv(1.0, 3.0) lo', 0x55555555),
  (9, 'fmadd(1.5, 2.25, 0.625) hi', 0x40100000),
  (10, 'fmadd(1.5, 2.25, 0.625) lo', 0x00000000),
  (11, 'fmsub(1.5, 2.25, 0.375) hi', 0x40080000),
  (12, 'fmsub(1.5, 2.25, 0.375) lo', 0x00000000),
  (13, 'fnmadd(1.5, 2.25, 0.625) hi', 0xc0100000),
  (14, 'fnmadd(1.5, 2.25, 0.625) lo', 0x00000000),

  // Single-precision arithmetic & IEEE round-to-nearest-even (PEM Ch. 3, 8).
  (15, 'fadds(1.0, 2^-24) tie-to-even', 0x3f800000),
  (16, 'fadds(1.0+2^-23, 2^-24) tie-to-even', 0x3f800002),
  (17, 'fsubs(3.5, 1.25)', 0x40100000),
  (18, 'fmuls(1.5, 1.5)', 0x40100000),
  (19, 'fdivs(1.0, 3.0)', 0x3eaaaaab),
  (20, 'fmadds(1.5, 2.0, 0.5)', 0x40600000),
  (21, 'fmsubs(1.5, 2.0, 0.5)', 0x40200000),
  (22, 'fnmadds(1.5, 2.0, 0.5)', 0xc0600000),

  // frsp (PEM Ch. 8): double 1.0/3.0 rounded to single, widened back to double.
  (23, 'frsp(1.0/3.0) hi', 0x3fd55555),
  (24, 'frsp(1.0/3.0) lo', 0x60000000),

  // fctiw (RN=00 ties-to-even) and fctiwz + stfiwx (PEM Ch. 8).
  (25, 'fctiw(+2.5)', 0x00000002),
  (26, 'fctiw(+3.5)', 0x00000004),
  (27, 'fctiw(-2.5)', 0xfffffffe),
  (28, 'fctiwz(+3.75)', 0x00000003),
  (29, 'fctiwz(-3.75)', 0xfffffffd),
  (30, 'fctiwz(+1e20) saturate max', 0x7fffffff),
  (31, 'fctiwz(-1e20) saturate min', 0x80000000),
  (32, 'fctiwz(QNaN)', 0x80000000),

  // fcmpu CR2(LT=8), CR3(GT=4), CR4(EQ=2), CR5(UN=1) (PEM Ch. 8).
  (33, 'fcmpu CR2..CR5', 0x00008421),

  // fsel (PEM Ch. 8): -0.0 >= 0 selects frC; < 0 and NaN select frB.
  (34, 'fsel(-0.0) hi', 0x40240000),
  (35, 'fsel(-0.0) lo', 0x00000000),
  (36, 'fsel(-0.5) hi', 0x40340000),
  (37, 'fsel(-0.5) lo', 0x00000000),
  (38, 'fsel(QNaN) hi', 0x40340000),
  (39, 'fsel(QNaN) lo', 0x00000000),

  // lfs -> stfd expansion, lfs ps1 duplication (750CL Ch. 3.3), lfd -> stfs.
  (43, 'lfs->stfd hi', 0x3fd55555),
  (44, 'lfs->stfd lo', 0x60000000),
  (45, 'lfs duplicates into ps1', 0x3eaaaaab),
  (46, 'lfd->stfs', 0x3eaaaaab),

  // Paired-single arithmetic and merge (750CL User's Manual Ch. 12).
  (47, 'ps_add ps0', 0x40c00000),
  (48, 'ps_add ps1', 0x41000000),
  (49, 'ps_mul ps0', 0x41a00000),
  (50, 'ps_mul ps1', 0x42700000),
  (51, 'ps_madd ps0', 0x41c00000),
  (52, 'ps_madd ps1', 0x42820000),
  (53, 'ps_sum0 ps0', 0x40e00000),
  (54, 'ps_sum0 ps1', 0x41a00000),
  (55, 'ps_sum1 ps0', 0x41200000),
  (56, 'ps_sum1 ps1', 0x40e00000),
  (57, 'ps_muls0 ps0', 0x41a00000),
  (58, 'ps_muls0 ps1', 0x41f00000),
  (59, 'ps_madds1 ps0', 0x42300000),
  (60, 'ps_madds1 ps1', 0x42820000),
  (61, 'ps_merge00 ps0', 0x40000000),
  (62, 'ps_merge00 ps1', 0x40800000),
  (63, 'ps_merge01 ps0', 0x40000000),
  (64, 'ps_merge01 ps1', 0x40a00000),
  (65, 'ps_merge10 ps0', 0x40400000),
  (66, 'ps_merge10 ps1', 0x40800000),
  (67, 'ps_merge11 ps0', 0x40400000),
  (68, 'ps_merge11 ps1', 0x40a00000),

  // Quantized psq_st / psq_l across GQR types, scales, W=1, clamping (750CL Ch. 3, 12).
  (69, 'psq_l float W=1 ps0', 0x3fc00000),
  (70, 'psq_l float W=1 ps1=1.0', 0x3f800000),
  (71, 'psq u8 scale +4 ps0 (1.5)', 0x3fc00000),
  (72, 'psq u8 scale +4 ps1 (clamped 255/16)', 0x417f0000),
  (73, 'psq u16 scale -2 ps0 (400.0)', 0x43c80000),
  (74, 'psq u16 scale -2 ps1 (clamped 0.0)', 0x00000000),
  (75, 'psq s8 scale +1 ps0 (-10.5)', 0xc1280000),
  (76, 'psq s8 scale +1 ps1 (clamped 127/2)', 0x427e0000),
  (77, 'psq s16 scale +3 ps0 (-12.25)', 0xc1440000),
  (78, 'psq s16 scale +3 ps1 (clamped -32768/8)', 0xc5800000),
];

double _bitsToF32(int bits) {
  final bd = ByteData(4)..setUint32(0, bits, Endian.big);
  return bd.getFloat32(0, Endian.big);
}

double _bitsToF64(int hi, int lo) {
  final bd = ByteData(8)
    ..setUint32(0, hi, Endian.big)
    ..setUint32(4, lo, Endian.big);
  return bd.getFloat64(0, Endian.big);
}

void main() {
  test('fputest DOL matches PowerPC PEM and 750CL expected results', () {
    final core = Gc()
      ..setRom(File('test/core/gc/programs/fputest.dol').readAsBytesSync());
    addTearDown(core.dispose);
    core.runFrame(core.scanlinesInFrame * 2);
    expect(core.cpu.stopReason, isNull);

    for (final (index, label, expected) in _expectedWords) {
      final actual = core.bus.read32(0x1000 + index * 4);
      expect(
        actual,
        expected,
        reason: 'word[$index] $label: '
            'expected 0x${expected.toRadixString(16).padLeft(8, '0')}, '
            'got 0x${actual.toRadixString(16).padLeft(8, '0')}',
      );
    }

    // fres(4.0) ~= 0.25 within PEM 1/256 relative error bound.
    final fresVal = _bitsToF32(core.bus.read32(0x1000 + 40 * 4));
    expect((fresVal - 0.25).abs(), lessThan(0.25 / 256.0 + 1e-6));

    // frsqrte(4.0) ~= 0.5 within PEM 1/32 relative error bound.
    final frsqrteVal = _bitsToF64(
      core.bus.read32(0x1000 + 41 * 4),
      core.bus.read32(0x1000 + 42 * 4),
    );
    expect((frsqrteVal - 0.5).abs(), lessThan(0.5 / 32.0 + 1e-6));
  });
}
