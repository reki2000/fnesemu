import 'dart:math' as math;
import 'dart:typed_data';

import 'gekko.dart';

// FPSCR bit masks (PowerPC bit 0 = MSB = 1 << 31).
const _fpscrFx = 0x80000000;
const _fpscrFex = 0x40000000;
const _fpscrVx = 0x20000000;
const _fpscrOx = 0x10000000;
const _fpscrUx = 0x08000000;
const _fpscrZx = 0x04000000;
const _fpscrXx = 0x02000000;
const _fpscrVxsnan = 0x01000000;
const _fpscrVxisi = 0x00800000;
const _fpscrVxidi = 0x00400000;
const _fpscrVxzdz = 0x00200000;
const _fpscrVximz = 0x00100000;
const _fpscrVxvc = 0x00080000;
const _fpscrVxsqrt = 0x00000200;
const _fpscrVxcvi = 0x00000100;
const _fpscrVe = 0x00000080;
const _fpscrOe = 0x00000040;
const _fpscrUe = 0x00000020;
const _fpscrZe = 0x00000010;
const _fpscrXe = 0x00000008;
const _fpscrVxBits = 0x01f80700;
const _fpscrSummaryMask = _fpscrFex | _fpscrVx;
const _fpscrReserved = 0x00000800;
// Exception status bits cleared by mcrfs.
const _fpscrMcrfsClear = 0x9ff80700;

// Shared scratch buffer for single-precision rounding and IEEE-754 bit access.
final _scratch = ByteData(8);
final _f32 = Float32List.view(_scratch.buffer);

// Precomputed 2^(-scale) and 2^(+scale) tables indexed by 6-bit signed GQR scale.
final _dequantScale = _buildScaleTable(-1);
final _quantScale = _buildScaleTable(1);

Float64List _buildScaleTable(int sign) {
  final table = Float64List(64);
  for (var i = 0; i < 64; i++) {
    final s = (i < 32 ? i : i - 64) * sign;
    table[i] = math.pow(2.0, s).toDouble();
  }
  return table;
}

@pragma('vm:prefer-inline')
double _single(double v) {
  _f32[0] = v;
  return _f32[0];
}

@pragma('vm:prefer-inline')
double _bitsToF32(int bits) {
  _scratch.setUint32(0, bits, Endian.host);
  return _f32[0];
}

@pragma('vm:prefer-inline')
int _f32ToBits(double v) {
  _f32[0] = v;
  return _scratch.getUint32(0, Endian.host);
}

@pragma('vm:prefer-inline')
double _loadDouble(Gekko c, int ea) {
  _scratch.setUint32(0, c.load32(ea), Endian.big);
  _scratch.setUint32(4, c.load32((ea + 4) & 0xffffffff), Endian.big);
  return _scratch.getFloat64(0, Endian.big);
}

@pragma('vm:prefer-inline')
void _storeDouble(Gekko c, int ea, double v) {
  _scratch.setFloat64(0, v, Endian.big);
  c.store32(ea, _scratch.getUint32(0, Endian.big));
  c.store32((ea + 4) & 0xffffffff, _scratch.getUint32(4, Endian.big));
}

@pragma('vm:prefer-inline')
double _neg(double v) {
  _scratch.setFloat64(0, v, Endian.big);
  _scratch.setUint32(
      0, _scratch.getUint32(0, Endian.big) ^ 0x80000000, Endian.big);
  return _scratch.getFloat64(0, Endian.big);
}

@pragma('vm:prefer-inline')
double _abs(double v) {
  _scratch.setFloat64(0, v, Endian.big);
  _scratch.setUint32(
      0, _scratch.getUint32(0, Endian.big) & 0x7fffffff, Endian.big);
  return _scratch.getFloat64(0, Endian.big);
}

@pragma('vm:prefer-inline')
double _nabs(double v) {
  _scratch.setFloat64(0, v, Endian.big);
  _scratch.setUint32(
      0, _scratch.getUint32(0, Endian.big) | 0x80000000, Endian.big);
  return _scratch.getFloat64(0, Endian.big);
}

@pragma('vm:prefer-inline')
double _packLowWord(int low32) {
  _scratch.setUint32(0, 0xfff80000, Endian.big);
  _scratch.setUint32(4, low32 & 0xffffffff, Endian.big);
  return _scratch.getFloat64(0, Endian.big);
}

@pragma('vm:prefer-inline')
int _unpackLowWord(double v) {
  _scratch.setFloat64(0, v, Endian.big);
  return _scratch.getUint32(4, Endian.big);
}

@pragma('vm:prefer-inline')
void _updateCr1(Gekko c) {
  c.cr = (c.cr & 0xf0ffffff) | ((c.fpscr >>> 4) & 0x0f000000);
}

@pragma('vm:prefer-inline')
void _recomputeSummary(Gekko c) {
  var f = c.fpscr & ~(_fpscrSummaryMask | _fpscrReserved);
  final vx = (f & _fpscrVxBits) != 0;
  if (vx) f |= _fpscrVx;
  final fex = (vx && (f & _fpscrVe) != 0) ||
      ((f & _fpscrOx) != 0 && (f & _fpscrOe) != 0) ||
      ((f & _fpscrUx) != 0 && (f & _fpscrUe) != 0) ||
      ((f & _fpscrZx) != 0 && (f & _fpscrZe) != 0) ||
      ((f & _fpscrXx) != 0 && (f & _fpscrXe) != 0);
  if (fex) f |= _fpscrFex;
  c.fpscr = f;
}

@pragma('vm:prefer-inline')
void _raiseException(Gekko c, int bit) {
  final prev = c.fpscr;
  if ((prev & bit) == 0) {
    c.fpscr = prev | bit | _fpscrFx;
  }
  _recomputeSummary(c);
}

@pragma('vm:prefer-inline')
bool _isSNaN(double v) {
  if (!v.isNaN) return false;
  _scratch.setFloat64(0, v, Endian.big);
  return (_scratch.getUint32(0, Endian.big) & 0x00080000) == 0;
}

@pragma('vm:prefer-inline')
void _setFprf(Gekko c, double v) {
  int fprf;
  if (v.isNaN) {
    fprf = 0x11;
  } else if (v == 0.0) {
    _scratch.setFloat64(0, v, Endian.big);
    final neg = (_scratch.getUint32(0, Endian.big) & 0x80000000) != 0;
    fprf = neg ? 0x12 : 0x02;
  } else if (v.isInfinite) {
    fprf = v < 0.0 ? 0x09 : 0x05;
  } else {
    final mag = v < 0.0 ? -v : v;
    final denorm = mag < 2.2250738585072014e-308;
    if (v < 0.0) {
      fprf = denorm ? 0x18 : 0x08;
    } else {
      fprf = denorm ? 0x14 : 0x04;
    }
  }
  c.fpscr = (c.fpscr & ~0x0001f000) | (fprf << 12);
}

void _checkAddSubFlags(Gekko c, double a, double b, double r) {
  if (_isSNaN(a) || _isSNaN(b)) {
    _raiseException(c, _fpscrVxsnan);
  } else if (r.isNaN && a.isInfinite && b.isInfinite) {
    _raiseException(c, _fpscrVxisi);
  }
}

void _checkMulFlags(Gekko c, double a, double b, double r) {
  if (_isSNaN(a) || _isSNaN(b)) {
    _raiseException(c, _fpscrVxsnan);
  } else if (r.isNaN &&
      ((a.isInfinite && b == 0.0) || (b.isInfinite && a == 0.0))) {
    _raiseException(c, _fpscrVximz);
  }
}

void _checkDivFlags(Gekko c, double a, double b, double r) {
  if (_isSNaN(a) || _isSNaN(b)) {
    _raiseException(c, _fpscrVxsnan);
  } else if (b == 0.0) {
    if (a == 0.0) {
      _raiseException(c, _fpscrVxzdz);
    } else if (!a.isNaN && !a.isInfinite) {
      _raiseException(c, _fpscrZx);
    }
  } else if (r.isNaN && a.isInfinite && b.isInfinite) {
    _raiseException(c, _fpscrVxidi);
  }
}

void _checkFmaFlags(Gekko c, double a, double b, double m, double r) {
  if (_isSNaN(a) || _isSNaN(b) || _isSNaN(m)) {
    _raiseException(c, _fpscrVxsnan);
  } else if (r.isNaN) {
    if ((a.isInfinite && m == 0.0) || (m.isInfinite && a == 0.0)) {
      _raiseException(c, _fpscrVximz);
    } else if ((a * m).isInfinite && b.isInfinite) {
      _raiseException(c, _fpscrVxisi);
    }
  }
}

void _compare(Gekko c, int crfD, double va, double vb, bool ordered) {
  int cc;
  if (va.isNaN || vb.isNaN) {
    cc = 1;
    if (_isSNaN(va) || _isSNaN(vb)) {
      _raiseException(c, _fpscrVxsnan);
      if (ordered && (c.fpscr & _fpscrVe) == 0) {
        _raiseException(c, _fpscrVxvc);
      }
    } else if (ordered) {
      _raiseException(c, _fpscrVxvc);
    }
  } else if (va < vb) {
    cc = 8;
  } else if (va > vb) {
    cc = 4;
  } else {
    cc = 2;
  }
  final shift = 28 - (crfD << 2);
  c.cr = (c.cr & ~(0xf << shift)) | (cc << shift);
  c.fpscr = (c.fpscr & ~0x0000f000) | (cc << 12);
}

int _toInt32(Gekko c, double v, int mode) {
  if (v.isNaN) {
    if (_isSNaN(v)) _raiseException(c, _fpscrVxsnan);
    _raiseException(c, _fpscrVxcvi);
    return 0x80000000;
  }
  if (v >= 2147483647.0) {
    if (v > 2147483647.0) _raiseException(c, _fpscrVxcvi);
    return 0x7fffffff;
  }
  if (v <= -2147483648.0) {
    if (v < -2147483648.0) _raiseException(c, _fpscrVxcvi);
    return 0x80000000;
  }
  switch (mode) {
    case 0: // round to nearest, ties to even
      final fl = v.floorToDouble();
      final diff = v - fl;
      if (diff > 0.5) return (fl.toInt() + 1) & 0xffffffff;
      if (diff < 0.5) return fl.toInt() & 0xffffffff;
      final i = fl.toInt();
      return ((i & 1) == 0 ? i : i + 1) & 0xffffffff;
    case 1: // round toward zero
      return v.truncate() & 0xffffffff;
    case 2: // round toward +infinity
      return v.ceil() & 0xffffffff;
    case 3: // round toward -infinity
      return v.floor() & 0xffffffff;
    default:
      return v.truncate() & 0xffffffff;
  }
}

double _dequantize(Gekko c, int ea, int type, int scale) {
  switch (type) {
    case 0:
      return _bitsToF32(c.load32(ea));
    case 4:
      return _single((0.0 + c.load8(ea)) * _dequantScale[scale]);
    case 5:
      return _single((0.0 + c.load16(ea)) * _dequantScale[scale]);
    case 6:
      final v = c.load8(ea);
      return _single((0.0 + (v >= 128 ? v - 256 : v)) * _dequantScale[scale]);
    case 7:
      final v = c.load16(ea);
      return _single(
          (0.0 + (v >= 32768 ? v - 65536 : v)) * _dequantScale[scale]);
    default:
      c.stopReason = 'invalid GQR load type $type';
      return 0.0;
  }
}

void _quantize(Gekko c, int ea, double v, int type, int scale) {
  switch (type) {
    case 0:
      c.store32(ea, _f32ToBits(v));
      return;
    case 4:
      final s = v * _quantScale[scale];
      final iv = s.isNaN || s <= 0.0
          ? 0
          : (s >= 255.0 ? 255 : s.truncate());
      c.store8(ea, iv);
      return;
    case 5:
      final s = v * _quantScale[scale];
      final iv = s.isNaN || s <= 0.0
          ? 0
          : (s >= 65535.0 ? 65535 : s.truncate());
      c.store16(ea, iv);
      return;
    case 6:
      final s = v * _quantScale[scale];
      final iv = s.isNaN
          ? 0
          : (s <= -128.0 ? -128 : (s >= 127.0 ? 127 : s.truncate()));
      c.store8(ea, iv & 0xff);
      return;
    case 7:
      final s = v * _quantScale[scale];
      final iv = s.isNaN
          ? 0
          : (s <= -32768.0 ? -32768 : (s >= 32767.0 ? 32767 : s.truncate()));
      c.store16(ea, iv & 0xffff);
      return;
    default:
      c.stopReason = 'invalid GQR store type $type';
      return;
  }
}

@pragma('vm:prefer-inline')
int _gqrElemSize(int type) {
  switch (type) {
    case 0:
      return 4;
    case 4:
    case 6:
      return 1;
    case 5:
    case 7:
      return 2;
    default:
      return 0;
  }
}

void _psqLoad(Gekko c, int d, int a, int ea, int w, int gqrIdx, bool update) {
  final gqr = c.spr[Gekko.gqr0Spr + gqrIdx];
  final type = (gqr >> 16) & 7;
  final scale = (gqr >> 24) & 0x3f;
  final step = _gqrElemSize(type);
  if (step == 0) {
    c.stopReason = 'invalid GQR load type $type';
    return;
  }
  final v0 = _dequantize(c, ea, type, scale);
  final v1 = w != 0
      ? 1.0
      : _dequantize(c, (ea + step) & 0xffffffff, type, scale);
  c.ps0[d] = v0;
  c.ps1[d] = v1;
  if (update) c.r[a] = ea;
}

void _psqStore(Gekko c, int s, int a, int ea, int w, int gqrIdx, bool update) {
  final gqr = c.spr[Gekko.gqr0Spr + gqrIdx];
  final type = gqr & 7;
  final scale = (gqr >> 8) & 0x3f;
  final step = _gqrElemSize(type);
  if (step == 0) {
    c.stopReason = 'invalid GQR store type $type';
    return;
  }
  _quantize(c, ea, c.ps0[s], type, scale);
  if (w == 0) {
    _quantize(c, (ea + step) & 0xffffffff, c.ps1[s], type, scale);
  }
  if (update) c.r[a] = ea;
}

@pragma('vm:prefer-inline')
int _simm16(int op) => ((op & 0xffff) ^ 0x8000) - 0x8000;

@pragma('vm:prefer-inline')
int _simm12(int op) => ((op & 0xfff) ^ 0x800) - 0x800;

/// Executes a floating point or paired-single instruction (primary opcodes
/// 4, 31 FP load/store, and 48..63) of [c].
void executeFloat(Gekko c, int op) {
  // MSR[FP] (bit 18 in PowerPC numbering, mask 0x2000) must be set.
  if (c.msr & 0x2000 == 0) {
    c.exception(Gekko.fpUnavailableVector, c.pc);
    return;
  }

  final primary = op >>> 26;
  switch (primary) {
    case 4:
      _execPairedSingle(c, op);
      return;
    case 31:
      _execIndexedLoadStore(c, op);
      return;
    case 48: // lfs
      final d = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final ea = ((a == 0 ? 0 : c.r[a]) + _simm16(op)) & 0xffffffff;
      final v = _bitsToF32(c.load32(ea));
      c.ps0[d] = v;
      c.ps1[d] = v;
      return;
    case 49: // lfsu
      final d = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final ea = (c.r[a] + _simm16(op)) & 0xffffffff;
      final v = _bitsToF32(c.load32(ea));
      c.ps0[d] = v;
      c.ps1[d] = v;
      c.r[a] = ea;
      return;
    case 50: // lfd
      final d = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final ea = ((a == 0 ? 0 : c.r[a]) + _simm16(op)) & 0xffffffff;
      c.ps0[d] = _loadDouble(c, ea);
      return;
    case 51: // lfdu
      final d = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final ea = (c.r[a] + _simm16(op)) & 0xffffffff;
      c.ps0[d] = _loadDouble(c, ea);
      c.r[a] = ea;
      return;
    case 52: // stfs
      final s = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final ea = ((a == 0 ? 0 : c.r[a]) + _simm16(op)) & 0xffffffff;
      c.store32(ea, _f32ToBits(c.ps0[s]));
      return;
    case 53: // stfsu
      final s = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final ea = (c.r[a] + _simm16(op)) & 0xffffffff;
      c.store32(ea, _f32ToBits(c.ps0[s]));
      c.r[a] = ea;
      return;
    case 54: // stfd
      final s = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final ea = ((a == 0 ? 0 : c.r[a]) + _simm16(op)) & 0xffffffff;
      _storeDouble(c, ea, c.ps0[s]);
      return;
    case 55: // stfdu
      final s = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final ea = (c.r[a] + _simm16(op)) & 0xffffffff;
      _storeDouble(c, ea, c.ps0[s]);
      c.r[a] = ea;
      return;
    case 56: // psq_l
      final d = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final w = (op >> 15) & 1;
      final i = (op >> 12) & 7;
      final ea = ((a == 0 ? 0 : c.r[a]) + _simm12(op)) & 0xffffffff;
      _psqLoad(c, d, a, ea, w, i, false);
      return;
    case 57: // psq_lu
      final d = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final w = (op >> 15) & 1;
      final i = (op >> 12) & 7;
      final ea = (c.r[a] + _simm12(op)) & 0xffffffff;
      _psqLoad(c, d, a, ea, w, i, true);
      return;
    case 60: // psq_st
      final s = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final w = (op >> 15) & 1;
      final i = (op >> 12) & 7;
      final ea = ((a == 0 ? 0 : c.r[a]) + _simm12(op)) & 0xffffffff;
      _psqStore(c, s, a, ea, w, i, false);
      return;
    case 61: // psq_stu
      final s = (op >> 21) & 31;
      final a = (op >> 16) & 31;
      final w = (op >> 15) & 1;
      final i = (op >> 12) & 7;
      final ea = (c.r[a] + _simm12(op)) & 0xffffffff;
      _psqStore(c, s, a, ea, w, i, true);
      return;
    case 59:
      _execSingle(c, op);
      return;
    case 63:
      _execDouble(c, op);
      return;
    default:
      c.stopReason = 'unimplemented floating point op ${op.toRadixString(16)}';
      return;
  }
}

void _execIndexedLoadStore(Gekko c, int op) {
  final d = (op >> 21) & 31;
  final a = (op >> 16) & 31;
  final b = (op >> 11) & 31;
  final xo = (op >> 1) & 1023;
  final ea = ((a == 0 ? 0 : c.r[a]) + c.r[b]) & 0xffffffff;
  switch (xo) {
    case 535: // lfsx
      final v = _bitsToF32(c.load32(ea));
      c.ps0[d] = v;
      c.ps1[d] = v;
      return;
    case 567: // lfsux
      final v = _bitsToF32(c.load32(ea));
      c.ps0[d] = v;
      c.ps1[d] = v;
      c.r[a] = ea;
      return;
    case 599: // lfdx
      c.ps0[d] = _loadDouble(c, ea);
      return;
    case 631: // lfdux
      c.ps0[d] = _loadDouble(c, ea);
      c.r[a] = ea;
      return;
    case 663: // stfsx
      c.store32(ea, _f32ToBits(c.ps0[d]));
      return;
    case 695: // stfsux
      c.store32(ea, _f32ToBits(c.ps0[d]));
      c.r[a] = ea;
      return;
    case 727: // stfdx
      _storeDouble(c, ea, c.ps0[d]);
      return;
    case 759: // stfdux
      _storeDouble(c, ea, c.ps0[d]);
      c.r[a] = ea;
      return;
    case 983: // stfiwx
      c.store32(ea, _unpackLowWord(c.ps0[d]));
      return;
    default:
      c.stopReason =
          'unimplemented floating point op31 xo=$xo (${op.toRadixString(16)})';
      return;
  }
}

void _execSingle(Gekko c, int op) {
  final d = (op >> 21) & 31;
  final a = (op >> 16) & 31;
  final b = (op >> 11) & 31;
  final cr = (op >> 6) & 31;
  final xo = (op >> 1) & 31;
  double res;
  switch (xo) {
    case 18: // fdivs
      final va = c.ps0[a], vb = c.ps0[b];
      res = _single(va / vb);
      _checkDivFlags(c, va, vb, res);
    case 20: // fsubs
      final va = c.ps0[a], vb = c.ps0[b];
      res = _single(va - vb);
      _checkAddSubFlags(c, va, vb, res);
    case 21: // fadds
      final va = c.ps0[a], vb = c.ps0[b];
      res = _single(va + vb);
      _checkAddSubFlags(c, va, vb, res);
    case 24: // fres
      final vb = c.ps0[b];
      if (_isSNaN(vb)) {
        _raiseException(c, _fpscrVxsnan);
        res = double.nan;
      } else if (vb == 0.0) {
        _raiseException(c, _fpscrZx);
        res = _single(1.0 / vb);
      } else {
        res = _single(1.0 / vb);
      }
    case 25: // fmuls
      final va = c.ps0[a], vc = c.ps0[cr];
      res = _single(va * vc);
      _checkMulFlags(c, va, vc, res);
    case 28: // fmsubs
      final va = c.ps0[a], vb = c.ps0[b], vc = c.ps0[cr];
      res = _single(va * vc - vb);
      _checkFmaFlags(c, va, vb, vc, res);
    case 29: // fmadds
      final va = c.ps0[a], vb = c.ps0[b], vc = c.ps0[cr];
      res = _single(va * vc + vb);
      _checkFmaFlags(c, va, vb, vc, res);
    case 30: // fnmsubs
      final va = c.ps0[a], vb = c.ps0[b], vc = c.ps0[cr];
      res = _single(-(va * vc - vb));
      _checkFmaFlags(c, va, vb, vc, res);
    case 31: // fnmadds
      final va = c.ps0[a], vb = c.ps0[b], vc = c.ps0[cr];
      res = _single(-(va * vc + vb));
      _checkFmaFlags(c, va, vb, vc, res);
    default:
      c.stopReason =
          'unimplemented op59 xo=$xo (${op.toRadixString(16)})';
      return;
  }
  c.ps0[d] = res;
  c.ps1[d] = res;
  _setFprf(c, res);
  if ((op & 1) != 0) _updateCr1(c);
}

void _execDouble(Gekko c, int op) {
  final d = (op >> 21) & 31;
  final a = (op >> 16) & 31;
  final b = (op >> 11) & 31;
  final cr = (op >> 6) & 31;
  final xo5 = (op >> 1) & 31;
  switch (xo5) {
    case 18: // fdiv
      final va = c.ps0[a], vb = c.ps0[b];
      final res = va / vb;
      _checkDivFlags(c, va, vb, res);
      c.ps0[d] = res;
      _setFprf(c, res);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 20: // fsub
      final va = c.ps0[a], vb = c.ps0[b];
      final res = va - vb;
      _checkAddSubFlags(c, va, vb, res);
      c.ps0[d] = res;
      _setFprf(c, res);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 21: // fadd
      final va = c.ps0[a], vb = c.ps0[b];
      final res = va + vb;
      _checkAddSubFlags(c, va, vb, res);
      c.ps0[d] = res;
      _setFprf(c, res);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 23: // fsel
      final va = c.ps0[a];
      c.ps0[d] = va >= 0.0 ? c.ps0[cr] : c.ps0[b];
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 25: // fmul
      final va = c.ps0[a], vc = c.ps0[cr];
      final res = va * vc;
      _checkMulFlags(c, va, vc, res);
      c.ps0[d] = res;
      _setFprf(c, res);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 26: // frsqrte
      final vb = c.ps0[b];
      double res;
      if (_isSNaN(vb)) {
        _raiseException(c, _fpscrVxsnan);
        res = double.nan;
      } else if (vb == 0.0) {
        _raiseException(c, _fpscrZx);
        res = 1.0 / vb;
      } else if (vb < 0.0) {
        _raiseException(c, _fpscrVxsqrt);
        res = double.nan;
      } else {
        res = 1.0 / math.sqrt(vb);
      }
      c.ps0[d] = res;
      _setFprf(c, res);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 28: // fmsub
      final va = c.ps0[a], vb = c.ps0[b], vc = c.ps0[cr];
      final res = va * vc - vb;
      _checkFmaFlags(c, va, vb, vc, res);
      c.ps0[d] = res;
      _setFprf(c, res);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 29: // fmadd
      final va = c.ps0[a], vb = c.ps0[b], vc = c.ps0[cr];
      final res = va * vc + vb;
      _checkFmaFlags(c, va, vb, vc, res);
      c.ps0[d] = res;
      _setFprf(c, res);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 30: // fnmsub
      final va = c.ps0[a], vb = c.ps0[b], vc = c.ps0[cr];
      final res = -(va * vc - vb);
      _checkFmaFlags(c, va, vb, vc, res);
      c.ps0[d] = res;
      _setFprf(c, res);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 31: // fnmadd
      final va = c.ps0[a], vb = c.ps0[b], vc = c.ps0[cr];
      final res = -(va * vc + vb);
      _checkFmaFlags(c, va, vb, vc, res);
      c.ps0[d] = res;
      _setFprf(c, res);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    default:
      break;
  }

  final xo10 = (op >> 1) & 1023;
  switch (xo10) {
    case 0: // fcmpu
      _compare(c, (op >> 23) & 7, c.ps0[a], c.ps0[b], false);
      return;
    case 12: // frsp
      final vb = c.ps0[b];
      if (_isSNaN(vb)) _raiseException(c, _fpscrVxsnan);
      final res = _single(vb);
      c.ps0[d] = res;
      c.ps1[d] = res;
      _setFprf(c, res);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 14: // fctiw
      c.ps0[d] = _packLowWord(_toInt32(c, c.ps0[b], c.fpscr & 3));
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 15: // fctiwz
      c.ps0[d] = _packLowWord(_toInt32(c, c.ps0[b], 1));
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 32: // fcmpo
      _compare(c, (op >> 23) & 7, c.ps0[a], c.ps0[b], true);
      return;
    case 38: // mtfsb1
      final bit = 1 << (31 - d);
      if ((bit & (_fpscrSummaryMask | _fpscrReserved)) == 0) {
        c.fpscr |= bit;
        _recomputeSummary(c);
      }
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 40: // fneg
      c.ps0[d] = _neg(c.ps0[b]);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 64: // mcrfs
      final crfD = (op >> 23) & 7;
      final crfS = (op >> 18) & 7;
      final sShift = 28 - (crfS << 2);
      final dShift = 28 - (crfD << 2);
      final nib = (c.fpscr >>> sShift) & 0xf;
      c.cr = (c.cr & ~(0xf << dShift)) | (nib << dShift);
      final clearMask = (0xf << sShift) & _fpscrMcrfsClear;
      if (clearMask != 0) {
        c.fpscr &= ~clearMask;
        _recomputeSummary(c);
      }
      return;
    case 70: // mtfsb0
      final bit = 1 << (31 - d);
      if ((bit & (_fpscrSummaryMask | _fpscrReserved)) == 0) {
        c.fpscr &= ~bit;
        _recomputeSummary(c);
      }
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 72: // fmr
      c.ps0[d] = c.ps0[b];
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 134: // mtfsfi
      final crfD = (op >> 23) & 7;
      final imm = (op >> 12) & 0xf;
      final shift = 28 - (crfD << 2);
      final mask = (0xf << shift) & ~(_fpscrSummaryMask | _fpscrReserved);
      c.fpscr = (c.fpscr & ~mask) | ((imm << shift) & mask);
      _recomputeSummary(c);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 136: // fnabs
      c.ps0[d] = _nabs(c.ps0[b]);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 264: // fabs
      c.ps0[d] = _abs(c.ps0[b]);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 583: // mffs
      c.ps0[d] = _packLowWord(c.fpscr);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 711: // mtfsf
      final fm = (op >> 17) & 0xff;
      final val = _unpackLowWord(c.ps0[b]);
      var mask = 0;
      for (var i = 0; i < 8; i++) {
        if ((fm & (1 << (7 - i))) != 0) {
          mask |= 0xf << (28 - (i << 2));
        }
      }
      mask &= ~(_fpscrSummaryMask | _fpscrReserved);
      c.fpscr = (c.fpscr & ~mask) | (val & mask);
      _recomputeSummary(c);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    default:
      c.stopReason =
          'unimplemented op63 xo=$xo10 (${op.toRadixString(16)})';
      return;
  }
}

void _execPairedSingle(Gekko c, int op) {
  final d = (op >> 21) & 31;
  final a = (op >> 16) & 31;
  final b = (op >> 11) & 31;
  final cr = (op >> 6) & 31;
  final xo5 = (op >> 1) & 31;
  switch (xo5) {
    case 6: // psq_lx / psq_lux
      final xo6 = (op >> 1) & 63;
      final w = (op >> 10) & 1;
      final i = (op >> 7) & 7;
      final ea = ((a == 0 ? 0 : c.r[a]) + c.r[b]) & 0xffffffff;
      if (xo6 == 6) {
        _psqLoad(c, d, a, ea, w, i, false);
      } else if (xo6 == 38) {
        _psqLoad(c, d, a, ea, w, i, true);
      } else {
        c.stopReason = 'unimplemented op4 xo6=$xo6 (${op.toRadixString(16)})';
      }
      return;
    case 7: // psq_stx / psq_stux
      final xo6 = (op >> 1) & 63;
      final w = (op >> 10) & 1;
      final i = (op >> 7) & 7;
      final ea = ((a == 0 ? 0 : c.r[a]) + c.r[b]) & 0xffffffff;
      if (xo6 == 7) {
        _psqStore(c, d, a, ea, w, i, false);
      } else if (xo6 == 39) {
        _psqStore(c, d, a, ea, w, i, true);
      } else {
        c.stopReason = 'unimplemented op4 xo6=$xo6 (${op.toRadixString(16)})';
      }
      return;
    case 10: // ps_sum0
      final a0 = c.ps0[a], b1 = c.ps1[b], c1 = c.ps1[cr];
      final r0 = _single(a0 + b1);
      _checkAddSubFlags(c, a0, b1, r0);
      c.ps0[d] = r0;
      c.ps1[d] = c1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 11: // ps_sum1
      final a0 = c.ps0[a], b1 = c.ps1[b], c0 = c.ps0[cr];
      final r1 = _single(a0 + b1);
      _checkAddSubFlags(c, a0, b1, r1);
      c.ps0[d] = c0;
      c.ps1[d] = r1;
      _setFprf(c, r1);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 12: // ps_muls0
      final a0 = c.ps0[a], a1 = c.ps1[a], c0 = c.ps0[cr];
      final r0 = _single(a0 * c0);
      final r1 = _single(a1 * c0);
      _checkMulFlags(c, a0, c0, r0);
      _checkMulFlags(c, a1, c0, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 13: // ps_muls1
      final a0 = c.ps0[a], a1 = c.ps1[a], c1 = c.ps1[cr];
      final r0 = _single(a0 * c1);
      final r1 = _single(a1 * c1);
      _checkMulFlags(c, a0, c1, r0);
      _checkMulFlags(c, a1, c1, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 14: // ps_madds0
      final a0 = c.ps0[a], a1 = c.ps1[a];
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final c0 = c.ps0[cr];
      final r0 = _single(a0 * c0 + b0);
      final r1 = _single(a1 * c0 + b1);
      _checkFmaFlags(c, a0, b0, c0, r0);
      _checkFmaFlags(c, a1, b1, c0, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 15: // ps_madds1
      final a0 = c.ps0[a], a1 = c.ps1[a];
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final c1 = c.ps1[cr];
      final r0 = _single(a0 * c1 + b0);
      final r1 = _single(a1 * c1 + b1);
      _checkFmaFlags(c, a0, b0, c1, r0);
      _checkFmaFlags(c, a1, b1, c1, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 18: // ps_div
      final a0 = c.ps0[a], a1 = c.ps1[a];
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final r0 = _single(a0 / b0);
      final r1 = _single(a1 / b1);
      _checkDivFlags(c, a0, b0, r0);
      _checkDivFlags(c, a1, b1, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 20: // ps_sub
      final a0 = c.ps0[a], a1 = c.ps1[a];
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final r0 = _single(a0 - b0);
      final r1 = _single(a1 - b1);
      _checkAddSubFlags(c, a0, b0, r0);
      _checkAddSubFlags(c, a1, b1, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 21: // ps_add
      final a0 = c.ps0[a], a1 = c.ps1[a];
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final r0 = _single(a0 + b0);
      final r1 = _single(a1 + b1);
      _checkAddSubFlags(c, a0, b0, r0);
      _checkAddSubFlags(c, a1, b1, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 23: // ps_sel
      final a0 = c.ps0[a], a1 = c.ps1[a];
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final c0 = c.ps0[cr], c1 = c.ps1[cr];
      c.ps0[d] = a0 >= 0.0 ? c0 : b0;
      c.ps1[d] = a1 >= 0.0 ? c1 : b1;
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 24: // ps_res
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final r0 = _recipSingle(c, b0);
      final r1 = _recipSingle(c, b1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 25: // ps_mul
      final a0 = c.ps0[a], a1 = c.ps1[a];
      final c0 = c.ps0[cr], c1 = c.ps1[cr];
      final r0 = _single(a0 * c0);
      final r1 = _single(a1 * c1);
      _checkMulFlags(c, a0, c0, r0);
      _checkMulFlags(c, a1, c1, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 26: // ps_rsqrte
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final r0 = _rsqrteSingle(c, b0);
      final r1 = _rsqrteSingle(c, b1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 28: // ps_msub
      final a0 = c.ps0[a], a1 = c.ps1[a];
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final c0 = c.ps0[cr], c1 = c.ps1[cr];
      final r0 = _single(a0 * c0 - b0);
      final r1 = _single(a1 * c1 - b1);
      _checkFmaFlags(c, a0, b0, c0, r0);
      _checkFmaFlags(c, a1, b1, c1, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 29: // ps_madd
      final a0 = c.ps0[a], a1 = c.ps1[a];
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final c0 = c.ps0[cr], c1 = c.ps1[cr];
      final r0 = _single(a0 * c0 + b0);
      final r1 = _single(a1 * c1 + b1);
      _checkFmaFlags(c, a0, b0, c0, r0);
      _checkFmaFlags(c, a1, b1, c1, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 30: // ps_nmsub
      final a0 = c.ps0[a], a1 = c.ps1[a];
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final c0 = c.ps0[cr], c1 = c.ps1[cr];
      final r0 = _single(-(a0 * c0 - b0));
      final r1 = _single(-(a1 * c1 - b1));
      _checkFmaFlags(c, a0, b0, c0, r0);
      _checkFmaFlags(c, a1, b1, c1, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 31: // ps_nmadd
      final a0 = c.ps0[a], a1 = c.ps1[a];
      final b0 = c.ps0[b], b1 = c.ps1[b];
      final c0 = c.ps0[cr], c1 = c.ps1[cr];
      final r0 = _single(-(a0 * c0 + b0));
      final r1 = _single(-(a1 * c1 + b1));
      _checkFmaFlags(c, a0, b0, c0, r0);
      _checkFmaFlags(c, a1, b1, c1, r1);
      c.ps0[d] = r0;
      c.ps1[d] = r1;
      _setFprf(c, r0);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    default:
      break;
  }

  final xo10 = (op >> 1) & 1023;
  switch (xo10) {
    case 0: // ps_cmpu0
      _compare(c, (op >> 23) & 7, c.ps0[a], c.ps0[b], false);
      return;
    case 32: // ps_cmpo0
      _compare(c, (op >> 23) & 7, c.ps0[a], c.ps0[b], true);
      return;
    case 40: // ps_neg
      final b0 = c.ps0[b], b1 = c.ps1[b];
      c.ps0[d] = _neg(b0);
      c.ps1[d] = _neg(b1);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 64: // ps_cmpu1
      _compare(c, (op >> 23) & 7, c.ps1[a], c.ps1[b], false);
      return;
    case 72: // ps_mr
      final b0 = c.ps0[b], b1 = c.ps1[b];
      c.ps0[d] = b0;
      c.ps1[d] = b1;
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 96: // ps_cmpo1
      _compare(c, (op >> 23) & 7, c.ps1[a], c.ps1[b], true);
      return;
    case 136: // ps_nabs
      final b0 = c.ps0[b], b1 = c.ps1[b];
      c.ps0[d] = _nabs(b0);
      c.ps1[d] = _nabs(b1);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 264: // ps_abs
      final b0 = c.ps0[b], b1 = c.ps1[b];
      c.ps0[d] = _abs(b0);
      c.ps1[d] = _abs(b1);
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 528: // ps_merge00
      final a0 = c.ps0[a], b0 = c.ps0[b];
      c.ps0[d] = a0;
      c.ps1[d] = b0;
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 560: // ps_merge01
      final a0 = c.ps0[a], b1 = c.ps1[b];
      c.ps0[d] = a0;
      c.ps1[d] = b1;
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 592: // ps_merge10
      final a1 = c.ps1[a], b0 = c.ps0[b];
      c.ps0[d] = a1;
      c.ps1[d] = b0;
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 624: // ps_merge11
      final a1 = c.ps1[a], b1 = c.ps1[b];
      c.ps0[d] = a1;
      c.ps1[d] = b1;
      if ((op & 1) != 0) _updateCr1(c);
      return;
    case 1014: // dcbz_l (handled outside floating point)
      c.stopReason = 'unimplemented dcbz_l';
      return;
    default:
      c.stopReason =
          'unimplemented op4 xo=$xo10 (${op.toRadixString(16)})';
      return;
  }
}

@pragma('vm:prefer-inline')
double _recipSingle(Gekko c, double v) {
  if (_isSNaN(v)) {
    _raiseException(c, _fpscrVxsnan);
    return double.nan;
  }
  if (v == 0.0) {
    _raiseException(c, _fpscrZx);
    return _single(1.0 / v);
  }
  return _single(1.0 / v);
}

@pragma('vm:prefer-inline')
double _rsqrteSingle(Gekko c, double v) {
  if (_isSNaN(v)) {
    _raiseException(c, _fpscrVxsnan);
    return double.nan;
  }
  if (v == 0.0) {
    _raiseException(c, _fpscrZx);
    return _single(1.0 / v);
  }
  if (v < 0.0) {
    _raiseException(c, _fpscrVxsqrt);
    return double.nan;
  }
  return _single(1.0 / math.sqrt(v));
}
