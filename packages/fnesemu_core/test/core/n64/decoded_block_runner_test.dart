import 'dart:typed_data';

import 'package:fnesemu_core/src/core/n64/decoded_block_runner.dart';
import 'package:fnesemu_core/src/core/n64/n64.dart';
import 'package:test/test.dart';

int _r(int rs, int rt, int rd, int shamt, int funct) =>
    (rs << 21) | (rt << 16) | (rd << 11) | (shamt << 6) | funct;
int _i(int op, int rs, int rt, int imm) =>
    (op << 26) | (rs << 21) | (rt << 16) | (imm & 0xffff);
int _fpu(int fmt, int ft, int fs, int fd, int fn) =>
    (0x11 << 26) | (fmt << 21) | (ft << 16) | (fs << 11) | (fd << 6) | fn;

Uint8List _romWith(List<int> words) {
  final rom = Uint8List(0x100000);
  final d = ByteData.sublistView(rom);
  d.setUint32(0, 0x80371240);
  d.setUint32(8, 0x80000400);
  for (var i = 0; i < words.length; i++) {
    d.setUint32(0x1000 + i * 4, words[i]);
  }
  return rom;
}

N64 _n64With(Uint8List rom, List<int> words, {required bool useBlocks}) {
  final n64 = N64(jit: false);
  if (!useBlocks) {
    n64.bus.decodedCode = null;
    n64.blockRunner = null;
  }
  n64.setRom(rom);
  const base = 0x80000400;
  for (var i = 0; i < words.length; i++) {
    n64.bus.ramWrite(base + i * 4, words[i], 4);
  }
  n64.cpu.reset(base);
  n64.cpu.cop0[12] |= 1 << 29; // enable COP1
  return n64;
}

void main() {
  test('decoded blocks match the interpreter across ALU, FPU, likely branches and SMC',
      () {
    final words = <int>[
      // lui + ori fusion & memory round-trip
      _i(0x0f, 0, 8, 0x8001), // lui t0, 0x8001
      _i(0x0d, 8, 8, 0x0020), // ori t0, t0, 0x0020 (fused)
      _i(0x09, 0, 9, 42), // addiu t1, r0, 42
      _i(0x2b, 8, 9, 0), // sw t1, 0(t0)
      _i(0x23, 8, 10, 0), // lw t2, 0(t0)
      // COP1 (FPU): convert 42 to single, add to itself -> 84, convert back
      (0x11 << 26) | (0x04 << 21) | (10 << 16) | (2 << 11), // mtc1 t2, f2
      _fpu(0x14, 0, 2, 4, 0x20), // cvt.s.w f4, f2
      _fpu(0x10, 4, 4, 6, 0x00), // add.s f6, f4, f4 -> 84.0
      _fpu(0x10, 0, 6, 8, 0x0d), // trunc.w.s f8, f6 -> 84
      (0x11 << 26) | (0x00 << 21) | (11 << 16) | (8 << 11), // mfc1 t3, f8
      // Likely branch not taken (annuls delay slot!)
      _i(0x14, 11, 0, 2), // beql t3, r0, +2 (not taken)
      _i(0x09, 11, 11, 999), // delay slot: MUST be annulled
      // Self-modifying code: patch instruction [15] from +1 to +7
      _i(0x0f, 0, 12, 0x8000), // lui t4, 0x8000
      _i(0x0f, 0, 13, 0x256b), // lui t5, 0x256b (addiu t3, t3, ...)
      _i(0x0d, 13, 13, 7), // ori t5, t5, 7
      _i(0x2b, 12, 13, 0x0400 + 16 * 4), // sw t5, patched(t4)
      _i(0x09, 11, 11, 1), // [16] patched to addiu t3, t3, 7 -> 91
      // 64-bit shift & add
      _r(0, 11, 14, 1, 0x38), // dsll t6, t3, 1 -> 182
      // Pure self-loop (idle skip)
      _i(0x23, 8, 15, 0), // lw t7, 0(t0) -> 42
      _i(0x05, 15, 0, -2), // bne t7, r0, -2
      0, // nop
    ];
    final rom = _romWith(words);
    final ref = _n64With(rom, words, useBlocks: false);
    final opt = _n64With(rom, words, useBlocks: true);
    addTearDown(ref.dispose);
    addTearDown(opt.dispose);

    ref.runFrame(2);
    opt.runFrame(2);

    expect(opt.cpu.clocks, ref.cpu.clocks);
    expect(opt.cpu.pc, ref.cpu.pc);
    expect(opt.cpu.r.values.toList(), ref.cpu.r.values.toList());
    expect(opt.cpu.r[11], 91); // 42*2 + 7 (delay slot annulled, SMC applied)
    expect(opt.cpu.r[14], 182);
    expect(opt.blockRunner, isA<N64DecodedBlockRunner>());
    expect(opt.blockRunner!.blockInsts, greaterThan(0));
  });

  test('a reset drops the blocks of the code it replaces', () {
    // two programs at the same address: a loop on t0, then a loop on t1
    final first = [
      _i(0x09, 8, 8, 1), // addiu t0, t0, 1
      _i(0x04, 0, 0, -2), // beq r0, r0, -2
      0, // nop
    ];
    final second = [
      _i(0x09, 9, 9, 1), // addiu t1, t1, 1
      _i(0x04, 0, 0, -2), // beq r0, r0, -2
      0, // nop
    ];
    final n64 = N64(jit: false);
    addTearDown(n64.dispose);
    n64.setRom(_romWith(first));
    n64.reset();
    n64.runFrame(4);
    expect(n64.cpu.r[8], greaterThan(0));
    expect(n64.blockRunner!.blockInsts, greaterThan(0));

    n64.setRom(_romWith(second));
    n64.reset();
    n64.runFrame(4);
    expect(n64.cpu.r[8], 0);
    expect(n64.cpu.r[9], greaterThan(0));
  });

  test('an undecodable start address is decoded once until it is written',
      () {
    final words = [
      _i(0x09, 0, 9, 1), // addiu t1, r0, 1
      _r(8, 9, 8, 0, 0x20), // add t0, t0, t1: not decodable
      _i(0x04, 0, 0, -2), // beq r0, r0, -2
      0, // nop
    ];
    final rom = _romWith(words);
    final ref = _n64With(rom, words, useBlocks: false);
    final opt = _n64With(rom, words, useBlocks: true);
    addTearDown(ref.dispose);
    addTearDown(opt.dispose);

    ref.runFrame(4);
    opt.runFrame(4);
    final runner = opt.blockRunner!;
    expect(opt.cpu.r.values.toList(), ref.cpu.r.values.toList());
    expect(opt.cpu.r[8], greaterThan(100));
    expect(runner.undecodableBlocks, 1);

    // Replace the add by an addu, which the blocks run.
    for (final n64 in [ref, opt]) {
      n64.bus.ramWrite(0x80000404, _r(8, 9, 8, 0, 0x21), 4);
    }
    final decoded = runner.blocksDecoded;
    ref.runFrame(4);
    opt.runFrame(4);
    expect(opt.cpu.r.values.toList(), ref.cpu.r.values.toList());
    expect(runner.undecodableBlocks, 1);
    expect(runner.blocksDecoded, greaterThan(decoded));
  });
}
