import 'dart:math';

import 'package:fnesemu_core/src/core/ps/bus.dart';
import 'package:fnesemu_core/src/core/ps/jit/ps_jit.dart';
import 'package:fnesemu_core/src/core/ps/r3000/r3000.dart';
import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:test/test.dart';

import '../../support/rounds.dart';

/// a random register value of mixed magnitudes, to reach the saturations
int _value(Random rnd) => switch (rnd.nextInt(4)) {
      0 => rnd.nextInt(0x100) - 0x80,
      1 => rnd.nextInt(0x10000),
      2 => rnd.nextInt(0x1000) | rnd.nextInt(0x1000) << 16,
      _ => rnd.nextInt(1 << 32),
    };

void main() {
  // The IR interpreter runs the functions, and the native and Wasm runtimes
  // compile them.
  for (final native in [false, true]) {
    test('the GTE functions compute as the GTE (native: $native)', () {
      final jit = PsJit.create(native: native);
      if (jit == null) {
        markTestSkipped('no native runtime on this host');
        return;
      }
      _compare(jit);
      jit.dispose();
    });
  }
}

void _compare(PsJit jit) {
  final rnd = Random(7);
  final reference = R3000(Bus());
  final bus = Bus(mem: jit.ram, rom: jit.rom, scratchPad: jit.scratchPad);
  final cpu = R3000(bus, regs: jit.regs);
  jit.attach(cpu, bus);
  final rt = jit.rt;
  var pc = 0x80010000;
  for (var n = 0; n < rounds(40000); n++) {
    final values = [for (var i = 0; i < 64; i++) _value(rnd)];
    for (final c in [reference.cop2, cpu.cop2]) {
      for (var i = 0; i < 32; i++) {
        c.writeCtrl(i, values[32 + i]);
      }
      for (var i = 0; i < 31; i++) {
        if (i == 15 || i == 28 || i == 29) continue;
        c.writeReg(i, values[i]);
      }
    }
    // every command, with the fields of MVMVA, sf and lm
    final inst = 0x4a000000 | rnd.nextInt(0x80000) << 6 | rnd.nextInt(64);
    reference.cop2.execCmd(inst);
    final b = IrBuilder(pc);
    b.call(jit.gteCommand(inst));
    rt.install(b.finish(IrExitTerm(IrExit(JitReason.user, pc + 4)), cost: 1));
    rt.ctx[JitCtx.budget] = 100;
    rt.ctx[JitCtx.stop] = 0;
    expect(rt.run(pc, 0), JitReason.user);
    pc += 8;
    for (var i = 0; i < 32; i++) {
      expect(cpu.cop2.readReg(i), reference.cop2.readReg(i),
          reason: 'data $i of ${inst.toRadixString(16)}');
      expect(cpu.cop2.readCtrl(i), reference.cop2.readCtrl(i),
          reason: 'control $i of ${inst.toRadixString(16)}');
    }
  }
}
