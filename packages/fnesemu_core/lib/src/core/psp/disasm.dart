/// Allegrex instruction formatting: the MIPS32 integer core with its
/// extensions, the FPU and the multimedia coprocessor (VFPU). It follows
/// the decoding of allegrex.dart and vfpu.dart and never reads machine
/// state.
library;

import 'dart:math' as math;

import '../../components/mips/disasm.dart';

class AllegrexDisasm {
  static const regs = MipsDisasm.gpr;
  static final _cop0 = [for (var i = 0; i < 32; i++) '\$$i'];

  static const _vfpuCompare = [
    'fl', 'eq', 'lt', 'le', 'tr', 'ne', 'ge', 'gt', //
    'ez', 'en', 'ei', 'es', 'nz', 'nn', 'ni', 'ns', //
  ];

  /// The three-operand operations by (major opcode << 4) | function.
  static const _arith = {
    0x180: 'vadd',
    0x181: 'vsub',
    0x187: 'vdiv',
    0x190: 'vmul',
    0x191: 'vdot',
    0x192: 'vscl',
    0x194: 'vhdp',
    0x195: 'vcrs',
    0x196: 'vdet',
    0x1b2: 'vmin',
    0x1b3: 'vmax',
    0x1b5: 'vscmp',
    0x1b6: 'vsge',
    0x1b7: 'vslt',
  };

  /// The one-source operations of VFPU4 with the rs field zero, by the
  /// selector at bits 22-16.
  static const _unary = {
    0x00: 'vmov',
    0x01: 'vabs',
    0x02: 'vneg',
    0x03: 'vidt',
    0x04: 'vsat0',
    0x05: 'vsat1',
    0x06: 'vzero',
    0x07: 'vone',
    0x10: 'vrcp',
    0x11: 'vrsq',
    0x12: 'vsin',
    0x13: 'vcos',
    0x14: 'vexp2',
    0x15: 'vlog2',
    0x16: 'vsqrt',
    0x17: 'vasin',
    0x18: 'vnrcp',
    0x1a: 'vnsin',
    0x1c: 'vrexp2',
    0x20: 'vrnds',
    0x21: 'vrndi',
    0x22: 'vrndf1',
    0x23: 'vrndf2',
    0x32: 'vf2h',
    0x33: 'vh2f',
    0x38: 'vuc2i',
    0x39: 'vc2i',
    0x3a: 'vus2i',
    0x3b: 'vs2i',
    0x3c: 'vi2uc',
    0x3d: 'vi2c',
    0x3e: 'vi2us',
    0x3f: 'vi2s',
    0x40: 'vsrt1',
    0x41: 'vsrt2',
    0x42: 'vbfy1',
    0x43: 'vbfy2',
    0x44: 'vocp',
    0x45: 'vsocp',
    0x46: 'vfad',
    0x47: 'vavg',
    0x48: 'vsrt3',
    0x49: 'vsrt4',
    0x4a: 'vsgn',
    0x50: 'vmfvc',
    0x51: 'vmtvc',
    0x59: 'vt4444',
    0x5a: 'vt5551',
    0x5b: 'vt5650',
  };

  /// The names of the vcst constants, from selector 0x60.
  static const _constants = [
    '0', 'huge', 'sqrt2', 'sqrt1_2', '2_sqrtpi', '2_pi', '1_pi', 'pi_4', //
    'pi_2', 'pi', 'e', 'log2e', 'log10e', 'ln2', 'ln10', '2pi', //
    'pi_6', 'log10two', 'log2ten', 'sqrt3_2', //
  ];

  /// The constants a source prefix substitutes, by swizzle plus four
  /// when the absolute-value bit is set.
  static const _prefixConstants = [
    '0', '1', '2', '1/2', '3', '1/3', '1/4', '1/6', //
  ];

  static String _hex(int value) => MipsDisasm.hex(value);

  static String _imm(int value) => value < 0
      ? '-0x${(-value).toRadixString(16)}'
      : '0x${value.toRadixString(16)}';

  static String _unknown(int word) => '.word ${_hex(word)}';

  /// A single element: S, the matrix, the column and the row.
  static String single(int o) => 'S${(o >> 2) & 7}${o & 3}${(o >> 5) & 3}';

  /// A vector of [n] lanes: a column (C, the matrix, the column and the
  /// first row) or a row (R, the matrix, the row and the first column).
  static String vector(int o, int n) {
    if (n == 1) return single(o);
    final half = (o >> 6) & 1;
    final start = n == 2 ? half * 2 : (n == 3 ? half : 0);
    return '${o & 0x20 == 0 ? 'C' : 'R'}${(o >> 2) & 7}${o & 3}$start';
  }

  /// A matrix of [n] by [n]: M, or E for the transposed form, then the
  /// matrix and the offsets of its first row and column.
  static String matrix(int o, int n) {
    final half = (o >> 6) & 1;
    final start = n == 2 ? half * 2 : (n == 3 ? half : 0);
    return '${o & 0x20 == 0 ? 'M' : 'E'}${(o >> 2) & 7}${o & 3}$start';
  }

  static String _control(int index) => switch (index) {
        128 => 'vpfxs',
        129 => 'vpfxt',
        130 => 'vpfxd',
        131 => 'vcc',
        >= 136 && <= 143 => 'rcx${index - 136}',
        < 128 => single(index),
        _ => 'vc$index',
      };

  /// Formats [word] fetched at [pc].
  static String disasm(int word, int pc) {
    final m = MipsDisasm(word, pc);
    final s = m.s, t = m.t, d = m.d, rd = m.rd, sa = m.sa;
    final own = switch (m.op) {
      0 => switch (m.fn) {
          2 when m.rs == 1 => 'rotr $d, $t, $sa',
          6 when sa & 1 != 0 => 'rotrv $d, $t, $s',
          10 || 11 => '${m.fn == 10 ? 'movz' : 'movn'} $d, $s, $t',
          22 || 23 => '${m.fn == 22 ? 'clz' : 'clo'} $d, $s',
          28 || 29 || 46 || 47 =>
            '${const {28: 'madd', 29: 'maddu', 46: 'msub', 47: 'msubu'}[m.fn]} $s, $t',
          44 || 45 => '${m.fn == 44 ? 'max' : 'min'} $d, $s, $t',
          _ => null,
        },
      1 when m.rt == 0x1f => 'synci ${m.address}',
      0x10 => switch (m.rs) {
          0x0b => '${word & 0x20 != 0 ? 'ei' : 'di'} $t',
          0x10 when m.fn == 0x18 => 'eret',
          _ => m.cop0(_cop0),
        },
      0x1c => switch (m.fn) {
          0x00 || 0x01 || 0x04 || 0x05 =>
            '${const {0: 'madd', 1: 'maddu', 4: 'msub', 5: 'msubu'}[m.fn]} $s, $t',
          0x02 => 'mul $d, $s, $t',
          0x20 || 0x21 => '${m.fn == 0x20 ? 'clz' : 'clo'} $d, $s',
          _ => null,
        },
      0x1f => switch (m.fn) {
          0x00 => 'ext $t, $s, $sa, ${rd + 1}',
          0x04 => 'ins $t, $s, $sa, ${rd - sa + 1}',
          0x20 => switch (sa) {
              0x02 => 'wsbh $d, $t',
              0x03 => 'wsbw $d, $t',
              0x10 => 'seb $d, $t',
              0x14 => 'bitrev $d, $t',
              0x18 => 'seh $d, $t',
              _ => null,
            },
          _ => null,
        },
      0x33 => 'pref ${m.rt}, ${m.address}',
      0x12 => _cop2(m.word, pc),
      0x18 || 0x19 || 0x1b => _vfpuArith(m.word),
      0x32 || 0x35 || 0x36 || 0x3a || 0x3d || 0x3e => _vfpuMemory(m.word),
      0x34 => _vfpu4(m.word),
      0x37 => _vfpu5(m.word),
      0x3c => _vfpu6(m.word),
      0x3f => switch (m.word) {
          0xffff0000 => 'vnop',
          0xffff0320 => 'vsync',
          0xffff040d => 'vflush',
          _ when m.word >>> 16 == 0xffff => 'vsync 0x${m.imm.toRadixString(16)}',
          _ => null,
        },
      _ => null,
    };
    return own ?? m.common(mips2: true) ?? m.cop1() ?? m.unknown;
  }

  static String _cop2(int word, int pc) {
    final rs = (word >> 21) & 31, t = regs[(word >> 16) & 31];
    final reg = ((word >> 11) & 0x1f) | (((word >> 6) & 3) << 5);
    return switch (rs) {
      0 => 'mfv $t, ${single(reg)}',
      4 => 'mtv $t, ${single(reg)}',
      2 => 'cfc2 $t, \$${(word >> 11) & 31}',
      6 => 'ctc2 $t, \$${(word >> 11) & 31}',
      3 => 'mfvc $t, ${_control(word & 0xff)}',
      7 => 'mtvc $t, ${_control(word & 0xff)}',
      8 =>
        'bv${(word >> 16) & 1 == 0 ? 'f' : 't'}${(word >> 17) & 1 != 0 ? 'l' : ''} '
            '${(word >> 18) & 7}, ${_hex(pc + 4 + (word & 0xffff).toSigned(16) * 4)}',
      _ => _unknown(word),
    };
  }

  static int _size(int word) => ((word >> 15) & 1) * 2 + ((word >> 7) & 1) + 1;

  static String _suffix(int n) => const ['', '.s', '.p', '.t', '.q'][n];

  static String _vfpuArith(int word) {
    final op = word >>> 26, func = (word >> 23) & 7, n = _size(word);
    final vd = word & 0x7f, vs = (word >> 8) & 0x7f, vt = (word >> 16) & 0x7f;
    if (op == 0x1b && func == 0) {
      final cond = word & 0xf;
      return 'vcmp${_suffix(n)} ${_vfpuCompare[cond]}, '
          '${vector(vs, n)}, ${vector(vt, n)}';
    }
    final key = (op << 4) | func;
    final name = _arith[key];
    if (name == null) return _unknown(word);
    final dest = switch (key) {
      0x191 || 0x194 || 0x196 => single(vd),
      _ => vector(vd, n),
    };
    final second = key == 0x192 ? single(vt) : vector(vt, n);
    return '$name${_suffix(n)} $dest, ${vector(vs, n)}, $second';
  }

  static String _vfpuMemory(int word) {
    final op = word >>> 26;
    final reg = (((word >> 16) & 0x1f) | ((word & 3) << 5)) & 0x7f;
    final offset = ((word & 0xffff) & ~3).toSigned(16);
    final at = '${_imm(offset)}(${regs[(word >> 21) & 31]})';
    final right = (word >> 1) & 1 != 0;
    return switch (op) {
      0x32 => 'lv.s ${single(reg)}, $at',
      0x3a => 'sv.s ${single(reg)}, $at',
      0x36 => 'lv.q ${vector(reg, 4)}, $at',
      0x3e => 'sv.q ${vector(reg, 4)}, $at',
      0x35 => 'lv${right ? 'r' : 'l'}.q ${vector(reg, 4)}, $at',
      _ => 'sv${right ? 'r' : 'l'}.q ${vector(reg, 4)}, $at',
    };
  }

  static String _vfpu4(int word) {
    final family = (word >> 23) & 7, sel = (word >> 16) & 0x7f;
    final vd = word & 0x7f, vs = (word >> 8) & 0x7f, n = _size(word);
    final x = _suffix(n);
    if (family == 4) {
      const names = ['vf2in', 'vf2iz', 'vf2iu', 'vf2id'];
      return '${names[(word >> 21) & 3]}$x ${vector(vd, n)}, '
          '${vector(vs, n)}, ${(word >> 16) & 31}';
    }
    if (family == 5) {
      final sub = (word >> 21) & 3;
      if (sub == 0) {
        return 'vi2f$x ${vector(vd, n)}, ${vector(vs, n)}, ${(word >> 16) & 31}';
      }
      if (sub == 1) {
        return 'vcmov${(word >> 19) & 1 == 0 ? 't' : 'f'}$x '
            '${vector(vd, n)}, ${vector(vs, n)}, ${(word >> 16) & 7}';
      }
      return _unknown(word);
    }
    if (family != 0) return _unknown(word);
    if (sel >= 0x60 && sel <= 0x73) {
      return 'vcst$x ${vector(vd, n)}, ${_constants[sel - 0x60]}';
    }
    final name = _unary[sel];
    if (name == null) return _unknown(word);
    int half(int m) => m < 2 ? 1 : m ~/ 2;
    return switch (sel) {
      0x03 ||
      0x06 ||
      0x07 ||
      0x21 ||
      0x22 ||
      0x23 =>
        '$name$x ${vector(vd, n)}',
      0x20 => '$name$x ${single(vs)}',
      0x46 || 0x47 => '$name$x ${single(vd)}, ${vector(vs, n)}',
      0x32 ||
      0x3e ||
      0x3f ||
      0x59 ||
      0x5a ||
      0x5b =>
        '$name$x ${vector(vd, half(n))}, ${vector(vs, n)}',
      0x3c || 0x3d => '$name$x ${single(vd)}, ${vector(vs, n)}',
      0x33 ||
      0x3a ||
      0x3b =>
        '$name$x ${vector(vd, math.min(n * 2, 4))}, ${vector(vs, n)}',
      0x38 || 0x39 => '$name$x ${vector(vd, 4)}, ${single(vs)}',
      0x50 => '$name ${single(vd)}, ${_control(128 + (vs & 0x7f))}',
      0x51 => '$name ${_control(128 + (vd & 0x7f))}, ${single(vs)}',
      _ => '$name$x ${vector(vd, n)}, ${vector(vs, n)}',
    };
  }

  static String _vfpu5(int word) {
    final func = (word >> 23) & 7;
    final reg = (word >> 16) & 0x7f;
    return switch (func) {
      0 => 'vpfxs ${_sourcePrefix(word)}',
      2 => 'vpfxt ${_sourcePrefix(word)}',
      4 => 'vpfxd ${_destPrefix(word)}',
      6 => 'viim.s ${single(reg)}, ${(word & 0xffff).toSigned(16)}',
      7 => 'vfim.s ${single(reg)}, ${_half(word & 0xffff)}',
      _ => _unknown(word),
    };
  }

  /// A source prefix: per lane a swizzle or a constant, with absolute
  /// value and negation.
  static String _sourcePrefix(int word) {
    final lanes = [
      for (var i = 0; i < 4; i++)
        () {
          final swizzle = (word >> (i * 2)) & 3;
          final abs = (word >> (8 + i)) & 1 != 0;
          final constant = (word >> (12 + i)) & 1 != 0;
          final negate = (word >> (16 + i)) & 1 != 0;
          final value = constant
              ? _prefixConstants[swizzle + (abs ? 4 : 0)]
              : (abs ? '|${'xyzw'[swizzle]}|' : 'xyzw'[swizzle]);
          return '${negate ? '-' : ''}$value';
        }(),
    ];
    return '[${lanes.join(', ')}]';
  }

  /// A destination prefix: per lane a saturation or a write mask.
  static String _destPrefix(int word) {
    final lanes = [
      for (var i = 0; i < 4; i++)
        (word >> (8 + i)) & 1 != 0
            ? 'm'
            : switch ((word >> (i * 2)) & 3) {
                1 => '0:1',
                3 => '-1:1',
                _ => '',
              },
    ];
    return '[${lanes.join(', ')}]';
  }

  static String _half(int bits) {
    final sign = bits & 0x8000 != 0 ? -1.0 : 1.0;
    final exponent = (bits >> 10) & 0x1f, mantissa = bits & 0x3ff;
    if (exponent == 0x1f) {
      return mantissa == 0 ? '${sign < 0 ? '-' : ''}inf' : 'nan';
    }
    final value = exponent == 0
        ? mantissa / 1024 * math.pow(2.0, -14)
        : (1 + mantissa / 1024) * math.pow(2.0, exponent - 15);
    return '${sign * value}';
  }

  static String _vfpu6(int word) {
    final func = (word >> 23) & 7, sel = (word >> 16) & 0x7f;
    final vd = word & 0x7f, vs = (word >> 8) & 0x7f, vt = (word >> 16) & 0x7f;
    final n = _size(word), x = _suffix(n);
    if (func == 7 && sel >= 0x20) {
      final imm = sel & 0x1f;
      final cosLane = imm & 3, sinLane = (imm >> 2) & 3;
      final sine = imm & 0x10 != 0 ? '-s' : 's';
      final lanes = [
        for (var i = 0; i < n; i++)
          i == cosLane
              ? 'c'
              : (sinLane == cosLane || i == sinLane ? sine : '0'),
      ];
      return 'vrot$x ${vector(vd, n)}, ${single(vs)}, [${lanes.join(', ')}]';
    }
    if (func == 7) {
      return switch (sel) {
        0 => 'vmmov$x ${matrix(vd, n)}, ${matrix(vs, n)}',
        3 => 'vmidt$x ${matrix(vd, n)}',
        6 => 'vmzero$x ${matrix(vd, n)}',
        7 => 'vmone$x ${matrix(vd, n)}',
        _ => _unknown(word),
      };
    }
    if (func == 0) {
      return 'vmmul$x ${matrix(vd, n)}, ${matrix(vs, n)}, ${matrix(vt, n)}';
    }
    if (func == 4) {
      return 'vmscl$x ${matrix(vd, n)}, ${matrix(vs, n)}, ${single(vt)}';
    }
    if (func >= 1 && func <= 3) {
      final count = func + 1;
      final homogeneous = n == func;
      return '${homogeneous ? 'vhtfm' : 'vtfm'}$count${_suffix(count)} '
          '${vector(vd, count)}, ${matrix(vs, count)}, '
          '${vector(vt, homogeneous ? func : count)}';
    }
    if (func == 5) {
      return n == 4
          ? 'vqmul.q ${vector(vd, 4)}, ${vector(vs, 4)}, ${vector(vt, 4)}'
          : 'vcrsp.t ${vector(vd, 3)}, ${vector(vs, 3)}, ${vector(vt, 3)}';
    }
    return _unknown(word);
  }
}
