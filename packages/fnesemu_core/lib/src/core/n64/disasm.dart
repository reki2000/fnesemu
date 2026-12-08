/// VR4300 (MIPS III) instruction formatting; never reads machine state.
library;

import '../../components/mips/disasm.dart';

class Vr4300Disasm {
  static const _cp0 = [
    'index',
    'random',
    'entrylo0',
    'entrylo1',
    'context',
    'pagemask',
    'wired',
    'reserved7',
    'badvaddr',
    'count',
    'entryhi',
    'compare',
    'status',
    'cause',
    'epc',
    'prid',
    'config',
    'lladdr',
    'watchlo',
    'watchhi',
    'xcontext',
    'reserved21',
    'reserved22',
    'reserved23',
    'reserved24',
    'reserved25',
    'perr',
    'cacheerr',
    'taglo',
    'taghi',
    'errorepc',
    'reserved31'
  ];
  static String disasm(int word, int pc) {
    final m = MipsDisasm(word, pc);
    if (m.op == 16) {
      if (m.rs == 1 || m.rs == 5) {
        return '${m.rs == 1 ? 'dmfc0' : 'dmtc0'} ${m.t}, ${_cp0[m.rd]}';
      }
      if (m.rs == 16) {
        const operations = {
          1: 'tlbr', 2: 'tlbwi', 6: 'tlbwr', 8: 'tlbp', 24: 'eret', 32: 'wait'
        };
        return operations[m.fn] ?? m.unknown;
      }
      return m.cop0(_cp0) ?? m.unknown;
    }
    return m.common(mips2: true, wide: true) ??
        m.cop1(double: true, wide: true) ??
        m.unknown;
  }
}
