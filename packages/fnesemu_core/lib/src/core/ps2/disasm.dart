import '../../components/mips/disasm.dart';

/// Disassembler for the PS2 Emotion Engine (R5900). The IOP uses the
/// R3000 disassembler of the PS core.
class Ps2Disasm {
  static const _eeCop0 = [
    'Index', 'Random', 'EntryLo0', 'EntryLo1', 'Context', 'PageMask', //
    'Wired', 'Reserved7', 'BadVAddr', 'Count', 'EntryHi', 'Compare', //
    'Status', 'Cause', 'EPC', 'PRId', 'Config', 'Reserved17', //
    'Reserved18', 'Reserved19', 'Reserved20', 'Reserved21', 'Reserved22', 'BadPAddr', //
    'Debug', 'Perf', 'Reserved26', 'Reserved27', 'TagLo', 'TagHi', //
    'ErrorEPC', 'Reserved31', //
  ];

  /// Disassembles an Emotion Engine (R5900) instruction.
  static String ee(int word, int pc) {
    final m = MipsDisasm(word, pc);
    final s = m.s, t = m.t, d = m.d, rs = m.rs, rt = m.rt;
    final own = switch (m.op) {
      0 => switch (m.fn) {
          10 || 11 => '${m.fn == 10 ? 'movz' : 'movn'} $d, $s, $t',
          24 || 25 => '${m.fn == 24 ? 'mult' : 'multu'} $d, $s, $t',
          40 => 'mfsa $d',
          41 => 'mtsa $s',
          _ => null,
        },
      1 when rt == 24 || rt == 25 => '${rt == 24 ? 'mtsab' : 'mtsah'} $s, ${m.simm}',
      16 when rs == 16 => const {
          1: 'tlbr', 2: 'tlbwi', 6: 'tlbwr', 8: 'tlbp', 24: 'eret', 56: 'ei', //
          57: 'di', //
        }[m.fn],
      16 => m.cop0(_eeCop0),
      17 when rs == 16 => switch (m.fn) {
          22 || 24 || 25 || 26 || 28 || 29 || 30 || 31 || 40 || 41 =>
            '${const {22: 'rsqrt', 24: 'adda', 25: 'suba', 26: 'mula', 28: 'madd', 29: 'msub', 30: 'madda', 31: 'msuba', 40: 'max', 41: 'min'}[m.fn]}.s f${m.sa}, f${m.rd}, f$rt',
          _ => null,
        },
      18 => switch (rs) {
          0 || 2 || 4 || 6 =>
            '${const ['mfc2', '', 'cfc2', '', 'mtc2', '', 'ctc2'][rs]} $t, vi${m.rd}',
          1 || 5 => '${rs == 1 ? 'qmfc2' : 'qmtc2'} $t, vf${m.rd}',
          8 when rt < 4 => '${const ['bc2f', 'bc2t', 'bc2fl', 'bc2tl'][rt]} ${m.branch}',
          >= 16 => 'c2 0x${m.word.toRadixString(16)}',
          _ => null,
        },
      28 => _mmi(m.word, rs, rt, m.rd, m.sa, m.fn),
      30 || 31 => m.memory(m.op == 30 ? 'lq' : 'sq'),
      51 => 'pref 0x${rt.toRadixString(16)}, ${m.address}',
      54 || 62 => m.memory(m.op == 54 ? 'lqc2' : 'sqc2', 'vf$rt'),
      _ => null,
    };
    return own ?? m.common(mips2: true, wide: true) ?? m.cop1() ?? m.unknown;
  }

  static String _mmi(int word, int rs, int rt, int rd, int sa, int fn) {
    const gpr = MipsDisasm.gpr;
    final regS = gpr[rs], regT = gpr[rt], regD = gpr[rd];
    switch (fn) {
      case 0x00:
        return 'madd $regD, $regS, $regT';
      case 0x01:
        return 'maddu $regD, $regS, $regT';
      case 0x04:
        return 'plzcw $regD, $regS';
      case 0x08:
        const mmi0 = {
          0x00: 'paddw',
          0x01: 'psubw',
          0x02: 'pcgtw',
          0x03: 'pmaxw',
          0x04: 'paddh',
          0x05: 'psubh',
          0x06: 'pcgth',
          0x07: 'pmaxh',
          0x08: 'paddb',
          0x09: 'psubb',
          0x0a: 'pcgtb',
          0x10: 'paddsw',
          0x11: 'psubsw',
          0x12: 'pextlw',
          0x13: 'ppacw',
          0x14: 'paddsh',
          0x15: 'psubsh',
          0x16: 'pextlh',
          0x17: 'ppach',
          0x18: 'paddsb',
          0x19: 'psubsb',
          0x1a: 'pextlb',
          0x1b: 'ppacb',
          0x1e: 'pext5',
          0x1f: 'ppac5',
        };
        if (mmi0.containsKey(sa)) return '${mmi0[sa]} $regD, $regS, $regT';
      case 0x09:
        const mmi2 = {
          0x00: 'pmaddw',
          0x02: 'psllvw',
          0x03: 'psrlvw',
          0x04: 'pmsubw',
          0x08: 'pmfhi',
          0x09: 'pmflo',
          0x0a: 'pinth',
          0x0c: 'pmultw',
          0x0d: 'pdivw',
          0x0e: 'pcpyld',
          0x10: 'pmaddh',
          0x11: 'phmadh',
          0x12: 'pand',
          0x13: 'pxor',
          0x14: 'pmsubh',
          0x15: 'phmsbh',
          0x1a: 'pexeh',
          0x1b: 'prevh',
          0x1c: 'pmulth',
          0x1d: 'pdivbw',
          0x1e: 'pexew',
          0x1f: 'prot3w',
        };
        if (sa == 0x08 || sa == 0x09) return '${mmi2[sa]} $regD';
        if (sa == 0x1a || sa == 0x1b || sa == 0x1e || sa == 0x1f) {
          return '${mmi2[sa]} $regD, $regT';
        }
        if (mmi2.containsKey(sa)) return '${mmi2[sa]} $regD, $regS, $regT';
      case 0x10:
        return 'mfhi1 $regD';
      case 0x11:
        return 'mthi1 $regS';
      case 0x12:
        return 'mflo1 $regD';
      case 0x13:
        return 'mtlo1 $regS';
      case 0x18:
        return 'mult1 $regD, $regS, $regT';
      case 0x19:
        return 'multu1 $regD, $regS, $regT';
      case 0x1a:
        return 'div1 $regS, $regT';
      case 0x1b:
        return 'divu1 $regS, $regT';
      case 0x20:
        return 'madd1 $regD, $regS, $regT';
      case 0x21:
        return 'maddu1 $regD, $regS, $regT';
      case 0x28:
        const mmi1 = {
          0x01: 'pabsw',
          0x02: 'pceqw',
          0x03: 'pminw',
          0x04: 'padsbh',
          0x05: 'pabsh',
          0x06: 'pceqh',
          0x07: 'pminh',
          0x0a: 'pceqb',
          0x10: 'padduw',
          0x11: 'psubuw',
          0x12: 'pextuw',
          0x14: 'padduh',
          0x15: 'psubuh',
          0x16: 'pextuh',
          0x18: 'paddub',
          0x19: 'psubub',
          0x1a: 'pextub',
          0x1b: 'qfsrv',
        };
        if (sa == 0x01 || sa == 0x05) return '${mmi1[sa]} $regD, $regT';
        if (mmi1.containsKey(sa)) return '${mmi1[sa]} $regD, $regS, $regT';
      case 0x29:
        const mmi3 = {
          0x00: 'pmadduw',
          0x03: 'psravw',
          0x08: 'pmthi',
          0x09: 'pmtlo',
          0x0a: 'pinteh',
          0x0c: 'pmultuw',
          0x0d: 'pdivuw',
          0x0e: 'pcpyud',
          0x12: 'por',
          0x13: 'pnor',
          0x1a: 'pexch',
          0x1b: 'pcpyh',
          0x1e: 'pexcw',
        };
        if (sa == 0x08 || sa == 0x09) return '${mmi3[sa]} $regS';
        if (sa == 0x1a || sa == 0x1b || sa == 0x1e) {
          return '${mmi3[sa]} $regD, $regT';
        }
        if (mmi3.containsKey(sa)) return '${mmi3[sa]} $regD, $regS, $regT';
      case 0x30:
        const pmfhl = ['lw', 'uw', 'slw', 'lh', 'sh'];
        return 'pmfhl.${sa < pmfhl.length ? pmfhl[sa] : sa} $regD';
      case 0x31:
        return 'pmthl.lw $regS';
      case 0x34:
        return 'psllh $regD, $regT, ${sa & 15}';
      case 0x36:
        return 'psrlh $regD, $regT, ${sa & 15}';
      case 0x37:
        return 'psrah $regD, $regT, ${sa & 15}';
      case 0x3c:
        return 'psllw $regD, $regT, $sa';
      case 0x3e:
        return 'psrlw $regD, $regT, $sa';
      case 0x3f:
        return 'psraw $regD, $regT, $sa';
    }
    return '.mmi 0x${word.toRadixString(16)}';
  }
}
