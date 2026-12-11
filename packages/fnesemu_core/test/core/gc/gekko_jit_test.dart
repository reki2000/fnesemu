import 'package:fnesemu_core/src/core/gc/cpu/gekko.dart';
import 'package:fnesemu_core/src/core/gc/jit/gekko_idle.dart';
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
int _b(int offset) => 18 << 26 | offset & 0x3fffffc;
int _mtspr(int spr, int rs) => _x(31, rs, spr & 31, spr >> 5, 467);
int _psq(int op, int f, int ra, int d, int i) =>
    op << 26 | f << 21 | ra << 16 | i << 12 | d & 0xfff;
const _blr = 0x4e800020, _bctr = 0x4e800420, _stop = 0, _rfi = 0x4c000064;

/// Address of the word at [index] of a program at [codeBase].
int _at(int index) => codeBase + index * 4;

void main() {
  test('idle loops are short polls without carried registers', () {
    int loop(List<int> code) => GekkoIdle.loopAt(
        codeBase, (pc) => code[(pc - codeBase) >> 2 & 0xff]);
    // lwz r5, 0(r1); cmpwi r5, 0; beq loop
    expect(loop([_d(32, 5, 1, 0), _d(11, 0, 5, 0), _bc(12, 2, -8)]), 3);
    expect(loop([_b(0)]), 1);
    // lwz r5, 0(r3); rlwinm. r5, r5, 0, 31, 31; bne out; b loop
    expect(
        loop([
          _d(32, 5, 3, 0),
          21 << 26 | 5 << 21 | 5 << 16 | 31 << 6 | 31 << 1 | 1,
          _bc(4, 2, 12),
          _b(-12),
        ]),
        4);
    // a counter is carried from one iteration to the next
    expect(loop([_addi(5, 5, 1), _d(11, 0, 5, 9), _bc(4, 2, -8)]), 0);
    // so is a CR field that the branch reads before the compare sets it
    expect(loop([_bc(12, 2, 16), _d(11, 0, 5, 0), _b(-8)]), 0);
    // a store, a decrement of CTR and a branch into the body
    expect(loop([_d(36, 5, 1, 0), _b(-4)]), 0);
    expect(loop([_d(32, 5, 1, 0), _bc(16, 0, -4)]), 0);
    expect(
        loop([_d(32, 5, 1, 0), _d(11, 0, 5, 0), _bc(12, 2, -4), _b(-12)]),
        0);
    // a call of a leaf function that reads a register:
    // loop: bl f; cmplwi r3, 0; bne loop; .long 0;
    // f: lis r3, 0xcc00; lhz r0, 0x5000(r3); rlwinm r3, r0, 17, 31, 31; blr
    List<int> call(List<int> f) =>
        [_bl(16), _d(10, 0, 3, 0), _bc(4, 2, -8), _stop, ...f];
    final poll = [
      _d(15, 3, 0, 0xcc00),
      _d(40, 0, 3, 0x5000),
      21 << 26 | 0 << 21 | 3 << 16 | 17 << 11 | 31 << 6 | 31 << 1,
      _blr,
    ];
    expect(loop(call(poll)), 3);
    expect(GekkoIdle.loop(codeBase, (pc) => call(poll)[(pc - codeBase) >> 2]),
        (length: 3, callee: _at(4), calleeLength: 4));
    // a callee with a store, a counter, a branch or too long
    expect(loop(call([_d(36, 0, 1, 0), _blr])), 0);
    expect(loop(call([_addi(3, 3, 1), _blr])), 0);
    expect(loop(call([_bc(12, 2, 8), _blr])), 0);
    expect(loop(call([for (var i = 0; i < 6; i++) _li(3, 0), _blr])), 0);
  });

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
        expect(x.cpu.state[Gekko.srr0Word] >> 12, codeBase >> 12);
      }
      final late = m.cpu.clocks - reference.cpu.clocks;
      expect(late, inInclusiveRange(0, GekkoTranslator.maxInstructions));
      expect(m.jit!.driver.executedClocks, greaterThan(0));
    });

    test('$name: mtmsr that sets EE takes a pending interrupt after it', () {
      final m = machine();
      if (m == null) return;
      final reference = GekkoMachine();
      // a loop that disables and enables interrupts as the OS does:
      // mfmsr r6; rlwinm r7, r6, 0, 17, 15; mtmsr r7; addi r5, r5, 1;
      // mtmsr r6; b loop
      final program = [
        _x(31, 6, 0, 0, 83),
        21 << 26 | 6 << 21 | 7 << 16 | 17 << 6 | 15 << 1,
        _x(31, 7, 0, 0, 146),
        _addi(5, 5, 1),
        _x(31, 6, 0, 0, 146),
        _b(-20),
      ];
      for (final x in [reference, m]) {
        x.put(codeBase, program);
        x.put(0x500, [_stop]);
        x.put(0x900, [_stop]);
        x.cpu
          ..setMsr(x.cpu.msr | 0x8000)
          ..decrementer = 3000;
        x.run();
        // the decrementer comes due while EE is clear or set
        expect(x.cpu.pc, 0x900);
        expect(x.cpu.state[Gekko.srr0Word] >> 12, codeBase >> 12);
      }
      // an external interrupt raised with EE clear is taken right after
      // the mtmsr that sets EE: li r5, 0; mtctr r8; addi r5, r5, 1; bdnz;
      // mtmsr r6; addi r5, r5, 1
      final second = [
        _li(5, 0),
        _mtctr(8),
        _addi(5, 5, 1),
        _bc(16, 0, -4),
        _x(31, 6, 0, 0, 146),
        _addi(5, 5, 1),
        _stop,
      ];
      for (final x in [reference, m]) {
        x.put(codeBase + 0x100, second);
        x.cpu
          ..reset(codeBase + 0x100)
          ..setMsr(0x00003032)
          ..externalInterrupt = true;
        x.cpu.r[6] = 0x00003032 | 0x8000;
        x.cpu.r[8] = 200;
        x.run();
        expect(x.cpu.pc, 0x500);
        expect(x.cpu.state[Gekko.srr0Word], codeBase + 0x100 + 5 * 4);
        expect(x.cpu.r[5], 200);
      }
      expect(m.jit!.driver.executedClocks, greaterThan(0));
    });

    test('$name: stores to the pipe and device loads call the bus', () {
      final m = machine();
      if (m == null) return;
      final reference = GekkoMachine();
      // lis r3, 0xcc01; li r5, 200; mtctr r5; loop: stw r4, -0x8000(r3);
      // sth r4, -0x8000(r3); stb r4, -0x8000(r3); stfs f1, -0x8000(r3);
      // lha r6, -0x8000(r3); addi r4, r4, 0x101; bdnz loop
      final program = [
        _d(15, 3, 0, 0xcc01),
        _li(5, 200),
        _mtctr(5),
        _d(36, 4, 3, -0x8000),
        _d(44, 4, 3, -0x8000),
        _d(38, 4, 3, -0x8000),
        _d(52, 1, 3, -0x8000),
        _d(42, 6, 3, -0x8000),
        _addi(4, 4, 0x101),
        _bc(16, 0, -24),
        _stop,
      ];
      for (final x in [reference, m]) {
        x.put(codeBase, program);
        x.cpu.ps0[1] = 1.5;
        x.run();
        expect(x.cpu.stopReason, isNotNull);
      }
      expect(m.pipe.writes, reference.pipe.writes);
      expect(m.pipe.writes.length, 200 * 4 * 3);
      expect(m.jit!.pipeSites, containsAll([_at(3), _at(4), _at(5), _at(6)]));
      expect(m.jit!.deviceLoadSites[_at(7)], 0x8c008000);
      expect(m.cpu.r[6], reference.cpu.r[6]);
      // after the first pass the loop runs compiled
      expect(m.jit!.driver.executedClocks, greaterThan(150 * 6));
    });

    test('$name: an interrupt raised by a pipe store is taken after it', () {
      final m = machine();
      if (m == null) return;
      final reference = GekkoMachine();
      // lis r3, 0xcc01; loop: stw r4, -0x8000(r3); addi r4, r4, 1; b loop
      final program = [
        _d(15, 3, 0, 0xcc01),
        _d(36, 4, 3, -0x8000),
        _addi(4, 4, 1),
        _b(-8),
      ];
      for (final x in [reference, m]) {
        x.put(codeBase, program);
        x.put(0x500, [_stop]);
        x.cpu.setMsr(x.cpu.msr | 0x8000);
        x.pipe.onWrite = (n) {
          if (n == 500) x.cpu.externalInterrupt = true;
        };
        x.run();
        expect(x.cpu.pc, 0x500);
        expect(x.cpu.state[Gekko.srr0Word], _at(2));
        expect(x.cpu.r[4], 499);
      }
      expect(m.pipe.writes, reference.pipe.writes);
      expect(m.jit!.pipeSites, contains(_at(1)));
    });

    test('$name: a loop polling memory skips to the decrementer', () {
      final m = machine();
      if (m == null) return;
      final reference = GekkoMachine();
      final program = [
        _d(32, 5, 1, 0), // lwz r5, 0(r1)
        _d(11, 0, 5, 0), // cmpwi r5, 0
        _bc(12, 2, -8), // beq to 0
        _stop,
      ];
      for (final x in [reference, m]) {
        x.put(codeBase, program);
        // the handler, in real mode: stw r6, 0(r7); rfi
        x.put(0x900, [_d(36, 6, 7, 0), _rfi]);
        x.bus.write32(dataBase, 0);
        x.cpu
          ..r[1] = 0x80000000 | dataBase
          ..r[6] = 5
          ..r[7] = dataBase
          ..setMsr(x.cpu.msr | 0x8000)
          ..decrementer = 4000;
        x.run();
        expect(x.cpu.pc, _at(3));
        expect(x.cpu.r[5], 5);
      }
      expect(m.cpu.clocks - reference.cpu.clocks, inInclusiveRange(-4, 4));
      expect(m.jit!.idleClocks, greaterThan(40000));
      expect(m.jit!.compiledClocks, lessThan(1000));
    });

    test('$name: a loop calling a poll skips to the decrementer', () {
      final m = machine();
      if (m == null) return;
      final reference = GekkoMachine();
      // loop: bl f; cmpwi r3, 0; beq loop; .long 0;
      // f: lwz r3, 0(r1); blr
      final program = [
        _bl(16),
        _d(11, 0, 3, 0),
        _bc(12, 2, -8),
        _stop,
        _d(32, 3, 1, 0),
        _blr,
      ];
      for (final x in [reference, m]) {
        x.put(codeBase, program);
        // the handler, in real mode: stw r6, 0(r7); rfi
        x.put(0x900, [_d(36, 6, 7, 0), _rfi]);
        x.bus.write32(dataBase, 0);
        x.cpu
          ..r[1] = 0x80000000 | dataBase
          ..r[6] = 5
          ..r[7] = dataBase
          ..setMsr(x.cpu.msr | 0x8000)
          ..decrementer = 4000;
        x.run();
        expect(x.cpu.pc, _at(3));
        expect(x.cpu.r[3], 5);
      }
      expect(m.cpu.clocks - reference.cpu.clocks, inInclusiveRange(-6, 6));
      expect(m.jit!.idleClocks, greaterThan(40000));
      expect(m.jit!.compiledClocks, lessThan(1000));
    });

    test('$name: a loop polling a device register and a branch to itself '
        'wait for the target', () {
      final m = machine();
      if (m == null) return;
      for (final program in [
        [
          _d(32, 5, 3, 0), // lwz r5, 0(r3)
          _x(31, 0, 5, 5, 0), // cmpw r5, r5
          _bc(12, 2, -8), // beq to 0
        ],
        [_b(0)],
      ]) {
        m.reset();
        m.put(codeBase, program);
        m.cpu.r[3] = 0xcc002000;
        m.run();
        expect(m.cpu.clocks, 100000);
        expect(m.cpu.pc, codeBase);
        expect(m.jit!.idleClocks, greaterThan(90000));
        m.jit!.idleClocks = 0;
      }
    });

    test('$name: a changed GQR type translates the block again', () {
      final m = machine();
      if (m == null) return;
      final program = [
        _li(6, 6),
        _mtctr(6),
        _psq(56, 1, 1, 0, 1), // 2: psq_l f1, 0(r1), 0, qr1
        _psq(60, 1, 1, 32, 2), // psq_st f1, 32(r1), 0, qr2
        _d(14, 1, 1, 4), // addi r1, r1, 4
        // GQR1 changes between a float and s16 in every pass, so that the
        // block from 2, translated in the second pass, meets the other
        // type in the third
        _mtspr(913, 8), // mtspr gqr1, r8
        _x(31, 8, 8, 9, 316), // xor r8, r8, r9
        _bc(16, 0, -20), // bdnz to 2
        _stop,
      ];
      same(m, program, init: (cpu) {
        cpu.r[1] = 0x80000000 | dataBase;
        cpu.r[8] = 0x3c070000; // s16 with scale -4 (times 16)
        cpu.r[9] = 0x3c070000;
        cpu.gqr[1] = 0; // float
        cpu.gqr[2] = 0x00000606; // s8 with scale 6
        for (var i = 0; i < 8; i++) {
          cpu.bus.write32(dataBase + i * 4, 0x3f800000 + i * 0x00100000);
          cpu.bus.write32(dataBase + 0x40 + i * 4, 0);
        }
      });
      expect(m.cpu.gqr[1], 0);
      expect(m.jit!.driver.executedClocks, greaterThan(0));
    });
  }
}
