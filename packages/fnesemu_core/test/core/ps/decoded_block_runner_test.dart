import 'dart:typed_data';

import 'package:fnesemu_core/src/core/ps/ps.dart';
import 'package:fnesemu_core/src/core/ps/r3000/decoded_block_runner.dart';
import 'package:fnesemu_core/src/sram.dart';
import 'package:test/test.dart';

int _r(int rs, int rt, int rd, int shamt, int funct) =>
    (rs << 21) | (rt << 16) | (rd << 11) | (shamt << 6) | funct;
int _i(int op, int rs, int rt, int imm) =>
    (op << 26) | (rs << 21) | (rt << 16) | (imm & 0xffff);

Ps _psWithCode(List<int> words, {required bool useBlocks}) {
  final ps = Ps(jit: false);
  ps.setSram(Sram());
  ps.reset();
  ps.bus.useScratchPad = true;
  if (!useBlocks) {
    ps.bus.decodedCode = null;
    ps.blockRunner = null;
  }
  const base = 0x80010000;
  for (var i = 0; i < words.length; i++) {
    ps.bus.write32(base + i * 4, words[i]);
  }
  ps.cpu.pc = base;
  ps.cpu.nextPc = base + 4;
  return ps;
}

void main() {
  test('decoded blocks match the interpreter across ALU, memory, fusion and SMC',
      () {
    // Program exercises: lui+ori fusion, lw+nop fusion, delayed load hazard,
    // scratchpad access, self-modifying code, and a pure idle self-loop.
    final words = <int>[
      _i(0x0f, 0, 8, 0x8002), // lui t0, 0x8002
      _i(0x0d, 8, 8, 0x0010), // ori t0, t0, 0x0010 (fused with lui)
      _i(0x09, 0, 9, 0x1234), // addiu t1, r0, 0x1234
      _i(0x2b, 8, 9, 0), // sw t1, 0(t0)
      _i(0x23, 8, 10, 0), // lw t2, 0(t0)
      0, // nop (fused with lw)
      _i(0x09, 10, 11, 1), // addiu t3, t2, 1 -> 0x1235
      // Scratchpad round-trip
      _i(0x0f, 0, 12, 0x1f80), // lui t4, 0x1f80
      _i(0x2b, 12, 11, 0x0004), // sw t3, 4(t4)
      _i(0x23, 12, 13, 0x0004), // lw t5, 4(t4) (delayed load)
      _r(13, 0, 14, 0, 0x21), // addu t6, t5, r0 (sees old t5 = 0!)
      _r(13, 0, 15, 0, 0x21), // addu t7, t5, r0 (sees new t5 = 0x1235)
      // Self-modifying code: patch the addiu below from +1 to +7
      _i(0x0f, 0, 16, 0x8001), // lui s0, 0x8001
      _i(0x0f, 0, 17, 0x2508), // lui s1, 0x2508 (addiu t0, t0, ...)
      _i(0x0d, 17, 17, 0x0007), // ori s1, s1, 7 -> addiu t0, t0, 7
      _i(0x2b, 16, 17, 17 * 4), // sw s1, patched(s0)
      0, // nop
      _i(0x09, 8, 8, 1), // [17] patched to addiu t0, t0, 7
      // Pure self-loop (idle skip candidate)
      _i(0x23, 12, 18, 0x0004), // lw s2, 4(t4)
      0, // nop
      _i(0x05, 18, 0, -3), // bne s2, r0, -3 (loops back to lw s2)
      0, // nop
    ];

    final ref = _psWithCode(words, useBlocks: false);
    final opt = _psWithCode(words, useBlocks: true);
    addTearDown(ref.dispose);
    addTearDown(opt.dispose);

    ref.runFrame(2);
    opt.runFrame(2);

    expect(opt.cpu.clocks, ref.cpu.clocks);
    expect(opt.cpu.pc, ref.cpu.pc);
    expect(opt.cpu.r.toList(), ref.cpu.r.toList());
    expect(opt.cpu.r[14], 0); // load delay preserved
    expect(opt.cpu.r[15], 0x1235);
    expect(opt.cpu.r[8], 0x80020017); // SMC took effect (+7, not +1)
    expect(opt.blockRunner, isA<PsDecodedBlockRunner>());
    expect(opt.blockRunner!.blockInsts, greaterThan(0));
  });

  test('a halfword write outside the blocks drops the decoded code', () {
    final words = [
      _i(0x09, 8, 8, 1), // addiu t0, t0, 1
      _i(0x04, 0, 0, -2), // beq r0, r0, -2
      0, // nop
    ];
    final ps = _psWithCode(words, useBlocks: true);
    addTearDown(ps.dispose);
    ps.runFrame(1);
    expect(ps.cpu.r[8], greaterThan(0));

    // Patch the immediate of the addiu to 0, as a CD-ROM DMA does.
    ps.bus.write16(0x80010000, 0);
    ps.cpu.r[8] = 0;
    ps.runFrame(1);
    expect(ps.cpu.r[8], 0);
  });

  test('the interpreter runs the EXE sideload hook at 0x80030000', () {
    // a jump from a block to the sideload address
    final ps = _psWithCode([
      _i(0x09, 0, 10, 1), // addiu t2, r0, 1
      _i(0x09, 0, 11, 1), // addiu t3, r0, 1
      2 << 26 | (0x80030000 >> 2) & 0x3ffffff, // j 0x80030000
      0, // nop
    ], useBlocks: true);
    addTearDown(ps.dispose);
    // a loop at the sideload address, which the hook replaces by the EXE
    final loop = [
      _i(0x09, 8, 8, 1), // addiu t0, t0, 1
      _i(0x04, 0, 0, -2), // beq r0, r0, -2
      0, // nop
    ];
    for (var i = 0; i < loop.length; i++) {
      ps.bus.write32(0x80030000 + i * 4, loop[i]);
    }
    // the EXE: a header of 0x800 bytes and the same loop on t1
    final exe = ByteData(0x800 + 0x100);
    exe.setUint32(0x10, 0x80040000, Endian.little); // entry
    exe.setUint32(0x18, 0x80040000, Endian.little); // load address
    exe.setUint32(0x1c, 0x100, Endian.little); // size
    final body = [
      _i(0x09, 9, 9, 1), // addiu t1, t1, 1
      _i(0x04, 0, 0, -2), // beq r0, r0, -2
      0, // nop
    ];
    for (var i = 0; i < body.length; i++) {
      exe.setUint32(0x800 + i * 4, body[i], Endian.little);
    }
    ps.cpu.exe = exe.buffer.asUint8List();

    ps.runFrame(4);
    expect(ps.cpu.r[8], 0);
    expect(ps.cpu.r[9], greaterThan(0));
    expect(ps.blockRunner!.blockInsts, greaterThan(0));
  });

  test('a store to the cache control register takes effect in the same run',
      () {
    final words = [
      _i(0x0f, 0, 8, 0xfffe), // lui t0, 0xfffe
      _i(0x2b, 8, 0, 0x0130), // sw r0, 0x130(t0): scratchpad off
      _i(0x0f, 0, 9, 0x1f80), // lui t1, 0x1f80
      _i(0x09, 0, 10, 0x55), // addiu t2, r0, 0x55
      _i(0x2b, 9, 10, 0), // sw t2, 0(t1): ignored
      _i(0x04, 0, 0, -1), // beq r0, r0, -1
      0, // nop
    ];
    final ref = _psWithCode(words, useBlocks: false);
    final opt = _psWithCode(words, useBlocks: true);
    addTearDown(ref.dispose);
    addTearDown(opt.dispose);

    ref.runFrame(4);
    opt.runFrame(4);
    expect(opt.bus.useScratchPad, isFalse);
    expect(opt.bus.scratchPad32[0], ref.bus.scratchPad32[0]);
    expect(opt.bus.scratchPad32[0], 0);
    expect(opt.cpu.r.toList(), ref.cpu.r.toList());
  });

  test('an undecodable start address is decoded once until it is written',
      () {
    final words = [
      _i(0x09, 0, 9, 1), // addiu t1, r0, 1
      0x40000000, // mfc0 r0, r0: not decodable
      _i(0x04, 0, 0, -2), // beq r0, r0, -2
      _r(8, 9, 8, 0, 0x21), // addu t0, t0, t1 (delay slot)
    ];
    final ref = _psWithCode(words, useBlocks: false);
    final opt = _psWithCode(words, useBlocks: true);
    addTearDown(ref.dispose);
    addTearDown(opt.dispose);

    ref.runFrame(4);
    opt.runFrame(4);
    final runner = opt.blockRunner!;
    expect(opt.cpu.r.toList(), ref.cpu.r.toList());
    expect(opt.cpu.r[8], greaterThan(100));
    expect(runner.undecodableBlocks, 1);

    // Replace the mfc0 by a nop, which the blocks run.
    for (final ps in [ref, opt]) {
      ps.bus.write32(0x80010004, 0);
    }
    final decoded = runner.blocksDecoded;
    ref.runFrame(4);
    opt.runFrame(4);
    expect(opt.cpu.r.toList(), ref.cpu.r.toList());
    expect(runner.undecodableBlocks, 1);
    expect(runner.blocksDecoded, greaterThan(decoded));
  });

  test('decoded blocks stop at each deadline where the interpreter stops', () {
    // A loop of delayed loads, byte and halfword accesses, trapping adds and
    // a branch that is not taken. Comparing the state at every scanline puts
    // the deadline at many places in the block, after a pending load and in
    // a delay slot.
    for (final data in [0x80020000, 0x1f800000]) {
      final hi = data >>> 16;
      final words = <int>[
        _i(0x0f, 0, 16, hi), // lui s0, data
        _i(0x09, 0, 17, 0x1357), // addiu s1, r0, 0x1357
        _i(0x2b, 16, 17, 0), // sw s1, 0(s0)
        _i(0x2b, 16, 17, 8), // sw s1, 8(s0)
        // loop:
        _i(0x23, 16, 8, 0), // lw t0, 0(s0)
        _r(8, 9, 9, 0, 0x21), // addu t1, t0, t1 (sees the old t0)
        _i(0x24, 16, 10, 1), // lbu t2, 1(s0)
        _r(10, 11, 11, 0, 0x21), // addu t3, t2, t3
        _i(0x21, 16, 12, 2), // lh t4, 2(s0)
        _i(0x28, 16, 9, 5), // sb t1, 5(s0)
        _i(0x29, 16, 11, 6), // sh t3, 6(s0)
        _i(0x20, 16, 13, 5), // lb t5, 5(s0)
        _r(9, 11, 14, 0, 0x20), // add t6, t1, t3
        _i(0x08, 15, 15, 1), // addi t7, t7, 1
        _r(14, 13, 18, 0, 0x22), // sub s2, t6, t5
        _i(0x04, 15, 0, 2), // beq t7, r0, +2 (not taken)
        _r(19, 9, 19, 0, 0x21), // addu s3, s3, t1 (delay slot)
        _i(0x23, 16, 20, 8), // lw s4, 8(s0)
        (0x02 << 26) | ((0x80010010 >>> 2) & 0x3ffffff), // j loop
        _r(20, 19, 21, 0, 0x21), // addu s5, s4, s3 (delay slot)
      ];

      final ref = _psWithCode(words, useBlocks: false);
      final opt = _psWithCode(words, useBlocks: true);
      addTearDown(ref.dispose);
      addTearDown(opt.dispose);

      for (var line = 0; line < 200; line++) {
        ref.runFrame(1);
        opt.runFrame(1);
        final where = 'data ${data.toRadixString(16)} line $line';
        expect(opt.cpu.clocks, ref.cpu.clocks, reason: where);
        expect(opt.cpu.pc, ref.cpu.pc, reason: where);
        expect(opt.cpu.nextPc, ref.cpu.nextPc, reason: where);
        expect(opt.cpu.inBranchDelay, ref.cpu.inBranchDelay, reason: where);
        expect(opt.cpu.inBranchTaken, ref.cpu.inBranchTaken, reason: where);
        expect(opt.cpu.nextDelayReg, ref.cpu.nextDelayReg, reason: where);
        expect(opt.cpu.nextDelayVal & 0xffffffff,
            ref.cpu.nextDelayVal & 0xffffffff, reason: where);
        expect(opt.cpu.r.toList(), ref.cpu.r.toList(), reason: where);
      }
      expect(opt.bus.mem32.sublist(0x8000, 0x8004),
          ref.bus.mem32.sublist(0x8000, 0x8004));
      expect(opt.bus.scratchPad32.sublist(0, 4),
          ref.bus.scratchPad32.sublist(0, 4));
      expect(opt.blockRunner!.blockInsts, greaterThan(0));
    }
  });

  test('a trapping add or subtract that overflows raises the exception', () {
    for (final trap in [
      _i(0x08, 8, 9, 1), // addi t1, t0, 1
      _r(8, 8, 9, 0, 0x20), // add t1, t0, t0
      _r(10, 8, 9, 0, 0x22), // sub t1, t2, t0
    ]) {
      final words = <int>[
        _i(0x0f, 0, 8, 0x7fff), // lui t0, 0x7fff
        _i(0x0d, 8, 8, 0xffff), // ori t0, t0, 0xffff
        _i(0x0f, 0, 10, 0x8000), // lui t2, 0x8000
        trap,
        _i(0x09, 0, 11, 1), // addiu t3, r0, 1 (skipped by the exception)
      ];
      final ref = _psWithCode(words, useBlocks: false);
      final opt = _psWithCode(words, useBlocks: true);
      addTearDown(ref.dispose);
      addTearDown(opt.dispose);

      // four instructions, up to the trapping one
      for (var i = 0; i < 4; i++) {
        ref.cpu.step();
      }
      opt.blockRunner!.run(opt.cpu.clocks + 6);
      expect(opt.cpu.epc, ref.cpu.epc);
      expect(opt.cpu.epc, 0x8001000c);
      expect(opt.cpu.cause, ref.cpu.cause);
      expect(opt.cpu.pc, 0x80000080);
      expect(opt.cpu.clocks, ref.cpu.clocks);
      expect(opt.cpu.pc, ref.cpu.pc);
      expect(opt.cpu.r.toList(), ref.cpu.r.toList());
    }
  });
}
