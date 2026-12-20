import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../../util/int.dart';
import '../../../util/jit_adapter.dart';
import '../bus.dart';
import '../cpu/gekko.dart';
import 'gekko_idle.dart';
import 'gekko_translator.dart';

/// Runs Gekko blocks on the registers ([state]) and the main memory
/// ([ram]) that the interpreter and the bus use.
///
/// Compiled code runs only while the BATs keep the standard mapping of the
/// boot ([GekkoMmu.standard]), so the mapping is not part of the block tag:
/// an instruction that can change it (mtspr of a BAT, rfi) is never
/// compiled and ends its block, mtmsr leaves before it unless it changes
/// MSR[EE] alone, and every run checks the mapping first.
/// The tag holds MSR[FP] ([GekkoTranslator.tagFp]). Main memory is mapped at physical 0 with the address mask
/// 0x0fffffff, which keeps the low 28 bits of the effective addresses of
/// the segments 0x8 and 0xc.
///
/// Code pages are write protected for compiled stores, and every block
/// guards its code words at its entry, which catches the writes of the
/// interpreter and of the device DMA into main memory.
///
/// A block that checks the type of a GQR is translated again when the
/// type has changed. An idle loop ([GekkoIdle]) is checked by
/// interpreting one iteration from its head: when the iteration comes
/// back to the head with the registers it started with, nothing that the
/// CPU can see changes before the target clock or the decrementer, which
/// the run skips to. The skipped clocks are not compiled clocks.
final class GekkoJit extends JitAdapter {
  static const _addrMask = 0x0fffffff;

  late final diagnostics =
      JitDiagnostics(rt, instructionBytes: 4, byteOrder: Endian.big);

  /// Main memory, which [GcBus] uses as its own.
  final Uint8List ram;

  /// The register view that [Gekko] uses as its own.
  final Uint32List state;

  late final Gekko cpu;
  late final GcBus bus;
  late final _code = JitCodeMemory(rt);
  late final _translator = GekkoTranslator(
      _fetch, _code.isReleased, rt.pageBytes,
      gqr: (i) => state[Gekko.gqrWord + i],
      onIdleLoop: _noteIdleLoop,
      pipeHelper: rt.addHelper(_pipeWrite),
      deviceReadHelper: rt.addHelper(_deviceRead));

  /// The stores that wrote to the write-gather pipe, which blocks
  /// translate into calls of the bus ([GekkoTranslator.pipeSites]).
  Set<int> get pipeSites => _translator.pipeSites;

  /// The loads of device registers, with their pages
  /// ([GekkoTranslator.deviceLoadSites]).
  Map<int, int> get deviceLoadSites => _translator.deviceLoadSites;

  /// A store of a pipe site: writes [value] of [size] bytes at the
  /// physical address [pa] through the bus, as the interpreter does, and
  /// returns 1 when the write raised the external interrupt. The clock of
  /// the CPU is that of the start of the run.
  int _pipeWrite(int pa, int value, int size) {
    final cpu = this.cpu;
    final before = cpu.externalInterrupt;
    switch (size) {
      case 1:
        bus.write8(pa, value.mask8);
      case 2:
        bus.write16(pa, value.mask16);
      default:
        bus.write32(pa, value.mask32);
    }
    return !before && cpu.externalInterrupt ? 1 : 0;
  }

  /// A load of a device load site: reads [size] bytes at the physical
  /// address [pa] through the bus, as the interpreter does. The devices
  /// change only between runs (they tick after the CPU), except the AI,
  /// whose counter follows the clock of the CPU and has no load sites.
  int _deviceRead(int pa, int size, int _) => switch (size) {
        1 => bus.read8(pa),
        2 => bus.read16(pa),
        _ => bus.read32(pa),
      };

  /// The page of the AI registers, whose loads stay with the interpreter.
  static const _aiPage = 0x0c006000;

  /// Makes the load at [pc] of the device register at [fault] a device
  /// load site, as [_notePipeSite] does for the stores.
  void _noteLoadSite(int pc, int fault) {
    final page = fault & 0x0ffff000;
    if (page >> 16 != 0x0c00 || page == _aiPage) return;
    if (_translator.deviceLoadSites.containsKey(pc)) return;
    _translator.deviceLoadSites[pc] = 0x80000000 | page;
    _dropBlocksWith(pc);
  }

  /// Makes the store at [pc] a pipe site and drops the blocks that hold
  /// it, so that they are translated again with the direct write.
  void _notePipeSite(int pc) {
    if (!_translator.pipeSites.add(pc)) return;
    _dropBlocksWith(pc);
  }

  /// Drops the blocks that may hold the instruction at [pc].
  void _dropBlocksWith(int pc) {
    for (var start = pc - (GekkoTranslator.maxInstructions - 1) * 4;
        start <= pc;
        start += 4) {
      for (var tag = 0; tag <= GekkoTranslator.tagFp; tag++) {
        if (rt.contains(start, tag)) _driver.invalidate(start, tag);
      }
    }
  }

  /// The head of the idle loop of each address of its body.
  final _idleHeads = <int, int>{};

  /// The registers at the head of an idle loop, before an iteration.
  final _idleRegisters = Uint32List(Gekko.fpscrWord);

  /// The clocks skipped in idle loops.
  int idleClocks = 0;
  late final _driver = JitDriver(rt,
      translate: _translate,
      codeWord: _fetch,
      codeMemory: _code,
      threshold: compileThreshold);

  GekkoJit._(super.rt, super.native, this.ram, int? threshold)
      : state = Uint32List.sublistView(
            rt.ctx, GekkoTranslator.ctxState, GekkoTranslator.ctxPending),
        super(compileThreshold: threshold);

  @override
  JitDriver get driver => _driver;

  /// A native runtime of this host, or with [native] false the reference
  /// IR executor; null when the host has no compiled backend.
  static GekkoJit? create({bool native = true, int? compileThreshold}) {
    if (Endian.host != Endian.little) return null;
    if (native) JitRuntime.resetPool();
    int read(int a, int s) => throw StateError('Unmapped compiled read');
    void write(int a, int s, int v) =>
        throw StateError('Unmapped compiled write');
    const words = GekkoTranslator.ctxWords;
    final rt = native
        ? JitRuntime.native(
            ctxWords: words, addrMask: _addrMask, read: read, write: write)
        : JitRuntime.interpreter(
            ctxWords: words, addrMask: _addrMask, read: read, write: write);
    if (rt == null) return null;
    // The doubles of the state need an 8-byte aligned context.
    if ((rt.ctx.offsetInBytes + GekkoTranslator.ctxState * 4) & 7 != 0) {
      rt.dispose();
      return null;
    }
    try {
      return GekkoJit._(rt, native, rt.alloc(GcBus.ramSize), compileThreshold);
    } on StateError {
      rt.dispose();
      return null;
    }
  }

  /// Connects the CPU and the bus built on [state] and [ram].
  void attach(Gekko cpu, GcBus bus) {
    if (!identical(cpu.state, state) || !identical(bus.ram, ram)) {
      throw ArgumentError('the CPU and the bus must use the JIT storage');
    }
    this.cpu = cpu;
    this.bus = bus;
    _code.map(0, GcBus.ramSize, ram);
    cpu.onInstructionInvalidate = _invalidateLine;
  }

  static bool _canFetch(int pc) =>
      pc & 0xb0000003 == 0x80000000 && (pc & _addrMask) < GcBus.ramSize;

  int? _fetch(int pc) => _canFetch(pc) ? bus.read32(pc & _addrMask) : null;

  void _noteIdleLoop(int head, int length) {
    for (var i = 0; i < length; i++) {
      _idleHeads[head + i * 4] = head;
    }
  }

  @override
  void reset() {
    super.reset();
    _idleHeads.clear();
    _translator.gqrChecks.clear();
    _translator.pipeSites.clear();
    _translator.deviceLoadSites.clear();
  }

  IrBlock? _translate(int pc, int tag) {
    final block = _translator.translate(pc, tag);
    if (block != null) _code.protect(pc, block: (pc, tag));
    return block;
  }

  /// icbi: drops the blocks that start in the 32-byte block at [ea]. The
  /// code guards catch a changed word in any block anyway.
  void _invalidateLine(int ea) {
    for (var pc = ea; pc < ea + 32; pc += 4) {
      for (var tag = 0; tag <= GekkoTranslator.tagFp; tag++) {
        if (rt.contains(pc, tag)) _driver.invalidate(pc, tag);
      }
    }
  }

  /// Runs compiled code up to [until] in CPU clocks, or up to the
  /// decrementer exception when it is enabled. The last block may run
  /// past the deadline. A block that leaves before an instruction it does
  /// not compile, or before an access it does not make, has the
  /// interpreter execute that instruction next.
  ///
  /// Returns false, having done nothing, when the CPU must take an
  /// interrupt or execute the next instruction itself.
  bool run(int until) {
    final cpu = this.cpu;
    if (suspended || cpu.stopReason != null || !cpu.mmu.standard) {
      return false;
    }
    var budget = until - cpu.clocks;
    // The run ends at the decrementer exception also with MSR[EE] clear,
    // so that an mtmsr that sets EE in it finds no exception due unless
    // the context says one is pending.
    final decrementer = cpu.clocksUntilDecrementer;
    if (cpu.msr.bit15) {
      if (cpu.externalInterrupt) return false;
      if (decrementer < budget) budget = decrementer;
    } else if (decrementer > 0 && decrementer < budget) {
      budget = decrementer;
    }
    if (budget <= 0) return false;
    rt.ctx[GekkoTranslator.ctxPending] =
        cpu.externalInterrupt || decrementer <= 0 ? 1 : 0;
    final pc = cpu.pc;
    if (_idleHeads.isNotEmpty) {
      final head = _idleHeads[pc];
      if (head != null) return _idle(head, until);
    }
    final tag = cpu.msr >> 13 & GekkoTranslator.tagFp;
    if (!_canFetch(pc) || _driver.isFallback(pc, tag)) return false;
    final reason = _driver.runBudgeted(pc, tag, budget);
    final spent = _driver.lastClocks;
    final interpret = reason >= GekkoTranslator.reasonInterpret;
    if (spent == 0 && !interpret) return false;
    cpu.pc = rt.exitPc;
    // a block costs one clock per instruction (Gekko.clocksPerInstruction)
    cpu.clocks += spent;
    switch (reason) {
      case GekkoTranslator.reasonIdle:
        _idle(cpu.pc, until);
      case GekkoTranslator.reasonInterrupts:
        break;
      case GekkoTranslator.reasonLoad:
        _noteLoadSite(cpu.pc, rt.ctx[JitCtx.faultAddr]);
        cpu.step();
      case GekkoTranslator.reasonStore:
        final fault = rt.ctx[JitCtx.faultAddr];
        if (fault & GekkoTranslator.pipePageMask & _addrMask ==
            GekkoTranslator.pipePage & _addrMask) {
          _notePipeSite(cpu.pc);
        } else {
          _code.noteStoreExit(fault);
        }
        cpu.step();
      case GekkoTranslator.reasonGqr:
        final blocks = _translator.gqrChecks.remove(cpu.pc);
        if (blocks != null) {
          for (final start in blocks) {
            if (rt.contains(start, tag)) _driver.invalidate(start, tag);
          }
        }
        cpu.step();
      case >= GekkoTranslator.reasonInterpret:
        cpu.step();
    }
    return true;
  }

  /// Runs the idle loop at [head] from the CPU's address in its body:
  /// the interpreter completes the iteration and runs one more, and when
  /// that one comes back to the head with the same registers, the clock
  /// moves to [until] or to the decrementer exception. Returns false when
  /// the loop is no longer there.
  bool _idle(int head, int until) {
    final cpu = this.cpu;
    final loop = GekkoIdle.loop(head, _fetch);
    if (loop == null || _idleHeads[cpu.pc] != head) {
      _idleHeads.removeWhere((_, h) => h == head);
      return false;
    }
    final end = head + loop.length * 4;
    final callee = loop.callee, calleeEnd = callee + loop.calleeLength * 4;
    // the instructions of an iteration, with those of the callee
    final length = loop.length + loop.calleeLength;
    bool inLoop() =>
        (cpu.pc >= head && cpu.pc < end ||
            cpu.pc >= callee && cpu.pc < calleeEnd) &&
        cpu.stopReason == null;
    if (!inLoop()) return false;
    var steps = 0;
    while (cpu.pc != head) {
      if (steps++ == length || !inLoop()) return true;
      cpu.step();
    }
    final registers = _idleRegisters;
    final state = this.state;
    for (var i = 0; i < registers.length; i++) {
      registers[i] = state[i];
    }
    for (var i = 0; i < length; i++) {
      if (!inLoop()) return true;
      cpu.step();
    }
    if (cpu.pc != head || cpu.stopReason != null) return true;
    for (var i = 0; i < registers.length; i++) {
      if (registers[i] != state[i]) return true;
    }
    var skip = until - cpu.clocks;
    if (cpu.msr.bit15) {
      if (cpu.externalInterrupt) return true;
      final decrementer = cpu.clocksUntilDecrementer;
      if (decrementer < skip) skip = decrementer;
    }
    if (skip > 0) {
      cpu.clocks += skip;
      idleClocks += skip;
      diagnostics.executionStats?.recordIdle(skip);
    }
    return true;
  }
}
