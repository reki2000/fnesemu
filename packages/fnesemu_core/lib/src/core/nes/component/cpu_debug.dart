import 'dart:core';

import '../../../trace_flow.dart';
import '../../../types.dart';
import '../../../util/disasm.dart';
import '../../../util/int.dart';
import 'cpu.dart';
import 'cpu_disasm.dart';

extension CpuDebugger on Cpu {
  TraceLog trace() {
    final op = read(regs.pc);
    final a = read(regs.pc + 1);
    final b = read(regs.pc + 2);

    final asm = _formattedDisasm(regs.pc, op, a, b);
    final reg =
        "A:${regs.a.x2} X:${regs.x.x2} Y:${regs.y.x2} P:${regs.p.x2} SP:${regs.s.x2}";

    return TraceLog(regs.pc, cycle, asm.toUpperCase(), reg.toUpperCase(),
        [regs.a, regs.x, regs.y, regs.p, regs.s],
        flow: trace6502Flow(op, regs.pc, operand: a | b << 8));
  }

  (String, int) dumpDisasm(int addr) {
    var result = "";
    final op = read(addr);
    final a = read(addr + 1);
    final b = read(addr + 2);
    result += _formattedDisasm(addr, op, a, b).toUpperCase();

    return (result, nesDisasm.length(op));
  }

  String _formattedDisasm(int pc, int op, int a, int b) => formatDisasm(
      pc.x4,
      [op, a, b].take(nesDisasm.length(op)).map((value) => value.x2).join(' '),
      nesDisasm.disasm(pc, op, a, b).substring(16),
      codeWidth: 8);

  String dumpNesTest() {
    final op = read(regs.pc);
    final a = read(regs.pc + 1);
    final b = read(regs.pc + 2);

    final asm = nesDisasm.disasm(regs.pc, op, a, b).padRight(47, " ");
    final reg =
        "A:${regs.a.x2} X:${regs.x.x2} Y:${regs.y.x2} P:${regs.p.x2} SP:${regs.s.x2}";

    final ppuCycle = cycle * 3;
    final ppuScanline = (ppuCycle ~/ 341).d3;
    final ppuHorizontalCycle = (ppuCycle % 341).d3;

    final result = "$asm $reg PPU:$ppuScanline,$ppuHorizontalCycle CYC:$cycle";
    return result.toUpperCase();
  }

  String dump(
      {showIRQVector = false,
      showRegs = false,
      showZeroPage = false,
      showStack = false}) {
    final code = dumpNesTest();
    // for (int i = -1; i < 2; i++) {
    //   code += dumpMem(regs.PC + i * 16, regs.PC);
    // }

    String mem = "";
    const header = "addr: +0 +1 +2 +3 +4 +5 +6 +7 +8 +9 +a +b +c +d +e +f\n";

    if (showIRQVector) {
      mem += dumpMem(0xfff0, 0x0000);
    }

    if (showZeroPage) {
      for (int i = 0; i < 8; i++) {
        mem += dumpMem(i * 16, 0xffff);
      }
    }
    if (showStack) {
      final base = (regs.s & 0xf0) | 0x100;
      for (int i = 0; i < 2; i++) {
        mem += dumpMem(base - 16 + i * 16, regs.s | 0x100);
      }
    }

    return "${showRegs ? code : ""}${mem.isNotEmpty ? header : ''}$mem";
  }

  String dumpMem(int addr, int target) {
    addr &= 0xfff0;
    var str = "${addr.x4}:";
    for (int i = 0; i < 16; i++) {
      str += ((addr + i) == target
              ? "["
              : (addr + i) == target + 1 && i != 0
                  ? "]"
                  : " ") +
          read(addr + i).x2;
    }
    return "$str\n";
  }
}
