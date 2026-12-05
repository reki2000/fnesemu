/// A minimal x86-64 encoder for the backend: 32-bit integer operations,
/// 64-bit pointer moves, and rel32 jumps to labels.
library;

import 'dart:typed_data';

/// General purpose registers by their encoding number.
abstract final class R {
  static const rax = 0, rcx = 1, rdx = 2, rbx = 3, rsp = 4, rbp = 5;
  static const rsi = 6, rdi = 7, r8 = 8, r9 = 9, r10 = 10, r11 = 11;
  static const r12 = 12, r13 = 13, r14 = 14, r15 = 15;
}

/// A memory operand `[base + index * scale + disp]`.
final class Mem {
  final int base;
  final int index; // -1 for none
  final int scale; // 1, 2, 4 or 8
  final int disp;
  const Mem(this.base, {this.index = -1, this.scale = 1, this.disp = 0});
}

/// The condition codes of jcc, setcc and cmovcc.
abstract final class Cc {
  static const b = 0x2, ae = 0x3, e = 0x4, ne = 0x5, be = 0x6, a = 0x7;
  static const s = 0x8, ns = 0x9, l = 0xc, ge = 0xd, le = 0xe, g = 0xf;
}

/// The /digit of the group-1 ALU instructions, also used to select the
/// `op r32, r/m32` opcode as `digit * 8 + 3`.
abstract final class Alu {
  static const add = 0, or = 1, and = 4, sub = 5, xor = 6, cmp = 7;
}

/// The /digit of the shift group.
abstract final class Shift {
  static const shl = 4, shr = 5, sar = 7;
}

final class Label {
  int offset = -1;
  final _uses = <int>[]; // offsets of rel32 fields
}

final class Assembler {
  final bool _vexOnly;

  Assembler({bool vexOnly = false}) : _vexOnly = vexOnly;

  void _checkLegacySse() {
    if (_vexOnly) throw StateError('Legacy SSE in VEX-only code');
  }

  var _b = Uint8List(4096);
  int _length = 0;

  int get offset => _length;
  Uint8List get bytes => Uint8List.sublistView(_b, 0, _length);

  void _grow() {
    final next = Uint8List(_b.length * 2);
    next.setRange(0, _length, _b);
    _b = next;
  }

  void u8(int v) {
    if (_length == _b.length) _grow();
    _b[_length++] = v;
  }

  void u32(int v) {
    if (_length + 4 > _b.length) _grow();
    for (int i = 0; i < 4; i++) {
      _b[_length++] = v >> (8 * i);
    }
  }

  void u64(int v) {
    if (_length + 8 > _b.length) _grow();
    for (int i = 0; i < 8; i++) {
      _b[_length++] = v >> (8 * i);
    }
  }

  // REX prefix; emitted when any bit is set or [force] (byte registers)
  void _rex(bool w, int reg, int index, int base, {bool force = false}) {
    final v = 0x40 |
        (w ? 8 : 0) |
        ((reg >> 3) & 1) << 2 |
        ((index >> 3) & 1) << 1 |
        ((base >> 3) & 1);
    if (v != 0x40 || force) u8(v);
  }

  void _modrmReg(int reg, int rm) => u8(0xc0 | (reg & 7) << 3 | (rm & 7));

  void _modrmMem(int reg, Mem m) {
    final base = m.base & 7;
    final needsSib = m.index >= 0 || base == R.rsp;
    final int mod;
    if (m.disp == 0 && base != R.rbp) {
      mod = 0;
    } else if (m.disp >= -128 && m.disp < 128) {
      mod = 1;
    } else {
      mod = 2;
    }
    if (needsSib) {
      u8(mod << 6 | (reg & 7) << 3 | 4);
      final ss = switch (m.scale) { 1 => 0, 2 => 1, 4 => 2, _ => 3 };
      final index = m.index < 0 ? 4 : (m.index & 7);
      u8(ss << 6 | index << 3 | base);
    } else {
      u8(mod << 6 | (reg & 7) << 3 | base);
    }
    if (mod == 1) u8(m.disp);
    if (mod == 2) u32(m.disp);
  }

  void _opMem(List<int> op, int reg, Mem m,
      {bool w = false, bool byteReg = false}) {
    _rex(w, reg, m.index < 0 ? 0 : m.index, m.base, force: byteReg && reg >= 4);
    for (final o in op) {
      u8(o);
    }
    _modrmMem(reg, m);
  }

  void _opReg(List<int> op, int reg, int rm, {bool w = false}) {
    _rex(w, reg, 0, rm);
    for (final o in op) {
      u8(o);
    }
    _modrmReg(reg, rm);
  }

  /// Uses only caller-saved XMM0/XMM1 and RAX/RCX at an IR operation.
  void floatBinary(int opcode, {required bool wide}) {
    _checkLegacySse();
    u8(0x66);
    _opReg([0x0f, 0x6e], 0, R.rax, w: wide);
    u8(0x66);
    _opReg([0x0f, 0x6e], 1, R.rcx, w: wide);
    if (!wide) {
      for (final reg in [0, 1]) {
        u8(0xf3);
        _opReg([0x0f, 0x5a], reg, reg);
      }
    }
    u8(0xf2);
    _opReg([0x0f, opcode], 0, 1);
    if (!wide) {
      u8(0xf2);
      _opReg([0x0f, 0x5a], 0, 0);
    }
    u8(0x66);
    _opReg([0x0f, 0x7e], 0, R.rax, w: wide);
  }

  /// The square root of the bits in RAX, through binary64 as in
  /// [floatBinary], using only XMM0.
  void floatSqrt({required bool wide}) {
    _checkLegacySse();
    u8(0x66);
    _opReg([0x0f, 0x6e], 0, R.rax, w: wide);
    if (!wide) {
      u8(0xf3);
      _opReg([0x0f, 0x5a], 0, 0);
    }
    u8(0xf2);
    _opReg([0x0f, 0x51], 0, 0);
    if (!wide) {
      u8(0xf2);
      _opReg([0x0f, 0x5a], 0, 0);
    }
    u8(0x66);
    _opReg([0x0f, 0x7e], 0, R.rax, w: wide);
  }

  /// Converts the binary32 or binary64 bits in RAX to the other width,
  /// using XMM0; narrowing rounds by MXCSR, which hosts keep at nearest.
  void floatConvert({required bool fromWide}) {
    _checkLegacySse();
    u8(0x66);
    _opReg([0x0f, 0x6e], 0, R.rax, w: fromWide);
    u8(fromWide ? 0xf2 : 0xf3); // cvtsd2ss or cvtss2sd
    _opReg([0x0f, 0x5a], 0, 0);
    u8(0x66);
    _opReg([0x0f, 0x7e], 0, R.rax, w: !fromWide);
  }

  /// Converts the binary32 or binary64 bits in RAX to a signed word in EAX,
  /// toward zero or by MXCSR rounding (nearest), using XMM0.
  void floatToInt({required bool wide, required bool truncate}) {
    _checkLegacySse();
    u8(0x66);
    _opReg([0x0f, 0x6e], 0, R.rax, w: wide);
    if (!wide) {
      u8(0xf3);
      _opReg([0x0f, 0x5a], 0, 0);
    }
    u8(0xf2); // cvttsd2si or cvtsd2si
    _opReg([0x0f, truncate ? 0x2c : 0x2d], R.rax, 0);
  }

  // moves

  void movRM(int dst, Mem m, {bool w = false}) => _opMem([0x8b], dst, m, w: w);
  void movMR(Mem m, int src, {bool w = false}) => _opMem([0x89], src, m, w: w);
  void movRM64(int dst, Mem m) => _opMem([0x8b], dst, m, w: true);
  void movMI(Mem m, int imm) {
    _opMem([0xc7], 0, m);
    u32(imm);
  }

  void movRR(int dst, int src, {bool w = false}) =>
      _opReg([0x89], src, dst, w: w);
  void movRI(int dst, int imm) {
    _rex(false, 0, 0, dst);
    u8(0xb8 + (dst & 7));
    u32(imm);
  }

  void movsxdRR(int dst, int src) => _opReg([0x63], dst, src, w: true);

  void bswap(int reg, {bool w = false}) {
    _rex(w, 0, 0, reg);
    u8(0x0f);
    u8(0xc8 + (reg & 7));
  }

  void swap16(int reg) {
    u8(0x66);
    _opReg([0xc1], 1, reg);
    u8(8);
  }

  void movRI64(int dst, int imm) {
    _rex(true, 0, 0, dst);
    u8(0xb8 + (dst & 7));
    u64(imm);
  }

  /// [movRI64] with the shortest encoding: a 32-bit move when [imm] fits
  /// unsigned, or a sign-extended 32-bit immediate when it fits signed
  void movRI64Short(int dst, int imm) {
    if (imm >= 0 && imm <= 0xffffffff) {
      movRI(dst, imm);
    } else if (imm == imm.toSigned(32)) {
      _opReg([0xc7], 0, dst, w: true);
      u32(imm & 0xffffffff);
    } else {
      movRI64(dst, imm);
    }
  }

  void mov16MR(Mem m, int src) {
    u8(0x66);
    _opMem([0x89], src, m);
  }

  void mov8MR(Mem m, int src) => _opMem([0x88], src, m, byteReg: true);

  void movzx8RM(int dst, Mem m, {bool w = false}) =>
      _opMem([0x0f, 0xb6], dst, m, w: w);
  void movzx16RM(int dst, Mem m, {bool w = false}) =>
      _opMem([0x0f, 0xb7], dst, m, w: w);
  void movsx8RM(int dst, Mem m, {bool w = false}) =>
      _opMem([0x0f, 0xbe], dst, m, w: w);
  void movsx16RM(int dst, Mem m, {bool w = false}) =>
      _opMem([0x0f, 0xbf], dst, m, w: w);
  void movzx8RR(int dst, int src, {bool w = false}) {
    _rex(w, dst, 0, src, force: src >= 4);
    u8(0x0f);
    u8(0xb6);
    _modrmReg(dst, src);
  }

  void movzx16RR(int dst, int src, {bool w = false}) =>
      _opReg([0x0f, 0xb7], dst, src, w: w);
  void movsx8RR(int dst, int src, {bool w = false}) {
    _rex(w, dst, 0, src, force: src >= 4);
    u8(0x0f);
    u8(0xbe);
    _modrmReg(dst, src);
  }

  void movsx16RR(int dst, int src, {bool w = false}) =>
      _opReg([0x0f, 0xbf], dst, src, w: w);

  // arithmetic

  void aluRM(int alu, int dst, Mem m, {bool w = false}) =>
      _opMem([alu * 8 + 3], dst, m, w: w);
  void aluRR(int alu, int dst, int src, {bool w = false}) =>
      _opReg([alu * 8 + 3], dst, src, w: w);
  void aluRI(int alu, int dst, int imm, {bool w = false}) {
    _rex(w, 0, 0, dst);
    if (imm >= -128 && imm < 128) {
      u8(0x83);
      _modrmReg(alu, dst);
      u8(imm);
    } else {
      u8(0x81);
      _modrmReg(alu, dst);
      u32(imm);
    }
  }

  void aluMI(int alu, Mem m, int imm) {
    if (imm >= -128 && imm < 128) {
      _opMem([0x83], alu, m);
      u8(imm);
    } else {
      _opMem([0x81], alu, m);
      u32(imm);
    }
  }

  void testRR64(int a, int b) => _opReg([0x85], b, a, w: true);
  void testRR(int a, int b, {bool w = false}) => _opReg([0x85], b, a, w: w);
  void testRI(int reg, int imm, {bool w = false}) {
    _rex(w, 0, 0, reg);
    u8(0xf7);
    _modrmReg(0, reg);
    u32(imm);
  }

  void shiftRCl(int shift, int dst, {bool w = false}) =>
      _opReg([0xd3], shift, dst, w: w);
  void shiftRI(int shift, int dst, int imm, {bool w = false}) {
    _opReg([0xc1], shift, dst, w: w);
    u8(imm);
  }

  void imulRI(int dst, int imm, {bool w = false}) {
    _opReg([imm >= -128 && imm < 128 ? 0x6b : 0x69], dst, dst, w: w);
    if (imm >= -128 && imm < 128) {
      u8(imm);
    } else {
      u32(imm);
    }
  }

  void imulRR(int dst, int src, {bool w = false}) =>
      _opReg([0x0f, 0xaf], dst, src, w: w);
  void imul1R(int src, {bool w = false}) => _opReg([0xf7], 5, src, w: w);
  void mul1R(int src, {bool w = false}) => _opReg([0xf7], 4, src, w: w);

  /// Sign-extend EAX into EDX:EAX or RAX into RDX:RAX before signed division.
  void signExtendDiv({bool w = false}) {
    if (w) u8(0x48);
    u8(0x99); // CDQ / CQO
  }

  /// Divide EDX:EAX or RDX:RAX by src (quotient in AX, remainder in DX).
  void divR(int src, {required bool signed, bool w = false}) =>
      _opReg([0xf7], signed ? 7 : 6, src, w: w);

  void imulRM(int dst, Mem m, {bool w = false}) =>
      _opMem([0x0f, 0xaf], dst, m, w: w);

  /// edx:eax = eax * [m], signed
  void imul1M(Mem m, {bool w = false}) => _opMem([0xf7], 5, m, w: w);

  /// edx:eax = eax * [m], unsigned
  void mul1M(Mem m, {bool w = false}) => _opMem([0xf7], 4, m, w: w);

  void setcc(int cc, int dst) {
    _rex(false, 0, 0, dst, force: dst >= 4);
    u8(0x0f);
    u8(0x90 + cc);
    _modrmReg(0, dst);
  }

  void cmovRR(int cc, int dst, int src, {bool w = false}) =>
      _opReg([0x0f, 0x40 + cc], dst, src, w: w);
  void cmovRM(int cc, int dst, Mem m, {bool w = false}) =>
      _opMem([0x0f, 0x40 + cc], dst, m, w: w);

  // SSE2 on XMM registers by number; [prefix] 0 for none

  void sseRR(int prefix, int op, int reg, int rm) {
    _checkLegacySse();
    if (prefix != 0) u8(prefix);
    _opReg([0x0f, op], reg, rm);
  }

  void sseRM(int prefix, int op, int reg, Mem m) {
    _checkLegacySse();
    if (prefix != 0) u8(prefix);
    _opMem([0x0f, op], reg, m);
  }

  /// with the RIP-relative memory operand at [l], which the instruction
  /// ends with
  void sseRL(int prefix, int op, int reg, Label l) {
    _checkLegacySse();
    if (prefix != 0) u8(prefix);
    _rex(false, reg, 0, 0);
    u8(0x0f);
    u8(op);
    u8((reg & 7) << 3 | 5);
    _rel32(l);
  }

  void movdquRM(int x, Mem m) => sseRM(0xf3, 0x6f, x, m);
  void movdquMR(Mem m, int x) => sseRM(0xf3, 0x7f, x, m);
  void movdqaRR(int dst, int src) => sseRR(0x66, 0x6f, dst, src);
  void movdqaRL(int dst, Label l) => sseRL(0x66, 0x6f, dst, l);

  /// MOVD from the 32-bit register [src] to [x]
  void movdXR(int x, int src) => sseRR(0x66, 0x6e, x, src);

  /// MOVD from the low lane of [x] to the 32-bit register [dst]
  void movdRX(int dst, int x) => sseRR(0x66, 0x7e, x, dst);
  void movmskps(int dst, int x) => sseRR(0, 0x50, dst, x);

  /// PMOVMSKB: the sign bits of the bytes of [x] to [dst]
  void pmovmskb(int dst, int x) => sseRR(0x66, 0xd7, dst, x);

  /// PSHUFLW: the low four words of [dst] picked from [src] by [imm]
  void pshuflw(int dst, int src, int imm) {
    sseRR(0xf2, 0x70, dst, src);
    u8(imm);
  }

  /// PSHUFHW: the high four words of [dst] picked from [src] by [imm]
  void pshufhw(int dst, int src, int imm) {
    sseRR(0xf3, 0x70, dst, src);
    u8(imm);
  }

  void pshufd(int dst, int src, int imm) {
    sseRR(0x66, 0x70, dst, src);
    u8(imm);
  }

  void shufps(int dst, int src, int imm) {
    sseRR(0, 0xc6, dst, src);
    u8(imm);
  }

  /// SHUFPD: the low lane of [dst] from lane `imm & 1` of [dst], the high
  /// lane from lane `imm >> 1 & 1` of [src]
  void shufpd(int dst, int src, int imm) {
    sseRR(0x66, 0xc6, dst, src);
    u8(imm);
  }

  /// CMPPD with the predicate [imm] (0 EQ, 1 LT, 2 LE, 4 NEQ, 5 NLT, 6 NLE)
  void cmppd(int dst, int src, int imm) {
    sseRR(0x66, 0xc2, dst, src);
    u8(imm);
  }

  void cvtdq2pd(int dst, int src) => sseRR(0xf3, 0xe6, dst, src);
  void cvtps2pd(int dst, int src) => sseRR(0, 0x5a, dst, src);
  void cvttpd2dq(int dst, int src) => sseRR(0x66, 0xe6, dst, src);
  void punpcklqdq(int dst, int src) => sseRR(0x66, 0x6c, dst, src);

  void shufpdRM(int dst, Mem m, int imm) {
    sseRM(0x66, 0xc6, dst, m);
    u8(imm);
  }

  /// PSLLQ (/6) or PSRLQ (/2) by [imm]
  void shiftQI(int digit, int x, int imm) {
    sseRR(0x66, 0x73, digit, x);
    u8(imm);
  }

  /// PSRLD (/2) or PSRAD (/4) by [imm]
  void shiftDI(int digit, int x, int imm) {
    sseRR(0x66, 0x72, digit, x);
    u8(imm);
  }

  // AVX / AVX2 / FMA (VEX-encoded 128-bit XMM and 256-bit YMM operations)

  /// Emits a 2-byte or 3-byte VEX prefix.
  /// [pp]: 0 none, 1 = 0x66, 2 = 0xF3, 3 = 0xF2.
  /// [map]: 1 = 0F, 2 = 0F 38, 3 = 0F 3A.
  void _vex(int pp, int map, int reg, int index, int rm, int vvvv,
      {bool y = true, bool w = false}) {
    final r = ((reg >> 3) & 1) ^ 1;
    final x = ((index >> 3) & 1) ^ 1;
    final b = ((rm >> 3) & 1) ^ 1;
    final v = (~vvvv) & 0xf;
    final l = y ? 1 : 0;
    if (map == 1 && !w && x == 1 && b == 1) {
      u8(0xc5);
      u8((r << 7) | (v << 3) | (l << 2) | pp);
      return;
    }
    u8(0xc4);
    u8((r << 7) | (x << 6) | (b << 5) | map);
    u8((w ? 0x80 : 0) | (v << 3) | (l << 2) | pp);
  }

  void vexRR(int pp, int map, int op, int reg, int vvvv, int rm,
      {bool y = true, bool w = false}) {
    _vex(pp, map, reg, 0, rm, vvvv, y: y, w: w);
    u8(op);
    _modrmReg(reg, rm);
  }

  void vexRM(int pp, int map, int op, int reg, int vvvv, Mem m,
      {bool y = true, bool w = false}) {
    _vex(pp, map, reg, m.index < 0 ? 0 : m.index, m.base, vvvv, y: y, w: w);
    u8(op);
    _modrmMem(reg, m);
  }

  /// VEX instruction with a RIP-relative memory operand at [l] (must have no
  /// trailing immediate byte).
  void vexRL(int pp, int map, int op, int reg, int vvvv, Label l,
      {bool y = true, bool w = false}) {
    _vex(pp, map, reg, 0, 0, vvvv, y: y, w: w);
    u8(op);
    u8((reg & 7) << 3 | 5);
    _rel32(l);
  }

  void vzeroupper() {
    u8(0xc5);
    u8(0xf8);
    u8(0x77);
  }

  void vmovdqaRR(int dst, int src, {bool y = true}) =>
      vexRR(1, 1, 0x6f, dst, 0, src, y: y);
  void vmovdqaRM(int dst, Mem m, {bool y = true}) =>
      vexRM(1, 1, 0x6f, dst, 0, m, y: y);
  void vmovdqaMR(Mem m, int src, {bool y = true}) =>
      vexRM(1, 1, 0x7f, src, 0, m, y: y);
  void vmovdqaRL(int dst, Label l, {bool y = true}) =>
      vexRL(1, 1, 0x6f, dst, 0, l, y: y);
  void vmovdquRM(int dst, Mem m, {bool y = true}) =>
      vexRM(2, 1, 0x6f, dst, 0, m, y: y);
  void vmovdquMR(Mem m, int src, {bool y = true}) =>
      vexRM(2, 1, 0x7f, src, 0, m, y: y);
  void vmovdquRL(int dst, Label l, {bool y = true}) =>
      vexRL(2, 1, 0x6f, dst, 0, l, y: y);

  void vpmovzxdqRR(int dst, int src, {bool y = true}) =>
      vexRR(1, 2, 0x35, dst, 0, src, y: y);
  void vpmovzxdqRM(int dst, Mem m, {bool y = true}) =>
      vexRM(1, 2, 0x35, dst, 0, m, y: y);
  void vpbroadcastdRR(int dst, int src, {bool y = true}) =>
      vexRR(1, 2, 0x58, dst, 0, src, y: y);
  void vbroadcastsdRR(int dst, int src) => vexRR(1, 2, 0x19, dst, 0, src);
  void vbroadcastsdRL(int dst, Label l) => vexRL(1, 2, 0x19, dst, 0, l);

  void vextracti128RR(int dstXmm, int srcYmm, int imm) {
    vexRR(1, 3, 0x39, srcYmm, 0, dstXmm);
    u8(imm);
  }

  void vinserti128RR(int dstYmm, int src1Ymm, int src2Xmm, int imm) {
    vexRR(1, 3, 0x38, dstYmm, src1Ymm, src2Xmm);
    u8(imm);
  }

  void vaddpdRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0x58, dst, a, b, y: y);
  void vaddpdRM(int dst, int a, Mem m, {bool y = true}) =>
      vexRM(1, 1, 0x58, dst, a, m, y: y);
  void vsubpdRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0x5c, dst, a, b, y: y);
  void vsubpdRM(int dst, int a, Mem m, {bool y = true}) =>
      vexRM(1, 1, 0x5c, dst, a, m, y: y);
  void vmulpdRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0x59, dst, a, b, y: y);
  void vmulpdRM(int dst, int a, Mem m, {bool y = true}) =>
      vexRM(1, 1, 0x59, dst, a, m, y: y);

  /// `dst = a * b + dst`
  void vfmadd231pdRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 2, 0xb8, dst, a, b, y: y, w: true);
  void vfmadd231pdRM(int dst, int a, Mem m, {bool y = true}) =>
      vexRM(1, 2, 0xb8, dst, a, m, y: y, w: true);

  /// `dst = -(a * b) + dst`
  void vfnmadd231pdRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 2, 0xbc, dst, a, b, y: y, w: true);
  void vfnmadd231pdRM(int dst, int a, Mem m, {bool y = true}) =>
      vexRM(1, 2, 0xbc, dst, a, m, y: y, w: true);

  void vcmppdRR(int dst, int a, int b, int imm, {bool y = true}) {
    vexRR(1, 1, 0xc2, dst, a, b, y: y);
    u8(imm);
  }

  void vcvtdq2pdRR(int dst, int src, {bool y = true}) =>
      vexRR(2, 1, 0xe6, dst, 0, src, y: y);
  void vcvttpd2dqRR(int dst, int src, {bool y = true}) =>
      vexRR(1, 1, 0xe6, dst, 0, src, y: y);
  void vmovmskpd(int dstGpr, int src, {bool y = true}) =>
      vexRR(1, 1, 0x50, dstGpr, 0, src, y: y);
  void vmovmskps(int dstGpr, int src, {bool y = false}) =>
      vexRR(0, 1, 0x50, dstGpr, 0, src, y: y);
  void vpmovmskb(int dstGpr, int src, {bool y = false}) =>
      vexRR(1, 1, 0xd7, dstGpr, 0, src, y: y);
  void vmovdXR(int x, int src, {bool wide = false}) =>
      vexRR(1, 1, 0x6e, x, 0, src, y: false, w: wide);
  void vmovdRX(int dst, int x, {bool wide = false}) =>
      vexRR(1, 1, 0x7e, x, 0, dst, y: false, w: wide);
  void vmovssRR(int dst, int a, int b) => vexRR(2, 1, 0x10, dst, a, b, y: false);
  void vpunpcklqdqRR(int dst, int a, int b, {bool y = false}) =>
      vexRR(1, 1, 0x6c, dst, a, b, y: y);

  void vpshuflwRR(int dst, int src, int imm, {bool y = false}) {
    vexRR(3, 1, 0x70, dst, 0, src, y: y);
    u8(imm);
  }

  void vpshufhwRR(int dst, int src, int imm, {bool y = false}) {
    vexRR(2, 1, 0x70, dst, 0, src, y: y);
    u8(imm);
  }

  void vshufpdRR(int dst, int a, int b, int imm, {bool y = false}) {
    vexRR(1, 1, 0xc6, dst, a, b, y: y);
    u8(imm);
  }

  void vshufpdRM(int dst, int a, Mem m, int imm, {bool y = false}) {
    vexRM(1, 1, 0xc6, dst, a, m, y: y);
    u8(imm);
  }

  void vpermqRR(int dst, int src, int imm) {
    vexRR(1, 3, 0x00, dst, 0, src, w: true);
    u8(imm);
  }

  void vpshufdRR(int dst, int src, int imm, {bool y = true}) {
    vexRR(1, 1, 0x70, dst, 0, src, y: y);
    u8(imm);
  }

  void vshufpsRR(int dst, int a, int b, int imm, {bool y = false}) {
    vexRR(0, 1, 0xc6, dst, a, b, y: y);
    u8(imm);
  }

  void vpblenddRR(int dst, int a, int b, int imm, {bool y = false}) {
    vexRR(1, 3, 0x02, dst, a, b, y: y);
    u8(imm);
  }

  /// VPSLLQ (/6) or VPSRLQ (/2) by [imm]: `dst = src op imm`.
  void vshiftQI(int digit, int dst, int src, int imm, {bool y = true}) {
    vexRR(1, 1, 0x73, digit, dst, src, y: y);
    u8(imm);
  }

  /// VPSRLD (/2), VPSRAD (/4) or VPSLLD (/6) by [imm]: `dst = src op imm`.
  void vshiftDI(int digit, int dst, int src, int imm, {bool y = true}) {
    vexRR(1, 1, 0x72, digit, dst, src, y: y);
    u8(imm);
  }

  void vpandRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0xdb, dst, a, b, y: y);
  void vpandRL(int dst, int a, Label l, {bool y = true}) =>
      vexRL(1, 1, 0xdb, dst, a, l, y: y);
  void vpandnRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0xdf, dst, a, b, y: y);
  void vporRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0xeb, dst, a, b, y: y);
  void vpxorRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0xef, dst, a, b, y: y);
  void vpxorRL(int dst, int a, Label l, {bool y = true}) =>
      vexRL(1, 1, 0xef, dst, a, l, y: y);

  /// Sets ZF when the intersection of [a] and [b] is empty.
  void vptestRR(int a, int b, {bool y = true}) =>
      vexRR(1, 2, 0x17, a, 0, b, y: y);

  void vpaddqRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0xd4, dst, a, b, y: y);
  void vpaddqRL(int dst, int a, Label l, {bool y = true}) =>
      vexRL(1, 1, 0xd4, dst, a, l, y: y);
  void vpadddRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0xfe, dst, a, b, y: y);
  void vpsubdRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0xfa, dst, a, b, y: y);
  void vpsubdRL(int dst, int a, Label l, {bool y = true}) =>
      vexRL(1, 1, 0xfa, dst, a, l, y: y);
  void vpcmpeqdRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0x76, dst, a, b, y: y);
  void vpcmpeqqRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 2, 0x29, dst, a, b, y: y);
  void vpcmpgtdRR(int dst, int a, int b, {bool y = true}) =>
      vexRR(1, 1, 0x66, dst, a, b, y: y);

  void vpcmpgtqRR(int dst, int a, int b) => vexRR(1, 2, 0x37, dst, a, b);
  void vpcmpgtqRL(int dst, int a, Label b) => vexRL(1, 2, 0x37, dst, a, b);

  // control flow

  void bind(Label l) {
    l.offset = offset;
  }

  void _rel32(Label l) {
    l._uses.add(offset);
    u32(0);
  }

  void jmp(Label l) {
    u8(0xe9);
    _rel32(l);
  }

  void jcc(int cc, Label l) {
    u8(0x0f);
    u8(0x80 + cc);
    _rel32(l);
  }

  /// jumps to an absolute address within ±2GiB of the code at [base]
  void jmpAbs(int target, int base) {
    u8(0xe9);
    u32(target - (base + offset + 4));
  }

  void jmpR(int r) => _opReg([0xff], 4, r);
  void callR(int r) => _opReg([0xff], 2, r);
  void push(int r) {
    _rex(false, 0, 0, r);
    u8(0x50 + (r & 7));
  }

  void pop(int r) {
    _rex(false, 0, 0, r);
    u8(0x58 + (r & 7));
  }

  void ret() => u8(0xc3);

  /// resolves the rel32 fields of every label
  void link(Iterable<Label> labels) {
    for (final l in labels) {
      if (l.offset < 0 && l._uses.isNotEmpty) {
        throw StateError('unbound label');
      }
      for (final use in l._uses) {
        final rel = l.offset - (use + 4);
        for (int i = 0; i < 4; i++) {
          _b[use + i] = rel >> (8 * i);
        }
      }
    }
  }
}
