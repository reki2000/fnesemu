import 'package:fnesemu_core/src/core/gc/cpu/gekko.dart';
import 'package:fnesemu_core/src/core/gc/jit/gekko_translator.dart';
import 'package:test/test.dart';

import 'gekko_jit_machine.dart';

int _d(int op, int rd, int ra, int imm) =>
    op << 26 | rd << 21 | ra << 16 | imm & 0xffff;
int _x(int op, int rd, int ra, int rb, int xo) =>
    op << 26 | rd << 21 | ra << 16 | rb << 11 | xo << 1;
int _li(int rd, int v) => _d(14, rd, 0, v);
int _addi(int rd, int ra, int v) => _d(14, rd, ra, v);
int _mtctr(int rs) => _x(31, rs, 9, 0, 467);
int _bc(int bo, int bi, int offset) =>
    16 << 26 | bo << 21 | bi << 16 | offset & 0xfffc;
int _bl(int offset) => 18 << 26 | offset & 0x3fffffc | 1;
const _blr = 0x4e800020, _bctr = 0x4e800420, _stop = 0;

/// Address of the word at [index] of a program at [codeBase].
int _at(int index) => codeBase + index * 4;

void main() {
  for (final native in [false, true]) {
    final name = native ? 'native' : 'reference IR';
    GekkoMachine? machine() {
      final m = GekkoMachine.compiled(native: native);
      if (m == null) markTestSkipped('no compiled backend on this host');
      return m;
    }

    /// Runs [program] interpreted and compiled and compares the results.
    void same(GekkoMachine m, List<int> program, {void Function(Gekko)? init}) {
      final reference = GekkoMachine();
      for (final x in [reference, m]) {
        x.reset();
        x.put(codeBase, program);
        init?.call(x.cpu);
        x.run();
      }
      final a = reference.snapshot(), b = m.snapshot();
      for (var i = 0; i < a.length; i++) {
        expect(b[i], a[i], reason: snapshotField(i));
      }
    }

    test('$name: loops, calls and branches to LR and CTR', () {
      final m = machine();
      if (m == null) return;
      final program = [
        _li(5, 0),
        _li(6, 100),
        _mtctr(6),
        _addi(5, 5, 3), // 3: the loop
        _bc(16, 0, -4), // bdnz
        _bl(5 * 4), // to 10
        _d(15, 8, 0, codeBase >> 16), // lis r8
        _d(24, 8, 8, _at(12) & 0xffff), // ori r8
        _mtctr(8),
        _bctr, // to 12
        _addi(7, 7, 1), // 10: the subroutine
        _blr, // to 6
        _d(11, 0, 5, 300), // 12: cmpwi r5, 300
        _bc(12, 2, 8), // beq to 15
        _li(9, 1),
        _stop,
      ];
      same(m, program, init: (cpu) => cpu.r[7] = cpu.r[9] = 0);
      expect(m.cpu.r[5], 300);
      expect(m.cpu.r[7], 1);
      expect(m.cpu.r[9], 0);
      expect(m.cpu.pc, _at(15));
      expect(m.jit!.driver.executedClocks, greaterThan(0));
    });

    test('$name: compiled stores into code take effect', () {
      final m = machine();
      if (m == null) return;
      // 40 passes of a loop that writes li r10, 2 over its own first
      // instruction; past 16 store exits the page is released.
      final program = [
        _li(6, 40),
        _mtctr(6),
        _d(15, 11, 0, codeBase >> 16), // lis r11
        _d(24, 11, 11, _at(6) & 0xffff), // ori r11
        _d(15, 12, 0, 0x3940), // lis r12: li r10, 2 = 0x39400002
        _d(24, 12, 12, 2),
        _li(10, 1), // 6: patched
        _x(31, 13, 13, 10, 266), // add r13, r13, r10
        _d(36, 12, 11, 0), // stw r12, 0(r11)
        _x(31, 0, 0, 11, 982), // icbi 0, r11
        _bc(16, 0, -16), // bdnz to 6
        _stop,
      ];
      same(m, program, init: (cpu) => cpu.r[13] = 0);
      expect(m.cpu.r[13], 1 + 39 * 2);
    });

    test('$name: code written by a device is retranslated', () {
      final m = machine();
      if (m == null) return;
      m.put(codeBase, [_li(5, 7), _addi(5, 5, 1), _stop]);
      m.run();
      expect(m.cpu.r[5], 8);
      final compiled = m.jit!.driver.executedClocks;
      expect(compiled, greaterThan(0));
      // as the DMA of a device: the bus memory directly
      m.bus.write32(codeBase & 0x0fffffff, _li(5, 9));
      m.cpu
        ..pc = codeBase
        ..stopReason = null;
      m.run();
      expect(m.cpu.r[5], 10);
      expect(m.jit!.driver.executedClocks, greaterThan(compiled));
    });

    test('$name: another BAT mapping uses the interpreter', () {
      final m = machine();
      if (m == null) return;
      for (final x in [m, GekkoMachine()]) {
        // DBAT0 maps 128 KiB at 0x80100000 to physical 0x200000; the
        // boot mapping moves to DBAT2, which DBAT0 overrides.
        final bats = x.mmu.bats;
        bats[12] = bats[8];
        bats[13] = bats[9];
        bats[8] = 0x80100002;
        bats[9] = 0x00200002;
        x.mmu.update(x.cpu.msr);
        expect(x.mmu.standard, isFalse);
        x.bus.write32(0x100000, 0x11111111);
        x.bus.write32(0x200000, 0x22222222);
        x.put(codeBase, [_d(15, 5, 0, 0x8010), _d(32, 6, 5, 0), _stop]);
        x.run();
        expect(x.cpu.r[6], 0x22222222);
      }
      expect(m.jit!.driver.executedClocks, 0);
    });

    test('$name: the decrementer interrupts between blocks', () {
      final m = machine();
      if (m == null) return;
      final reference = GekkoMachine();
      final program = [_addi(5, 5, 1), 0x4bfffffc]; // b -4
      for (final x in [reference, m]) {
        x.put(codeBase, program);
        x.put(0x900, [_stop]); // the vector, in real mode
        x.cpu
          ..setMsr(x.cpu.msr | 0x8000)
          ..decrementer = 1000;
        x.run();
        expect(x.cpu.pc, 0x900);
        expect(x.cpu.spr[Gekko.srr0Spr] >> 12, codeBase >> 12);
      }
      final late = m.cpu.clocks - reference.cpu.clocks;
      expect(late, inInclusiveRange(0, GekkoTranslator.maxInstructions));
      expect(m.jit!.driver.executedClocks, greaterThan(0));
    });
  }
}
