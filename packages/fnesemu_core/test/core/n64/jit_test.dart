import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/n64/bus.dart';
import 'package:fnesemu_core/src/core/n64/cpu.dart';
import 'package:fnesemu_core/src/core/n64/jit/n64_jit.dart';
import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:test/test.dart';

const _pc = 0x80001000;
int _i(int op, int s, int t, int immediate) =>
    op << 26 | s << 21 | t << 16 | (immediate & 0xffff);

final class _Machine {
  final N64Jit? jit;
  late final N64Bus bus = N64Bus(ram: jit?.ram);
  late final Vr4300 cpu =
      Vr4300(bus, registers: jit?.regs, fpu: jit?.fpu, cop0: jit?.cop0);
  _Machine(this.jit) {
    jit?.attach(cpu, bus);
  }
  void load(List<int> code, {int seed = 7}) {
    jit?.reset();
    bus.ram.fillRange(0, 0x6000, 0);
    bus.mi.fillRange(0, bus.mi.length, 0);
    bus.audioCycles = 0;
    cpu.reset(_pc);
    final rnd = Random(seed);
    for (var i = 1; i < 32; i++) {
      cpu.r[i] = rnd.nextInt(0x100000000) << 32 | rnd.nextInt(0x100000000);
    }
    cpu.r[28] = 0x80004000.toSigned(32);
    for (var i = 0; i < code.length; i++) {
      bus.ramWrite(0x1000 + i * 4, code[i], 4);
    }
    bus.ramWrite(0x1000 + code.length * 4, 0x70000000, 4);
  }

  void run(int limit) {
    while (cpu.clocks < limit && cpu.stopReason == null) {
      final before = cpu.clocks;
      var budget = min(limit - before, cpu.clocksUntilCompare);
      if (bus.audioCycles > 0) budget = min(budget, bus.audioCycles);
      if (jit?.run(budget) != true) cpu.step();
      bus.tick(cpu.clocks - before);
    }
  }

  void matches(_Machine other, {String? reason}) {
    expect(cpu.r.toList(), other.cpu.r.toList(), reason: reason);
    expect([
      cpu.pc,
      cpu.nextPc,
      cpu.clocks,
      cpu.hi,
      cpu.lo
    ], [
      other.cpu.pc,
      other.cpu.nextPc,
      other.cpu.clocks,
      other.cpu.hi,
      other.cpu.lo
    ], reason: reason);
    expect(cpu.cop0, other.cpu.cop0, reason: reason);
    expect(cpu.stopReason, other.cpu.stopReason, reason: reason);
    expect(
        cpu.fpu.data.buffer.asUint8List(
            cpu.fpu.data.offsetInBytes, cpu.fpu.data.lengthInBytes),
        other.cpu.fpu.data.buffer.asUint8List(
            other.cpu.fpu.data.offsetInBytes, other.cpu.fpu.data.lengthInBytes),
        reason: reason);
    expect((
      cpu.fpu.control,
      cpu.fpu.wide
    ), (
      other.cpu.fpu.control,
      other.cpu.fpu.wide
    ), reason: reason);
    expect(
        bus.ram.sublist(0x1000, 0x5000), other.bus.ram.sublist(0x1000, 0x5000),
        reason: reason);
    expect(bus.mi, other.bus.mi, reason: reason);
    expect(bus.audioCycles, other.bus.audioCycles, reason: reason);
  }

  void dispose() => jit?.dispose();
}

void main() {
  test('compiled RAM accesses observe deferred RDP writes', () {
    final jit = N64Jit.create(compileThreshold: 1)!;
    final machine = _Machine(jit);
    addTearDown(machine.dispose);
    machine.load([
      _i(0x23, 28, 2, 0),
      _i(0x23, 28, 3, 0x1000),
    ]);
    final bus = machine.bus;
    bus.onRdramWatch = jit.watchRdram;
    bus.onRdramUnwatch = jit.unwatchRdram;
    bus.ramWrite(0x4000, 0x12345678, 4);
    bus.ramWrite(0x5000, 0x11111111, 4);
    machine.run(2); // Install a block with both loads before watching its page.

    var commits = 0;
    machine.cpu.reset(_pc);
    machine.cpu.r[28] = 0x80004000.toSigned(32);
    bus.watchRdram(0x5000, 0x5010, () {
      commits++;
      bus.unwatchRdram();
      bus.ramWrite(0x5000, 0x22334455, 4);
    });
    machine.run(1);
    expect(machine.cpu.r[2], 0x12345678);
    expect(commits, 0);
    machine.run(2);
    expect(machine.cpu.r[3], 0x22334455);
    expect(commits, 1);
  });

  test('CPU profiling preserves faults, registers, memory and clocks', () {
    final expected = _Machine(null);
    final actual =
        _Machine(N64Jit.create(native: false, compileThreshold: 100000)!);
    addTearDown(actual.dispose);
    for (final machine in [expected, actual]) {
      machine.load([
        _i(9, 0, 1, 42),
        _i(0x2b, 28, 1, 0),
        _i(0x23, 28, 2, 0),
        _i(0x23, 28, 3, 1)
      ]);
    }
    final stats = actual.jit!.diagnostics.enableExecutionStats();
    for (var i = 0; i < 4; i++) {
      actual.cpu.step();
      expected.cpu.step();
    }
    actual.matches(expected);
    expect(stats.cpuClocks, actual.cpu.clocks);
    expect(stats.cpuDispatches, 4);
    expect((stats.report()['memory'] as List).map((e) => e['kind']),
        containsAll(['fetch', 'read', 'write']));
    actual.jit!.recordIdle(7);
    expect(stats.idleClocks, 7);
    actual.jit!.diagnostics.disableExecutionStats();
    expect(actual.cpu.executionStats, isNull);
  });

  for (final native in [false, true]) {
    group(native ? 'native' : 'reference IR', () {
      late _Machine reference, actual;
      setUp(() {
        reference = _Machine(null);
        actual = _Machine(N64Jit.create(
            native: native, compileThreshold: 1, inlineJumps: true)!);
      });
      tearDown(() => actual.dispose());


      test('big endian signed and unsigned memory operations agree', () {
        final code = [
          _i(63, 28, 1, 0),
          _i(55, 28, 2, 0),
          _i(43, 28, 3, 8),
          _i(35, 28, 4, 8),
          _i(39, 28, 5, 8),
          _i(41, 28, 6, 12),
          _i(33, 28, 7, 12),
          _i(37, 28, 8, 12),
          _i(40, 28, 9, 14),
          _i(32, 28, 10, 14),
          _i(36, 28, 11, 14),
        ];
        for (final m in [reference, actual]) m.load(code);
        actual.run(code.length);
        reference.run(max(code.length, actual.cpu.clocks));
        actual.matches(reference);
        expect(actual.jit!.compiledClocks, native ? code.length : 0);
      });












      test('native FP compares match the CPU for zeros, signs and widths', () {
        actual.dispose();
        actual = _Machine(N64Jit.create(
            native: native,
            compileThreshold: 1,
            nativeFpu: true,
            fpuHelpers: false)!);
        const values = [
          0.0,
          -0.0,
          1e-40,
          -1e-40,
          1.25,
          -1.25,
          2.5,
          -2.5,
          double.infinity,
          double.nan
        ];
        for (final wide in [false, true]) {
          for (final fmt in [16, 17]) {
            for (final fn in [0x32, 0x3c, 0x3e]) {
              for (final control in [0x1, 0x800001]) {
                for (final x in values) {
                  for (final y in values) {
                    final compare =
                        17 << 26 | fmt << 21 | 4 << 16 | 2 << 11 | fn;
                    final code = [compare, 0x4445f800];
                    for (final m in [reference, actual]) {
                      m.load(code);
                      m.cpu.fpu.wide = wide;
                      m.cpu.fpu.control = control;
                      m.cpu.fpu.setValue(2, fmt, x);
                      m.cpu.fpu.setValue(4, fmt, y);
                    }
                    actual.run(code.length);
                    reference.run(max(code.length, actual.cpu.clocks));
                    actual.matches(reference,
                        reason: 'FR=$wide fmt=$fmt fn=$fn $x $y');
                    if (native && x.isFinite && y.isFinite) {
                      expect(actual.jit!.compiledClocks, code.length);
                    }
                  }
                }
              }
            }
          }
        }
      });

      test('Status moves match the CPU or leave for it', () {
        // MFC0 r1, Status; MTC0 r2, Status; MFC0 r3, Status; MFC0 r4, EPC
        const code = [0x40016000, 0x40826000, 0x40036000, 0x40047000];
        for (final (old, value, cause, compiles) in [
          (0x20000000, 0x20000001, 0x0000, true), // enable, none pending
          (0x20000101, 0x20000100, 0x0000, true), // disable
          (0x20000100, 0x20000101, 0x0100, false), // lets IP0 in
          (0x20000000, 0x24000000, 0x0000, false), // FR
          (0x20000000, 0x00000000, 0x0000, false), // CU1
          (0x20000000, 0x20000002, 0x0000, false), // EXL
          (0x2000ff00, 0x2000ff00, 0x0000, true),
        ]) {
          for (final m in [reference, actual]) {
            m.load(code);
            m.cpu.cop0[12] = old;
            m.cpu.cop0[13] = cause;
            m.cpu.cop0[14] = 0x80001234;
            m.cpu.fpu.wide = (old & 0x04000000) != 0;
            m.cpu.r[2] = value.toSigned(32) ^ 0x123400000000;
          }
          final before = actual.jit!.compiledClocks;
          actual.run(code.length);
          reference.run(max(code.length, actual.cpu.clocks));
          actual.matches(reference,
              reason: '${old.toRadixString(16)} ${value.toRadixString(16)}');
          final compiled = actual.jit!.compiledClocks - before;
          if (native && compiles) expect(compiled, code.length);
        }
      });

      test('native FP arithmetic and word conversions match the CPU', () {
        actual.dispose();
        actual = _Machine(N64Jit.create(
            native: native,
            compileThreshold: 1,
            nativeFpu: true,
            fpuHelpers: false)!);
        const values = [
          0.0,
          -0.0,
          1e-40,
          -1e-310,
          1.25,
          -1.25,
          3.0,
          -7.5,
          1e38,
          1.0000001,
          double.infinity,
          double.nan
        ];
        void check(int op, void Function(_Machine m) setUp, String reason,
            bool compiles) {
          final code = [op, 0x4445f800];
          for (final m in [reference, actual]) {
            m.load(code);
            setUp(m);
          }
          actual.run(code.length);
          reference.run(max(code.length, actual.cpu.clocks));
          actual.matches(reference, reason: reason);
          if (native && compiles) {
            expect(actual.jit!.compiledClocks, code.length, reason: reason);
          }
        }

        for (final wide in [false, true]) {
          for (final fmt in [16, 17]) {
            for (var fn = 0; fn <= 7; fn++) {
              for (final x in values) {
                for (final y in values) {
                  final op = 17 << 26 | fmt << 21 | 4 << 16 | 2 << 11 | 6 << 6 | fn;
                  check(op, (m) {
                    m.cpu.fpu.wide = wide;
                    m.cpu.fpu.control = 1;
                    m.cpu.fpu.setValue(2, fmt, x);
                    m.cpu.fpu.setValue(4, fmt, y);
                  }, 'FR=$wide fmt=$fmt fn=$fn $x $y', () {
                    // the operands as stored in the format
                    double stored(double v) =>
                        fmt == 16 ? (Float32List(1)..[0] = v)[0] : v;
                    final a = stored(x), c = stored(y);
                    return fn == 6 ||
                        a.isFinite &&
                            (fn != 4 || a > 0) &&
                            (fn > 3 || c.isFinite && (fn != 3 || c != 0));
                  }());
                }
              }
            }
          }
          for (final fn in [32, 33]) {
            for (final w in [
              0,
              1,
              -1,
              16777217,
              -16777219,
              0x7fffffff,
              -0x80000000,
              123456789
            ]) {
              check(17 << 26 | 20 << 21 | 2 << 11 | 6 << 6 | fn, (m) {
                m.cpu.fpu.wide = wide;
                m.cpu.fpu.setWord(2, w);
              }, 'FR=$wide CVT fn=$fn $w', true);
            }
          }
        }
      });











    },
        skip: native && !JitRuntime.nativeSupported
            ? 'No compiled backend'
            : false);
  }
}
