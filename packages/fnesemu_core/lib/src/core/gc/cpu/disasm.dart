/// Gekko (PowerPC 750 with paired singles) instruction formatting; never
/// reads machine state.
///
/// The syntax follows the usual PowerPC assembler: lower-case mnemonics,
/// registers as r3, f1 and cr2, decimal immediates, branch targets as
/// absolute addresses, and the simplified mnemonics of the PowerPC
/// Programming Environments Manual where they apply. Condition register
/// bits are written as `eq` for cr0 and `4*cr1+eq` for the other fields.
library;

String _h(int v) => '0x${(v & 0xffffffff).toRadixString(16)}';

String _word(int op) => '.word 0x${op.toRadixString(16).padLeft(8, '0')}';

int _s16(int v) => (v & 0xffff) - ((v & 0x8000) << 1);

const _crBitNames = ['lt', 'gt', 'eq', 'un'];

String _crBit(int bit) {
  final f = bit >> 2;
  final n = _crBitNames[bit & 3];
  return f == 0 ? n : '4*cr$f+$n';
}

const _sprNames = {
  1: 'xer',
  8: 'lr',
  9: 'ctr',
  18: 'dsisr',
  19: 'dar',
  22: 'dec',
  25: 'sdr1',
  26: 'srr0',
  27: 'srr1',
  272: 'sprg0',
  273: 'sprg1',
  274: 'sprg2',
  275: 'sprg3',
  282: 'ear',
  284: 'tbl',
  285: 'tbu',
  287: 'pvr',
  528: 'ibat0u',
  529: 'ibat0l',
  530: 'ibat1u',
  531: 'ibat1l',
  532: 'ibat2u',
  533: 'ibat2l',
  534: 'ibat3u',
  535: 'ibat3l',
  536: 'dbat0u',
  537: 'dbat0l',
  538: 'dbat1u',
  539: 'dbat1l',
  540: 'dbat2u',
  541: 'dbat2l',
  542: 'dbat3u',
  543: 'dbat3l',
  912: 'gqr0',
  913: 'gqr1',
  914: 'gqr2',
  915: 'gqr3',
  916: 'gqr4',
  917: 'gqr5',
  918: 'gqr6',
  919: 'gqr7',
  920: 'hid2',
  921: 'wpar',
  922: 'dmau',
  923: 'dmal',
  936: 'ummcr0',
  937: 'upmc1',
  938: 'upmc2',
  939: 'usia',
  940: 'ummcr1',
  941: 'upmc3',
  942: 'upmc4',
  952: 'mmcr0',
  953: 'pmc1',
  954: 'pmc2',
  955: 'sia',
  956: 'mmcr1',
  957: 'pmc3',
  958: 'pmc4',
  1008: 'hid0',
  1009: 'hid1',
  1010: 'iabr',
  1013: 'dabr',
  1017: 'l2cr',
  1019: 'ictc',
  1020: 'thrm1',
  1021: 'thrm2',
  1022: 'thrm3',
};

/// The TO field values that have a trap simplified mnemonic.
const _trapNames = {
  1: 'lgt',
  2: 'llt',
  4: 'eq',
  5: 'lge',
  6: 'lle',
  8: 'gt',
  12: 'ge',
  16: 'lt',
  20: 'le',
  24: 'ne',
  31: 'u',
};

/// XO-form integer arithmetic of primary opcode 31, by the 9-bit XO;
/// the value is the operand count (2: rD, rA; 3: rD, rA, rB).
const _xoArith = {
  8: ('subfc', 3),
  10: ('addc', 3),
  11: ('mulhwu', 3),
  40: ('subf', 3),
  75: ('mulhw', 3),
  104: ('neg', 2),
  136: ('subfe', 3),
  138: ('adde', 3),
  200: ('subfze', 2),
  202: ('addze', 2),
  232: ('subfme', 2),
  234: ('addme', 2),
  235: ('mullw', 3),
  266: ('add', 3),
  459: ('divwu', 3),
  491: ('divw', 3),
};

/// X-form logical and shift operations of opcode 31: rA, rS, rB.
const _logical = {
  24: 'slw',
  28: 'and',
  60: 'andc',
  124: 'nor',
  284: 'eqv',
  316: 'xor',
  412: 'orc',
  444: 'or',
  476: 'nand',
  536: 'srw',
  792: 'sraw',
};

/// Indexed integer loads and stores of opcode 31: rD, rA|0, rB. The
/// update forms take rA itself, which is printed the same way.
const _indexedInt = {
  20: 'lwarx',
  23: 'lwzx',
  55: 'lwzux',
  87: 'lbzx',
  119: 'lbzux',
  151: 'stwx',
  183: 'stwux',
  215: 'stbx',
  247: 'stbux',
  279: 'lhzx',
  311: 'lhzux',
  310: 'eciwx',
  343: 'lhax',
  375: 'lhaux',
  407: 'sthx',
  438: 'ecowx',
  439: 'sthux',
  533: 'lswx',
  534: 'lwbrx',
  661: 'stswx',
  662: 'stwbrx',
  790: 'lhbrx',
  918: 'sthbrx',
};

/// Indexed floating point loads and stores of opcode 31: frD, rA|0, rB.
const _indexedFloat = {
  535: 'lfsx',
  567: 'lfsux',
  599: 'lfdx',
  631: 'lfdux',
  663: 'stfsx',
  695: 'stfsux',
  727: 'stfdx',
  759: 'stfdux',
  983: 'stfiwx',
};

/// Cache management of opcode 31: rA|0, rB.
const _cache = {
  54: 'dcbst',
  86: 'dcbf',
  246: 'dcbtst',
  278: 'dcbt',
  470: 'dcbi',
  982: 'icbi',
  1014: 'dcbz',
};

/// D-form loads and stores by primary opcode; `true` for floating point.
const _dForm = {
  32: ('lwz', false),
  33: ('lwzu', false),
  34: ('lbz', false),
  35: ('lbzu', false),
  36: ('stw', false),
  37: ('stwu', false),
  38: ('stb', false),
  39: ('stbu', false),
  40: ('lhz', false),
  41: ('lhzu', false),
  42: ('lha', false),
  43: ('lhau', false),
  44: ('sth', false),
  45: ('sthu', false),
  46: ('lmw', false),
  47: ('stmw', false),
  48: ('lfs', true),
  49: ('lfsu', true),
  50: ('lfd', true),
  51: ('lfdu', true),
  52: ('stfs', true),
  53: ('stfsu', true),
  54: ('stfd', true),
  55: ('stfdu', true),
};

/// Operand shapes of the A-form floating point operations.
enum _A { dab, dac, dacb, db }

/// A-form operations of opcode 59 (single precision), by the 5-bit XO.
const _aSingle = {
  18: ('fdivs', _A.dab),
  20: ('fsubs', _A.dab),
  21: ('fadds', _A.dab),
  24: ('fres', _A.db),
  25: ('fmuls', _A.dac),
  28: ('fmsubs', _A.dacb),
  29: ('fmadds', _A.dacb),
  30: ('fnmsubs', _A.dacb),
  31: ('fnmadds', _A.dacb),
};

/// A-form operations of opcode 63 (double precision), by the 5-bit XO.
const _aDouble = {
  18: ('fdiv', _A.dab),
  20: ('fsub', _A.dab),
  21: ('fadd', _A.dab),
  23: ('fsel', _A.dacb),
  25: ('fmul', _A.dac),
  26: ('frsqrte', _A.db),
  28: ('fmsub', _A.dacb),
  29: ('fmadd', _A.dacb),
  30: ('fnmsub', _A.dacb),
  31: ('fnmadd', _A.dacb),
};

/// A-form paired-single operations of opcode 4, by the 5-bit XO.
const _aPaired = {
  10: ('ps_sum0', _A.dacb),
  11: ('ps_sum1', _A.dacb),
  12: ('ps_muls0', _A.dac),
  13: ('ps_muls1', _A.dac),
  14: ('ps_madds0', _A.dacb),
  15: ('ps_madds1', _A.dacb),
  18: ('ps_div', _A.dab),
  20: ('ps_sub', _A.dab),
  21: ('ps_add', _A.dab),
  23: ('ps_sel', _A.dacb),
  24: ('ps_res', _A.db),
  25: ('ps_mul', _A.dac),
  26: ('ps_rsqrte', _A.db),
  28: ('ps_msub', _A.dacb),
  29: ('ps_madd', _A.dacb),
  30: ('ps_nmsub', _A.dacb),
  31: ('ps_nmadd', _A.dacb),
};

/// X-form paired-single moves of opcode 4 with frD, frB operands.
const _psMove = {40: 'ps_neg', 72: 'ps_mr', 136: 'ps_nabs', 264: 'ps_abs'};

/// X-form paired-single merges of opcode 4: frD, frA, frB.
const _psMerge = {
  528: 'ps_merge00',
  560: 'ps_merge01',
  592: 'ps_merge10',
  624: 'ps_merge11',
};

/// X-form paired-single compares of opcode 4: crfD, frA, frB.
const _psCompare = {
  0: 'ps_cmpu0',
  32: 'ps_cmpo0',
  64: 'ps_cmpu1',
  96: 'ps_cmpo1',
};

/// Indexed paired-single quantized loads and stores, by the 6-bit XO.
const _psqIndexed = {
  6: 'psq_lx',
  7: 'psq_stx',
  38: 'psq_lux',
  39: 'psq_stux',
};

/// X-form floating point moves of opcode 63 with frD, frB operands.
const _fMove = {
  12: 'frsp',
  14: 'fctiw',
  15: 'fctiwz',
  40: 'fneg',
  72: 'fmr',
  136: 'fnabs',
  264: 'fabs',
};

/// Formats the instruction [op] at address [pc].
String gekkoDisasm(int op, int pc) {
  op &= 0xffffffff;
  return _Insn(op, pc).format() ?? _word(op);
}

class _Insn {
  final int op, pc;
  _Insn(this.op, this.pc);

  int get primary => op >>> 26;
  int get d => (op >> 21) & 31;
  int get a => (op >> 16) & 31;
  int get b => (op >> 11) & 31;
  int get c => (op >> 6) & 31;
  int get xo10 => (op >> 1) & 1023;
  int get xo9 => (op >> 1) & 511;
  int get xo5 => (op >> 1) & 31;
  bool get rc => op & 1 != 0;
  bool get oe => op & 0x400 != 0;
  int get simm => _s16(op);
  int get uimm => op & 0xffff;
  int get crfD => (op >> 23) & 7;
  int get crfS => (op >> 18) & 7;
  int get spr => a | (b << 5);

  String get dot => rc ? '.' : '';
  String get rD => 'r$d';
  String get rA => 'r$a';
  String get rB => 'r$b';
  String get fD => 'f$d';
  String get fA => 'f$a';
  String get fB => 'f$b';
  String get fC => 'f$c';

  /// The rA|0 operand: register zero reads as the literal 0.
  String get rA0 => a == 0 ? '0' : rA;

  String get memD => '$simm($rA0)';

  String? format() => switch (primary) {
        3 => _trap('twi', '$rA, $simm', 'i'),
        4 => _paired(),
        7 => 'mulli $rD, $rA, $simm',
        8 => 'subfic $rD, $rA, $simm',
        10 => _compare('cmplwi', '$uimm'),
        11 => _compare('cmpwi', '$simm'),
        12 => 'addic $rD, $rA, $simm',
        13 => 'addic. $rD, $rA, $simm',
        14 => a == 0
            ? 'li $rD, $simm'
            : simm < 0
                ? 'subi $rD, $rA, ${-simm}'
                : 'addi $rD, $rA, $simm',
        15 => a == 0 ? 'lis $rD, $simm' : 'addis $rD, $rA, $simm',
        16 => _bc(),
        17 => op == 0x44000002 ? 'sc' : null,
        18 => _b(),
        19 => _op19(),
        20 => _rotate('rlwimi', '$b'),
        21 => _rlwinm(),
        23 => _rotate('rlwnm', rB, simple: 'rotlw'),
        24 => op == 0x60000000 ? 'nop' : 'ori r$a, r$d, $uimm',
        25 => 'oris r$a, r$d, $uimm',
        26 => 'xori r$a, r$d, $uimm',
        27 => 'xoris r$a, r$d, $uimm',
        28 => 'andi. r$a, r$d, $uimm',
        29 => 'andis. r$a, r$d, $uimm',
        31 => _op31(),
        56 || 57 || 60 || 61 => _psq(),
        59 => _aForm(_aSingle),
        63 => _op63(),
        _ => _loadStore(),
      };

  String? _loadStore() {
    final e = _dForm[primary];
    if (e == null) return null;
    return '${e.$1} ${e.$2 ? fD : rD}, $memD';
  }

  String _trap(String base, String operands, String suffix) {
    final to = d;
    if (suffix.isEmpty && op == 0x7fe00008) return 'trap';
    final name = _trapNames[to];
    return name == null ? '$base $to, $operands' : 'tw$name$suffix $operands';
  }

  String? _compare(String name, String operands) {
    if (op & 0x00600000 != 0) return null; // L and the reserved bit
    final cr = crfD == 0 ? '' : 'cr$crfD, ';
    return '$name $cr$rA, $operands';
  }

  // branches

  /// The suffix of the static prediction hint (the y bit of BO): `+`
  /// predicts taken. [backward] tells a bc whose displacement is negative;
  /// the hint inverts the default prediction of backward taken.
  static String _hint(int bo, bool backward) {
    if (bo & 0x14 == 0x14 || bo & 1 == 0) return '';
    return backward ? '-' : '+';
  }

  /// The simplified mnemonic stem of a conditional branch and its
  /// condition operand, or null when BO has no simplified form.
  (String, String)? _branchCondition(int bo, int bi) {
    if (bo & 4 == 0) {
      // decrement the count register
      final z = bo & 2 != 0 ? 'dz' : 'dnz';
      if (bo & 16 != 0) return (z, '');
      return ('$z${bo & 8 != 0 ? 't' : 'f'}', _crBit(bi));
    }
    if (bo & 16 != 0) return null; // branch always
    final t = bo & 8 != 0;
    final cond = switch (bi & 3) {
      0 => t ? 'lt' : 'ge',
      1 => t ? 'gt' : 'le',
      2 => t ? 'eq' : 'ne',
      _ => t ? 'so' : 'ns',
    };
    return (cond, bi >> 2 == 0 ? '' : 'cr${bi >> 2}');
  }

  String _b() {
    final aa = op & 2 != 0;
    final lk = op & 1 != 0;
    final li = (op & 0x03fffffc) - ((op & 0x02000000) << 1);
    final target = aa ? li : pc + li;
    return 'b${lk ? 'l' : ''}${aa ? 'a' : ''} ${_h(target)}';
  }

  String _bc() {
    final bo = d, bi = a;
    final aa = op & 2 != 0;
    final lk = op & 1 != 0;
    final bd = _s16(op & 0xfffc);
    final target = _h(aa ? bd : pc + bd);
    final suffix = '${lk ? 'l' : ''}${aa ? 'a' : ''}';
    final cond = _branchCondition(bo, bi);
    if (cond == null) return 'bc$suffix $bo, ${_crBit(bi)}, $target';
    final hint = _hint(bo, bd < 0);
    final operand = cond.$2.isEmpty ? '' : '${cond.$2}, ';
    return 'b${cond.$1}$suffix$hint $operand$target';
  }

  /// bclr and bcctr; [to] is `lr` or `ctr`.
  String? _bcReg(String to) {
    final bo = d, bi = a;
    final lk = op & 1 != 0 ? 'l' : '';
    if (to == 'ctr' && bo & 4 == 0) return null; // decrement is invalid
    if (bo & 0x14 == 0x14) return 'b$to$lk';
    final cond = _branchCondition(bo, bi);
    if (cond == null) return 'bc$to$lk $bo, ${_crBit(bi)}';
    final hint = _hint(bo, false);
    final operand = cond.$2.isEmpty ? '' : ' ${cond.$2}';
    return 'b${cond.$1}$to$lk$hint$operand';
  }

  String? _op19() {
    final bd = 'cr${d >> 2}';
    switch (xo10) {
      case 0:
        return 'mcrf $bd, cr$crfS';
      case 16:
        return _bcReg('lr');
      case 50:
        return 'rfi';
      case 150:
        return 'isync';
      case 528:
        return _bcReg('ctr');
    }
    final name = switch (xo10) {
      33 => 'crnor',
      129 => 'crandc',
      193 => 'crxor',
      225 => 'crnand',
      257 => 'crand',
      289 => 'creqv',
      417 => 'crorc',
      449 => 'cror',
      _ => null,
    };
    if (name == null) return null;
    final (cd, ca, cb) = (_crBit(d), _crBit(a), _crBit(b));
    if (d == a && a == b) {
      if (name == 'crxor') return 'crclr $cd';
      if (name == 'creqv') return 'crset $cd';
    }
    if (a == b) {
      if (name == 'cror') return 'crmove $cd, $ca';
      if (name == 'crnor') return 'crnot $cd, $ca';
    }
    return '$name $cd, $ca, $cb';
  }

  // rotates

  String _rotate(String name, String shift, {String? simple}) {
    final mb = c, me = xo5;
    if (simple != null && mb == 0 && me == 31) {
      return '$simple$dot r$a, r$d, $shift';
    }
    return '$name$dot r$a, r$d, $shift, $mb, $me';
  }

  String _rlwinm() {
    final sh = b, mb = c, me = xo5;
    final ops = 'r$a, r$d';
    if (mb == 0 && me == 31) return 'rotlwi$dot $ops, $sh';
    if (mb == 0 && sh != 0 && me == 31 - sh) return 'slwi$dot $ops, $sh';
    if (me == 31 && mb != 0 && sh == 32 - mb) return 'srwi$dot $ops, $mb';
    if (sh == 0 && me == 31) return 'clrlwi$dot $ops, $mb';
    if (sh == 0 && mb == 0) return 'clrrwi$dot $ops, ${31 - me}';
    return 'rlwinm$dot $ops, $sh, $mb, $me';
  }

  // opcode 31

  String? _op31() {
    final arith = _xoArith[xo9];
    if (arith != null) {
      final (name, n) = arith;
      if (name == 'mulhwu' || name == 'mulhw') {
        if (oe) return null;
      }
      if (n == 2 && b != 0) return null;
      final o = oe ? 'o' : '';
      return n == 2 ? '$name$o$dot $rD, $rA' : '$name$o$dot $rD, $rA, $rB';
    }
    final x = xo10;
    final logical = _logical[x];
    if (logical != null) {
      if (x == 444 && d == b) return 'mr$dot r$a, r$d';
      if (x == 124 && d == b) return 'not$dot r$a, r$d';
      return '$logical$dot r$a, r$d, $rB';
    }
    final indexed = _indexedInt[x];
    if (indexed != null) {
      if (x == 20 && rc) return null;
      return '$indexed $rD, $rA0, $rB';
    }
    final indexedFloat = _indexedFloat[x];
    if (indexedFloat != null) return '$indexedFloat $fD, $rA0, $rB';
    final cache = _cache[x];
    if (cache != null) return '$cache $rA0, $rB';
    switch (x) {
      case 0:
        return _compare('cmpw', rB);
      case 4:
        return _trap('tw', '$rA, $rB', '');
      case 19:
        return 'mfcr $rD';
      case 26:
        return 'cntlzw$dot r$a, r$d';
      case 32:
        return _compare('cmplw', rB);
      case 83:
        return 'mfmsr $rD';
      case 144:
        final fxm = (op >> 12) & 0xff;
        return fxm == 0xff ? 'mtcr $rD' : 'mtcrf $fxm, $rD';
      case 146:
        return 'mtmsr $rD';
      case 150:
        return rc ? 'stwcx. $rD, $rA0, $rB' : null;
      case 210:
        return 'mtsr ${a & 15}, $rD';
      case 242:
        return 'mtsrin $rD, $rB';
      case 306:
        return 'tlbie $rB';
      case 339:
        return _mfspr();
      case 371:
        return switch (spr) {
          268 => 'mftb $rD',
          269 => 'mftbu $rD',
          _ => 'mftb $rD, $spr',
        };
      case 467:
        return _mtspr();
      case 512:
        return 'mcrxr cr$crfD';
      case 566:
        return 'tlbsync';
      case 595:
        return 'mfsr $rD, ${a & 15}';
      case 597:
        return 'lswi $rD, $rA0, $b';
      case 598:
        return 'sync';
      case 659:
        return 'mfsrin $rD, $rB';
      case 725:
        return 'stswi $rD, $rA0, $b';
      case 824:
        return 'srawi$dot r$a, r$d, $b';
      case 854:
        return 'eieio';
      case 922:
        return 'extsh$dot r$a, r$d';
      case 954:
        return 'extsb$dot r$a, r$d';
    }
    return null;
  }

  String _mfspr() => switch (spr) {
        1 => 'mfxer $rD',
        8 => 'mflr $rD',
        9 => 'mfctr $rD',
        _ => 'mfspr $rD, ${_sprNames[spr] ?? spr}',
      };

  String _mtspr() => switch (spr) {
        1 => 'mtxer $rD',
        8 => 'mtlr $rD',
        9 => 'mtctr $rD',
        _ => 'mtspr ${_sprNames[spr] ?? spr}, $rD',
      };

  // floating point

  String? _aForm(Map<int, (String, _A)> table) {
    final e = table[xo5];
    if (e == null) return null;
    final name = '${e.$1}$dot';
    return switch (e.$2) {
      _A.dab => '$name $fD, $fA, $fB',
      _A.dac => '$name $fD, $fA, $fC',
      _A.dacb => '$name $fD, $fA, $fC, $fB',
      _A.db => '$name $fD, $fB',
    };
  }

  String? _op63() {
    final a = _aForm(_aDouble);
    if (a != null) return a;
    final move = _fMove[xo10];
    if (move != null) return '$move$dot $fD, $fB';
    return switch (xo10) {
      0 => 'fcmpu cr$crfD, $fA, $fB',
      32 => 'fcmpo cr$crfD, $fA, $fB',
      38 => 'mtfsb1$dot $d',
      64 => 'mcrfs cr$crfD, cr$crfS',
      70 => 'mtfsb0$dot $d',
      134 => 'mtfsfi$dot $crfD, ${(op >> 12) & 15}',
      583 => 'mffs$dot $fD',
      711 => 'mtfsf$dot ${(op >> 17) & 0xff}, $fB',
      _ => null,
    };
  }

  // paired singles

  /// The W (one value instead of two) and I (GQR index) fields of a
  /// quantized load or store, at bit [shift] of the word.
  String _wi(int shift) => '${(op >> (shift + 3)) & 1}, ${(op >> shift) & 7}';

  String _psq() {
    final name = switch (primary) {
      56 => 'psq_l',
      57 => 'psq_lu',
      60 => 'psq_st',
      _ => 'psq_stu',
    };
    final d12 = (op & 0xfff) - ((op & 0x800) << 1);
    return '$name $fD, $d12($rA0), ${_wi(12)}';
  }

  String? _paired() {
    final a = _aForm(_aPaired);
    if (a != null) return a;
    final q = _psqIndexed[(op >> 1) & 63];
    if (q != null) return '$q $fD, $rA0, $rB, ${_wi(7)}';
    final x = xo10;
    final move = _psMove[x];
    if (move != null) return '$move$dot $fD, $fB';
    final merge = _psMerge[x];
    if (merge != null) return '$merge$dot $fD, $fA, $fB';
    final compare = _psCompare[x];
    if (compare != null) return '$compare cr$crfD, $fA, $fB';
    if (x == 1014) return 'dcbz_l $rA0, $rB';
    return null;
  }
}
