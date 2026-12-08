import '../../components/sh2/disasm.dart';
import '../../util/int.dart';

/// SH-4 mnemonics from the SH-4 Programming Manual and this core's decoder:
/// the SH-4 additions here, the rest from the SH-2 disassembler.
/// FPSCR selects the arithmetic precision and FMOV register-pair interpretation.
String dcSh4Disasm(int opcode, int address, {int fpscr = 0}) {
  final op = opcode & 0xffff, n = (op >> 8) & 15, m = (op >> 4) & 15;
  final sh4 = switch (op) {
        0x0038 => 'ldtlb',
        0x0048 => 'clrs',
        0x0058 => 'sets',
        _ => null,
      } ??
      switch (op & 0xf0ff) {
        0x0083 => 'pref @r$n',
        0x0093 => 'ocbi @r$n',
        0x00a3 => 'ocbp @r$n',
        0x00b3 => 'ocbwb @r$n',
        0x00c3 => 'movca.l r0,@r$n',
        0x003a => 'stc sgr,r$n',
        0x4032 => 'stc.l sgr,@-r$n',
        0x00fa => 'stc dbr,r$n',
        0x40f2 => 'stc.l dbr,@-r$n',
        0x40fa => 'ldc r$n,dbr',
        0x40f6 => 'ldc.l @r$n+,dbr',
        _ => null,
      } ??
      switch (op & 0xf00f) {
        0x400c => 'shad r$m,r$n',
        0x400d => 'shld r$m,r$n',
        _ => _register(op, n),
      };
  if (sh4 != null) return sh4;
  if (op >> 12 == 15) return _floating(op, fpscr) ?? '.word 0x${op.x4}';
  return Sh2Disasm.disasm(op, address);
}

/// The transfers of the registers that the SH-2 lacks: SSR, SPC, the banked
/// registers, FPUL and FPSCR.
String? _register(int op, int n) {
  final selector = (op >> 4) & 15;
  final control = switch (selector) {
    3 => 'ssr',
    4 => 'spc',
    >= 8 => 'r${selector - 8}_bank',
    _ => null,
  };
  if (control != null) {
    return switch (op & 0xf00f) {
      0x0002 => 'stc $control,r$n',
      0x4003 => 'stc.l $control,@-r$n',
      0x400e => 'ldc r$n,$control',
      0x4007 => 'ldc.l @r$n+,$control',
      _ => null,
    };
  }
  final special = switch (selector) { 5 => 'fpul', 6 => 'fpscr', _ => null };
  if (special == null) return null;
  return switch (op & 0xf00f) {
    0x000a => 'sts $special,r$n',
    0x4002 => 'sts.l $special,@-r$n',
    0x400a => 'lds r$n,$special',
    0x4006 => 'lds.l @r$n+,$special',
    _ => null,
  };
}

String? _floating(int op, int fpscr) {
  final n = (op >> 8) & 15, m = (op >> 4) & 15, low = op & 15;
  final wide = fpscr & 0x80000 != 0, pair = fpscr & 0x100000 != 0;
  String? arithmetic(int index) =>
      wide ? (index.isEven ? 'dr$index' : null) : 'fr$index';
  String move(int index) =>
      pair ? '${index.isEven ? 'dr' : 'xd'}${index & 14}' : 'fr$index';
  if (low >= 6 && low <= 12) {
    final suffix = pair ? 'd' : 's';
    return switch (low) {
      6 => 'fmov.$suffix @(r0,r$m),${move(n)}',
      7 => 'fmov.$suffix ${move(m)},@(r0,r$n)',
      8 => 'fmov.$suffix @r$m,${move(n)}',
      9 => 'fmov.$suffix @r$m+,${move(n)}',
      10 => 'fmov.$suffix ${move(m)},@r$n',
      11 => 'fmov.$suffix ${move(m)},@-r$n',
      _ => 'fmov ${move(m)},${move(n)}',
    };
  }
  if (op == 0xfbfd || op == 0xf3fd) {
    return wide
        ? null
        : op == 0xfbfd
            ? 'frchg'
            : 'fschg';
  }
  if (op & 0xf0ff == 0xf00d) return 'fsts fpul,fr$n';
  if (op & 0xf0ff == 0xf01d) return 'flds fr$n,fpul';
  if (!wide && op & 0xf0ff == 0xf08d) return 'fldi0 fr$n';
  if (!wide && op & 0xf0ff == 0xf09d) return 'fldi1 fr$n';
  if (!wide && op & 0xf0ff == 0xf0ed) {
    return 'fipr fv${(n & 3) * 4},fv${(n >> 2) * 4}';
  }
  if (!wide && op & 0xf3ff == 0xf1fd) return 'ftrv xmtrx,fv${(n >> 2) * 4}';
  if (!wide && op & 0xf1ff == 0xf0fd) return 'fsca fpul,dr$n';
  final rn = arithmetic(n), rm = arithmetic(m);
  if (low <= 5) {
    if (rn == null || rm == null) return null;
    return '${[
      'fadd',
      'fsub',
      'fmul',
      'fdiv',
      'fcmp/eq',
      'fcmp/gt'
    ][low]} $rm,$rn';
  }
  if (low == 14 && !wide) return 'fmac fr0,fr$m,fr$n';
  if (rn == null) return null;
  return switch (op & 0xf0ff) {
    0xf02d => 'float fpul,$rn',
    0xf03d => 'ftrc $rn,fpul',
    0xf04d => 'fneg $rn',
    0xf05d => 'fabs $rn',
    0xf06d => 'fsqrt $rn',
    0xf07d => wide ? null : 'fsrra fr$n',
    0xf0ad => wide ? 'fcnvsd fpul,$rn' : null,
    0xf0bd => wide ? 'fcnvds $rn,fpul' : null,
    _ => null,
  };
}
