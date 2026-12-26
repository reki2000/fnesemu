import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../../util/int.dart';
import '../../../util/jit_adapter.dart';
import '../bus.dart';
import '../r5900/r5900.dart';
import '../vu.dart';
import 'r5900_translator.dart';
import 'vu_jit.dart';

/// [R5900Translator] blocks share RAM, general registers and scratchpad with
/// the interpreter. The page tables cover the whole address space and map
/// RAM in each of its segments and the scratchpad at its address, so an
/// access to anything else returns to the interpreter before its effects.
/// Entry requires identity-mapped user addresses ([Tlb.userIdentity]).
final class Ps2Jit extends JitAdapter {
  late final diagnostics =
      JitDiagnostics(rt, instructionBytes: 4, byteOrder: Endian.little)
        ..memoryRegion = _memoryRegion;
  final Uint8List ram, scratch;
  late final Uint32List _ramWords =
      Uint32List.view(ram.buffer, ram.offsetInBytes, ram.length >> 2);
  late final Int64List gpr = Int64List.view(
      rt.ctx.buffer, rt.ctx.offsetInBytes + R5900Translator.ctxRegs * 4, 64);
  late final Uint32List fpr = Uint32List.view(rt.ctx.buffer,
      rt.ctx.offsetInBytes + R5900Translator.ctxFpr * 4, 32);
  late final Uint32List cop0 = Uint32List.view(rt.ctx.buffer,
      rt.ctx.offsetInBytes + R5900Translator.ctxCop0 * 4, 32);

  /// HI, LO, HI1 and LO1 as compiled code keeps them, each in two words
  late final Int64List multiply = Int64List.view(
      rt.ctx.buffer, rt.ctx.offsetInBytes + R5900Translator.ctxHi * 4, 4);

  /// the COP1 accumulator and FCR31 as compiled code keeps them
  late final Uint32List fpuControl = Uint32List.view(rt.ctx.buffer,
      rt.ctx.offsetInBytes + R5900Translator.ctxFacc * 4, 2);

  /// SA as compiled code keeps it
  late final Uint32List shiftAmount = Uint32List.view(rt.ctx.buffer,
      rt.ctx.offsetInBytes + R5900Translator.ctxSa * 4, 1);
  late final R5900 cpu;
  late final R5900Translator _translator;

  /// the VU0 of [newVu0], whose registers compiled code reads and writes
  Vu? _vu0;

  /// Returns a VU0 that keeps its registers in the context, for the
  /// compiled COP2 instructions, and whose micro programs [micro] runs.
  Vu newVu0([VuJit? micro]) {
    Uint32List words(int word, int length) => Uint32List.view(
        rt.ctx.buffer, rt.ctx.offsetInBytes + word * 4, length);
    final vu = _vu0 = Vu(0,
        vf: words(R5900Translator.ctxVu0Vf, 128),
        acc: words(R5900Translator.ctxVu0Vf + 128, 4),
        vi: Uint16List.view(rt.ctx.buffer,
            rt.ctx.offsetInBytes + R5900Translator.ctxVu0Vi * 4, 16),
        scalars: words(R5900Translator.ctxVu0Scalars, Vu.scalarWords),
        micro: micro?.micro,
        data: micro?.data,
        vfReady: micro?.ready);
    micro?.attach(vu);
    return vu;
  }
  late final _code = JitCodeMemory(rt);
  (int, int)? _translating;
  late final _driver = JitDriver(rt,
      translate: (pc, tag) {
        _translating = (pc, tag);
        return _translator.translate(pc, tag: tag);
      },
      codeWord: _fetch,
      codeMemory: _code,
      threshold: compileThreshold)
    ..onClear = _forgetRefused
    ..onInvalidate = (pc, tag) => _refusedKey[(pc >> 2) & _refusedMask] = -1;

  // Recent entries that [JitDriver.isFallback] has refused, by the low bits
  // of their pc: the pc with the tag above it, and the code word. The
  // interpreter runs the instructions that do not translate one by one, so
  // a hit gives the answer of the driver without its lookup. The driver
  // hooks drop the entries that it forgets.
  static const _refusedMask = 1023;
  final _refusedKey = Int64List(_refusedMask + 1)..fillRange(0, 1024, -1);
  final _refusedWord = Int64List(_refusedMask + 1);

  void _forgetRefused() => _refusedKey.fillRange(0, _refusedMask + 1, -1);

  /// Tells of a store that left the code for a protected page.
  void noteStoreExit(int address) => _code.noteStoreExit(address);

  /// the scalars of VU0 in the context
  late final Uint32List vu0Scalars = Uint32List.view(rt.ctx.buffer,
      rt.ctx.offsetInBytes + R5900Translator.ctxVu0Scalars * 4, Vu.scalarWords);

  // A recent LW that exited before executing because its address was outside
  // the JIT's RAM mapping. The base register and instruction are rechecked
  // on every hit: the same instruction can later address RAM, and code can
  // be modified without going through the JIT.
  int _unmappedLoadPc = -1, _unmappedLoadWord = 0;
  int _unmappedLoadBase = 0, _unmappedLoadOffset = 0;

  Ps2Jit._(super.rt, super.native, int? threshold, this.ram, this.scratch)
      : super(compileThreshold: threshold);

  @override
  JitDriver get driver => _driver;

  /// pages of 16 KiB, the size of the scratchpad, which keep the tables of
  /// the whole address space small
  static const _pageShift = Ps2Bus.codePageShift;

  /// With [exact] the floating point results equal those of the interpreter;
  /// see [JitRuntime.native] for the differences without it.
  static Ps2Jit? create(
      {bool native = true, bool exact = false, int? compileThreshold}) {
    if (Endian.host != Endian.little) return null;
    if (native) JitRuntime.resetPool();
    int read(int a, int s) => throw StateError('Unmapped compiled read');
    void write(int a, int s, int v) =>
        throw StateError('Unmapped compiled write');
    final runtime = native
        ? JitRuntime.native(
            ctxWords: R5900Translator.ctxWords,
            addrMask: 0xffffffff,
            pageShift: _pageShift,
            read: read,
            write: write,
            singleVectors: !exact)
        : JitRuntime.interpreter(
            ctxWords: R5900Translator.ctxWords,
            addrMask: 0xffffffff,
            pageShift: _pageShift,
            read: read,
            write: write);
    if (runtime == null) return null;
    // The guest memory comes out of the runtime's memory pool, which the
    // Wasm runtime shares between every live runtime. A pool with no room
    // for it leaves this host without a recompiler, as a runtime that
    // cannot be created does, instead of failing the construction of the
    // core when the memory is first touched.
    final Uint8List ram, scratch;
    try {
      ram = runtime.alloc(Ps2Bus.ramSize);
      scratch = runtime.alloc(Ps2Bus.scratchSize);
    } on StateError {
      runtime.dispose();
      return null;
    }
    return Ps2Jit._(runtime, native, compileThreshold, ram, scratch);
  }

  /// where compiled code finds main memory: the user segment and its uncached
  /// and UCAB views, and the two kernel segments
  static const _ramBases = [
    0, 0x20000000, 0x30000000, 0x80000000, 0xa0000000, //
  ];

  /// [codePages] takes the marks of the pages with code for a native machine
  /// that runs the code, in place of those of the bus.
  void attach(R5900 cpu, {Uint8List? codePages}) {
    this.cpu = cpu;
    for (final base in _ramBases) {
      _code.map(base, ram.length, ram);
    }
    final bus = cpu.bus;
    final pages = codePages ?? bus.codePages;
    _code.onProtection = (host, offset, protected) =>
        pages[offset >> _pageShift] = protected ? 1 : 0;
    bus.onCodeWrite = noteWrite;
    // The scratchpad holds no compiled code, so it needs no protection.
    rt.mapPages(Ps2Bus.scratchBase, scratch.length, scratch);
    _translator = R5900Translator(
        fetch: _fetch,
        protect: (at) => _code.protect(at, block: _translating),
        endsAfterStore: _code.isReleased,
        vectors: rt.vectors,
        single: rt.singleVectors,
        deferExitStores: rt.supportsDeferredExitStores);
  }

  /// Tells of a write to a page of main memory with code.
  void noteWrite(int address) => _code.noteWrite(address);

  String _memoryRegion(int address) {
    if (_isScratch(address)) return 'scratch';
    if (!_compiledSegment(address)) return 'tlb';
    return address & 0x1fffffff < ram.length ? 'ram' : 'unmapped';
  }

  /// the segments that compiled code reaches without the TLB
  static bool _compiledSegment(int address) =>
      (0x33 >> ((address & 0xffffffff) >>> 29)).bit0;

  static bool _isScratch(int address) =>
      (address.mask32) & ~(Ps2Bus.scratchSize - 1) == Ps2Bus.scratchBase;

  bool _canFetch(int pc) =>
      _compiledSegment(pc) &&
      pc & 3 == 0 &&
      (pc & 0x1fffffff) + 4 <= ram.length;

  int? _fetch(int pc) =>
      _canFetch(pc) ? _ramWords[(pc & 0x1fffffff) >>> 2] : null;

  @override
  void reset() {
    _unmappedLoadPc = -1;
    super.reset();
  }

  bool _outsideRam(int base, int offset) {
    var address = (cpu.reg(base) + offset).mask32;
    if (address >>> 28 == 3 && cpu.bus.tlb!.ucabIdentity) {
      address &= 0x0fffffff;
    }
    return !_isScratch(address) &&
        (!_compiledSegment(address) || (address & 0x1fffffff) >= ram.length);
  }

  void _rememberUnmappedLoad(int pc) {
    final word = _fetch(pc);
    if (word == null || word >>> 26 != 35) return; // LW
    final base = (word >>> 21).mask5;
    final offset = word.rel16;
    if (!_outsideRam(base, offset)) return;
    _unmappedLoadPc = pc;
    _unmappedLoadWord = word;
    _unmappedLoadBase = base;
    _unmappedLoadOffset = offset;
  }

  /// Runs compiled code for about [budget] clocks. Returns false when the
  /// next instruction is left to the interpreter.
  bool run(int budget) {
    if (budget <= 0 || suspended) return false;
    final cpu = this.cpu;
    final pc = cpu.pc;
    // The tag records whether COP1 and COP2 are usable: blocks compiled
    // with a bit clear translate no instructions of that coprocessor, so
    // a usable exception is never skipped, and blocks compiled with it
    // set keep working when the bit later clears. COP2 counts as usable
    // only when VU0 keeps its registers in the context.
    final status = cpu.cop0[R5900.cop0Status];
    final tlb = cpu.bus.tlb!;
    final cop0Usable =
        status.bit28 || status & 0x6 != 0 || status & 0x18 == 0;
    final tag = ((status >> 29).mask1) |
        (_vu0 != null && identical(cpu.vu0, _vu0) ? status >> 29 & 2 : 0) |
        (tlb.ucabIdentity ? 4 : 0) |
        (cop0Usable && identical(cpu.cop0, cop0) ? 8 : 0);
    if (!_canFetch(pc)) return false;
    final word = _ramWords[(pc & 0x1fffffff) >>> 2];
    final slot = (pc >> 2) & _refusedMask;
    if (_refusedKey[slot] == pc | tag << 32 && word == _refusedWord[slot]) {
      return false;
    }
    if (!tlb.userIdentity) return false;
    if (pc == _unmappedLoadPc &&
        word == _unmappedLoadWord &&
        _outsideRam(_unmappedLoadBase, _unmappedLoadOffset)) {
      return false;
    }
    if (_driver.isFallback(pc, tag)) {
      _refusedKey[slot] = pc | tag << 32;
      _refusedWord[slot] = word;
      return false;
    }
    if (!cpu.prepareCompiled()) return false;
    final untilCompare = cpu.instructionsUntilCompare;
    if (untilCompare != 0 && untilCompare < budget) budget = untilCompare;
    final reason = _driver.runBudgeted(pc, tag, budget);
    final spent = _driver.lastClocks;
    if (reason == R5900Translator.storeExit) {
      _code.noteStoreExit(rt.ctx[JitCtx.faultAddr]);
    }
    if (spent == 0) {
      if (reason == R5900Translator.interpret && rt.exitPc == pc) {
        _rememberUnmappedLoad(pc);
      }
      return false;
    }
    cpu.finishCompiled(spent, rt.exitPc);
    return true;
  }

}
