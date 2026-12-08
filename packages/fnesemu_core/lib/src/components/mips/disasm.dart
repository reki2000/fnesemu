/// The instruction formatting that the MIPS disassemblers of the R3000,
/// VR4300, R5900 and Allegrex share. It never reads machine state.
library;

/// The fields of one instruction and the formats of the instructions that
/// the MIPS CPUs have in common. A disassembler formats its own
/// instructions first and then calls [common] and [cop1].
class MipsDisasm {
  MipsDisasm(int word, this.pc, {this.note})
      : word = word & 0xffffffff,
        op = (word >>> 26) & 63,
        rs = (word >>> 21) & 31,
        rt = (word >>> 16) & 31,
        rd = (word >>> 11) & 31,
        sa = (word >>> 6) & 31,
        fn = word & 63,
        imm = word & 0xffff,
        simm = (word & 0xffff).toSigned(16);

  static const gpr = [
    'zero', 'at', 'v0', 'v1', 'a0', 'a1', 'a2', 'a3', //
    't0', 't1', 't2', 't3', 't4', 't5', 't6', 't7', //
    's0', 's1', 's2', 's3', 's4', 's5', 's6', 's7', //
    't8', 't9', 'k0', 'k1', 'gp', 'sp', 'fp', 'ra', //
  ];

  static const conditions = [
    'f', 'un', 'eq', 'ueq', 'olt', 'ult', 'ole', 'ule', //
    'sf', 'ngle', 'seq', 'ngl', 'lt', 'nge', 'le', 'ngt', //
  ];

  final int word, pc, op, rs, rt, rd, sa, fn, imm, simm;

  /// Appended to a memory operand: a name for the address, for example.
  final String Function(int base, int offset)? note;

  String get s => gpr[rs];
  String get t => gpr[rt];
  String get d => gpr[rd];

  static String hex(int value) =>
      '0x${(value & 0xffffffff).toRadixString(16).padLeft(8, '0')}';

  String get branch => hex(pc + 4 + simm * 4);
  String get jump => hex((pc + 4) & 0xf0000000 | (word & 0x3ffffff) << 2);
  String get code => '0x${((word >>> 6) & 0xfffff).toRadixString(16)}';
  String get unknown => '.word ${hex(word)}';

  /// The memory operand of a load or a store.
  String get address => '$simm($s)${note?.call(rs, simm) ?? ''}';

  String memory(String name, [String? register]) =>
      '$name ${register ?? t}, $address';

  /// The instructions of MIPS I. [mips2] adds those of MIPS II and the
  /// cache operation, [wide] the 64-bit ones of MIPS III. The coprocessors
  /// are left to the caller. Null for any other instruction.
  String? common({bool mips2 = false, bool wide = false}) {
    switch (op) {
      case 0:
        if (word == 0) return 'nop';
        final name = _special[fn] ??
            (mips2 ? _specialMips2[fn] : null) ??
            (wide ? _specialWide[fn] : null);
        return switch (name) {
          null => null,
          'sll' ||
          'srl' ||
          'sra' ||
          'dsll' ||
          'dsrl' ||
          'dsra' || //
          'dsll32' ||
          'dsrl32' ||
          'dsra32' =>
            '$name $d, $t, $sa',
          'sllv' ||
          'srlv' ||
          'srav' ||
          'dsllv' ||
          'dsrlv' ||
          'dsrav' =>
            '$name $d, $t, $s',
          'jr' || 'mthi' || 'mtlo' => '$name $s',
          'jalr' => 'jalr $d, $s',
          'syscall' || 'break' => '$name $code',
          'sync' => 'sync',
          'mfhi' || 'mflo' => '$name $d',
          'mult' ||
          'multu' ||
          'div' ||
          'divu' ||
          'dmult' ||
          'dmultu' || //
          'ddiv' ||
          'ddivu' ||
          'tge' ||
          'tgeu' ||
          'tlt' ||
          'tltu' || //
          'teq' ||
          'tne' =>
            '$name $s, $t',
          _ => '$name $d, $s, $t',
        };
      case 1:
        final name = _regimm[rt] ?? (mips2 ? _regimmMips2[rt] : null);
        if (name == null) return null;
        return name.startsWith('t') ? '$name $s, $simm' : '$name $s, $branch';
      case 2:
        return 'j $jump';
      case 3:
        return 'jal $jump';
      case 4 || 5:
        return '${op == 4 ? 'beq' : 'bne'} $s, $t, $branch';
      case 6 || 7:
        return '${op == 6 ? 'blez' : 'bgtz'} $s, $branch';
      case 20 || 21 when mips2:
        return '${op == 20 ? 'beql' : 'bnel'} $s, $t, $branch';
      case 22 || 23 when mips2:
        return '${op == 22 ? 'blezl' : 'bgtzl'} $s, $branch';
      case 8 || 9 || 10 || 11:
        return '${_immediate[op - 8]} $t, $s, $simm';
      case 24 || 25 when wide:
        return '${op == 24 ? 'daddi' : 'daddiu'} $t, $s, $simm';
      case 12 || 13 || 14:
        return '${_logic[op - 12]} $t, $s, 0x${imm.toRadixString(16)}';
      case 15:
        return 'lui $t, 0x${imm.toRadixString(16)}';
      case 47 when mips2:
        return 'cache 0x${rt.toRadixString(16)}, $address';
    }
    final name = _memory[op] ??
        (mips2 ? _memoryMips2[op] : null) ??
        (wide ? _memoryWide[op] : null);
    return name == null ? null : memory(name);
  }

  /// The moves of a coprocessor 0 register named in [names].
  String? cop0(List<String> names) => switch (rs) {
        0 => 'mfc0 $t, ${names[rd]}',
        4 => 'mtc0 $t, ${names[rd]}',
        _ => null,
      };

  /// The FPU instructions that the VR4300, R5900 and Allegrex share.
  /// [double] adds the double format, [wide] the 64-bit moves and
  /// conversions.
  String? cop1({bool double = false, bool wide = false}) {
    switch (op) {
      case 49 || 57:
        return memory(op == 49 ? 'lwc1' : 'swc1', 'f$rt');
      case 53 || 61 when double:
        return memory(op == 53 ? 'ldc1' : 'sdc1', 'f$rt');
      case 17:
        break;
      default:
        return null;
    }
    final fs = rd, fd = sa;
    switch (rs) {
      case 0 || 4:
        return '${rs == 0 ? 'mfc1' : 'mtc1'} $t, f$fs';
      case 1 || 5 when wide:
        return '${rs == 1 ? 'dmfc1' : 'dmtc1'} $t, f$fs';
      case 2 || 6:
        return '${rs == 2 ? 'cfc1' : 'ctc1'} $t, fcr$fs';
      case 8 when rt < 4:
        return '${const ['bc1f', 'bc1t', 'bc1fl', 'bc1tl'][rt]} $branch';
    }
    final format = switch (rs) {
      16 => 's',
      17 when double => 'd',
      20 => 'w',
      21 when wide => 'l',
      _ => null,
    };
    if (format == null) return null;
    final float = rs < 20;
    if (float && fn < 4) {
      return '${const [
        'add',
        'sub',
        'mul',
        'div'
      ][fn]}.$format f$fd, f$fs, f$rt';
    }
    if (float && fn >= 48) return 'c.${conditions[fn - 48]}.$format f$fs, f$rt';
    final name = switch (fn) {
      4 || 5 || 6 || 7 when float => const [
          'sqrt',
          'abs',
          'mov',
          'neg'
        ][fn - 4],
      >= 8 && < 12 when float && wide => const [
          'round.l',
          'trunc.l',
          'ceil.l',
          'floor.l'
        ][fn - 8],
      >= 12 && < 16 when float => const [
          'round.w',
          'trunc.w',
          'ceil.w',
          'floor.w'
        ][fn - 12],
      32 when format != 's' => 'cvt.s',
      33 when double && format != 'd' => 'cvt.d',
      36 when float => 'cvt.w',
      37 when float && wide => 'cvt.l',
      _ => null,
    };
    return name == null ? null : '$name.$format f$fd, f$fs';
  }

  static const _special = {
    0: 'sll', 2: 'srl', 3: 'sra', 4: 'sllv', 6: 'srlv', 7: 'srav', //
    8: 'jr', 9: 'jalr', 12: 'syscall', 13: 'break', //
    16: 'mfhi', 17: 'mthi', 18: 'mflo', 19: 'mtlo', //
    24: 'mult', 25: 'multu', 26: 'div', 27: 'divu', //
    32: 'add', 33: 'addu', 34: 'sub', 35: 'subu', //
    36: 'and', 37: 'or', 38: 'xor', 39: 'nor', 42: 'slt', 43: 'sltu', //
  };
  static const _specialMips2 = {
    15: 'sync', 48: 'tge', 49: 'tgeu', 50: 'tlt', 51: 'tltu', 52: 'teq', //
    54: 'tne', //
  };
  static const _specialWide = {
    20: 'dsllv', 22: 'dsrlv', 23: 'dsrav', //
    28: 'dmult', 29: 'dmultu', 30: 'ddiv', 31: 'ddivu', //
    44: 'dadd', 45: 'daddu', 46: 'dsub', 47: 'dsubu', //
    56: 'dsll', 58: 'dsrl', 59: 'dsra', 60: 'dsll32', 62: 'dsrl32', //
    63: 'dsra32', //
  };
  static const _regimm = {0: 'bltz', 1: 'bgez', 16: 'bltzal', 17: 'bgezal'};
  static const _regimmMips2 = {
    2: 'bltzl', 3: 'bgezl', 18: 'bltzall', 19: 'bgezall', //
    8: 'tgei', 9: 'tgeiu', 10: 'tlti', 11: 'tltiu', 12: 'teqi', 14: 'tnei', //
  };
  static const _immediate = ['addi', 'addiu', 'slti', 'sltiu'];
  static const _logic = ['andi', 'ori', 'xori'];
  static const _memory = {
    32: 'lb', 33: 'lh', 34: 'lwl', 35: 'lw', 36: 'lbu', 37: 'lhu', //
    38: 'lwr', 40: 'sb', 41: 'sh', 42: 'swl', 43: 'sw', 46: 'swr', //
  };
  static const _memoryMips2 = {48: 'll', 56: 'sc'};
  static const _memoryWide = {
    26: 'ldl', 27: 'ldr', 39: 'lwu', 44: 'sdl', 45: 'sdr', 52: 'lld', //
    55: 'ld', 60: 'scd', 63: 'sd', //
  };
}
