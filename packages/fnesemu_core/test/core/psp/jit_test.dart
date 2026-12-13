import 'package:fnesemu_core/src/core/psp/allegrex.dart';
import 'package:fnesemu_core/src/core/psp/memory.dart';
import 'package:fnesemu_core/src/core/psp/psp.dart';
import 'package:fnesemu_core/src/core/psp/psp_jit.dart';
import 'package:fnesemu_core/src/core/psp/vfpu.dart';
import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:test/test.dart';

import 'fixture.dart';
import 'psp_test.dart' show buildProgram;

const _entry = 0x08800000;

void _loadProgram(Allegrex cpu, int at, List<int> words) {
  for (final (index, word) in words.indexed) {
    cpu.mem.write32(at + index * 4, word);
  }
  cpu.jumpTo(at);
}

void _expectCpu(Allegrex cpu, Allegrex interpreter) {
  expect(cpu.clocks, interpreter.clocks);
  expect(cpu.pc, interpreter.pc);
  expect(cpu.nextPc, interpreter.nextPc);
  expect(cpu.r, interpreter.r);
  expect(cpu.hi, interpreter.hi);
  expect(cpu.lo, interpreter.lo);
  expect(cpu.linked, interpreter.linked);
  expect(cpu.fcc, interpreter.fcc);
  expect(cpu.vfpuZeroLanes, interpreter.vfpuZeroLanes);
  expect(cpu.vpfxs, interpreter.vpfxs);
  expect(cpu.vpfxt, interpreter.vpfxt);
  expect(cpu.vpfxd, interpreter.vpfxd);
  expect(cpu.vcc, interpreter.vcc);
  expect(cpu.v, interpreter.v);
  expect(cpu.fprBits, interpreter.fprBits);
}

/// The initial value of VFPU storage lane [i]: distinct and never zero.
int _seed(int i) => 0x3f800000 + i * 0x10001;

/// MTVC, MFVC and MFC2 of VFPU register file index [index].
int _mtvc(int rt, int index) => 0x48e00000 | (rt << 16) | (index & 0xff);
int _mfvc(int rt, int index) => 0x48600000 | (rt << 16) | (index & 0xff);
int _mfc2(int rt, int index) =>
    0x48000000 |
    (rt << 16) |
    ((index & 31) << 11) |
    (((index >> 5) & 3) << 6);

/// VZERO of [n] lanes (1 to 4) at VFPU operand [operand].
int _vzero(int n, int operand) =>
    0xd0060000 | (((n - 1) & 1) << 7) | (((n - 1) >> 1) << 15) | operand;

int _vpfxs(int imm) => 0xdc000000 | imm;
int _vpfxt(int imm) => 0xdd000000 | imm;
int _vpfxd(int imm) => 0xde000000 | imm;

void main() {
  for (final native in [false, true]) {
    group(native ? 'native' : 'reference IR',
        skip: native && !JitRuntime.nativeSupported, () {
      late PspJit jit;
      late Allegrex cpu, interpreter;

      setUp(() {
        jit = PspJit.create(native: native, compileThreshold: 1)!;
        cpu =
            Allegrex(jit.memory, regs: jit.regs, fpr: jit.fpr, vfpr: jit.vfpr);
        interpreter = Allegrex(PspMemory());
      });

      tearDown(() => jit.dispose());

      int runCompiled([int budget = 256]) {
        final before = cpu.clocks;
        jit.run(cpu, budget);
        final spent = cpu.clocks - before;
        expect(spent, inInclusiveRange(0, budget));
        for (var i = 0; i < spent; i++) {
          expect(interpreter.step(), isTrue);
        }
        _expectCpu(cpu, interpreter);
        return spent;
      }

      test('integer, raw FPU transfers, memory mirrors and branch slots', () {
        final a = Asm(_entry);
        a.li(Reg.t0, 0x48830000);
        a.li(Reg.t1, 0x44208000);
        a.li(Reg.t2, 0x7f800001);
        a.i(0x11, 4, Reg.t2, 3 << 11); // MTC1
        a.i(0x39, Reg.t0, 3, 0); // SWC1
        a.i(0x31, Reg.t0, 4, 0); // LWC1
        a.i(0x11, 0, Reg.t3, 4 << 11); // MFC1
        a.sw(Reg.t3, 0, Reg.t1);
        a.lb(Reg.t4, 2, Reg.t1);
        a.li(Reg.a0, -2);
        a.r(Reg.a0, Reg.t2, 0, 0, 0x18); // MULT
        a.r(0, 0, Reg.a1, 0, 0x10); // MFHI
        a.branch(0x14, Reg.a0, 0, 'end'); // BEQL misses
        a.syscall(1); // The missed branch annuls even an interpreter-only slot.
        a.branch(0x15, Reg.a0, 0, 'call'); // BNEL is taken
        a.addiu(Reg.a0, 0, 0); // Changes the input to the branch.
        a.addiu(Reg.a2, 0, 99);
        a.label('call');
        a.liAbs(Reg.t5, 'target');
        a.jalr(Reg.t5, Reg.t5);
        a.addiu(Reg.a3, Reg.t5, 0); // Reads the new link.
        a.label('end');
        a.addiu(Reg.a2, 0, 100);
        a.label('target');
        a.syscall(2);
        final words = a.finish();
        _loadProgram(cpu, _entry, words);
        _loadProgram(interpreter, _entry, words);

        cpu.linked = interpreter.linked = true;
        expect(runCompiled(), greaterThan(0));
        expect(cpu.pc, a.addr('target'));
        expect(cpu.r[Reg.a3], a.addr('end'));
        expect(cpu.r[Reg.a2], 0);
        expect(cpu.linked, isFalse);
        expect(cpu.mem.read32(0x08830000), 0x7f800001);
        expect(cpu.mem.read32(0x04008000), 0x7f800001);
      });

      test('a load exit in a delay slot restores the pre-branch link', () {
        final a = Asm(_entry);
        a.addiu(Reg.t0, 0, 1);
        a.label('branch');
        a.jalr(Reg.t1, Reg.t1);
        a.lw(Reg.v0, 0, Reg.t0); // Unaligned and unmapped.
        a.nop();
        a.label('target');
        a.syscall(0);
        final words = a.finish();
        _loadProgram(cpu, _entry, words);
        _loadProgram(interpreter, _entry, words);
        cpu.r[Reg.t1] = interpreter.r[Reg.t1] = a.addr('target');

        expect(runCompiled(), 1);
        expect(cpu.pc, a.addr('branch'));
        expect(cpu.r[Reg.t1], a.addr('target'));
        expect(cpu.step(), isTrue);
        expect(interpreter.step(), isTrue);
        expect(cpu.pc, a.addr('branch') + 4);
        expect(runCompiled(), 0);
        expect(cpu.step(), isTrue);
        expect(interpreter.step(), isTrue);
        _expectCpu(cpu, interpreter);
      });

      test('floating-point arithmetic, condition codes and vector transfers',
          () {
        final a = Asm(_entry);
        void fp(int format, int ft, int fs, int fd, int fn) =>
            a.i(0x11, format, ft, fs << 11 | fd << 6 | fn);

        fp(0x14, 0, 0, 3, 0x20); // CVT.S.W of the largest signed word.
        fp(0x10, 2, 1, 4, 0x02); // MUL.S
        fp(0x10, 0, 4, 5, 0x0d); // TRUNC.W.S
        fp(0x10, 7, 6, 8, 0x32); // C.EQ.S compares +0 and -0 in FCC2.
        fp(0x10, 2, 8, 12, 0x31); // C.UN.S compares a NaN in FCC3.
        a.branch(0x11, 8, 11, 'vector'); // BC1TL on FCC2
        a.addiu(Reg.v0, Reg.zero, 7);
        a.addiu(Reg.v0, Reg.zero, 9);
        a.label('vector');
        a.li(Reg.t0, 0x40010000);
        a.i(0x36, Reg.t0, 3, 1); // LV.Q into a row.
        a.i(0x3e, Reg.t0, 3, 17); // SV.Q of that row to the next quad.
        a.syscall(0);
        final words = a.finish();
        for (final target in [cpu, interpreter]) {
          _loadProgram(target, _entry, words);
          target.fprBits.setAll(0, [
            0x7fffffff,
            0xbfc00000,
            0x40000000,
            0,
            0,
            0,
            0,
            0x80000000,
            0x7f800001
          ]);
          for (var i = 0; i < 4; i++) {
            target.mem.write32(PspMemory.scratchAt + i * 4, 0x7f800001 + i);
          }
        }

        expect(runCompiled(), words.length - 2);
        expect(cpu.r[Reg.v0], 7);
        expect(cpu.fcc, (1 << 2) | (1 << 3));
        expect(cpu.fprBits[5], 0xfffffffd);
        expect(cpu.mem.readBytes(PspMemory.scratchAt + 16, 16),
            cpu.mem.readBytes(PspMemory.scratchAt, 16));
      });

      test('stores to a mirrored code page update the next instruction', () {
        const vramCode = PspMemory.vramAt;
        final a = Asm(vramCode);
        a.sw(Reg.t1, 4, Reg.t0);
        a.addiu(Reg.v0, 0, 0);
        a.syscall(0);
        final words = a.finish();
        _loadProgram(cpu, vramCode, words);
        _loadProgram(interpreter, vramCode, words);
        cpu.r[Reg.t0] = interpreter.r[Reg.t0] = 0x44600000;
        for (var i = 1; i <= JitCodeMemory.storeExitLimit + 1; i++) {
          cpu.jumpTo(vramCode);
          interpreter.jumpTo(vramCode);
          cpu.r[Reg.t1] = interpreter.r[Reg.t1] = 0x24020000 | i;
          final spent = runCompiled();
          if (i <= JitCodeMemory.storeExitLimit) {
            expect(spent, 0);
            expect(cpu.step(), isTrue);
            expect(interpreter.step(), isTrue);
            expect(runCompiled(), 1);
          } else {
            expect(spent, 2);
          }
          expect(cpu.r[Reg.v0], i);
          expect(cpu.pc, vramCode + 8);
        }
      });

      // Loads [words] into both processors with a distinct vector register
      // file and stale zero-lane flags.
      void load(List<int> words, {void Function(Allegrex)? init}) {
        for (final target in [cpu, interpreter]) {
          _loadProgram(target, _entry, words);
          for (var i = 0; i < target.v.length; i++) {
            target.v[i] = _seed(i);
          }
          target.vfpuZeroLanes = 0xf;
          init?.call(target);
        }
      }

      void stepBoth(int count) {
        for (var i = 0; i < count; i++) {
          expect(cpu.step(), isTrue);
          expect(interpreter.step(), isTrue);
        }
        _expectCpu(cpu, interpreter);
      }

      /// Whether VFPU storage lane [i] still has its initial value.
      bool untouched(int i) => cpu.v[i] == _seed(i);

      group('MTVC', () {
        test('register file indices 0, 32, 64, 96 and 127 compile', () {
          const indices = [0, 32, 64, 96, 127, 5, 77];
          const values = [
            0x3f800000,
            0x80000000,
            0xffffffff,
            0x7fc00000,
            0x7f800001,
            0x00000001,
            0x12345678,
          ];
          const reads = [Reg.a0, Reg.a1, Reg.a2, Reg.a3, Reg.t2, Reg.t3, Reg.t4];
          const reads2 = [Reg.s0, Reg.s1, Reg.s2, Reg.s3, Reg.s4, Reg.s5, Reg.s6];
          final a = Asm(_entry);
          for (var i = 0; i < indices.length; i++) {
            a.li(Reg.t0, values[i]);
            a.word(_mtvc(Reg.t0, indices[i]));
          }
          for (var i = 0; i < indices.length; i++) {
            a.word(_mfvc(reads[i], indices[i]));
            a.word(_mfc2(reads2[i], indices[i]));
          }
          a.label('end');
          a.syscall(0);
          load(a.finish());

          expect(runCompiled(), (a.addr('end') - _entry) ~/ 4);
          expect(cpu.pc, a.addr('end'));
          for (var i = 0; i < indices.length; i++) {
            final lane = PspVfpuExec.operandLanes(indices[i], 1)[0];
            expect(cpu.v[lane], values[i], reason: 'index ${indices[i]}');
            expect(cpu.r[reads[i]] & 0xffffffff, values[i]);
            expect(cpu.r[reads2[i]] & 0xffffffff, values[i]);
          }
          expect(cpu.vfpuZeroLanes, 0);
        });

        test('the zero register writes zero and neighbours stay', () {
          final a = Asm(_entry);
          a.word(_mtvc(Reg.zero, 6));
          a.word(_mtvc(Reg.zero, 127));
          a.word(_mfvc(Reg.a0, 6));
          a.label('end');
          a.syscall(0);
          load(a.finish());
          cpu.r[Reg.a0] = interpreter.r[Reg.a0] = 0x55;

          expect(runCompiled(), 3);
          expect(cpu.v[PspVfpuExec.operandLanes(6, 1)[0]], 0);
          expect(cpu.v[PspVfpuExec.operandLanes(127, 1)[0]], 0);
          expect(cpu.r[Reg.a0], 0);
          final zero = {
            PspVfpuExec.operandLanes(6, 1)[0],
            PspVfpuExec.operandLanes(127, 1)[0],
          };
          for (var i = 0; i < cpu.v.length; i++) {
            if (!zero.contains(i)) expect(untouched(i), isTrue, reason: '$i');
          }
        });

        for (final index in [128, 129, 130, 131]) {
          test('control index $index leaves the block for the interpreter',
              () {
            final a = Asm(_entry);
            a.li(Reg.t0, 0xfedcba98);
            a.label('mtvc');
            a.word(_mtvc(Reg.t0, index));
            a.word(_mfvc(Reg.a0, index));
            a.syscall(0);
            load(a.finish());

            expect(runCompiled(), (a.addr('mtvc') - _entry) ~/ 4);
            expect(cpu.pc, a.addr('mtvc'));
            stepBoth(2);
            switch (index) {
              case 128:
                expect(cpu.vpfxs, 0xfedcba98 & 0xfffff);
              case 129:
                expect(cpu.vpfxt, 0xfedcba98 & 0xfffff);
              case 130:
                expect(cpu.vpfxd, 0xfedcba98 & 0xfff);
              case 131:
                expect(cpu.vcc, 0x98);
            }
          });
        }

        test('pending prefixes are not consumed and reach the exit', () {
          final a = Asm(_entry);
          a.li(Reg.t0, 0x40490fdb);
          a.word(_vpfxs(0x000b1));
          a.word(_vpfxt(0x10039));
          a.word(_vpfxd(0x00305));
          a.word(_mtvc(Reg.t0, 40));
          a.word(_mfvc(Reg.a0, 40));
          a.word(_mfc2(Reg.a1, 40));
          a.label('end');
          a.syscall(0);
          load(a.finish());

          expect(runCompiled(), (a.addr('end') - _entry) ~/ 4);
          expect(cpu.vpfxs, 0x000b1);
          expect(cpu.vpfxt, 0x10039);
          expect(cpu.vpfxd, 0x00305);
          expect(cpu.r[Reg.a0], 0x40490fdb);
          expect(cpu.r[Reg.a1], 0x40490fdb);
        });

        test('a pending prefix is consumed by the next VFPU operation', () {
          final a = Asm(_entry);
          a.li(Reg.t0, 0x3f000000);
          a.word(_vpfxd(0x00200)); // Masks lane 2.
          a.word(_mtvc(Reg.t0, 33));
          a.word(_vzero(4, 0x08));
          a.word(_vzero(4, 0x0c));
          a.label('end');
          a.syscall(0);
          load(a.finish());

          // The masked VZERO falls back; run until the syscall.
          while (cpu.pc != a.addr('end')) {
            runCompiled();
            if (cpu.pc != a.addr('end')) stepBoth(1);
          }
          final lanes2 = PspVfpuExec.operandLanes(0x0c, 4);
          for (final lane in lanes2) {
            expect(cpu.v[lane], 0, reason: 'second VZERO lane $lane');
          }
        });

        test('clears the zero-lane flags', () {
          final a = Asm(_entry);
          a.li(Reg.t0, 7);
          a.word(_mtvc(Reg.t0, 9));
          a.label('end');
          a.syscall(0);
          load(a.finish());
          expect(cpu.vfpuZeroLanes, 0xf);

          runCompiled();
          expect(cpu.vfpuZeroLanes, 0);
          expect(interpreter.vfpuZeroLanes, 0);
        });
      });

      group('VZERO', () {
        for (var n = 1; n <= 4; n++) {
          final operands = n == 1
              ? [0x0e | (3 << 5), 0x14 | (1 << 5), 0x00, 0x7f]
              : [0x06, 0x25, 0x4c, 0x6b, 0x00, 0x20, 0x7c & ~0x40];
          for (final operand in operands) {
            test('width $n operand 0x${operand.toRadixString(16)}', () {
              final a = Asm(_entry);
              a.word(_vzero(n, operand));
              a.label('end');
              a.syscall(0);
              load(a.finish());

              expect(runCompiled(), 1);
              final lanes = PspVfpuExec.operandLanes(operand, n);
              expect(lanes.toSet().length, n);
              for (var i = 0; i < cpu.v.length; i++) {
                expect(cpu.v[i], lanes.contains(i) ? 0 : _seed(i),
                    reason: 'lane $i');
              }
              expect(cpu.vfpuZeroLanes, 0);
            });
          }
        }

        final prefixCases = <String, List<int>>{
          'source swizzle': [_vpfxs(0x1b)],
          'source negate, abs and constants': [_vpfxs(0xf5a1e)],
          'target': [_vpfxt(0x0001b)],
          'destination mask': [_vpfxd(0x00500)],
          'destination mask of every lane': [_vpfxd(0x00f00)],
          'destination saturation': [_vpfxd(0x000d5)],
          'destination mask and saturation': [_vpfxd(0x00a77)],
          'all three': [_vpfxs(0x2d1b), _vpfxt(0x111), _vpfxd(0x00201)],
        };
        for (final entry in prefixCases.entries) {
          for (final n in [1, 2, 3, 4]) {
            test('${entry.key} falls back at width $n', () {
              final a = Asm(_entry);
              for (final w in entry.value) {
                a.word(w);
              }
              a.label('first');
              a.word(_vzero(n, 0x04));
              a.word(_vzero(n, 0x4c)); // Plain: prefixes must be gone.
              a.label('end');
              a.syscall(0);
              load(a.finish());

              expect(runCompiled(), entry.value.length);
              expect(cpu.pc, a.addr('first'));
              stepBoth(1);
              expect(cpu.vpfxs, AllegrexState.pfxDefault);
              expect(cpu.vpfxt, AllegrexState.pfxDefault);
              expect(cpu.vpfxd, AllegrexState.pfxdDefault);
              expect(runCompiled(), 1);
              expect(cpu.pc, a.addr('end'));
              for (final lane in PspVfpuExec.operandLanes(0x4c, n)) {
                expect(cpu.v[lane], 0, reason: 'second VZERO lane $lane');
              }
            });
          }
        }

        test('a taken branch executes VZERO in its delay slot', () {
          final a = Asm(_entry);
          a.addiu(Reg.t0, 0, 1);
          a.addiu(Reg.t1, 0, 1);
          a.branch(0x04, Reg.t0, Reg.t1, 'end');
          a.word(_vzero(4, 0x04));
          a.word(_vzero(4, 0x08)); // Skipped.
          a.label('end');
          a.syscall(0);
          load(a.finish());

          runCompiled();
          expect(cpu.pc, a.addr('end'));
          for (final lane in PspVfpuExec.operandLanes(0x04, 4)) {
            expect(cpu.v[lane], 0);
          }
          for (final lane in PspVfpuExec.operandLanes(0x08, 4)) {
            expect(cpu.v[lane], _seed(lane));
          }
        });

        test('a missed branch executes VZERO in its delay slot', () {
          final a = Asm(_entry);
          a.addiu(Reg.t0, 0, 1);
          a.branch(0x05, Reg.t0, Reg.t0, 'end'); // BNE misses.
          a.word(_vzero(2, 0x04));
          a.word(_vzero(2, 0x08));
          a.label('end');
          a.syscall(0);
          load(a.finish());

          runCompiled();
          expect(cpu.pc, a.addr('end'));
          for (final lane in [
            ...PspVfpuExec.operandLanes(0x04, 2),
            ...PspVfpuExec.operandLanes(0x08, 2)
          ]) {
            expect(cpu.v[lane], 0);
          }
        });

        test('a missed likely branch annuls a VZERO and an MTVC slot', () {
          for (final slot in [_vzero(4, 0x04), _mtvc(Reg.t0, 17)]) {
            final a = Asm(_entry);
            a.addiu(Reg.t0, 0, 1);
            a.branch(0x15, Reg.t0, Reg.t0, 'end'); // BNEL misses.
            a.word(slot);
            a.addiu(Reg.v0, 0, 5); // Runs after the annulled slot.
            a.label('end');
            a.syscall(0);
            load(a.finish());
            cpu.jumpTo(_entry);
            interpreter.jumpTo(_entry);

            runCompiled();
            expect(cpu.pc, a.addr('end'));
            expect(cpu.r[Reg.v0], 5);
            for (var i = 0; i < cpu.v.length; i++) {
              expect(untouched(i), isTrue, reason: 'lane $i');
            }
          }
        });

        test('a taken branch executes MTVC in its delay slot', () {
          final a = Asm(_entry);
          a.addiu(Reg.t0, 0, 1);
          a.branch(0x04, Reg.t0, Reg.t0, 'end');
          a.word(_mtvc(Reg.t0, 3));
          a.word(_mtvc(Reg.t0, 4)); // Skipped.
          a.label('end');
          a.syscall(0);
          load(a.finish());

          runCompiled();
          expect(cpu.v[PspVfpuExec.operandLanes(3, 1)[0]], 1);
          expect(untouched(PspVfpuExec.operandLanes(4, 1)[0]), isTrue);
        });

        test('a pending prefix before a branch reaches the delay slot', () {
          final a = Asm(_entry);
          a.addiu(Reg.t0, 0, 1);
          a.word(_vpfxd(0x00100));
          a.branch(0x04, Reg.t0, Reg.t0, 'end');
          a.word(_vzero(4, 0x04));
          a.label('end');
          a.word(_vzero(4, 0x08));
          a.syscall(0);
          load(a.finish());

          runCompiled();
          while (cpu.pc != a.addr('end') + 4) {
            stepBoth(1);
            runCompiled();
          }
          _expectCpu(cpu, interpreter);
        });

        // A budget that ends the block before a VZERO or an MTVC must not
        // leak their writes, wherever it falls.
        for (var budget = 0; budget <= 9; budget++) {
          test('budget $budget ends the block without leaked writes', () {
            final a = Asm(_entry);
            a.addiu(Reg.t0, 0, 3);
            a.word(_mtvc(Reg.t0, 20));
            a.word(_vzero(4, 0x04));
            a.word(_mtvc(Reg.t0, 21));
            a.word(_vzero(3, 0x09));
            a.word(_mtvc(Reg.t0, 22));
            a.word(_vzero(2, 0x4a));
            a.word(_mtvc(Reg.t0, 23));
            a.word(_vzero(1, 0x6e));
            a.label('end');
            a.syscall(0);
            load(a.finish());

            runCompiled(budget);
            while (cpu.pc != a.addr('end')) {
              stepBoth(1);
              runCompiled();
            }
            _expectCpu(cpu, interpreter);
            for (final lane in PspVfpuExec.operandLanes(0x04, 4)) {
              expect(cpu.v[lane], 0);
            }
          });
        }

        test('a faulting load before VZERO leaves the later writes out', () {
          final a = Asm(_entry);
          a.addiu(Reg.t0, 0, 1);
          a.word(_mtvc(Reg.t0, 20));
          a.word(_vzero(4, 0x04));
          a.label('fault');
          a.lw(Reg.v0, 0, Reg.t0); // Unaligned and unmapped.
          a.word(_vzero(4, 0x08));
          a.word(_mtvc(Reg.t0, 21));
          a.label('end');
          a.syscall(0);
          load(a.finish());

          runCompiled();
          expect(cpu.pc, a.addr('fault'));
          for (final lane in PspVfpuExec.operandLanes(0x08, 4)) {
            expect(cpu.v[lane], _seed(lane));
          }
          expect(untouched(PspVfpuExec.operandLanes(21, 1)[0]), isTrue);
        });
      });
    });
  }

  test('frame execution and interpreter share clocks and checkpoints',
      skip: !JitRuntime.nativeSupported, () {
    final rom = buildProgram(workerDelay: 10000, spinWhileWaiting: true);
    final compiled = Psp(jit: true)..setRom(rom);
    final interpreted = Psp(jit: false)..setRom(rom);
    addTearDown(compiled.dispose);
    addTearDown(interpreted.dispose);

    var stopped = false;
    for (var line = 0; line < 3 * compiled.scanlinesInFrame; line++) {
      final expected = interpreted.exec(false);
      final actual = compiled.exec(false);
      expect(actual.stopped, expected.stopped);
      expect(actual.scanlineRendered, expected.scanlineRendered);
      _expectCpu(compiled.cpu, interpreted.cpu);
      if (actual.stopped) {
        stopped = true;
        break;
      }
      if (line == 2 * compiled.scanlinesInFrame + 30) {
        expect(compiled.jitClocks, greaterThan(0));
        compiled.loadState(interpreted.saveState());
        expect(compiled.jitClocks, 0);
      }
    }
    expect(stopped, isTrue);
    expect(compiled.saveState(), interpreted.saveState());
  });

  test('a hot loop stops at the scanline deadline and supports single stepping',
      skip: !JitRuntime.nativeSupported, () {
    final a = Asm(_entry);
    a.label('loop');
    a.addiu(Reg.v0, Reg.v0, 1);
    a.jTo('loop');
    a.addiu(Reg.v1, Reg.v1, 1);
    final (rom, _) = buildTestElf(code: a.finish());
    final compiled = Psp(jit: true)..setRom(rom);
    final interpreted = Psp(jit: false)..setRom(rom);
    addTearDown(compiled.dispose);
    addTearDown(interpreted.dispose);

    compiled.exec(false);
    interpreted.exec(false);
    expect(compiled.cpuClocks, compiled.clocksInScanline);
    expect(compiled.jitClocks, greaterThan(0));
    _expectCpu(compiled.cpu, interpreted.cpu);
    final jitClocks = compiled.jitClocks;
    compiled.exec(true);
    interpreted.exec(true);
    expect(compiled.jitClocks, jitClocks);
    _expectCpu(compiled.cpu, interpreted.cpu);

    compiled.jitSuspended = true;
    compiled.exec(false);
    interpreted.exec(false);
    expect(compiled.jitClocks, jitClocks);
    _expectCpu(compiled.cpu, interpreted.cpu);
  });
}
