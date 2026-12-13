part of 'sh4.dart';

/// Compiled SH-4 execution sharing registers and main RAM with [Sh4].
/// Main RAM is mapped at each physical mirror; any other access, and every
/// instruction the translator rejects, returns to the interpreter. The bus
/// cache must stay coherent so that RAM always holds current data.
/// The MMU observers keep the runtime's translation tables in step with the
/// TLB, and retire P0 blocks whose page comes to translate elsewhere.
final class Sh4Jit extends JitAdapter {
  // Only a native runtime is created, so the adapter is always native.
  Sh4Jit._(JitRuntime rt, int compileThreshold)
      : super(rt, true, compileThreshold: compileThreshold);

  @override
  JitDriver get driver => _driver;
  late final Uint8List ram = rt.alloc(DcBus.ramSize);
  late final _queuePage = rt.alloc(rt.pageBytes);
  late final storeQueues = Uint8List.sublistView(_queuePage, 0, 64);
  late final int _reads = rt.addTranslationTable(
      write: false,
      directStart: Sh4Translator.directStart,
      directEnd: Sh4Translator.directEnd,
      keyed: true);
  late final int _writes = rt.addTranslationTable(
      write: true,
      directStart: Sh4Translator.directStart,
      directEnd: Sh4Translator.directEnd,
      keyed: true);

  /// The physical page and the blocks of each P0 page under a key, by
  /// `page | key`.
  final _blockPages = <int, (int, List<(int, int)>)>{};
  final _blockPageBits = Uint32List(128);
  late final Sh4 _cpu;
  late final _code = JitCodeMemory(rt);
  late final _translator = Sh4Translator(
      fetch: _fetch,
      protect: _code.protect,
      codePage: _codePage,
      readTable: _reads,
      writeTable: _writes,
      fpuHelper: rt.addHelper(_floatingPoint),
      prefetchHelper: rt.addHelper(_prefetch),
      registerReadHelper: rt.addHelper(_readRegister),
      registerWriteHelper: rt.addHelper(_writeRegister),
      loadTlbHelper: rt.addHelper(_loadTlb),
      // The driver translates the block about to run, so the context holds
      // its entry state.
      entryValue: (word) => rt.ctx[word]);
  late final _driver = JitDriver(rt,
      translate: _translate,
      codeWord: _codeWord,
      codeMemory: _code,
      threshold: compileThreshold,
      prepareFirst: true,
      maxDispatches: 64,
      continueAfterExit: (reason) =>
          reason == JitReason.invalid ||
          reason == JitReason.miss &&
              rt.ctx[JitCtx.stop] == 0 &&
              rt.ctx[JitCtx.budget].toSigned(32) > 0);
  // Blocks never change the mode, the MMU or the address space, so the
  // tag found at entry holds for every block of a run.
  late final diagnostics = JitDiagnostics(rt,
      instructionBytes: 2, byteOrder: Endian.little, guestExit: (pc, reason) {
    if (reason != Sh4Translator.interpret) return null;
    final opcode = _codeWord(pc);
    return opcode != null && !Sh4Translator.supported(opcode, _tag)
        ? 'unsupportedInstruction'
        : null;
  });

  static Sh4Jit? create({int compileThreshold = 4}) {
    // Dc creates its SH-4 runtime first when it initializes, so claiming
    // the shared pool here covers the ARM runtime it creates next.
    JitRuntime.resetPool();
    final rt = JitRuntime.native(
        ctxWords: Sh4Translator.ctxWords,
        addrMask: 0x1fffffff,
        read: (_, __) => throw StateError('Unmapped SH-4 read'),
        write: (_, __, ___) => throw StateError('Unmapped SH-4 write'));
    if (rt == null) return null;
    final jit = Sh4Jit._(rt, compileThreshold);
    for (var mirror = 0; mirror < 4; mirror++) {
      jit._code
          .map(0x0c000000 + mirror * DcBus.ramSize, DcBus.ramSize, jit.ram);
    }
    rt.mapPages(Sh4Translator.queueAlias, rt.pageBytes, jit._queuePage);
    return jit;
  }

  void _attach(Sh4 cpu) {
    _cpu = cpu;
    cpu.bus.mmu
      ..onTranslate = _record
      ..onEntryChange = _forget
      ..onFlush = _flush;
  }

  /// Records a translation of a 4 KiB or larger page to main RAM.
  void _record(
      int address, int physical, int offsetMask, bool write, bool privileged) {
    if (offsetMask < 0xfff || address >= 0x80000000) return;
    physical &= 0x1fffffff;
    if (physical < 0x0c000000 || physical >= 0x10000000) return;
    final mmu = _cpu.bus.mmu;
    final key = Sh4Translator.keyBits(Sh4Translator.mmuTag(0, 0,
        user: !privileged, space: _space(mmu.control, mmu.pteh, privileged)));
    if (!write) {
      final pageIdx = (address >>> 12) & 4095;
      if (_blockPageBits[pageIdx >> 5] & (1 << (pageIdx & 31)) != 0) {
        final blocks = _blockPages[(address & 0xfffff000) | key];
        if (blocks != null && blocks.$1 != physical & 0x1ffff000) {
          _blockPages.remove((address & 0xfffff000) | key);
          for (final (pc, tag) in blocks.$2) {
            _driver.invalidate(pc, tag);
          }
        }
      }
    }
    rt.mapTranslation(write ? _writes : _reads, address, key, physical);
  }

  /// Drops the slots of an entry's old range.
  void _forget(int high, int offsetMask) {
    if (offsetMask < 0xfff) return;
    final base = high & ~offsetMask & 0xfffff000;
    final pages = (offsetMask + 1) >>> 12;
    for (var i = 0; i < pages && i < 1 << 20; i++) {
      final page = (base + (i << 12)) & 0xffffffff;
      rt.unmapTranslation(_reads, page);
      rt.unmapTranslation(_writes, page);
    }
  }

  void _flush() {
    rt.clearTranslations(_reads);
    rt.clearTranslations(_writes);
  }

  IrBlock? _translate(int pc, int tag) {
    final block = _translator.translate(pc, tag: tag);
    if (block != null && tag & Sh4Translator.tagMmu != 0 && pc < 0x80000000) {
      final page = _codePage(pc, tag)!;
      final key = (pc & 0xfffff000) | Sh4Translator.keyBits(tag);
      final pageIdx = (pc >>> 12) & 4095;
      _blockPageBits[pageIdx >> 5] |= 1 << (pageIdx & 31);
      final known = _blockPages[key];
      if (known == null || known.$1 != page) {
        _blockPages[key] = (page, [(pc, tag)]);
      } else {
        known.$2.add((pc, tag));
      }
    }
    return block;
  }

  static int _space(int control, int pteh, bool privileged) =>
      privileged && control & 0x100 != 0 ? 256 : pteh & 255;

  int? _codePage(int address, int tag) =>
      rt.translate(_reads, Sh4Translator.keyBits(tag), address & 0xfffff000);

  /// The instruction word at a virtual [pc] under the current mode.
  int? _codeWord(int pc) {
    pc &= 0xffffffff;
    final mmu = _cpu.bus.mmu;
    if (!mmu.enabled) return _fetch(pc);
    if (pc >= 0x80000000) {
      return _cpu.privileged && Sh4Translator.untranslated(pc)
          ? _fetch(pc)
          : null;
    }
    final page = _codePage(pc, _tag);
    return page == null ? null : _fetch(page | (pc & 0xfff));
  }

  Uint32List _view(int word) =>
      Uint32List.view(rt.ctx.buffer, rt.ctx.offsetInBytes + word * 4, 16);

  int get _tag {
    final cpu = _cpu, mmu = cpu.bus.mmu;
    if (!mmu.enabled) return Sh4Translator.tagOf(cpu._sr, cpu._fpscr);
    final privileged = cpu.privileged;
    return Sh4Translator.mmuTag(cpu._sr, cpu._fpscr,
        user: !privileged,
        space: _space(mmu.control, mmu.pteh, privileged),
        queue: mmu.control & 0x200 == 0);
  }

  int? _fetch(int pc) {
    if (pc & 1 != 0 || pc.mask32 >= 0xc0000000) return null;
    final page = rt.readPages[(pc & rt.addrMask) >>> rt.pageShift];
    if (page == null) return null;
    final offset = page.$2 + (pc & (rt.pageBytes - 1));
    return page.$1[offset] | (page.$1[offset + 1] << 8);
  }

  int _run(int budget) {
    final cpu = _cpu, ctx = rt.ctx;
    final tag = _tag;
    if (_driver.isFallback(cpu.pc, tag)) return 0;
    ctx[Sh4Translator.sr] = cpu._sr;
    ctx[Sh4Translator.gbr] = cpu.gbr;
    ctx[Sh4Translator.pr] = cpu.pr;
    ctx[Sh4Translator.mach] = cpu.mach;
    ctx[Sh4Translator.macl] = cpu.macl;
    ctx[Sh4Translator.fpul] = cpu.fpul;
    ctx[Sh4Translator.fpscr] = cpu._fpscr;
    // [Sh4.runCompiled] has just evaluated the pending interrupts.
    ctx[Sh4Translator.pendingLevel] = cpu._pendingPriority;
    ctx[JitCtx.faultAddr] = 0;
    if (_idleSkips > 0 && _idle(cpu.pc, tag)) {
      _idleSkips--;
      return budget;
    }
    final reason = _driver.runBudgeted(cpu.pc, tag, budget);
    // Blocks never change the register bank or FPU mode bits.
    cpu._sr = ctx[Sh4Translator.sr];
    cpu.gbr = ctx[Sh4Translator.gbr];
    cpu.pr = ctx[Sh4Translator.pr];
    cpu.mach = ctx[Sh4Translator.mach];
    cpu.macl = ctx[Sh4Translator.macl];
    cpu.fpul = ctx[Sh4Translator.fpul];
    cpu._fpscr = ctx[Sh4Translator.fpscr];
    final steps = _driver.lastClocks;
    if (steps > 0) cpu.pc = rt.exitPc;
    if (reason == Sh4Translator.exceptionReturn) {
      cpu.sr = cpu.ssr;
      cpu.pc = cpu.spc;
    }
    if (reason == Sh4Translator.readFault ||
        reason == Sh4Translator.writeFault) {
      // A TLB miss enters its handler here; interpreting the access would
      // raise it through a costly Dart exception.
      cpu._raiseDataMiss(ctx[JitCtx.faultAddr],
          write: reason == Sh4Translator.writeFault);
    }
    if (reason == Sh4Translator.interpret ||
        reason == Sh4Translator.writeFault) {
      // A store into a code page: leave later stores to the entry guards.
      var fault = ctx[JitCtx.faultAddr];
      if (fault != 0 && fault < 0x80000000 && tag & Sh4Translator.tagMmu != 0) {
        fault = rt.translate(_reads, Sh4Translator.keyBits(tag), fault) ?? 0;
      }
      if (fault != 0 && _code.isProtected(fault)) _code.release(fault);
    }
    if (reason != JitReason.budget) {
      _forgetIdle();
    } else if (_idle(cpu.pc, tag)) {
      _idleSkips = idleSkips;
    } else {
      // The runs of a loop may end alternately at a few of its blocks.
      final slot = _idleNext;
      _idleNext = (slot + 1) % _idlePcs.length;
      _idlePcs[slot] = cpu.pc;
      _idleTags[slot] = tag;
      _idleStates.setRange(
          slot * _stateWords, (slot + 1) * _stateWords, ctx, Sh4Translator.regs);
      _idleSkips = 0;
    }
    return steps;
  }

  /// A run that spends its whole budget and ends at the PC, the tag and
  /// the registers of one of the last such runs waits in a loop for a
  /// change from outside: an interrupt, which changes the registers, or a
  /// device or a DMA writing memory. The next [idleSkips] runs in that
  /// state consume their budget without executing it; then one run
  /// executes and reads memory again.
  static const idleSkips = 15;
  static const _stateWords = Sh4Translator.pendingLevel - Sh4Translator.regs;
  final _idlePcs = Int64List(4)..fillRange(0, 4, -1), _idleTags = Int64List(4);
  final _idleStates = Uint32List(4 * _stateWords);
  int _idleNext = 0, _idleSkips = 0;

  void _forgetIdle() {
    _idlePcs.fillRange(0, _idlePcs.length, -1);
    _idleSkips = 0;
  }

  @override
  void reset() {
    super.reset();
    _forgetIdle();
  }

  bool _idle(int pc, int tag) {
    final ctx = rt.ctx, states = _idleStates;
    for (var slot = 0; slot < _idlePcs.length; slot++) {
      if (pc != _idlePcs[slot] || tag != _idleTags[slot]) continue;
      final base = slot * _stateWords;
      var same = true;
      for (var i = 0; i < _stateWords && same; i++) {
        same = ctx[Sh4Translator.regs + i] == states[base + i];
      }
      if (same) return true;
    }
    return false;
  }

  int _prefetch(int address, int _, int __) {
    if (!DcBus.isStoreQueue(address)) return 0;
    try {
      // A translation fault leaves before any side effect of the transfer,
      // and the interpreter raises it when it runs the instruction again.
      if (_cpu.bus
              .tryTransferStoreQueue(address, privileged: _cpu.privileged) !=
          null) {
        return 1;
      }
      // The transfer may raise an interrupt, so a later LDC SR leaves.
      rt.ctx[Sh4Translator.pendingLevel] = 16;
    } on DcCpuException {
      return 1;
    } on DcUnsupported {
      return 1;
    }
    return 0;
  }

  // CCN registers need no device sync; [Sh4Translator.plainRegister]
  // selects the ones without other effects.
  int _readRegister(int address, int _, int __) => _cpu.bus.read32(address);

  int _writeRegister(int address, int value, int _) {
    _cpu.bus.write32(address, value);
    return 0;
  }

  int _loadTlb(int _, int __, int ___) {
    _cpu._loadTlb();
    return 0;
  }

  int _floatingPoint(int op, int pc, int _) {
    final cpu = _cpu, ctx = rt.ctx;
    cpu._sr = ctx[Sh4Translator.sr];
    cpu.fpul = ctx[Sh4Translator.fpul];
    final saved = cpu._fpscr = ctx[Sh4Translator.fpscr];
    cpu.pc = pc;
    try {
      cpu._fpuOp(op, (op >> 8) & 15, (op >> 4) & 15);
    } on DcCpuException {
      cpu._fpscr = saved;
      return 1;
    } on DcUnsupported {
      cpu._fpscr = saved;
      return 1;
    }
    ctx[Sh4Translator.sr] = cpu._sr;
    ctx[Sh4Translator.fpul] = cpu.fpul;
    ctx[Sh4Translator.fpscr] = cpu._fpscr;
    return 0;
  }
}
