import 'dart:math';

import 'package:fnesemu_core/src/core/ps2/bus.dart';
import 'package:fnesemu_core/src/core/ps2/jit/ps2_jit.dart';
import 'package:fnesemu_core/src/core/ps2/jit/r5900_translator.dart';
import 'package:fnesemu_core/src/core/ps2/r5900/r5900.dart';
import 'package:fnesemu_core/src/core/ps2/vu.dart';
import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:test/test.dart';

import '../../support/aggregated_cases.dart';

int _r(int fn, {int rs = 0, int rt = 0, int rd = 0, int sa = 0}) =>
    rs << 21 | rt << 16 | rd << 11 | sa << 6 | fn;
int _i(int op, int rs, int rt, int imm) =>
    op << 26 | rs << 21 | rt << 16 | (imm & 0xffff);

const _base = 0x100000, _data = 0x200000;

class _CountingIo implements IoPort {
  int reads = 0;

  @override
  bool handles(int address) => address == 0x1000f000;

  @override
  int read(int address, int size) {
    reads++;
    return 0x81234567;
  }

  @override
  bool write(int address, int size, int value) => false;
}

/// A program that touches the translated instructions and ends in a loop
/// on itself. r1 holds the data address.
final _program = [
  _i(15, 0, 1, _data >> 16), // lui r1, data
  _i(9, 0, 2, -5), // addiu r2, zero, -5
  _i(13, 0, 3, 0x8001), // ori r3, zero, 0x8001
  _r(0, rt: 3, rd: 4, sa: 16), // sll r4, r3, 16
  _r(3, rt: 4, rd: 5, sa: 4), // sra r5, r4, 4
  _r(2, rt: 4, rd: 6, sa: 4), // srl r6, r4, 4
  _r(60, rt: 2, rd: 7, sa: 3), // dsll32 r7, r2, 3
  _r(62, rt: 7, rd: 8, sa: 1), // dsrl32 r8, r7, 1
  _r(63, rt: 7, rd: 9, sa: 0), // dsra32 r9, r7, 0
  _r(45, rs: 7, rt: 3, rd: 10), // daddu r10, r7, r3
  _r(47, rs: 3, rt: 7, rd: 11), // dsubu r11, r3, r7
  _r(42, rs: 2, rt: 3, rd: 12), // slt r12, r2, r3
  _r(43, rs: 2, rt: 3, rd: 13), // sltu r13, r2, r3
  _i(10, 2, 14, -4), // slti r14, r2, -4
  _i(11, 3, 15, -1), // sltiu r15, r3, -1
  _r(10, rs: 3, rt: 0, rd: 16), // movz r16, r3, zero
  _r(11, rs: 3, rt: 0, rd: 17), // movn r17, r3, zero
  _r(20, rs: 2, rt: 3, rd: 18), // dsllv r18, r3, r2
  _r(39, rs: 2, rt: 3, rd: 19), // nor r19, r2, r3
  _i(43, 1, 4, 0), // sw r4, 0(r1)
  _i(41, 1, 3, 6), // sh r3, 6(r1)
  _i(40, 1, 2, 9), // sb r2, 9(r1)
  _i(63, 1, 7, 16), // sd r7, 16(r1)
  _i(32, 1, 20, 9), // lb r20, 9(r1)
  _i(36, 1, 21, 9), // lbu r21, 9(r1)
  _i(33, 1, 22, 6), // lh r22, 6(r1)
  _i(37, 1, 23, 6), // lhu r23, 6(r1)
  _i(35, 1, 24, 0), // lw r24, 0(r1)
  _i(39, 1, 25, 0), // lwu r25, 0(r1)
  _i(55, 1, 26, 16), // ld r26, 16(r1)
  _i(30, 1, 27, 5), // lq r27, 5(r1): aligned down to 0
  _i(31, 1, 27, 32), // sq r27, 32(r1)
  _i(9, 0, 28, 3), // addiu r28, zero, 3
  // loop: r29 += r28 three times
  _r(33, rs: 29, rt: 28, rd: 29), // addu r29, r29, r28
  _i(9, 28, 28, -1), // addiu r28, r28, -1
  _i(5, 28, 0, -3), // bne r28, zero, loop
  _r(0), // nop
  _i(20, 0, 2, 2), // beql zero, r2, +2: not taken, skips the slot
  _i(9, 0, 30, 1), // addiu r30, zero, 1 (annulled)
  _i(3, 0, 0, 0), // jal target, patched below
  _i(9, 0, 30, 7), // addiu r30, zero, 7 (delay slot)
  _i(4, 0, 0, -1), // end: beq zero, zero, end
  _r(0), // nop
];

final _jalAt = _program.indexOf(_i(3, 0, 0, 0));

List<int> _words() {
  final words = List.of(_program);
  // jal to the end loop
  final end = _base + (_program.length - 2) * 4;
  words[_jalAt] = 3 << 26 | ((end >> 2) & 0x3ffffff);
  return words;
}

(R5900, Ps2Bus) _load(Ps2Jit? jit,
    [List<int>? words, List<int>? data]) {
  final bus = Ps2Bus(ram: jit?.ram, scratch: jit?.scratch);
  final cpu = R5900(bus,
      gpr: jit?.gpr,
      cop0: jit?.cop0,
      fpr: jit?.fpr,
      multiply: jit?.multiply,
      fpuControl: jit?.fpuControl,
          shiftAmount: jit?.shiftAmount)
    ..vu0 = jit?.newVu0() ?? Vu(0);
  jit?.attach(cpu);
  final program = words ?? _words();
  for (var i = 0; i < program.length; i++) {
    bus.write32(_base + i * 4, program[i]);
  }
  if (data == null) {
    bus.write64(_data, 0x0123456789abcdef);
    bus.write64(_data + 8, -0x0123456789abcdf0);
  } else {
    for (var i = 0; i < data.length; i++) {
      bus.write32(_data + i * 4, data[i]);
    }
  }
  cpu.jumpTo(_base);
  return (cpu, bus);
}

/// Starts [program] again on a CPU of [_load].
void _restart(R5900 cpu, Ps2Bus bus, List<int> program,
    [List<int> data = const []]) {
  cpu.reset();
  for (var i = 0; i < program.length; i++) {
    bus.write32(_base + i * 4, program[i]);
  }
  for (var i = 0; i < data.length; i++) {
    bus.write32(_data + i * 4, data[i]);
  }
  cpu.jumpTo(_base);
}

void _compare(Ps2Jit? jit, String name,
    [List<int>? words, List<int>? data]) {
  final (expected, expectedBus) = _load(null, words, data);
  while (expected.clocks < 400) {
    expected.step();
  }
  final (cpu, bus) = _load(jit, words, data);
  var compiled = 0;
  for (var guard = 0; cpu.clocks < 400 && guard < 10000; guard++) {
    final before = cpu.clocks;
    if (jit != null && jit.run(400 - cpu.clocks)) {
      compiled += cpu.clocks - before;
    } else {
      cpu.step();
    }
  }
  expect(compiled, greaterThan(0), reason: '$name ran no compiled code');
  expect(cpu.pc, expected.pc, reason: name);
  for (var r = 0; r < 64; r++) {
    expect(cpu.gpr[r], expected.gpr[r], reason: '$name gpr[$r]');
  }
  for (var r = 0; r < 32; r++) {
    expect(cpu.fpr[r], expected.fpr[r], reason: '$name fpr[$r]');
  }
  expect(cpu.facc, expected.facc, reason: '$name facc');
  expect(cpu.fcr31, expected.fcr31, reason: '$name fcr31');
  for (var a = _data; a < _data + 96; a += 8) {
    expect(bus.read64(a), expectedBus.read64(a), reason: '$name 0x$a');
  }
  final vu = cpu.vu0!, expectedVu = expected.vu0!;
  for (var w = 0; w < 128; w++) {
    expect(vu.vf[w], expectedVu.vf[w], reason: '$name vf word $w');
  }
  expect(vu.acc, expectedVu.acc, reason: '$name acc');
  for (final n in [for (var r = 0; r < 16; r++) r, 16, 17, 18, 20, 21, 22]) {
    expect(vu.readControl(n), expectedVu.readControl(n),
        reason: '$name control $n');
  }
}

int _cop1(int fmt, {int ft = 0, int fs = 0, int fd = 0, int fn = 0}) =>
    17 << 26 | fmt << 21 | ft << 16 | fs << 11 | fd << 6 | fn;
int _s(int fn, {int ft = 0, int fs = 0, int fd = 0}) =>
    _cop1(16, ft: ft, fs: fs, fd: fd, fn: fn);

final _cop1Data = [
  0x3fc00000, // 1.5
  0x40100000, // 2.25
  0x7f800000, // exponent field 255: 2^128
  0x00000001, // a denormal image
  0x00800000, // 2^-126
  0xc0000000, // -2.0
  0x4f000000, // 2^31
  0x00000000, // 0
];

/// A COP1 program: every translated form, the flag paths (divide by zero,
/// invalid, overflow, underflow), the accumulator forms, a load that
/// leaves the compiled memory mapping between two FPU operations (the
/// side exit snapshot path), and an FPU operation in a branch delay slot.
final _cop1Program = [
  _i(15, 0, 1, _data >> 16), // lui r1, data
  _i(49, 1, 1, 0), // lwc1 f1, 0(r1)
  _i(49, 1, 2, 4), // lwc1 f2, 4(r1)
  _i(49, 1, 4, 8), // lwc1 f4, 8(r1)
  _i(49, 1, 5, 12), // lwc1 f5, 12(r1)
  _i(49, 1, 6, 16), // lwc1 f6, 16(r1)
  _i(49, 1, 7, 20), // lwc1 f7, 20(r1)
  _i(49, 1, 8, 24), // lwc1 f8, 24(r1)
  _i(49, 1, 0, 28), // lwc1 f0, 28(r1)
  _s(0x00, fs: 1, ft: 2, fd: 3), // add.s f3, f1, f2
  _s(0x01, fs: 1, ft: 2, fd: 10), // sub.s f10, f1, f2
  _s(0x02, fs: 1, ft: 2, fd: 11), // mul.s f11, f1, f2
  _s(0x03, fs: 2, ft: 1, fd: 12), // div.s f12, f2, f1
  _s(0x03, fs: 1, ft: 0, fd: 13), // div.s f13, f1, f0
  _s(0x03, fs: 0, ft: 0, fd: 14), // div.s f14, f0, f0
  _s(0x04, ft: 2, fd: 15), // sqrt.s f15, f2
  _s(0x04, ft: 7, fd: 16), // sqrt.s f16, f7
  _s(0x16, fs: 1, ft: 2, fd: 17), // rsqrt.s f17, f1, f2
  _s(0x05, fs: 7, fd: 18), // abs.s f18, f7
  _s(0x07, fs: 1, fd: 19), // neg.s f19, f1
  _s(0x06, fs: 2, fd: 20), // mov.s f20, f2
  _s(0x00, fs: 4, ft: 4, fd: 21), // add.s f21, f4, f4
  _s(0x00, fs: 5, ft: 1, fd: 22), // add.s f22, f5, f1
  _s(0x02, fs: 6, ft: 6, fd: 23), // mul.s f23, f6, f6
  _s(0x18, fs: 1, ft: 2), // adda.s f1, f2
  _s(0x1c, fs: 1, ft: 2, fd: 24), // madd.s f24, f1, f2
  _s(0x1d, fs: 1, ft: 2, fd: 25), // msub.s f25, f1, f2
  _s(0x1e, fs: 1, ft: 2), // madda.s f1, f2
  _s(0x1f, fs: 1, ft: 2), // msuba.s f1, f2
  _s(0x24, fs: 2, fd: 26), // cvt.w.s f26, f2
  _s(0x24, fs: 8, fd: 27), // cvt.w.s f27, f8
  _s(0x28, fs: 1, ft: 7, fd: 28), // max.s f28, f1, f7
  _s(0x29, fs: 1, ft: 7, fd: 29), // min.s f29, f1, f7
  _s(0x32, fs: 1, ft: 2), // c.eq.s f1, f2
  _s(0x34, fs: 1, ft: 2), // c.lt.s f1, f2
  _cop1(2, ft: 5, fs: 31), // cfc1 r5, 31
  _s(0x30), // c.f.s
  _cop1(2, ft: 6, fs: 31), // cfc1 r6, 31
  _cop1(0, ft: 7, fs: 3), // mfc1 r7, f3
  _cop1(4, ft: 7, fs: 30), // mtc1 r7, f30
  _i(57, 1, 3, 32), // swc1 f3, 32(r1)
  _i(57, 1, 13, 36), // swc1 f13, 36(r1)
  _i(57, 1, 24, 40), // swc1 f24, 40(r1)
  _i(43, 1, 5, 44), // sw r5, 44(r1)
  _s(0x02, fs: 1, ft: 2, fd: 9), // mul.s f9, f1, f2
  _i(15, 0, 8, 0x1f80), // lui r8, 0x1f80
  _i(35, 8, 10, 0), // lw r10, 0(r8): the scratchpad, outside the mapping
  _s(0x00, fs: 9, ft: 1, fd: 9), // add.s f9, f9, f1
  _i(13, 0, 11, 0xffff), // ori r11, zero, 0xffff
  _cop1(6, ft: 11, fs: 31), // ctc1 r11, 31
  _s(0x00, fs: 1, ft: 2, fd: 31), // add.s f31, f1, f2
  _cop1(2, ft: 12, fs: 31), // cfc1 r12, 31
  _i(4, 0, 0, 2), // beq zero, zero, +2
  _s(0x00, fs: 1, ft: 2, fd: 31), // add.s f31, f1, f2 (delay slot)
  _i(9, 0, 30, 1), // addiu r30, zero, 1 (skipped)
  _i(4, 0, 0, -1), // end: beq zero, zero, end
  _r(0), // nop
];

/// BC1 [kind] (0 BC1F, 1 BC1T, 2 BC1FL, 3 BC1TL) over [offset] words
int _bc1(int kind, int offset) => _cop1(8, ft: kind) | (offset & 0xffff);

/// A BC1 program: each form taken and not taken, and a compare in a delay
/// slot, which the branch before it does not see.
final _bc1Program = [
  _i(15, 0, 1, _data >> 16), // lui r1, data
  _i(49, 1, 1, 0), // lwc1 f1, 0(r1)
  _i(49, 1, 2, 4), // lwc1 f2, 4(r1)
  _s(0x34, fs: 1, ft: 2), // c.lt.s f1, f2: true
  _bc1(1, 2), // bc1t +2: taken
  _i(9, 0, 2, 1), // addiu r2, zero, 1 (delay slot)
  _i(9, 0, 3, 1), // addiu r3, zero, 1 (skipped)
  _bc1(0, 2), // bc1f +2: not taken
  _i(9, 0, 4, 1), // addiu r4, zero, 1 (delay slot)
  _i(9, 0, 5, 1), // addiu r5, zero, 1
  _s(0x30), // c.f.s: false
  _bc1(3, 2), // bc1tl +2: not taken
  _i(9, 0, 6, 1), // addiu r6, zero, 1 (annulled)
  _i(9, 0, 7, 1), // addiu r7, zero, 1
  _bc1(2, 2), // bc1fl +2: taken
  _i(9, 0, 8, 1), // addiu r8, zero, 1 (delay slot)
  _i(9, 0, 9, 1), // addiu r9, zero, 1 (skipped)
  _bc1(1, 2), // bc1t +2: not taken
  _s(0x32, fs: 1, ft: 1), // c.eq.s f1, f1 (delay slot): true
  _i(9, 0, 10, 1), // addiu r10, zero, 1
  _bc1(1, 2), // bc1t +2: taken
  _r(0), // nop
  _i(9, 0, 11, 1), // addiu r11, zero, 1 (skipped)
  _r(0), // nop: the end loop starts at an even clock
  _i(4, 0, 0, -1), // end: beq zero, zero, end
  _r(0), // nop
];

/// a COP2 macro instruction: [funct] of the upper encoding
int _v(int funct, {int dest = 15, int ft = 0, int fs = 0, int fd = 0}) =>
    18 << 26 | 1 << 25 | dest << 21 | ft << 16 | fs << 11 | fd << 6 | funct;

/// a COP2 macro instruction of the special codes 0x3c to 0x3f
int _vs(int code, {int dest = 15, int ft = 0, int fs = 0}) =>
    _v(0x3c | (code & 3), dest: dest, ft: ft, fs: fs, fd: code >> 2);

/// a COP2 move: QMFC2 (1), CFC2 (2), QMTC2 (5) or CTC2 (6)
int _c2(int rs, int rt, int rd) => 18 << 26 | rs << 21 | rt << 16 | rd << 11;

final _cop2Data = [
  0x3fc00000, 0x40100000, 0xc0000000, 0x3f800000, // 1.5 2.25 -2 1
  0x40400000, 0xbf000000, 0x00000000, 0x41200000, // 3 -0.5 0 10
  0x7f000000, 0x00800000, 0x80800000, 0x7f7fffff, // 2^127 2^-126 -2^-126 max
  0x00000005, 0xfffffff0, 0x00001234, 0x00010000, // integers
];

/// A COP2 program: the VU0 transfers, the upper, accumulator and integer
/// macro forms, the flag paths (overflow, underflow, sticky status, CLIP
/// history), the control registers, and a load that leaves the compiled
/// memory mapping between two macro instructions (the side exit snapshot
/// path).
final _cop2Program = [
  _i(15, 0, 1, _data >> 16), // lui r1, data
  _i(54, 1, 1, 0), // lqc2 vf1, 0(r1)
  _i(54, 1, 2, 16), // lqc2 vf2, 16(r1)
  _i(54, 1, 3, 32), // lqc2 vf3, 32(r1)
  _i(54, 1, 19, 48), // lqc2 vf19, 48(r1)
  _i(15, 0, 2, 0x4040), // lui r2, 3.0
  _c2(6, 2, 21), // ctc2 r2, I
  _i(15, 0, 3, 0x3f00), // lui r3, 0.5
  _c2(6, 3, 22), // ctc2 r3, Q
  _v(0x28, ft: 2, fs: 1, fd: 4), // vadd vf4, vf1, vf2
  _v(0x2c, dest: 10, ft: 2, fs: 1, fd: 5), // vsub.xz vf5, vf1, vf2
  _v(0x19, dest: 1, ft: 3, fs: 1, fd: 6), // vmuly.w vf6, vf1, vf3y
  _v(0x22, ft: 0, fs: 1, fd: 7), // vaddi vf7, vf1, I
  _v(0x1c, ft: 0, fs: 2, fd: 8), // vmulq vf8, vf2, Q
  _vs(0x2a, ft: 2, fs: 1), // vmula ACC, vf1, vf2
  _v(0x29, ft: 2, fs: 1, fd: 9), // vmadd vf9, vf1, vf2
  _v(0x0f, dest: 6, ft: 2, fs: 1, fd: 9), // vmsubw.yz vf9, vf1, vf2w
  _vs(0x2e, dest: 14, ft: 2, fs: 1), // vopmula ACC, vf1, vf2
  _v(0x2e, dest: 14, ft: 2, fs: 1, fd: 10), // vopmsub vf10, vf1, vf2
  _v(0x2b, ft: 2, fs: 1, fd: 11), // vmax vf11, vf1, vf2
  _v(0x1f, ft: 0, fs: 2, fd: 11), // vminii vf11, vf2, I
  _vs(0x1d, ft: 12, fs: 5), // vabs vf12, vf5
  _vs(0x10, ft: 13, fs: 19), // vitof0 vf13, vf19
  _vs(0x15, ft: 14, fs: 2), // vftoi4 vf14, vf2
  _v(0x2a, ft: 3, fs: 3, fd: 20), // vmul vf20, vf3, vf3: overflow, underflow
  _c2(2, 4, 16), // cfc2 r4, status
  _c2(2, 5, 17), // cfc2 r5, mac
  _vs(0x1f, ft: 2, fs: 1), // vclipw vf1, vf2w
  _vs(0x1f, ft: 1, fs: 3), // vclipw vf3, vf1w
  _c2(2, 6, 18), // cfc2 r6, clip
  _vs(0x30, dest: 13, ft: 15, fs: 1), // vmove.xyw vf15, vf1
  _vs(0x31, ft: 16, fs: 1), // vmr32 vf16, vf1
  _vs(0x3c, dest: 0, ft: 1, fs: 19), // vmtir vi1, vf19x
  _vs(0x3c, dest: 1, ft: 7, fs: 19), // vmtir vi7, vf19y
  _v(0x32, ft: 2, fs: 1, fd: 0x1d), // viaddi vi2, vi1, -3
  _v(0x30, ft: 2, fs: 1, fd: 3), // viadd vi3, vi1, vi2
  _v(0x34, ft: 7, fs: 3, fd: 4), // viand vi4, vi3, vi7
  _v(0x35, ft: 7, fs: 3, fd: 5), // vior vi5, vi3, vi7
  _v(0x31, ft: 3, fs: 1, fd: 6), // visub vi6, vi1, vi3
  _vs(0x3d, dest: 5, ft: 17, fs: 6), // vmfir.xz vf17, vi6
  _c2(2, 7, 6), // cfc2 r7, vi6
  _c2(1, 8, 4), // qmfc2 r8, vf4
  _i(15, 0, 9, 0x1f80), // lui r9, 0x1f80
  _i(35, 9, 10, 0), // lw r10, 0(r9): the scratchpad, outside the mapping
  _v(0x28, ft: 2, fs: 8, fd: 21), // vadd vf21, vf8, vf2
  _r(45, rs: 8, rt: 8, rd: 11), // daddu r11, r8, r8
  _c2(5, 11, 18), // qmtc2 r11, vf18
  _c2(6, 0, 16), // ctc2 zero, status
  _v(0x2c, ft: 2, fs: 2, fd: 22), // vsub vf22, vf2, vf2: zero
  _c2(2, 12, 16), // cfc2 r12, status
  _c2(6, 12, 1), // ctc2 r12, vi1
  _i(62, 1, 9, 48), // sqc2 vf9, 48(r1)
  _i(62, 1, 10, 64), // sqc2 vf10, 64(r1)
  _i(62, 1, 18, 80), // sqc2 vf18, 80(r1)
  _i(4, 0, 0, 2), // beq zero, zero, +2
  _v(0x28, ft: 1, fs: 1, fd: 23), // vadd vf23, vf1, vf1 (delay slot)
  _i(9, 0, 30, 1), // addiu r30, zero, 1 (skipped)
  _i(4, 0, 0, -1), // end: beq zero, zero, end
  _r(0), // nop
];

/// an MMI instruction of function [fn]
int _mmi(int fn, {int rs = 0, int rt = 0, int rd = 0}) =>
    28 << 26 | _r(fn, rs: rs, rt: rt, rd: rd);

/// A program of the unaligned loads and stores at every byte offset of
/// the word and doubleword forms, the multiplies of both pipes with the
/// accumulating forms, and CVT.S.W.
final _mixProgram = [
  _i(15, 0, 1, _data >> 16), // lui r1, data
  _i(55, 1, 2, 0), // ld r2, 0(r1)
  _i(55, 1, 3, 8), // ld r3, 8(r1)
  for (var k = 0; k < 8; k++) ...[
    _r(45, rs: 2, rt: 0, rd: 4 + k), // daddu r(4+k), r2, zero
    _i(26, 1, 4 + k, k), // ldl r(4+k), k(r1)
    _i(27, 1, 4 + k, 8 + k), // ldr r(4+k), 8+k(r1)
  ],
  for (var k = 0; k < 4; k++) ...[
    _r(45, rs: 3, rt: 0, rd: 12 + k), // daddu r(12+k), r3, zero
    _i(34, 1, 12 + k, k), // lwl r(12+k), k(r1)
    _r(45, rs: 3, rt: 0, rd: 16 + k), // daddu r(16+k), r3, zero
    _i(38, 1, 16 + k, 4 + k), // lwr r(16+k), 4+k(r1)
  ],
  for (var k = 0; k < 8; k++) ...[
    _i(44, 1, 3, 16 + k * 8 + k), // sdl r3, 16+9k(r1)
  ],
  _i(45, 1, 2, 19), // sdr r2, 19(r1)
  _i(45, 1, 3, 80), // sdr r3, 80(r1)
  _i(45, 1, 2, 87), // sdr r2, 87(r1)
  _i(42, 1, 2, 89), // swl r2, 89(r1)
  _i(42, 1, 3, 92), // swl r3, 92(r1)
  _i(46, 1, 2, 94), // swr r2, 94(r1)
  _i(46, 1, 3, 72), // swr r3, 72(r1)
  _r(24, rs: 2, rt: 3, rd: 20), // mult r20, r2, r3
  _r(16, rd: 21), // mfhi r21
  _r(25, rs: 2, rt: 3, rd: 22), // multu r22, r2, r3
  _r(16, rd: 23), // mfhi r23
  _mmi(0x00, rs: 3, rt: 3, rd: 24), // madd r24, r3, r3
  _r(16, rd: 25), // mfhi r25
  _mmi(0x01, rs: 2, rt: 3, rd: 26), // maddu r26, r2, r3
  _r(18, rd: 27), // mflo r27
  _mmi(0x18, rs: 3, rt: 2, rd: 28), // mult1 r28, r3, r2
  _mmi(0x10, rd: 29), // mfhi1 r29
  _mmi(0x19, rs: 3, rt: 2), // multu1 zero, r3, r2
  _mmi(0x12, rd: 30), // mflo1 r30
  _cop1(4, ft: 2, fs: 1), // mtc1 r2, f1
  _cop1(4, ft: 3, fs: 2), // mtc1 r3, f2
  _cop1(20, fs: 1, fd: 3, fn: 0x20), // cvt.s.w f3, f1
  _cop1(20, fs: 2, fd: 4, fn: 0x20), // cvt.s.w f4, f2
  _cop1(20, fs: 0, fd: 5, fn: 0x20), // cvt.s.w f5, f0
  _r(0), // nop
  _i(4, 0, 0, -1), // end: beq zero, zero, end
  _r(0), // nop
];

void main() {
  final agg = AggregatedCases();
  void addTearDown(void Function() tearDown) => agg.addTearDown(tearDown);


  agg.add('compiled code matches the interpreter', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return; // no little-endian host
    addTearDown(jit.dispose);
    _compare(jit, 'native');
  });

  agg.add('the reference IR matches the interpreter', () {
    final jit = Ps2Jit.create(exact: true, native: false, compileThreshold: 1)!;
    addTearDown(jit.dispose);
    _compare(jit, 'reference');
  });

  agg.add('compiled COP1 matches the interpreter', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return; // no little-endian host
    addTearDown(jit.dispose);
    _compare(jit, 'native cop1', _cop1Program, _cop1Data);
  });

  agg.add('reference IR COP1 matches the interpreter', () {
    final jit = Ps2Jit.create(exact: true, native: false, compileThreshold: 1)!;
    addTearDown(jit.dispose);
    _compare(jit, 'reference cop1', _cop1Program, _cop1Data);
  });

  agg.add('EE translation preserves the tag at each continuation', () {
    const tag = 7; // COP1, COP2 and UCAB
    IrBlock translate(int instruction, {int limit = 2}) =>
        R5900Translator(
          fetch: (pc) => pc == _base ? instruction : 0,
          protect: (_) => false,
          vectors: true,
          maxInstructions: limit,
        ).translate(_base, tag: tag)!;

    for (final instruction in [_i(5, 1, 0, 2), _bc1(1, 2), _bc1(3, 2)]) {
      final block = translate(instruction);
      final branch = block.term as IrBranch;
      expect((branch.tagTrue, branch.tagFalse), (tag, tag));
      if (instruction == _bc1(3, 2)) {
        final exit = block.exits.single;
        expect((exit.link, exit.pc, exit.tag), (true, _base + 8, tag));
      }
    }

    final direct = translate(2 << 26 | (_base >> 2)).term as IrJump;
    final indirect = translate(_r(8, rs: 31)).term as IrJumpDyn;
    final limit = translate(0, limit: 1).term as IrJump;
    expect((direct.tag, indirect.tag, limit.tag), (tag, tag, tag));
  });

  agg.add('EE links warm COP1 blocks through an annulled delay slot', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return;
    addTearDown(jit.dispose);
    final (cpu, _) = _load(jit, [
      _bc1(3, 4), // BC1TL with the condition clear
      _i(9, 0, 2, 1), // annulled
      _s(6, fs: 1, fd: 2), // MOV.S
      2 << 26 | (_base >> 2), // J to the branch
      0,
    ]);
    cpu.fpr[1] = 0x3f800000;
    expect(jit.run(1), isTrue);
    cpu.jumpTo(_base + 8);
    expect(jit.run(1), isTrue);

    cpu.jumpTo(_base);
    cpu.fpr[2] = 0;
    final exits = <int>[];
    jit.rt.onNativeExit = (entry, exit, reason, budget, spent, stop, fault) =>
        exits.add(reason);
    expect(jit.run(8), isTrue);
    expect(exits, [JitReason.budget]);
    expect(cpu.fpr[2], 0x3f800000);
    expect(cpu.reg(2), 0);
    expect(cpu.pc, _base);

    cpu.cop0[R5900.cop0Status] &= ~(1 << 29);
    expect(jit.run(8), isFalse);
    expect(cpu.pc, _base);
  });

  agg.add('EE releases a hot code-and-data page after repeated store exits and guards SMC', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return;
    addTearDown(jit.dispose);
    // Code at _base writes data at _base + 0x100 (same 4KiB page) in a loop,
    // then patches the instruction at _base + 24 before executing it.
    final (cpu, bus) = _load(jit, [
      _i(9, 1, 1, 1), // ADDIU r1, r1, 1
      _i(43, 4, 1, 0x100), // SW r1, 0x100(r4) -- same page as code
      _i(5, 1, 5, -3), // BNE r1, r5, loop
      0, // NOP
      _i(43, 4, 6, 24), // SW r6, 24(r4) -- self-modifies the next instruction
      0, // NOP
      _i(9, 2, 2, 1), // ADDIU r2, r2, 1 (patched to +7)
      _i(9, 0, 3, 1), // ADDIU r3, r0, 1 (done marker)
    ]);
    cpu.setReg(4, _base);
    cpu.setReg(5, JitCodeMemory.storeExitLimit + 10);
    cpu.setReg(6, _i(9, 2, 2, 7)); // ADDIU r2, r2, 7

    var storeExits = 0;
    jit.rt.onNativeExit = (entry, exit, reason, budget, spent, stop, fault) {
      if (reason == R5900Translator.storeExit) storeExits++;
    };
    while (cpu.reg(3) == 0) {
      if (!jit.run(64)) cpu.step();
    }
    expect(storeExits, JitCodeMemory.storeExitLimit);
    expect(bus.read32(_base + 0x100), JitCodeMemory.storeExitLimit + 10);
    expect(cpu.reg(2), 7);
  });

  agg.add('a write of the host to warm code runs the new code', () {
    for (final native in [false, true]) {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) continue;
      addTearDown(jit.dispose);
      final (cpu, bus) = _load(jit, [
        _i(9, 0, 2, 0), // ADDIU r2, zero, 0 (rewritten below)
        _i(9, 2, 3, 1), // ADDIU r3, r2, 1
      ]);
      final other = _base + (1 << Ps2Bus.codePageShift);
      bus
        ..write32(other, _i(9, 0, 4, 9))
        ..write32(other + 4, 0);
      int run(int pc, int reg) {
        cpu.jumpTo(pc);
        while (cpu.pc < pc + 8) {
          if (!jit.run(2)) cpu.step();
        }
        return cpu.reg(reg);
      }

      final pair = _i(9, 2, 3, 1) << 32;
      final writes = <void Function(int)>[
        (n) => bus.write32(_base, _i(9, 0, 2, n)),
        (n) => bus.write32(0x80000000 + _base, _i(9, 0, 2, n)),
        (n) => bus.write8(_base, n),
        (n) => bus.write16(_base, n),
        (n) => bus.write64(_base, pair | _i(9, 0, 2, n)),
        (n) => bus.writePhysical64(_base, pair | _i(9, 0, 2, n)),
      ];
      // past the writes that release the page, too
      for (var n = 1; n < 100; n++) {
        writes[n % writes.length](n);
        expect(run(_base, 3), n + 1, reason: 'write $n, native: $native');
        expect(run(_base, 3), n + 1);
        expect(run(other, 4), 9);
      }
      expect(jit.driver.executedClocks, greaterThan(100));
      // only the page that was written is released
      expect(bus.codePages[_base >> Ps2Bus.codePageShift], 0);
      expect(bus.codePages[other >> Ps2Bus.codePageShift], 1);
      // a write over the boundary changes the first byte of the other page
      bus.write16(other - 1, 11 << 8);
      expect(run(other, 4), 11);
      jit.reset();
      expect(bus.codePages.every((p) => p == 0), isTrue);
    }
  });

  agg.add('EE splits before a released page after a store in a protected page', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return;
    addTearDown(jit.dispose);
    // Page B starts at _base + 0x4000. First release page B by repeated stores,
    // then run code at the end of protected page A (_base + 0x3ff8) whose store
    // patches the first instruction of page B (_base + 0x4000).
    const pageB = _base + 0x4000;
    final (cpu, bus) = _load(jit, [
      _i(9, 1, 1, 1), // ADDIU r1, r1, 1
      _i(43, 4, 1, 0x100), // SW r1, 0x100(r4) -- writes page B
      _i(5, 1, 5, -3), // BNE r1, r5, loop
      0, // NOP
      2 << 26 | ((_base + 0x3ff8) >> 2), // J pageA_tail
      0, // NOP
    ]);
    // Put a warm block in page B so page B starts protected, then gets released.
    bus.write32(pageB, _i(9, 2, 2, 1)); // ADDIU r2, r2, 1 (to be patched to +9)
    bus.write32(pageB + 4, _i(9, 0, 3, 1)); // ADDIU r3, r0, 1 (done)
    // Put the cross-page store at the end of protected page A.
    bus.write32(_base + 0x3ff8, _i(43, 4, 6, 0)); // SW r6, 0(r4) -> patches pageB
    bus.write32(_base + 0x3ffc, 0); // NOP (still in page A)

    // Warm page B first so it is protected.
    cpu.jumpTo(pageB);
    expect(jit.run(4), isTrue);
    expect(cpu.reg(2), 1);

    // Now run from _base: release page B, jump to page A tail, patch page B, execute it.
    cpu.jumpTo(_base);
    cpu.setReg(1, 0);
    cpu.setReg(2, 0);
    cpu.setReg(3, 0);
    cpu.setReg(4, pageB);
    cpu.setReg(5, JitCodeMemory.storeExitLimit + 2);
    cpu.setReg(6, _i(9, 2, 2, 9)); // ADDIU r2, r2, 9
    while (cpu.reg(3) == 0) {
      if (!jit.run(64)) cpu.step();
    }
    expect(cpu.reg(2), 9);
  });

  for (final native in [false, true]) {
    agg.add('compiled BC1 matches the interpreter (native: $native)', () {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) return; // no little-endian host
      addTearDown(jit.dispose);
      _compare(jit, 'bc1 $native', _bc1Program, _cop1Data);
    });
    agg.add('compiled unaligned accesses, multiplies and CVT.S.W match the interpreter (native: $native)', () {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) return; // no little-endian host
      addTearDown(jit.dispose);
      _compare(jit, 'mix $native', _mixProgram, [
        0x89abcdef, 0x01234567, 0x7654321f, 0xfedcba98, //
        for (var i = 0; i < 20; i++) 0x11111111 * (i & 15) ^ 0x5a5a5a5a,
      ]);
    });
    agg.add('compiled COP2 matches the interpreter (native: $native)', () {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) return; // no little-endian host
      addTearDown(jit.dispose);
      _compare(jit, 'cop2 $native', _cop2Program, _cop2Data);
    });
  }


  for (final native in [false, true]) {
    agg.add('${native ? 'native' : 'reference'} EE DIV/DIVU and MMI DIV1/DIVU1 preserve HI/LO', () {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) {
        agg.skip('Native JIT unsupported on this host');
      }
      addTearDown(jit.dispose);
      final (expected, expectedBus) = _load(null);
      final (actual, actualBus) = _load(jit);

      // Include zero divisors, signed MIN/-1, unsigned word operands,
      // negative operands, and upper halves of 64-bit GPR values.
      final pairs = [
        (0, 0),
        (1, 0),
        (-1, 0),
        (-7, 3),
        (7, -3),
        (-0x80000000, -1),
        (0x80000000, 2),
        (0xffffffff, 3),
        (0x7fffffff00000009, -0x100000001),
        (-0x8000000000000000, 0),
      ];
      for (final signed in [true, false]) {
        for (final (x, y) in pairs) {
          const mmi = 28 << 26;
          final instructions = [
            _r(17, rs: 1), // MTHI
            _r(19, rs: 2), // MTLO
            mmi | _r(0x11, rs: 2), // MTHI1
            mmi | _r(0x13, rs: 1), // MTLO1
            _r(signed ? 26 : 27, rs: 1, rt: 2), // DIV/DIVU
            _r(18, rd: 3), // MFLO
            _r(16, rd: 4), // MFHI
            mmi | _r(signed ? 0x1a : 0x1b, rs: 1, rt: 2),
            mmi | _r(0x12, rd: 5), // MFLO1
            mmi | _r(0x10, rd: 6), // MFHI1
            _r(17, rs: 3), // MTHI (tests writeback across JIT boundaries)
            _r(19, rs: 4), // MTLO
            mmi | _r(0x11, rs: 5),
            mmi | _r(0x13, rs: 6),
          ];
          jit.reset();
          for (final (cpu, bus) in [(expected, expectedBus), (actual, actualBus)]) {
            cpu.reset();
            for (final (index, instruction) in instructions.indexed) {
              bus.write32(_base + index * 4, instruction);
            }
            // End translation before the next fixture instruction so that
            // JIT execution cannot run past the comparison boundary.
            bus.write32(_base + instructions.length * 4, _r(12)); // SYSCALL
            cpu.setReg(1, x);
            cpu.setReg(2, y);
            cpu.jumpTo(_base);
          }
          for (var i = 0; i < instructions.length; i++) {
            expected.step();
          }
          var compiled = 0;
          for (var guard = 0; actual.clocks < instructions.length && guard < 100; guard++) {
            final before = actual.clocks;
            if (jit.run(instructions.length - actual.clocks)) {
              compiled += actual.clocks - before;
            } else {
              actual.step();
            }
          }
          expect(actual.clocks, instructions.length, reason: '$signed $x / $y');
          for (var i = 0; i < 64; i++) {
            expect(actual.gpr[i], expected.gpr[i],
                reason: 'gpr[$i] signed=$signed $x / $y');
          }
          expect((actual.hi, actual.lo, actual.hi1, actual.lo1),
              (expected.hi, expected.lo, expected.hi1, expected.lo1),
              reason: 'HI/LO signed=$signed $x / $y');
          expect(compiled, greaterThan(0),
              reason: 'DIV instructions were not compiled: $signed $x / $y');
        }
      }
    });
  }

  agg.add('unmapped LW skips repeated empty native entries but still reads IO', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return;
    addTearDown(jit.dispose);
    final io = _CountingIo();
    final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch)..io = io;
    final cpu = R5900(bus,
        gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
    jit.attach(cpu);
    bus.write32(_base, _i(35, 3, 2, -4)); // lw r2, -4(r3)
    cpu.setReg(3, 0xb000f004); // uncached alias of the IO register
    cpu.jumpTo(_base);
    expect(jit.run(1), isFalse);
    final entries = jit.rt.nativeEntries;
    expect(entries, greaterThan(0));
    expect(cpu.step(), isTrue);
    expect(io.reads, 1);
    expect(cpu.reg(2), 0x81234567.toSigned(32));

    cpu.jumpTo(_base);
    expect(jit.run(1), isFalse);
    expect(jit.rt.nativeEntries, entries);
    expect(cpu.step(), isTrue);
    expect(io.reads, 2);
    expect(cpu.reg(2), 0x81234567.toSigned(32));

    // The same load can address RAM without recompiling its instruction.
    bus.write32(_data, 0x76543210);
    cpu.setReg(3, 0x80000000 + _data + 4);
    cpu.jumpTo(_base);
    expect(jit.run(1), isTrue);
    expect(jit.rt.nativeEntries, greaterThan(entries));
    expect(cpu.reg(2), 0x76543210);
  });

  agg.add('reference IR preserves IO reads and a later RAM load', () {
    final jit = Ps2Jit.create(exact: true, native: false, compileThreshold: 1)!;
    addTearDown(jit.dispose);
    final io = _CountingIo();
    final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch)..io = io;
    final cpu = R5900(bus,
        gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
    jit.attach(cpu);
    bus.write32(_base, _i(35, 3, 2, -4));
    cpu.setReg(3, 0xb000f004);
    for (var i = 0; i < 2; i++) {
      cpu.jumpTo(_base);
      expect(jit.run(1), isFalse);
      expect(cpu.step(), isTrue);
      expect(io.reads, i + 1);
      expect(cpu.reg(2), 0x81234567.toSigned(32));
    }

    bus.write32(_data, 0x76543210);
    cpu.setReg(3, 0x80000000 + _data + 4);
    cpu.jumpTo(_base);
    expect(jit.run(1), isTrue);
    expect(cpu.reg(2), 0x76543210);
  });

  agg.add('rewritten code invalidates the unmapped LW fast path', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return;
    addTearDown(jit.dispose);
    final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch)..io = _CountingIo();
    final cpu = R5900(bus,
        gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
    jit.attach(cpu);
    bus.write32(_base, _i(35, 3, 2, -4));
    cpu.setReg(3, 0xb000f004);
    cpu.jumpTo(_base);
    expect(jit.run(1), isFalse);
    expect(cpu.step(), isTrue);

    final entries = jit.rt.nativeEntries;
    bus.write32(_base, _i(9, 0, 2, 123)); // replace LW with ADDIU
    cpu.jumpTo(_base);
    expect(jit.run(1), isTrue);
    expect(jit.rt.nativeEntries, greaterThan(entries));
    expect(cpu.reg(2), 123);
  });

  agg.add('an interrupt is taken before a cached unmapped load', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return;
    addTearDown(jit.dispose);
    final io = _CountingIo();
    final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch)..io = io;
    final cpu = R5900(bus,
        gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
    jit.attach(cpu);
    bus.write32(_base, _i(35, 3, 2, -4));
    cpu.setReg(3, 0xb000f004);
    cpu.jumpTo(_base);
    expect(jit.run(1), isFalse);
    expect(cpu.step(), isTrue);
    expect(io.reads, 1);

    cpu.jumpTo(_base);
    cpu.cop0[R5900.cop0Status] = (1 << 16) | 1 | R5900.ipIntc;
    cpu.setInterruptLine(R5900.ipIntc, true);
    expect(jit.run(1), isFalse);
    expect(cpu.step(), isTrue);
    expect(cpu.cop0[R5900.cop0Epc], _base);
    expect(cpu.pc, 0x80000204);
    expect(io.reads, 1);
  });

  agg.add('a cached unmapped load still executes as a branch delay slot', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return;
    addTearDown(jit.dispose);
    final io = _CountingIo();
    final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch)..io = io;
    final cpu = R5900(bus,
        gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
    jit.attach(cpu);
    bus.write32(_base, _i(4, 0, 0, 2)); // beq r0, r0, target
    bus.write32(_base + 4, _i(35, 3, 2, -4));
    cpu.setReg(3, 0xb000f004);
    cpu.jumpTo(_base + 4);
    expect(jit.run(1), isFalse);
    expect(cpu.step(), isTrue);

    cpu.jumpTo(_base);
    expect(cpu.step(), isTrue);
    expect(cpu.pc, _base + 4);
    final entries = jit.rt.nativeEntries;
    expect(jit.run(1), isFalse);
    expect(jit.rt.nativeEntries, entries);
    expect(cpu.step(), isTrue);
    expect(cpu.pc, _base + 12);
    expect(io.reads, 2);
  });

  agg.add('a remapped TLB address uses the interpreter and the new mapping', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return;
    addTearDown(jit.dispose);
    final io = _CountingIo();
    final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch)..io = io;
    final cpu = R5900(bus,
        gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
    jit.attach(cpu);
    const code = 0x80000000 + _base;
    bus.write32(code, _i(35, 3, 2, -4));
    cpu.setReg(3, 0xb000f004);
    cpu.jumpTo(code);
    expect(jit.run(1), isFalse);
    expect(cpu.step(), isTrue);
    expect(io.reads, 1);

    bus.write32(_data, 0x76543210);
    // The odd page at 0x1000f000 now maps to main memory.
    cpu.tlb.write(0, 0, 0x1000e000, 1, ((_data >> 12) << 6) | 7);
    expect(cpu.tlb.userIdentity, isFalse);
    cpu.setReg(3, 0x1000f004);
    cpu.jumpTo(code);
    expect(jit.run(1), isFalse);
    expect(cpu.step(), isTrue);
    expect(cpu.reg(2), 0x76543210);
    expect(io.reads, 1);
  });

  agg.add('a misaligned cached load still raises an address exception', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return;
    addTearDown(jit.dispose);
    final io = _CountingIo();
    final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch)..io = io;
    final cpu = R5900(bus,
        gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
    jit.attach(cpu);
    bus.write32(_base, _i(35, 3, 2, -4));
    cpu.setReg(3, 0xb000f004);
    cpu.jumpTo(_base);
    expect(jit.run(1), isFalse);
    expect(cpu.step(), isTrue);

    cpu.cop0[R5900.cop0Status] = 0;
    cpu.setReg(3, 0xb000f005);
    cpu.jumpTo(_base);
    expect(jit.run(1), isFalse);
    expect(cpu.step(), isTrue);
    expect(cpu.cop0[R5900.cop0BadVAddr], 0xb000f001);
    expect(cpu.cop0[R5900.cop0Epc], _base);
    expect(cpu.pc, 0x80000180);
    expect(io.reads, 1);
  });

  agg.add('reset clears the cached unmapped load', () {
    final jit = Ps2Jit.create(exact: true, compileThreshold: 1);
    if (jit == null) return;
    addTearDown(jit.dispose);
    final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch)..io = _CountingIo();
    final cpu = R5900(bus,
        gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
    jit.attach(cpu);
    bus.write32(_base, _i(35, 3, 2, -4));
    cpu.setReg(3, 0xb000f004);
    cpu.jumpTo(_base);
    expect(jit.run(1), isFalse);
    expect(cpu.step(), isTrue);

    final entries = jit.rt.nativeEntries;
    jit.reset();
    cpu.jumpTo(_base);
    expect(jit.run(1), isFalse);
    expect(jit.rt.nativeEntries, greaterThan(entries));
  });

  agg.add('an overflowing ADD leaves to the interpreter for the exception', () {
    final jit = Ps2Jit.create(exact: true, native: false, compileThreshold: 1)!;
    addTearDown(jit.dispose);
    final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch);
    final cpu = R5900(bus,
        gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
    jit.attach(cpu);
    final program = [
      _i(15, 0, 1, 0x7fff), // lui r1, 0x7fff
      _i(9, 0, 3, 1), // addiu r3, zero, 1
      _r(32, rs: 1, rt: 1, rd: 2), // add r2, r1, r1: overflows
      _i(9, 0, 4, 1), // addiu r4, zero, 1
    ];
    for (var i = 0; i < program.length; i++) {
      bus.write32(_base + i * 4, program[i]);
    }
    cpu.jumpTo(_base);
    cpu.cop0[R5900.cop0Status] = 0; // exceptions go to 0x80000180
    expect(jit.run(100), isTrue);
    expect(cpu.pc, _base + 8);
    expect(cpu.reg(3), 1);
    cpu.step();
    expect(cpu.pc, 0x80000180);
    expect(cpu.reg(2), 0);
  });

  agg.add('compiled code shares the scratchpad at its address only', () {
    final jit = Ps2Jit.create(exact: true, native: false, compileThreshold: 1)!;
    addTearDown(jit.dispose);
    final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch);
    final cpu = R5900(bus,
        gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
    jit.attach(cpu);
    // the end of main memory in kseg0
    const outside = 0x80000000 + Ps2Bus.ramSize;
    final program = [
      _i(15, 0, 1, 0x7000), // lui r1, 0x7000
      _i(9, 0, 2, 0x1234), // addiu r2, zero, 0x1234
      _i(43, 1, 2, 0x10), // sw r2, 0x10(r1)
      _i(35, 1, 3, 0x10), // lw r3, 0x10(r1)
      _i(15, 0, 4, outside >>> 16), // lui r4
      _i(35, 4, 5, 0x10), // lw r5, 0x10(r4): not the scratchpad
    ];
    for (var i = 0; i < program.length; i++) {
      bus.write32(_base + i * 4, program[i]);
    }
    cpu.jumpTo(_base);
    expect(jit.run(100), isTrue);
    expect(cpu.pc, _base + 20);
    expect(cpu.reg(3), 0x1234);
    expect(bus.read32(Ps2Bus.scratchBase + 0x10), 0x1234);
    cpu.step();
    expect(cpu.reg(5), 0);
  });

  agg.add('cached base checks still reject RAM and scratchpad boundary crossings',
      () {
    for (final native in [false, true]) {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) continue;
      addTearDown(jit.dispose);
      final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch);
      final cpu = R5900(bus,
          gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
      jit.attach(cpu);

      // RAM end: lw at 0x01fffffc succeeds, lw at +4 must exit.
      bus.write32(Ps2Bus.ramSize - 4, 0x11223344);
      bus.write32(Ps2Bus.scratchBase, 0xdeadbeef);
      final ramEdge = [
        _i(35, 1, 2, 0), // lw r2, 0(r1) -> 0x01fffffc
        _i(35, 1, 3, 4), // lw r3, 4(r1) -> 0x02000000 (must exit)
      ];
      for (var i = 0; i < ramEdge.length; i++) {
        bus.write32(_base + i * 4, ramEdge[i]);
      }
      cpu.setReg(1, Ps2Bus.ramSize - 4);
      cpu.jumpTo(_base);
      expect(jit.run(100), isTrue);
      expect(cpu.pc, _base + 4);
      expect(cpu.reg(2), 0x11223344);
      cpu.step();
      expect(cpu.reg(3), 0);

      // Scratchpad base to -4: lw at 0x70000000 succeeds, lw at -4 must exit.
      final scratchLow = [
        _i(35, 1, 4, 0), // lw r4, 0(r1) -> 0x70000000
        _i(35, 1, 5, -4), // lw r5, -4(r1) -> 0x6ffffffc (outside scratch: must exit)
      ];
      for (var i = 0; i < scratchLow.length; i++) {
        bus.write32(_base + 0x40 + i * 4, scratchLow[i]);
      }
      cpu.setReg(1, Ps2Bus.scratchBase);
      cpu.jumpTo(_base + 0x40);
      expect(jit.run(100), isTrue);
      expect(cpu.pc, _base + 0x44);
      expect(cpu.reg(4), 0xdeadbeef.toSigned(32));

      // Scratchpad end to +4: lw at 0x70003ffc succeeds, lw at +4 must exit.
      bus.write32(Ps2Bus.scratchBase + Ps2Bus.scratchSize - 4, 0x55667788);
      final scratchHigh = [
        _i(35, 1, 6, 0), // lw r6, 0(r1) -> 0x70003ffc
        _i(35, 1, 7, 4), // lw r7, 4(r1) -> 0x70004000 (outside scratch: must exit)
      ];
      for (var i = 0; i < scratchHigh.length; i++) {
        bus.write32(_base + 0x80 + i * 4, scratchHigh[i]);
      }
      cpu.setReg(1, Ps2Bus.scratchBase + Ps2Bus.scratchSize - 4);
      cpu.jumpTo(_base + 0x80);
      expect(jit.run(100), isTrue);
      expect(cpu.pc, _base + 0x84);
      expect(cpu.reg(6), 0x55667788);

      // Constant-folded base at RAM end: lw at +0 succeeds, lw at +4 exits.
      final constEdge = [
        _i(15, 0, 8, (Ps2Bus.ramSize - 4) >>> 16), // lui r8, 0x01ff
        _i(13, 8, 8, (Ps2Bus.ramSize - 4) & 0xffff), // ori r8, r8, 0xfffc
        _i(35, 8, 9, 0), // lw r9, 0(r8) -> 0x01fffffc (folded const)
        _i(35, 8, 10, 4), // lw r10, 4(r8) -> 0x02000000 (must exit)
      ];
      for (var i = 0; i < constEdge.length; i++) {
        bus.write32(_base + 0xc0 + i * 4, constEdge[i]);
      }
      cpu.jumpTo(_base + 0xc0);
      expect(jit.run(100), isTrue);
      expect(cpu.pc, _base + 0xcc);
      expect(cpu.reg(9), 0x11223344);
      cpu.step();
      expect(cpu.reg(10), 0);
    }
  });

  agg.add('compiled code finds main memory in each segment', () {
    for (final native in [false, true]) {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) continue;
      addTearDown(jit.dispose);
      final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch);
      final cpu = R5900(bus,
          gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
      jit.attach(cpu);

      // lw r2, 8(r1) and addiu r3, r2, 1
      bus.write32(_base, _i(35, 1, 2, 8));
      bus.write32(_base + 4, _i(9, 2, 3, 1));
      bus.write32(_data + 8, 41);
      for (final (segment, mapped) in [
        (0, true),
        (0x20000000, true),
        (0x80000000, true),
        (0xa0000000, true),
        // without the entries of the TLB for it
        (0x30000000, false),
        (0x10000000, false),
        (0x40000000, false),
        (0xc0000000, false),
        (0xf0000000, false),
      ]) {
        cpu
          ..setReg(1, segment + (_data & 0x1fffffff))
          ..setReg(3, 0)
          ..jumpTo(_base);
        expect(jit.run(2), mapped, reason: segment.toRadixString(16));
        expect(cpu.reg(3), mapped ? 42 : 0, reason: segment.toRadixString(16));
      }
    }
  });

  agg.add('a store through another segment leaves the block of its code', () {
    for (final native in [false, true]) {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) continue;
      addTearDown(jit.dispose);
      final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch);
      final cpu = R5900(bus,
          gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
      jit.attach(cpu);
      for (final segment in [0, 0x80000000, 0xa0000000]) {
        // the store changes the addiu after it
        bus.write32(_base, _i(43, 1, 2, 4)); // sw r2, 4(r1)
        bus.write32(_base + 4, _i(9, 0, 3, 1)); // addiu r3, zero, 1
        cpu
          ..setReg(1, segment + (_base & 0x1fffffff))
          ..setReg(2, _i(9, 0, 3, 2))
          ..setReg(3, 0)
          ..jumpTo(_base);
        while (cpu.pc < _base + 8) {
          if (!jit.run(2)) cpu.step();
        }
        expect(cpu.reg(3), 2, reason: segment.toRadixString(16));
      }
    }
  });

  agg.add('128-bit LQ and SQ fast paths preserve all four words', () {
    for (final native in [false, true]) {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) continue;
      addTearDown(jit.dispose);
      final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch);
      final cpu = R5900(bus,
          gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
      jit.attach(cpu);
      // Pre-load clean 128-bit register r2 and dirty register r3.
      bus.write32(_data + 0x00, 0x01020304);
      bus.write32(_data + 0x04, 0x05060708);
      bus.write32(_data + 0x08, 0x090a0b0c);
      bus.write32(_data + 0x0c, 0x0d0e0f10);
      bus.write32(_data + 0x10, 0xa1a2a3a4);
      bus.write32(_data + 0x14, 0xb1b2b3b4);
      bus.write32(_data + 0x18, 0xc1c2c3c4);
      bus.write32(_data + 0x1c, 0xd1d2d3d4);
      final program = [
        _i(30, 1, 2, 0x00), // lq r2, 0(r1)
        _i(30, 1, 3, 0x10), // lq r3, 16(r1)
        _i(31, 1, 2, 0x20), // sq r2, 32(r1) (clean)
        _i(9, 3, 3, 1), // addiu r3, r3, 1 (marks r3 dirty)
        _i(31, 1, 3, 0x30), // sq r3, 48(r1) (dirty)
        _i(31, 1, 0, 0x40), // sq zero, 64(r1)
        _i(30, 1, 4, 0x20), // lq r4, 32(r1)
        _i(30, 1, 5, 0x30), // lq r5, 48(r1)
      ];
      for (var i = 0; i < program.length; i++) {
        bus.write32(_base + i * 4, program[i]);
      }
      bus.write32(_data + 0x40, 0xffffffff);
      bus.write32(_data + 0x4c, 0xffffffff);
      cpu.setReg(1, _data);
      cpu.jumpTo(_base);
      expect(jit.run(100), isTrue);
      for (var i = 0; i < 4; i++) {
        expect(bus.read32(_data + 0x20 + i * 4), bus.read32(_data + i * 4));
        expect(bus.read32(_data + 0x40 + i * 4), 0);
      }
      expect(bus.read32(_data + 0x30), (0xa1a2a3a4 + 1) & 0xffffffff);
      expect(bus.read32(_data + 0x34), 0xffffffff); // sign-extended addiu
      expect(bus.read32(_data + 0x38), 0xc1c2c3c4);
      expect(bus.read32(_data + 0x3c), 0xd1d2d3d4);
      expect(cpu.reg(4), bus.read64(_data));
      expect(cpu.reg(5), bus.read64(_data + 0x30));
    }
  });

  agg.add('compiled 128-bit MMI bitwise, copy and HI/LO transfers match interpreter',
      () {
    int mmi(int fn, {int rs = 0, int rt = 0, int rd = 0, int sa = 0}) =>
        (28 << 26) | (rs << 21) | (rt << 16) | (rd << 11) | (sa << 6) | fn;

    final program = [
      _i(30, 1, 2, 0x00), // lq r2, 0(r1)
      _i(30, 1, 3, 0x10), // lq r3, 16(r1)
      mmi(0x09, rs: 2, rt: 3, rd: 4, sa: 0x0e), // pcpyld r4, r2, r3
      mmi(0x29, rs: 2, rt: 3, rd: 5, sa: 0x0e), // pcpyud r5, r2, r3
      mmi(0x09, rs: 2, rt: 3, rd: 6, sa: 0x12), // pand r6, r2, r3
      mmi(0x09, rs: 2, rt: 3, rd: 7, sa: 0x13), // pxor r7, r2, r3
      mmi(0x29, rs: 2, rt: 3, rd: 8, sa: 0x12), // por r8, r2, r3
      mmi(0x29, rs: 2, rt: 0, rd: 9, sa: 0x12), // por r9, r2, zero (clean v128)
      mmi(0x29, rs: 2, rt: 3, rd: 10, sa: 0x13), // pnor r10, r2, r3
      mmi(0x29, rs: 4, rd: 0, sa: 0x08), // pmthi r4
      mmi(0x29, rs: 5, rd: 0, sa: 0x09), // pmtlo r5
      mmi(0x09, rd: 11, sa: 0x08), // pmfhi r11
      mmi(0x09, rd: 12, sa: 0x09), // pmflo r12
      mmi(0x20, rs: 2, rt: 3, rd: 13), // madd1 r13, r2, r3
      mmi(0x21, rs: 2, rt: 3, rd: 14), // maddu1 r14, r2, r3
      mmi(0x08, rs: 2, rt: 3, rd: 18, sa: 0x12), // pextlw r18, r2, r3
      mmi(0x28, rs: 2, rt: 3, rd: 19, sa: 0x12), // pextuw r19, r2, r3
      mmi(0x08, rs: 2, rt: 3, rd: 20, sa: 0x13), // ppacw r20, r2, r3
      _i(15, 0, 21, 0x7000), // lui r21, 0x7000 (const scratchpad base)
      _i(43, 21, 2, 0x20), // sw r2, 0x20(r21)
      _i(35, 21, 22, 0x20), // lw r22, 0x20(r21)
      _i(35, 1, 15, 0), // lw r15, 0(r1) (populates normal base cache)
      _i(9, 1, 1, 16), // addiu r1, r1, 16 (shifts both base caches)
      _i(35, 1, 16, 0), // lw r16, 0(r1) (reuses normal base cache)
      _i(30, 1, 17, 0), // lq r17, 0(r1) (reuses quad base cache)
    ];

    void init(Ps2Bus bus, R5900 cpu) {
      for (var i = 0; i < program.length; i++) {
        bus.write32(_base + i * 4, program[i]);
      }
      bus.write32(_base + program.length * 4, 0x0000000c); // syscall stops block
      bus.write32(_data + 0x00, 0x12345678);
      bus.write32(_data + 0x04, 0x9abcdef0);
      bus.write32(_data + 0x08, 0x0f1e2d3c);
      bus.write32(_data + 0x0c, 0x4b5a6978);
      bus.write32(_data + 0x10, 0xfedcba98);
      bus.write32(_data + 0x14, 0x76543210);
      bus.write32(_data + 0x18, 0x8796a5b4);
      bus.write32(_data + 0x1c, 0xc3d2e1f0);
      cpu.setReg(1, _data);
      cpu.jumpTo(_base);
    }

    final refBus = Ps2Bus();
    final refCpu = R5900(refBus);
    init(refBus, refCpu);
    for (var i = 0; i < program.length; i++) {
      refCpu.step();
    }

    for (final native in [false, true]) {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) continue;
      addTearDown(jit.dispose);
      final bus = Ps2Bus(ram: jit.ram, scratch: jit.scratch);
      final cpu = R5900(bus,
          gpr: jit.gpr, multiply: jit.multiply, fpuControl: jit.fpuControl,
          shiftAmount: jit.shiftAmount);
      jit.attach(cpu);
      init(bus, cpu);
      expect(jit.run(100), isTrue);
      expect(cpu.pc, refCpu.pc);
      for (var r = 0; r < 32; r++) {
        expect(cpu.gpr[r * 2], refCpu.gpr[r * 2], reason: 'low r$r');
        expect(cpu.gpr[r * 2 + 1], refCpu.gpr[r * 2 + 1], reason: 'high r$r');
      }
      expect(cpu.hi, refCpu.hi);
      expect(cpu.lo, refCpu.lo);
      expect(cpu.hi1, refCpu.hi1);
      expect(cpu.lo1, refCpu.lo1);
    }
  });

  agg.add('compiled MFC0 reads live Status, EPC and TagLo and guards user mode',
      () {
    int mfc0(int rt, int rd) => 16 << 26 | rt << 16 | rd << 11;
    // Block: MFC0 r2, TagLo; MFC0 r3, Status; MFC0 r4, EPC; MFC0 r0, TagLo;
    //        BEQ r0, r0, +1 (with MFC0 r5, TagLo in delay slot); NOP; ADDIU r6, r2, 1
    final program = <int>[
      mfc0(2, 28),
      mfc0(3, 12),
      mfc0(4, 14),
      mfc0(0, 28),
      4 << 26 | 2, // beq r0, r0, +2 (skips next insn after delay slot)
      mfc0(5, 28), // delay slot
      0, // skipped
      9 << 26 | 2 << 21 | 6 << 16 | 1, // addiu r6, r2, 1
      0x0000000c, // syscall (ends block)
    ];
    for (final native in [false, true]) {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) continue;
      addTearDown(jit.dispose);
      final (cpu, _) = _load(jit, program);
      final (ref, _) = _load(null, program);

      void setup(R5900 c, int tagLo, int status, int epc) {
        c.cop0[28] = tagLo;
        c.cop0[12] = status;
        c.cop0[14] = epc;
        c.gpr[2 * 2 + 1] = 0x1122334455667788;
        c.gpr[3 * 2 + 1] = 0x2233445566778899;
        c.gpr[4 * 2 + 1] = 0x33445566778899aa;
        c.gpr[5 * 2 + 1] = 0x445566778899aabb;
        c.jumpTo(_base);
      }

      // First run: negative 32-bit values (sign-extended to low 64 bits)
      setup(cpu, 0x80001234, 0x90000001, 0x80004320);
      setup(ref, 0x80001234, 0x90000001, 0x80004320);
      expect(jit.run(100), isTrue);
      expect(cpu.clocks, 7);
      for (var i = 0; i < 7; i++) {
        ref.step();
      }
      expect(cpu.pc, ref.pc);
      for (final r in [0, 2, 3, 4, 5, 6]) {
        expect(cpu.gpr[r * 2], ref.gpr[r * 2], reason: 'run1 low r$r');
        expect(cpu.gpr[r * 2 + 1], ref.gpr[r * 2 + 1], reason: 'run1 high r$r');
      }

      // Second run of the same compiled block with mutated COP0 values
      setup(cpu, 0x12345678, 0x10000000, 0x00100020);
      setup(ref, 0x12345678, 0x10000000, 0x00100020);
      expect(jit.run(100), isTrue);
      expect(cpu.clocks, 14);
      for (var i = 0; i < 7; i++) {
        ref.step();
      }
      for (final r in [0, 2, 3, 4, 5, 6]) {
        expect(cpu.gpr[r * 2], ref.gpr[r * 2], reason: 'run2 low r$r');
        expect(cpu.gpr[r * 2 + 1], ref.gpr[r * 2 + 1], reason: 'run2 high r$r');
      }

      // User mode with CU0=0 must not compile MFC0 (raises unusable exception)
      cpu.cop0[12] = 0x00000010; // KSU=user, EXL=0, ERL=0, CU0=0
      cpu.jumpTo(_base);
      expect(jit.run(100), isFalse);
      cpu.step();
      expect((cpu.cop0[R5900.cop0Cause] >> 2) & 0x1f, R5900.excUnusable);
    }
  });

  agg.add('compiled packed shifts, packs, PLZCW and SA forms match', () {
    int mmi(int fn, {int rs = 0, int rt = 0, int rd = 0, int sa = 0}) =>
        (28 << 26) | _r(fn, rs: rs, rt: rt, rd: rd, sa: sa);
    final random = Random(7);
    final values = [0, -1, 1, 0x7fffffff, 0x80000000, 0x40000000, 0xffff8000];
    int word() => random.nextBool()
        ? values[random.nextInt(values.length)]
        : random.nextInt(1 << 32);
    final (ref, refBus) = _load(null);
    for (final native in [false, true]) {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) continue;
      addTearDown(jit.dispose);
      final (cpu, bus) = _load(jit);
      for (var round = 0; round < 12; round++) {
        final n = random.nextInt(32);
        final sa = random.nextInt(16);
        final cases = [
          for (final fn in [0x34, 0x36, 0x3c, 0x3e, 0x3f])
            for (final shift in [0, n, 31]) mmi(fn, rt: 2, rd: 4, sa: shift),
          for (final (fn, form) in [
            (0x08, 0x16), (0x08, 0x17), (0x08, 0x1a), (0x08, 0x1b), //
            (0x28, 0x16), (0x28, 0x1a), (0x09, 0x1b), (0x29, 0x1b),
            (0x30, 0x00), (0x04, 0x00),
          ]) ...[
            mmi(fn, rs: 2, rt: 3, rd: 4, sa: form),
            mmi(fn, rs: 2, rt: 3, rd: 2, sa: form),
          ],
          for (final set in [
            _r(41, rs: 5), // MTSA
            _i(1, 5, 24, sa), // MTSAB
            _i(1, 5, 25, sa), // MTSAH
          ])
            set,
        ];
        final data = [for (var i = 0; i < 12; i++) word()];
        for (final op in cases) {
          final program = [
            _i(15, 0, 1, _data >> 16),
            _i(30, 1, 2, 0), // lq r2
            _i(30, 1, 3, 16), // lq r3
            _i(30, 1, 5, 32), // lq r5
            _r(17, rs: 3), // mthi r3
            _r(19, rs: 2), // mtlo r2
            op,
            _r(40, rd: 6), // mfsa r6
            mmi(0x28, rs: 2, rt: 3, rd: 7, sa: 0x1b), // qfsrv r7, r2, r3
            _i(4, 0, 0, -1),
            _r(0),
          ];
          jit.reset();
          _restart(cpu, bus, program, data);
          _restart(ref, refBus, program, data);
          expect(jit.run(9), isTrue);
          expect(cpu.clocks, greaterThanOrEqualTo(9));
          while (ref.clocks < cpu.clocks) {
            ref.step();
          }
          final reason = '$native round $round op ${op.toRadixString(16)}';
          expect(cpu.gpr, ref.gpr, reason: reason);
          expect(cpu.sa, ref.sa, reason: reason);
        }
      }
    }
  });

  agg.add('a BREAK behind a likely branch does not stop compiled code', () {
    for (final divisor in [3, 0]) {
      final program = [
        _i(9, 0, 2, 100),
        _i(9, 0, 3, divisor),
        _r(26, rs: 2, rt: 3), // div r2, r3
        _i(20, 3, 0, 1), // beql r3, zero, +1
        _r(13), // break
        _r(18, rd: 4), // mflo r4
        _r(12), // syscall
      ];
      final (ref, _) = _load(null, program);
      while (ref.clocks < (divisor == 0 ? 5 : 6)) {
        ref.step();
      }
      for (final native in [false, true]) {
        final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
        if (jit == null) continue;
        addTearDown(jit.dispose);
        final (cpu, _) = _load(jit, program);
        expect(jit.run(100), isTrue);
        expect(cpu.clocks, divisor == 0 ? 3 : 5);
        while (cpu.clocks < ref.clocks) {
          cpu.step();
        }
        expect(cpu.pc, ref.pc);
        expect(cpu.gpr, ref.gpr);
        expect(cpu.cop0, ref.cop0);
      }
    }
  });

  agg.add('compiled COP0 writes and ERET take interrupts as the interpreter',
      () {
    int cop0(int rs, int rt, int rd) => 16 << 26 | rs << 21 | rt << 16 | rd << 11;
    const ei = 16 << 26 | 16 << 21 | 0x38, di = ei + 1;
    const eret = 16 << 26 | 16 << 21 | 0x18;
    const after = _base + 0x100;
    const ready = 0x70010401; // CU0 to CU2, EIE, IM2 and IE
    final programs = {
      'mtc0 status': [cop0(4, 5, 12), cop0(0, 6, 13), cop0(0, 7, 12)],
      'ei': [ei, cop0(0, 7, 12), di, cop0(0, 8, 12)],
      'eret': [cop0(4, 9, 14), cop0(0, 7, 14), eret],
      'slot': [_i(4, 0, 0, 1), cop0(4, 5, 12), cop0(0, 7, 12)],
    };
    final statuses = [
      ready, ready | 2, ready | 4, ready & ~1, ready & ~0x10000, //
      ready & ~0x400, ready | 0x10, 0x10, 0x12, ready & ~(1 << 30), 0x10000013,
    ];
    for (final native in [false, true]) {
      final jit = Ps2Jit.create(exact: true, native: native, compileThreshold: 1);
      if (jit == null) continue;
      addTearDown(jit.dispose);
      var compiled = 0;
      final (cpu, bus) = _load(jit);
      final (ref, refBus) = _load(null);
      for (final MapEntry(key: name, value: words) in programs.entries) {
        jit.reset();
        final program = [
          _i(9, 0, 10, 1), ...words, _i(9, 10, 10, 1), _i(4, 0, 0, -1), _r(0), //
        ];
        for (final before in statuses) {
          for (final written in statuses) {
            for (final cause in [0, 0x400, 0x800]) {
              void start(R5900 cpu, Ps2Bus bus) {
                _restart(cpu, bus, program);
                bus
                  ..write32(after, _i(9, 10, 10, 5))
                  ..write32(after + 4, _i(4, 0, 0, -1))
                  ..write32(after + 8, 0);
                cpu.cop0[R5900.cop0Status] = before;
                cpu.cop0[R5900.cop0Cause] = cause;
                cpu.cop0[30] = after + 4;
                cpu
                  ..setReg(5, written)
                  ..setReg(9, after);
              }

              start(ref, refBus);
              for (var i = 0; i < 7; i++) {
                ref.step();
              }
              start(cpu, bus);
              while (cpu.clocks < 7) {
                final at = cpu.clocks;
                if (jit.run(1)) {
                  compiled += cpu.clocks - at;
                } else {
                  cpu.step();
                }
              }
              while (ref.clocks < cpu.clocks) {
                ref.step();
              }
              final reason = '$name $native ${before.toRadixString(16)} '
                  '${written.toRadixString(16)} ${cause.toRadixString(16)}';
              expect(cpu.pc, ref.pc, reason: reason);
              expect(cpu.cop0, ref.cop0, reason: reason);
              expect(cpu.gpr, ref.gpr, reason: reason);
            }
          }
        }
      }
      expect(compiled, greaterThan(1000));
    }
  });

  agg.run(chunks: 2);
}
