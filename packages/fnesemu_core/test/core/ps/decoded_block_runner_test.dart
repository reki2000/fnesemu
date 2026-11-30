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
}
