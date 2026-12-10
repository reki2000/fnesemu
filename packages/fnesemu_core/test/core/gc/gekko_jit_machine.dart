import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/cpu/gekko.dart';
import 'package:fnesemu_core/src/core/gc/cpu/mmu.dart';
import 'package:fnesemu_core/src/core/gc/jit/gekko_jit.dart';

/// The address of the test programs, in the cached segment.
const codeBase = 0x80003000;

/// The physical address of the data the programs access.
const dataBase = 0x100000;
const dataSize = 0x10000;

/// A CPU with the BATs of the boot, interpreted or with a recompiler.
class GekkoMachine {
  final GekkoJit? jit;
  final GcBus bus;
  final mmu = GekkoMmu();
  late final Gekko cpu;

  GekkoMachine({this.jit}) : bus = GcBus(ram: jit?.ram) {
    cpu = Gekko(bus, mmu, state: jit?.state);
    jit?.attach(cpu, bus);
    reset();
  }

  /// A CPU with the reference IR executor (native false) or the compiled
  /// backend of the host, or null when the host has none.
  static GekkoMachine? compiled({bool native = true}) {
    final jit = GekkoJit.create(native: native, compileThreshold: 1);
    return jit == null ? null : GekkoMachine(jit: jit);
  }

  void reset() {
    jit?.reset();
    cpu.reset(codeBase);
    final bats = mmu.bats;
    bats[0] = 0x80001fff;
    bats[1] = 0x00000002;
    bats[2] = 0xc0001fff;
    bats[3] = 0x0000002a;
    bats[8] = 0x80001fff;
    bats[9] = 0x00000002;
    bats[10] = 0xc0001fff;
    bats[11] = 0x0000002a;
    cpu.setMsr(0x00003032); // FP, ME, IR, DR, RI
    mmu.update(cpu.msr);
  }

  void put(int ea, List<int> words) {
    for (var i = 0; i < words.length; i++) {
      bus.write32((ea & 0x0fffffff) + i * 4, words[i]);
    }
  }

  /// Runs until the CPU stops at an unimplemented instruction or [clocks]
  /// have passed, with compiled code where the recompiler can run it.
  void run({int clocks = 100000}) {
    final until = cpu.clocks + clocks;
    final jit = this.jit;
    while (cpu.stopReason == null && cpu.clocks < until) {
      if (jit == null || !jit.run(until)) cpu.step();
    }
  }

  /// The registers, the clock and the data as one comparable value.
  List<Object?> snapshot() => [
        cpu.pc,
        cpu.clocks,
        cpu.stopReason,
        for (var i = 0; i < 32; i++) cpu.r[i],
        cpu.cr,
        cpu.xer,
        cpu.lr,
        cpu.ctr,
        Uint32List.fromList(cpu.state.sublist(Gekko.ps0Word, Gekko.stateWords)),
        cpu.fpscr,
        cpu.msr,
        Uint8List.fromList(bus.ram.sublist(dataBase, dataBase + dataSize)),
        Map.of(bus.unmapped),
        cpu.state[Gekko.srr0Word],
        cpu.state[Gekko.srr1Word],
      ];
}

/// The names of the snapshot entries, for messages.
String snapshotField(int i) => switch (i) {
      0 => 'pc',
      1 => 'clocks',
      2 => 'stopReason',
      < 35 => 'r${i - 3}',
      35 => 'cr',
      36 => 'xer',
      37 => 'lr',
      38 => 'ctr',
      39 => 'fprs',
      40 => 'fpscr',
      41 => 'msr',
      42 => 'data',
      43 => 'unmapped',
      44 => 'srr0',
      _ => 'srr1',
    };
