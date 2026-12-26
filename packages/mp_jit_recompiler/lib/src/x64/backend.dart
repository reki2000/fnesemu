import '../dyn_table.dart';
import '../ir.dart';
import '../native_env.dart';
import 'allocation.dart';
import 'assembler.dart';

/// Translates [IrBlock]s to x86-64 code.
///
/// IR values use block-local registers, rematerialized constants or stack
/// slots. rbx holds the context, which the page tables, the link slots and
/// the dynamic jump table follow in the same allocation.
abstract final class X64Backend {
  static const maxValues = 4096;

  /// the Win64 shadow space below the value slots
  static const _shadow = 32;

  /// the v128 values of a block
  static const maxVectors = 1024;

  /// The v128 value slots, above the scalar slots and the scratch words,
  /// 16-byte aligned. A slot holds the forms of a value that its uses need:
  /// the bits, the binary64 values of the images as two halves, and the
  /// flags of a vector unit operation.
  static const _vectorSlots = _shadow + 8 * maxValues + 32;
  static const _vectorSlot = 64;

  /// Win64 preserves XMM8 through XMM15 across the trampoline and helpers.
  static const _homes = 8, _firstHome = 8;
  static const _homeSave = _vectorSlots + _vectorSlot * maxVectors;

  /// the frame below the pushed registers, keeping rsp 16-byte aligned
  static const frame = _homeSave + 16 * _homes + 8;

  static const dynEntries = DynTable.entries;
  static const dynEntryBits = DynTable.entryBits; // 16 bytes: pc, tag, entry

  static const _saved = [
    R.rbx, R.rbp, R.r12, R.r13, R.r14, R.r15, R.rsi, R.rdi, //
  ];

  // The MXCSR of the host: rounding to nearest, all exceptions masked. The
  // one of single precision vector code also truncates, and reads and writes
  // subnormal numbers as zeros.
  static const _hostMxcsr = 0x1f80, _singleMxcsr = 0xffc0;

  static Mem _scratch(int i) => Mem(R.rsp, disp: _shadow + 8 * (maxValues + i));
  static Mem _ctx(int word) => Mem(R.rbx, disp: 4 * word);

  /// the trampoline `int enter(void* entry)` which sets up rbx
  /// and jumps to a block, and at [exitOffset] the exit which
  /// returns the reason in eax to the caller
  static (List<int>, int exitOffset) trampoline(
      {required bool win64,
      required int ctx,
      bool avx2 = false,
      bool single = false}) {
    final a = Assembler(vexOnly: avx2);
    for (final r in _saved) {
      a.push(r);
    }
    // Win64 grows a stack only through its guard page, so each page of the
    // frame is touched in order there. The stacks of other hosts are
    // reserved in whole, and touching would only cost stores at each entry.
    if (win64) {
      for (int p = 4096; p <= frame; p += 4096) {
        a.movMR(Mem(R.rsp, disp: -p), R.rax);
      }
      a.movMR(Mem(R.rsp, disp: -frame), R.rax);
    }
    a.aluRI(Alu.sub, R.rsp, frame, w: true);
    if (win64) {
      for (var h = 0; h < _homes; h++) {
        final slot = Mem(R.rsp, disp: _homeSave + 16 * h);
        if (avx2) {
          a.vmovdquMR(slot, _firstHome + h, y: false);
        } else {
          a.movdquMR(slot, _firstHome + h);
        }
      }
    }
    if (single) {
      a.movMI(_scratch(0), _singleMxcsr);
      a.vldmxcsrRM(_scratch(0));
    }
    a.movRI64(R.rbx, ctx);
    a.jmpR(win64 ? R.rcx : R.rdi);

    final exitOffset = a.offset;
    a.movMR(_ctx(JitCtx.exitReason), R.rax);
    if (single) {
      a.movMI(_scratch(0), _hostMxcsr);
      a.vldmxcsrRM(_scratch(0));
    }
    if (win64) {
      for (var h = 0; h < _homes; h++) {
        final slot = Mem(R.rsp, disp: _homeSave + 16 * h);
        if (avx2) {
          a.vmovdquRM(_firstHome + h, slot, y: false);
        } else {
          a.movdquRM(_firstHome + h, slot);
        }
      }
    }
    a.aluRI(Alu.add, R.rsp, frame, w: true);
    for (final r in _saved.reversed) {
      a.pop(r);
    }
    a.ret();
    return (a.bytes, exitOffset);
  }

  /// compiles [block] to be placed at the native address [base]. A
  /// [function] is a helper instead, see [JitRuntime.addFunction]: it is
  /// called from a block with rbx set, keeps its own frame
  /// and returns after the stores of its exit term. With [single], which
  /// needs [avx2] and [fma], vector unit operations work on the register
  /// images in single precision; see [JitRuntime.native].
  static List<int> compile(IrBlock block, int base, NativeEnv env,
      {bool function = false, (int, int)? localMemory,
      bool avx2 = false, bool fma = false, bool single = false}) {
    if (block.insts.length > maxValues) {
      throw StateError('block too long: ${block.insts.length} values');
    }
    if (function && (block.exits.isNotEmpty || block.term is! IrExitTerm)) {
      throw ArgumentError('A function leaves only through its exit term');
    }
    final insts = block.insts;
    final ymm = avx2 && insts.any((i) =>
        irIsVuArithmetic(i.op) || i.op == IrOp.vuItof || i.op == IrOp.vuFtoi);
    final a = Assembler(vexOnly: ymm);
    final allocation = X64Allocation(block, win64: env.win64, function: function);
    final registers = allocation.registers;
    // The slots are numbered densely, scalars and vectors apart, so that a
    // block touches few cache lines of its frame.
    final slots = List<int>.filled(insts.length, 0);
    var scalarSlots = 0, vectorSlots = 0;
    for (var v = 0; v < insts.length; v++) {
      if (insts[v].op == IrOp.constant) continue;
      slots[v] =
          insts[v].type == IrType.v128 ? vectorSlots++ : scalarSlots++;
    }
    Mem slot(int v) => Mem(R.rsp, disp: _shadow + 8 * slots[v]);
    if (vectorSlots > maxVectors) {
      throw StateError('block too long: $vectorSlots vector values');
    }
    Mem vectorSlot(int v, [int offset = 0]) =>
        Mem(R.rsp, disp: _vectorSlots + _vectorSlot * slots[v] + offset);
    Mem decodedSlot(int v, int half) => vectorSlot(v, 16 + 16 * half);
    Mem flagSlot(int v) => vectorSlot(v, 48);
    bool wide(int v) => insts[v].type == IrType.i64;
    bool vector(int v) => insts[v].type == IrType.v128;
    int? constant(int v) {
      final i = insts[v];
      if (i.op != IrOp.constant) return null;
      return wide(v) ? (i.imm & 0xffffffff) | (i.immHi << 32) : i.imm;
    }

    bool immediate(int c, bool w) => !w || c == c.toSigned(32);
    void load(int dst, int v) {
      final c = constant(v), reg = registers[v], w = wide(v);
      if (c != null) {
        w ? a.movRI64Short(dst, c) : a.movRI(dst, c);
      } else if (reg >= 0) {
        if (dst != reg) a.movRR(dst, reg, w: w);
      } else {
        a.movRM(dst, slot(v), w: w);
      }
    }

    void save(int v, int src) {
      if (allocation.lastUse[v] < 0) return;
      final reg = registers[v], w = wide(v);
      if (reg >= 0) {
        if (src != reg) a.movRR(reg, src, w: w);
      } else {
        a.movMR(slot(v), src, w: w);
      }
    }

    void aluValue(int op, int dst, int v, {bool w = false}) {
      final c = constant(v), reg = registers[v];
      if (c != null && immediate(c, w)) {
        a.aluRI(op, dst, c, w: w);
      } else if (c != null) {
        load(R.rcx, v);
        a.aluRR(op, dst, R.rcx, w: w);
      } else if (reg >= 0) {
        a.aluRR(op, dst, reg, w: w);
      } else {
        a.aluRM(op, dst, slot(v), w: w);
      }
    }

    void compareZero(int v) {
      final reg = registers[v], c = constant(v);
      if (c != null) {
        a.movRI(R.rdx, c);
        a.aluRI(Alu.cmp, R.rdx, 0);
      } else if (reg >= 0) {
        a.aluRI(Alu.cmp, reg, 0);
      } else {
        a.aluMI(Alu.cmp, slot(v), 0);
      }
    }

    final labels = <Label>[];
    Label label() {
      final l = Label();
      labels.add(l);
      return l;
    }

    // 16-byte constants after the code, aligned for SSE memory operands
    final pool = <String, (Label, List<int>)>{};
    Label words(List<int> w) =>
        (pool[w.join(',')] ??= (label(), [for (final x in w) x & 0xffffffff]))
            .$1;
    Label lanes32(int v) => words([v, v, v, v]);
    Label lanes64(int v) => words([v, v >> 32, v, v >> 32]);
    Label laneMask(int mask) =>
        words([for (var k = 0; k < 4; k++) mask & (1 << k) != 0 ? -1 : 0]);

    Label ymmLanes64(int v) =>
        words([for (var i = 0; i < 4; i++) ...[v, v >> 32]]);
    void loadVector(int x, Mem from, {bool wide = false}) {
      if (ymm) {
        a.vmovdquRM(x, from, y: wide);
      } else {
        a.movdquRM(x, from);
      }
    }

    void storeVector(Mem to, int x, {bool wide = false}) {
      if (ymm) {
        a.vmovdquMR(to, x, y: wide);
      } else {
        a.movdquMR(to, x);
      }
    }

    void moveVector(int dst, int src, {bool wide = false}) {
      if (ymm) {
        a.vmovdqaRR(dst, src, y: wide);
      } else {
        a.movdqaRR(dst, src);
      }
    }

    void rawBinary(int op, int dst, int src) {
      if (ymm) {
        a.vexRR(1, 1, op, dst, dst, src, y: false);
      } else {
        a.sseRR(0x66, op, dst, src);
      }
    }

    void rawConstant(int op, int dst, Label src) {
      if (ymm) {
        a.vexRL(1, 1, op, dst, dst, src, y: false);
      } else {
        a.sseRL(0x66, op, dst, src);
      }
    }

    void rawShuffle(int dst, int src, int lanes) {
      if (ymm) {
        a.vpshufdRR(dst, src, lanes, y: false);
      } else {
        a.pshufd(dst, src, lanes);
      }
    }

    // Keep scalar operations VEX-encoded when YMM homes are live, while
    // retaining the same binary64 intermediate as the SSE scalar path.
    // Rounding toward zero once in binary32 equals rounding toward zero in
    // binary64 and then in binary32, so the single mode converts nothing.
    void fromDoubleBits(int x, int src, bool wide) {
      a.vmovdXR(x, src, wide: wide);
      if (!wide && !single) a.vexRR(2, 1, 0x5a, x, x, x, y: false); // VCVTSS2SD
    }

    void toDoubleBits(int x, bool wide) {
      if (!wide && !single) a.vexRR(3, 1, 0x5a, x, x, x, y: false); // VCVTSD2SS
      a.vmovdRX(R.rax, x, wide: wide);
    }

    void leaveVectorCode() {
      if (ymm) a.vzeroupper();
    }

    late final hostMxcsr = words(const [_hostMxcsr, 0, 0, 0]);
    late final singleMxcsr = words(const [_singleMxcsr, 0, 0, 0]);

    void hostCall() {
      leaveVectorCode();
      if (single) a.vldmxcsrRL(hostMxcsr);
      a.callR(R.rax);
      if (single) a.vldmxcsrRL(singleMxcsr);
    }

    // The forms of each v128 value that its uses need: the bits, which
    // exits and lane operations take, and the binary64 values, which vector
    // unit operations take. A value computes them where it is defined: the
    // bits of a vector unit operation are encoded only when needed, and
    // the binary64 values of other values are decoded only when needed.
    final lastBitsUse = List<int>.filled(insts.length, -1);
    final lastDecodedUse = List<int>.filled(insts.length, -1);
    bool needBits(int v) => lastBitsUse[v] >= 0;
    bool needDecoded(int v) => lastDecodedUse[v] >= 0;
    void useBits(int v, int at) {
      if (!needBits(v)) lastBitsUse[v] = at;
    }

    void useDecoded(int v, int at) {
      if (single) {
        useBits(v, at);
        return;
      }
      if (!needDecoded(v)) lastDecodedUse[v] = at;
    }

    final lastFlagUse = List<int>.filled(insts.length, -1);
    final vectorExits = List<bool>.filled(block.exits.length, false);
    bool exitNeeds(IrExit e, int at) {
      var vectors = false;
      for (final (_, v) in e.stores) {
        if (!vector(v.index)) continue;
        useBits(v.index, at);
        vectors = true;
      }
      return vectors;
    }

    if (block.term case IrExitTerm(:final exit)) {
      exitNeeds(exit, insts.length);
    }
    for (var i = insts.length - 1; i >= 0; i--) {
      final inst = insts[i];
      final exit = switch (inst.op) {
        IrOp.exitIf || IrOp.guardMapped => inst.aux,
        _ => inst.exit,
      };
      if (exit >= 0 && exitNeeds(block.exits[exit], i)) {
        vectorExits[exit] = true;
      }
      switch (inst.op) {
        case IrOp.ctxStore when vector(inst.a):
          useBits(inst.a, i);
        case IrOp.store when vector(inst.b):
          useBits(inst.b, i);
        case IrOp.vExtract || IrOp.vInsert || IrOp.vuItof:
          useBits(inst.a, i);
        case IrOp.vShuffle:
          if (needBits(i)) useBits(inst.a, i);
          if (needDecoded(i)) useDecoded(inst.a, i);
        case IrOp.vuMax || IrOp.vuMin || IrOp.vuClip:
          useBits(inst.a, i);
          useBits(inst.b, i);
        case IrOp.vBlend:
          if (needBits(i)) {
            useBits(inst.a, i);
            useBits(inst.b, i);
          }
          if (needDecoded(i)) {
            useDecoded(inst.a, i);
            useDecoded(inst.b, i);
          }
        case IrOp.vuAdd || IrOp.vuSub || IrOp.vuMul:
          useDecoded(inst.a, i);
          useDecoded(inst.b, i);
        case IrOp.vuMadd || IrOp.vuMsub:
          useDecoded(inst.a, i);
          useDecoded(inst.b, i);
          useDecoded(inst.c, i);
        case IrOp.vuMac:
          if (lastFlagUse[inst.a] < 0) lastFlagUse[inst.a] = i;
        case IrOp.vuFtoi:
          useDecoded(inst.a, i);
        default:
      }
    }

    // A home key packs the value index and form: bits or either decoded half.
    // Defined forms reach the stack only when a live home must be spilled.
    // System V also has XMM6 and XMM7 available without a trampoline save.
    final firstHome = env.win64 ? _firstHome : 6;
    final homeCount = 16 - firstHome;
    final homeKey = List<int>.filled(homeCount, -1);
    final homeStamp = List<int>.filled(homeCount, 0);
    final homeDirty = List<bool>.filled(homeCount, false);
    final homeOf = <int, int>{};
    var stamp = 0, at = 0;
    // AVX keeps one decoded home. With SSE, the halves of a splat alias.
    int formOf(int v, int form) =>
        form == 2 && (ymm || insts[v].op == IrOp.vSplat) ? 1 : form;
    Mem formSlot(int v, int form) =>
        form == 0 ? vectorSlot(v) : decodedSlot(v, formOf(v, form) - 1);

    int homeLastUse(int key) =>
        key & 3 == 0 ? lastBitsUse[key >> 2] : lastDecodedUse[key >> 2];

    void spillHome(int h, int key) {
      storeVector(formSlot(key >> 2, key & 3), firstHome + h,
          wide: ymm && key & 3 != 0);
    }

    /// the home of the form [form] of [v], or null
    int? home(int v, int form) {
      final h = homeOf[v * 4 + formOf(v, form)];
      if (h == null) return null;
      homeStamp[h] = ++stamp;
      return firstHome + h;
    }

    /// a home for the form [form] of [v]: its own, a free or dead one, or
    /// the one used least recently
    int claim(int v, int form) {
      final key = v * 4 + formOf(v, form);
      var h = homeOf[key];
      if (h == null) {
        var best = 0;
        for (var k = 0; k < homeCount; k++) {
          final other = homeKey[k];
          if (other < 0 || homeLastUse(other) < at) {
            best = k;
            break;
          }
          if (homeStamp[k] < homeStamp[best]) best = k;
        }
        h = best;
        final old = homeKey[h];
        if (old >= 0) {
          // Another operand of this instruction may still need the value.
          if (homeDirty[h] && homeLastUse(old) >= at) spillHome(h, old);
          homeOf.remove(old);
        }
        homeDirty[h] = false;
        homeKey[h] = key;
        homeOf[key] = h;
      }
      homeStamp[h] = ++stamp;
      return firstHome + h;
    }

    int defineHome(int v, int form) {
      final reg = claim(v, form);
      homeDirty[reg - firstHome] = true;
      return reg;
    }

    int claimDecoded(int v, int half) => defineHome(v, 1 + half);

    // Win64 preserves the low halves of the home registers only. Both
    // ABIs clobber their upper halves, including through VZEROUPPER.
    bool clobberedHome(int key) => !env.win64 || (ymm && key & 3 != 0);

    void spillAndForgetHomes() {
      for (var h = 0; h < homeCount; h++) {
        final key = homeKey[h];
        if (key < 0 || !clobberedHome(key)) continue;
        if (homeDirty[h] && homeLastUse(key) > at) spillHome(h, key);
        homeDirty[h] = false;
        homeKey[h] = -1;
        homeOf.remove(key);
      }
    }

    /// Captures a returning memory stub's homes at its branch point.
    /// Only that path spills the dirty forms and reloads the live homes.
    (void Function(), void Function()) homeCallSaves() {
      if (env.win64 && !ymm) return (() {}, () {});
      final kept = [
        for (var h = 0; h < homeCount; h++)
          if (homeKey[h] >= 0 && clobberedHome(homeKey[h]) &&
              homeLastUse(homeKey[h]) > at)
            (h, homeKey[h], homeDirty[h]),
      ];
      return (
        () {
          for (final (h, key, dirty) in kept) {
            if (dirty) spillHome(h, key);
          }
        },
        () {
          for (final (h, key, _) in kept) {
            loadVector(firstHome + h, formSlot(key >> 2, key & 3),
                wide: ymm && key & 3 != 0);
          }
        }
      );
    }

    /// Copies the form [form] of [v] in XMM [x] to its home when a later
    /// use reads it.
    void keep(int v, int form, int x) {
      final end = form == 0 ? lastBitsUse[v] : lastDecodedUse[v];
      if (end > at) moveVector(claim(v, form), x, wide: ymm && form != 0);
    }

    /// Loads the form [form] of [v] into XMM [x].
    void fetch(int x, int v, int form, {bool keepCopy = true}) {
      final h = home(v, form);
      if (h != null) {
        if (h != x) moveVector(x, h, wide: ymm && form != 0);
        return;
      }
      loadVector(x, formSlot(v, form), wide: ymm && form != 0);
      if (keepCopy) keep(v, form, x);
    }

    /// SHUFPD of [x] with the form [form] of [v]
    void shufpdForm(int x, int v, int form, int select) {
      final h = home(v, form);
      if (h != null) {
        a.shufpd(x, h, select);
      } else {
        a.shufpdRM(x, formSlot(v, form), select);
      }
    }

    void vload(int x, int v) => fetch(x, v, 0);

    int rawTarget(int v) => needBits(v) ? defineHome(v, 0) : 0;

    void vsave(int v, int x) {
      if (needBits(v)) moveVector(defineHome(v, 0), x);
    }

    int rawSource(int v, int scratch) {
      final reg = home(v, 0);
      if (reg != null) return reg;
      loadVector(scratch, vectorSlot(v));
      return scratch;
    }

    // SSE2 opcodes, all with the 0x66 prefix
    const pand = 0xdb, pandn = 0xdf, por = 0xeb, pxor = 0xef;
    const paddq = 0xd4, psubd = 0xfa, pcmpeqd = 0x76, pcmpgtd = 0x66;

    /// the [IrOp.vuMax] key of each lane of XMM [x] into [k], with the
    /// temporary [t]: the magnitude, negated for a sign, and 0 for an
    /// exponent 0
    void imageKey(int k, int x, int t) {
      moveVector(k, x);
      rawConstant(pand, k, lanes32(0x7fffffff));
      moveVector(t, x);
      if (ymm) {
        a.vshiftDI(4, t, t, 31, y: false);
      } else {
        a.shiftDI(4, t, 31);
      }
      rawBinary(pxor, k, t);
      rawBinary(psubd, k, t);
      moveVector(t, x);
      rawConstant(pand, t, lanes32(0x7f800000));
      rawConstant(pcmpeqd, t, lanes32(0));
      rawBinary(pandn, t, k);
      moveVector(k, t);
    }

    /// Keeps the raw images of [encodeLanes] in lane order for [v].
    void encodedImages(int v) {
      // the sign, the bits of a normal image, and the largest magnitude of
      // an overflow, which is the overflow mask shifted down; XMM2 to XMM5
      // keep the sign and the masks
      a.sseRL(0x66, pand, 2, lanes32(0x80000000));
      a.movdqaRR(1, 4);
      a.sseRR(0x66, por, 1, 5);
      a.sseRR(0x66, pandn, 1, 0);
      a.sseRR(0x66, por, 1, 2);
      a.movdqaRR(0, 5);
      a.shiftDI(2, 0, 1);
      a.sseRR(0x66, por, 1, 0);
      vsave(v, 1);
    }


    /// Forms the result masks from XMM0 and XMM1. The high words go into
    /// XMM2, underflows into XMM4, and overflows into XMM5. Images retain
    /// lane order. Flag-only packing takes the lanes in reverse order.
    void encodeLanes({required bool bits, required bool flags}) {
      if (flags && !bits) {
        a.movdqaRR(2, 1);
        a.shufps(2, 0, 0x77);
      } else {
        a.movdqaRR(2, 0);
        a.shufps(2, 1, 0xdd);
      }
      if (bits) {
        a.shiftQI(2, 0, 29);
        a.shiftQI(2, 1, 29);
        a.shufps(0, 1, 0x88);
        a.sseRL(0x66, psubd, 0, lanes32(896 << 23));
      }
      a.movdqaRR(1, 2);
      a.sseRL(0x66, pand, 1, lanes32(0x7fffffff));
      a.movdqaRL(4, lanes32(897 << 20));
      a.sseRR(0x66, pcmpgtd, 4, 1);
      a.movdqaRR(5, 1);
      a.sseRL(0x66, pcmpgtd, 5, lanes32((1152 << 20) - 1));
      if (flags) {
        // A nonzero result cannot be a binary64 subnormal: input images
        // are multiples of 2^-149, so FMAC results are multiples of
        // 2^-298. The high magnitude word alone distinguishes zero.
        a.sseRR(0x66, pxor, 3, 3);
        a.sseRR(0x66, pcmpeqd, 3, 1);
        a.sseRR(0x66, pandn, 3, 4);
      }
    }

    /// Loads into XMM [x] the binary64 values of half [half] of the lanes
    /// [lanes] of [v], as [IrOp.vShuffle] selects them.
    void decodedLanes(int x, int v, int lanes, int half,
        {bool keepCopy = true}) {
      if (insts[v].op == IrOp.vSplat) {
        fetch(x, v, 1, keepCopy: keepCopy);
        return;
      }
      final p = (lanes >> 4 * half) & 3, q = (lanes >> 4 * half + 2) & 3;
      final select = (p & 1) | (q & 1) << 1;
      fetch(x, v, 1 + (p >> 1), keepCopy: keepCopy);
      if (p >> 1 != q >> 1) {
        shufpdForm(x, v, 1 + (q >> 1), select);
      } else if (select != 2) {
        a.shufpd(x, x, select);
      }
    }

    final fused = allocation.fused;
    // A single-use comparison can set the flags for its branch or select
    // directly instead of producing a boolean with SETcc/MOVZX followed by
    // CMP against zero. Sets the flags for [v] and returns the condition
    // code that holds when [v] is true. RAX is a scratch register.
    int condition(int v) {
      if (fused[v] >= 0) {
        final cmp = insts[v];
        final w = wide(cmp.a);
        // The operand's own register serves a comparison, which only reads.
        int operand(int x) {
          if (constant(x) == null && registers[x] >= 0) return registers[x];
          load(R.rax, x);
          return R.rax;
        }

        final ka = constant(cmp.a), kb = constant(cmp.b);
        if (cmp.op == IrOp.ltU &&
            ka != null &&
            kb == null &&
            !w &&
            !wide(cmp.b) &&
            immediate(ka, false)) {
          // K < x unsigned is x above K.
          a.aluRI(Alu.cmp, operand(cmp.b), ka);
          return Cc.a;
        }
        final test = cmp.op == IrOp.and;
        if (ka == null && kb != null && immediate(kb, w)) {
          final reg = operand(cmp.a);
          test
              ? a.testRI(reg, kb, w: w)
              : a.aluRI(Alu.cmp, reg, kb, w: w);
        } else if (ka == null && kb == null && registers[cmp.b] >= 0) {
          final reg = operand(cmp.a);
          test
              ? a.testRR(reg, registers[cmp.b], w: w)
              : a.aluRR(Alu.cmp, reg, registers[cmp.b], w: w);
        } else {
          load(R.rax, cmp.a);
          aluValue(test ? Alu.and : Alu.cmp, R.rax, cmp.b, w: w);
        }
        return switch (cmp.op) {
          IrOp.eq => Cc.e,
          IrOp.ne || IrOp.and => Cc.ne,
          IrOp.ltS => Cc.l,
          IrOp.ltU => Cc.b,
          _ => throw StateError('not a fused condition'),
        };
      }
      compareZero(v);
      return Cc.ne;
    }

    void jumpOnCondition(int v, Label target, {required bool whenTrue}) {
      final cc = condition(v);
      a.jcc(whenTrue ? cc : cc ^ 1, target);
    }

    final stubs = <void Function()>[];
    final exitStubs = <int, Label>{};
    final win64 = env.win64;
    final arg0 = win64 ? R.rcx : R.rdi;
    final arg1 = win64 ? R.rdx : R.rsi;
    final arg2 = win64 ? R.r8 : R.rdx;

    // Capture the homes where a branch leaves the block. Later code can
    // evict them or reuse the same registers before the stub is emitted.
    List<int>? exitHomes(IrExit e) {
      if (!e.stores.any((store) => vector(store.$2.index))) return null;
      return [
        for (final (_, v) in e.stores)
          if (vector(v.index)) homeOf[4 * v.index] ?? -1 else -1,
      ];
    }

    void exitStores(List<(int, IrValue)> stores, List<int>? homes) {
      for (var i = 0; i < stores.length; i++) {
        final (word, v) = stores[i];
        if (vector(v.index)) {
          final h = homes![i];
          if (h < 0) loadVector(0, vectorSlot(v.index));
          storeVector(_ctx(word), h < 0 ? 0 : firstHome + h);
        } else {
          load(R.rcx, v.index);
          a.movMR(_ctx(word), R.rcx, w: wide(v.index));
        }
      }
    }

    // jumps to the exit with eax = reason after setting the exit pc and tag
    late void Function(int, int) linkTo;
    void exitTo(
      int reason,
      int pc,
      int tag, {
      int refund = 0,
      List<(int, IrValue)> stores = const [],
      bool linked = false,
      List<int>? homes,
    }) {
      exitStores(stores, homes);
      if (refund != 0) a.aluMI(Alu.add, _ctx(JitCtx.budget), refund);
      if (linked) {
        linkTo(pc, tag);
        return;
      }
      a.movMI(_ctx(JitCtx.exitPc), pc);
      a.movMI(_ctx(JitCtx.exitTag), tag);
      a.movRI(R.rax, reason);
      leaveVectorCode();
      a.jmpAbs(env.exitStub, base);
    }

    Label stub(void Function() emit) {
      final l = label();
      stubs.add(() {
        a.bind(l);
        emit();
      });
      return l;
    }

    linkTo = (pc, tag) {
      final s = env.slotFor(pc, tag);
      final miss = stub(() => exitTo(JitReason.miss, pc, tag));
      leaveVectorCode();
      a.movRM64(R.rax, Mem(R.rbx, disp: env.slotsOffset + 8 * s));
      a.testRR64(R.rax, R.rax);
      a.jcc(Cc.e, miss);
      a.jmpR(R.rax);
    };

    if (function) {
      // The calling block keeps its values in its frame, so the function
      // takes a frame below it; rsp is 16-byte aligned after the sub.
      if (win64) {
        for (int p = 4096; p <= frame; p += 4096) {
          a.movMR(Mem(R.rsp, disp: -p), R.rax);
        }
        a.movMR(Mem(R.rsp, disp: -frame), R.rax);
      }
      a.aluRI(Alu.sub, R.rsp, frame, w: true);
      if (win64) {
        for (var h = 0; h < _homes; h++) {
          storeVector(Mem(R.rsp, disp: _homeSave + 16 * h), _firstHome + h);
        }
      }
    }

    // Entry checks
    final entryExit = function
        ? null
        : stub(() => exitTo(JitReason.budget, block.pc, block.tag));
    if (entryExit != null) {
      a.aluMI(Alu.cmp, _ctx(JitCtx.stop), 0);
      a.jcc(Cc.ne, entryExit);
      a.aluMI(Alu.cmp, _ctx(JitCtx.budget), 0);
      a.jcc(Cc.le, entryExit);
    }
    if (!function && block.entryGuards.isNotEmpty) {
      final invalid =
          stub(() => exitTo(JitReason.invalid, block.pc, block.tag));
      // Group adjacent host words, combining mismatch bits for AVX2 and
      // equality masks for SSE. Partial groups read only guarded words.
      final guarded = <(int, int)>[
        for (final g in block.entryGuards)
          if (env.guardAddr(g.addr) case final host?)
            (
              host,
              g.endian == IrEndian.little
                  ? g.value
                  : ((g.value & 255) << 24) |
                      ((g.value & 0xff00) << 8) |
                      ((g.value >>> 8) & 0xff00) |
                      (g.value >>> 24)
            ),
      ]..sort((x, y) => x.$1.compareTo(y.$1));
      int? base;
      Mem at(int host) {
        if (base == null || host - base! >= 0x7ffffff0 || host < base!) {
          base = host;
          a.movRI64(R.rax, host);
        }
        return Mem(R.rax, disp: host - base!);
      }

      var groups = 0;
      var k = 0;
      while (k < guarded.length) {
        final host = guarded[k].$1;
        if (k + 3 < guarded.length &&
            guarded[k + 1].$1 == host + 4 &&
            guarded[k + 2].$1 == host + 8 &&
            guarded[k + 3].$1 == host + 12) {
          final x = groups == 0 ? 1 : 0;
          final wide = ymm && k + 7 < guarded.length &&
              guarded[k + 4].$1 == host + 16 &&
              guarded[k + 5].$1 == host + 20 &&
              guarded[k + 6].$1 == host + 24 &&
              guarded[k + 7].$1 == host + 28;
          final count = wide ? 8 : 4;
          loadVector(x, at(host), wide: wide);
          final expected =
              words([for (var j = 0; j < count; j++) guarded[k + j].$2]);
          if (ymm) {
            a.vpxorRL(x, x, expected, y: wide);
            if (groups > 0) a.vporRR(1, 1, 0);
          } else {
            rawConstant(0x76, x, expected); // PCMPEQD
            if (groups > 0) rawBinary(0xdb, 1, 0); // PAND
          }
          groups++;
          k += count;
          continue;
        }
        a.aluMI(Alu.cmp, at(host), guarded[k].$2);
        a.jcc(Cc.ne, invalid);
        k++;
      }
      if (groups > 0) {
        if (ymm) {
          a.vptestRR(1, 1);
        } else {
          a.movmskps(R.rcx, 1);
          a.aluRI(Alu.cmp, R.rcx, 15);
        }
        a.jcc(Cc.ne, invalid);
      }
    }
    if (!function) {
      if (env.blockEntryFn != 0) {
        a.movRI64(R.rax, env.blockEntryFn);
        hostCall();
      }
      a.aluMI(Alu.sub, _ctx(JitCtx.budget), block.cost);
    }

    // the page lookup of the address in eax: rdx = host page or 0,
    // ecx = offset in the page; eax keeps the address. The table is given by
    // its distance from the context.
    void lookup(int table) {
      a.movRR(R.rcx, R.rax);
      if (env.addrMask != 0xffffffff) a.aluRI(Alu.and, R.rcx, env.addrMask);
      a.movRR(R.rdx, R.rcx);
      a.shiftRI(Shift.shr, R.rdx, env.pageShift);
      a.movRM64(R.rdx, Mem(R.rbx, index: R.rdx, scale: 8, disp: table));
    }

    Mem localAccess(IrInst inst) {
      final (base, mask) = localMemory!;
      final alignedMask = mask & ~(inst.imm - 1);
      final offset = constant(inst.a);
      if (offset != null || alignedMask == 0) {
        a.movRI64(R.rdx, base + ((offset ?? 0) & alignedMask));
        return Mem(R.rdx);
      }
      load(R.rcx, inst.a);
      a.aluRI(Alu.and, R.rcx, alignedMask);
      a.movRI64(R.rdx, base);
      return Mem(R.rdx, index: R.rcx);
    }

    // Like lookup, through the translation of inst for an address outside
    // the table's direct window, jumping to miss when its slot misses.
    void translatedLookup(IrInst inst, int table, Label miss) {
      final id = inst.translationTable;
      final t = env.translationTable(id);
      final done = label();
      final windowed = t.directEnd > t.directStart;
      if (windowed) {
        final direct = stub(() {
          lookup(table);
          a.testRR64(R.rdx, R.rdx);
          a.jcc(Cc.e, miss);
          a.jmp(done);
        });
        a.movRR(R.rcx, R.rax);
        if (t.directStart != 0) a.aluRI(Alu.sub, R.rcx, t.directStart);
        a.aluRI(Alu.cmp, R.rcx, t.directEnd - t.directStart);
        a.jcc(Cc.b, direct);
      }
      a.movRR(R.rcx, R.rax);
      a.shiftRI(Shift.shr, R.rcx, env.pageShift);
      final hash = t.slotHash(inst.translationKey) & (t.slots - 1);
      if (hash != 0) a.aluRI(Alu.xor, R.rcx, hash);
      a.aluRI(Alu.and, R.rcx, t.slots - 1);
      a.shiftRI(Shift.shl, R.rcx, 4);
      a.movRI64(R.rdx, env.translationAddress(id));
      a.aluRR(Alu.add, R.rdx, R.rcx, w: true);
      a.movRR(R.rcx, R.rax);
      a.aluRI(Alu.and, R.rcx, ~((1 << env.pageShift) - 1) & 0xffffffff);
      a.aluRI(Alu.or, R.rcx, inst.translationKey);
      a.aluRM(Alu.cmp, R.rcx, Mem(R.rdx));
      a.jcc(Cc.ne, miss);
      a.movRM64(R.rdx, Mem(R.rdx, disp: 8));
      a.movRR(R.rcx, R.rax);
      if (windowed) a.bind(done);
    }

    // Like translatedLookup, for a compile-time constant guest address: the
    // direct-window decision, translation slot address, expected key and page
    // offset are folded into immediates.
    Mem constTranslatedLookup(
        IrInst inst, int address, int table, Label miss) {
      final id = inst.translationTable;
      final t = env.translationTable(id);
      final u = address.toUnsigned(32);
      final pageMask = (1 << env.pageShift) - 1;
      if (t.isDirect(u)) {
        final mapped = u & env.addrMask;
        a.movRM64(R.rdx, Mem(R.rbx, disp: table + 8 * (mapped >>> env.pageShift)));
        a.testRR64(R.rdx, R.rdx);
        a.jcc(Cc.e, miss);
        return Mem(R.rdx, disp: mapped & pageMask);
      }
      final slot = t.slotOf(u, env.pageShift, inst.translationKey);
      final expected = (u & ~pageMask & 0xffffffff) | inst.translationKey;
      a.movRI64(R.rdx, env.translationAddress(id) + slot * 16);
      a.movRI(R.rcx, expected);
      a.aluRM(Alu.cmp, R.rcx, Mem(R.rdx));
      a.jcc(Cc.ne, miss);
      a.movRM64(R.rdx, Mem(R.rdx, disp: 8));
      return Mem(R.rdx, disp: u & pageMask);
    }

    Label sideExit(IrExit e, {bool fault = false, void Function()? prepare}) {
      final homes = exitHomes(e);
      return stub(() {
        if (fault) a.movMR(_ctx(JitCtx.faultAddr), R.rax);
        prepare?.call();
        exitTo(
          e.reason,
          e.pc,
          e.tag,
          refund: e.refund(block.cost),
          stores: e.stores,
          linked: e.link,
          homes: homes,
        );
      });
    }

    void swap(int reg, int size, IrEndian endian) {
      if (endian == IrEndian.little || size == 1) return;
      if (size == 2) {
        a.swap16(reg);
      } else {
        a.bswap(reg, w: size == 8);
      }
    }

    void finishLoad(IrInst inst) {
      swap(R.rax, inst.imm, inst.endian);
      final w = inst.type == IrType.i64, signed = inst.aux != 0;
      switch (inst.imm) {
        case 1:
          signed ? a.movsx8RR(R.rax, R.rax, w: w) : a.movzx8RR(R.rax, R.rax);
        case 2:
          signed ? a.movsx16RR(R.rax, R.rax, w: w) : a.movzx16RR(R.rax, R.rax);
        case 4:
          if (w && signed) a.movsxdRR(R.rax, R.rax);
      }
    }

    void readCallback(IrInst inst) {
      a.movMR(_scratch(0), R.rax);
      void part(int offset) {
        a.movRM(arg0, _scratch(0));
        if (offset != 0) a.aluRI(Alu.add, arg0, offset);
        a.movRI(arg1, inst.imm == 8 ? 4 : inst.imm);
        a.movRI(arg2, 0);
        a.movRI64(R.rax, env.readFn);
        hostCall();
        a.movRR(R.rax, R.rax);
      }

      part(0);
      if (inst.imm == 8) {
        a.movMR(_scratch(1), R.rax, w: true);
        part(4);
        a.shiftRI(Shift.shl, R.rax, 32, w: true);
        a.aluRM(Alu.or, R.rax, _scratch(1), w: true);
      }
    }

    void writeCallback(IrInst inst) {
      a.movMR(_scratch(0), R.rax);
      load(R.rax, inst.b);
      swap(R.rax, inst.imm, inst.endian);
      a.movMR(_scratch(1), R.rax, w: true);
      void part(int offset) {
        a.movRM(arg0, _scratch(0));
        if (offset != 0) a.aluRI(Alu.add, arg0, offset);
        a.movRM(arg1, Mem(R.rsp, disp: _shadow + 8 * (maxValues + 1) + offset));
        a.movRI(arg2, inst.imm == 8 ? 4 : inst.imm);
        a.movRI64(R.rax, env.writeFn);
        hostCall();
      }

      part(0);
      if (inst.imm == 8) part(4);
    }

    int ymmSource(int v, int scratch, [int lanes = 0xe4]) {
      final h = home(v, 1);
      if (h == null) {
        loadVector(scratch, formSlot(v, 1), wide: true);
      }
      final src = h ?? scratch;
      if (lanes == 0xe4 || insts[v].op == IrOp.vSplat) return src;
      a.vpermqRR(scratch, src, lanes);
      return scratch;
    }

    void decodeYmm(int v, int x) {
      final dst = claimDecoded(v, 0);
      // Build the binary64 images directly, including the largest input
      // exponent. The exponent-zero mask flushes both signs to positive zero.
      // Sign extension puts the sign directly in the binary64 sign bit.
      // The unsigned image magnitude exceeds the fraction mask exactly
      // when its exponent is nonzero.
      a.vexRR(1, 2, 0x25, 0, 0, x); // VPMOVSXDQ
      a.vpandRL(1, 0, ymmLanes64(0x7fffffff));
      a.vpcmpgtqRL(2, 1, ymmLanes64(0x007fffff));
      a.vpandRL(0, 0, ymmLanes64(-0x8000000000000000));
      a.vshiftQI(6, 1, 1, 29);
      a.vpaddqRL(1, 1, ymmLanes64(896 << 52));
      a.vporRR(1, 1, 0);
      a.vpandRR(dst, 2, 1);
    }

    // Collect the low or high word of each binary64 lane, in guest order.
    // The temporary XMM register must be distinct from the source.
    void gatherWords(int dst, int src, int temp, int words) {
      a.vextracti128RR(temp, src, 1);
      a.vshufpsRR(dst, src, temp, words);
    }

    // Register 5 contains the overflow mask, in lane order in either form.
    void clampOverflowYmm(int h, {required bool qwordMask}) {
      a.vptestRR(5, 5, y: qwordMask);
      final over = label(), back = label();
      a.jcc(Cc.ne, over);
      a.bind(back);
      stubs.add(() {
        a.bind(over);
        final mask = qwordMask ? 5 : 1;
        if (!qwordMask) a.vexRR(1, 2, 0x25, mask, 0, 5); // VPMOVSXDQ
        a.vpandRL(0, h, ymmLanes64(-0x8000000000000000));
        a.vexRL(1, 1, por, 0, 0, ymmLanes64(0x47ffffffe0000000));
        a.vpandRR(0, 0, mask);
        a.vpandnRR(h, mask, h);
        a.vporRR(h, h, 0);
        a.jmp(back);
      });
    }

    /// Truncate and clamp the decoded value without forming register images
    /// or MAC masks. Clearing the sign for the comparisons makes the
    /// binary64 image sortable as a signed integer.
    void decodedResultYmm(int h) {
      a.vpandRL(1, 0, ymmLanes64(0x7fffffffffffffff));
      a.vmovdquRL(2, ymmLanes64(897 << 52));
      a.vpcmpgtqRR(2, 2, 1);
      // Both signed zero images and underflows read as positive zero when
      // decoded. All other lanes retain their sign and top fraction bits.
      a.vexRL(1, 1, pandn, 2, 2, ymmLanes64(-1 << 29));
      a.vpandRR(h, 0, 2);
      a.vpcmpgtqRL(5, 1, ymmLanes64((1152 << 52) - 1));
      clampOverflowYmm(h, qwordMask: true);
    }

    /// Forms the underflow mask in XMM4, the overflow mask in XMM5 and, for
    /// the flags, the mask of the nonzero underflows in XMM3, from the high
    /// words of a binary64 result in XMM2.
    void resultMasks({required bool flags}) {
      a.vpandRL(1, 2, lanes32(0x7fffffff), y: false);
      a.vmovdqaRL(4, lanes32(897 << 20), y: false);
      a.vpcmpgtdRR(4, 4, 1, y: false);
      a.vexRL(1, 1, pcmpgtd, 5, 1, lanes32((1152 << 20) - 1), y: false);
      if (flags) {
        // As in encodeLanes, nonzero FMAC results have a nonzero binary64
        // exponent, so the low words do not affect the underflow mask.
        a.vpxorRR(3, 3, 3, y: false);
        a.vpcmpeqdRR(3, 3, 1, y: false);
        a.vpandnRR(3, 3, 4, y: false);
      }
    }

    /// The images of the binary64 result in YMM0 into XMM [dst], after
    /// [resultMasks].
    void resultImage(int dst) {
      a.vshiftQI(2, 0, 0, 29);
      gatherWords(0, 0, 1, 0x88);
      a.vpsubdRL(0, 0, lanes32(896 << 23), y: false);
      a.vporRR(1, 4, 5, y: false);
      a.vpandnRR(0, 1, 0, y: false);
      a.vpandRL(1, 2, lanes32(0x80000000), y: false);
      a.vporRR(0, 0, 1, y: false);
      a.vshiftDI(2, 1, 5, 1, y: false);
      a.vporRR(dst, 0, 1, y: false);
    }

    /// The MAC flags into [dst], after [resultMasks].
    void resultFlags(int dst) {
      a.vexRR(1, 1, 0x6b, 4, 4, 2, y: false); // VPACKSSDW
      a.vexRR(1, 1, 0x6b, 3, 3, 5, y: false);
      a.vexRR(1, 1, 0x63, 4, 4, 3, y: false); // VPACKSSWB
      // MAC numbers the lanes in reverse order within each group.
      a.vexRL(1, 2, 0, 4, 4, words(const [
        0x00010203, 0x04050607, 0x08090a0b, 0x0c0d0e0f,
      ]), y: false); // VPSHUFB
      a.vpmovmskb(dst, 4);
    }

    /// Encode the binary64 result in YMM0 and preserve only the requested
    /// forms. The image and MAC use the same exponent tests.
    void resultYmm(int i) {
      final bits = needBits(i), decoded = needDecoded(i);
      final flagUse = lastFlagUse[i], flags = flagUse >= 0;
      if (!bits && !decoded && !flags) return;
      final h = decoded ? claimDecoded(i, 0) : -1;
      if (!bits && !flags) {
        decodedResultYmm(h);
        return;
      }
      if (decoded) moveVector(h, 0, wide: true);
      gatherWords(2, 0, 1, 0xdd);
      resultMasks(flags: flags);
      if (bits) resultImage(rawTarget(i));
      if (decoded) {
        a.vexRR(1, 2, 0x25, 1, 0, 4); // VPMOVSXDQ
        a.vexRL(1, 1, pandn, 1, 1, ymmLanes64(-1 << 29));
        a.vpandRR(h, h, 1);
        clampOverflowYmm(h, qwordMask: false);
      }
      if (flags) {
        final direct = flagUse == i + 1;
        final dst = direct && registers[flagUse] >= 0
            ? registers[flagUse] : R.rax;
        resultFlags(dst);
        if (direct) {
          save(flagUse, dst);
        } else {
          a.movMR(flagSlot(i), dst);
        }
      }
    }

    /// The binary64 values of the images in XMM [x], into YMM [dst], with
    /// YMM4 and YMM5 as temporaries.
    void decodeImages(int dst, int x) {
      a.vexRR(1, 2, 0x25, 4, 0, x); // VPMOVSXDQ
      a.vpandRL(5, 4, ymmLanes64(0x7fffffff));
      a.vpandRL(4, 4, ymmLanes64(-0x8000000000000000));
      a.vpcmpgtqRL(dst, 5, ymmLanes64(0x007fffff));
      a.vshiftQI(6, 5, 5, 29);
      a.vpaddqRL(5, 5, ymmLanes64(896 << 52));
      a.vporRR(4, 4, 5);
      a.vpandRR(dst, dst, 4);
    }

    /// The operation of [inst] in binary64 on the images in the given XMM
    /// registers: the image of the result goes into XMM0, and with [flags]
    /// its MAC flags into EAX.
    void wideArithmetic(IrInst inst, int x, int y, int c,
        {required bool flags}) {
      // XMM1 to XMM3 hold an operand only when it is the one of their number.
      decodeImages(0, x);
      decodeImages(1, y);
      if (c >= 0) decodeImages(2, c);
      switch (inst.op) {
        case IrOp.vuAdd:
          a.vaddpdRR(0, 0, 1);
        case IrOp.vuSub:
          a.vsubpdRR(0, 0, 1);
        case IrOp.vuMul:
          a.vmulpdRR(0, 0, 1);
        case IrOp.vuMadd:
          a.vfmadd231pdRR(2, 0, 1);
        default:
          a.vfnmadd231pdRR(2, 0, 1);
      }
      if (c >= 0) moveVector(0, 2, wide: true);
      gatherWords(2, 0, 1, 0xdd);
      resultMasks(flags: flags);
      resultImage(0);
      if (flags) resultFlags(R.rax);
    }

    /// Goes [back] with the MAC flags in EAX when every special lane of the
    /// result in XMM0, whose mask is in XMM4, is an exact zero: a product
    /// with a zero, or a sum of equal magnitudes.
    void exactZeros(IrInst inst, int x, int y, Label back) {
      const eq = 0;
      void compare(int dst, int p, int q) {
        a.vexRR(0, 1, 0xc2, dst, p, q, y: false); // VCMPPS
        a.u8(eq);
      }

      switch (inst.op) {
        case IrOp.vuMul:
          a.vpxorRR(3, 3, 3, y: false);
          compare(5, x, 3);
          compare(3, y, 3);
          a.vporRR(5, 5, 3, y: false);
        case IrOp.vuSub:
          compare(5, x, y);
        case IrOp.vuAdd:
          a.vpxorRL(3, y, lanes32(0x80000000), y: false);
          compare(5, x, 3);
        default:
          return;
      }
      a.vpxorRR(3, 3, 3, y: false);
      compare(3, 0, 3);
      a.vpandRR(5, 5, 3, y: false);
      final other = label();
      a.vptestRR(5, 4, y: false); // sets CF when XMM5 covers XMM4
      a.jcc(Cc.ae, other);
      a.vexRR(1, 1, 0x6b, 3, 3, 0, y: false); // VPACKSSDW
      a.vpxorRR(5, 5, 5, y: false);
      a.vexRR(1, 1, 0x63, 3, 3, 5, y: false); // VPACKSSWB
      a.vexRL(1, 2, 0, 3, 3, words(const [
        0x00010203, 0x04050607, 0x08090a0b, 0x0c0d0e0f,
      ]), y: false); // VPSHUFB
      a.vpmovmskb(R.rax, 3);
      a.jmp(back);
      a.bind(other);
    }

    /// The operation [i] on register images. Truncation in single precision
    /// gives the image of the result at once. MXCSR reads an exponent of 0 as
    /// zero, and an operand with the exponent 255, as well as an overflow,
    /// gives a magnitude of 0x7f7fffff or more: a stub then repeats the
    /// operation in binary64. For the MAC flags a zero goes there too, as it
    /// can be an underflow, which leaves only the signs here.
    void arithmeticSingle(int i) {
      final inst = insts[i];
      final flagUse = lastFlagUse[i], flags = flagUse >= 0;
      if (!needBits(i) && !flags) return;
      int source(int v, int scratch, int lanes) {
        final src = rawSource(v, scratch);
        if (lanes == 0xe4 || insts[v].op == IrOp.vSplat) return src;
        a.vpshufdRR(scratch, src, lanes, y: false);
        return scratch;
      }

      final x = source(inst.a, 1, inst.imm & 0xff);
      final y = source(inst.b, 2, inst.imm >> 8);
      final c = inst.c >= 0 ? rawSource(inst.c, 3) : -1;
      const pshufd = 0x1b;
      switch (inst.op) {
        case IrOp.vuAdd:
          a.vexRR(0, 1, 0x58, 0, x, y, y: false); // VADDPS
        case IrOp.vuSub:
          a.vexRR(0, 1, 0x5c, 0, x, y, y: false); // VSUBPS
        case IrOp.vuMul:
          a.vexRR(0, 1, 0x59, 0, x, y, y: false); // VMULPS
        default:
          moveVector(0, c);
          a.vexRR(1, 2, inst.op == IrOp.vuMadd ? 0xb8 : 0xbc, 0, x, y,
              y: false); // VFMADD231PS or VFNMADD231PS
      }
      a.vpandRL(4, 0, lanes32(0x7fffffff), y: false);
      if (flags) {
        // 0 becomes the largest signed value, and 1 the smallest.
        a.vexRL(1, 1, 0xfe, 4, 4, lanes32(0x7fffffff), y: false); // VPADDD
      }
      a.vexRL(1, 1, pcmpgtd, 4, 4,
          lanes32(flags ? 0xff7ffffd : 0x7f7ffffe), y: false);
      a.vptestRR(4, 4, y: false);
      final special = label(), back = label();
      a.jcc(Cc.ne, special);
      if (flags) {
        a.vpshufdRR(4, 0, pshufd, y: false);
        a.vmovmskps(R.rax, 4);
        a.shiftRI(Shift.shl, R.rax, 4);
      }
      a.bind(back);
      stubs.add(() {
        a.bind(special);
        if (flags) exactZeros(inst, x, y, back);
        wideArithmetic(inst, x, y, c, flags: flags);
        a.jmp(back);
      });
      if (needBits(i)) moveVector(defineHome(i, 0), 0);
      if (flags) {
        flagUse == i + 1
            ? save(flagUse, R.rax)
            : a.movMR(flagSlot(i), R.rax);
      }
    }

    void arithmeticYmm(int i) {
      if (single) {
        arithmeticSingle(i);
        return;
      }
      final inst = insts[i];
      final x = ymmSource(inst.a, 1, inst.imm & 0xff);
      final y = ymmSource(inst.b, 2, inst.imm >> 8);
      switch (inst.op) {
        case IrOp.vuAdd:
          a.vaddpdRR(0, x, y);
        case IrOp.vuSub:
          a.vsubpdRR(0, x, y);
        case IrOp.vuMul:
          a.vmulpdRR(0, x, y);
        default:
          final acc = ymmSource(inst.c, 3);
          final add = inst.op == IrOp.vuMadd;
          if (fma) {
            // Decoded operands have at most 24 significant bits. Their
            // product is exact and within the normal binary64 exponent range.
            moveVector(0, acc, wide: true);
            if (add) {
              a.vfmadd231pdRR(0, x, y);
            } else {
              a.vfnmadd231pdRR(0, x, y);
            }
          } else {
            a.vmulpdRR(0, x, y);
            if (add) {
              a.vaddpdRR(0, acc, 0);
            } else {
              a.vsubpdRR(0, acc, 0);
            }
          }
      }
      resultYmm(i);
    }

    /// Keeps the binary64 values of the images in XMM [x] in the homes of
    /// [v] when a use needs them. CVTPS2PD converts the images with the
    /// exponents 1 to 254 exactly, after the images of exponent 0 are
    /// cleared to +0. A stub converts the images when one has exponent 255.
    void decodeAt(int v, int x) {
      if (!needDecoded(v)) return;
      if (ymm) {
        decodeYmm(v, x);
        return;
      }
      if (x != 0) {
        a.movdqaRR(0, x);
      }
      final homes = [
        claimDecoded(v, 0),
        if (insts[v].op != IrOp.vSplat) claimDecoded(v, 1),
      ];

      a.movdqaRR(1, 0);
      a.sseRL(0x66, pand, 1, lanes32(0x7f800000));
      a.sseRR(0x66, pxor, 2, 2);
      a.sseRR(0x66, pcmpeqd, 2, 1);
      a.sseRL(0x66, pcmpeqd, 1, lanes32(0x7f800000));
      a.movmskps(R.rcx, 1);
      a.testRR(R.rcx, R.rcx);
      final top = label(), done = label();
      a.jcc(Cc.ne, top);
      a.sseRR(0x66, pandn, 2, 0);
      a.cvtps2pd(homes[0], 2);
      if (homes.length == 2) {
        a.pshufd(2, 2, 0x0e);
        a.cvtps2pd(homes[1], 2);
      }
      a.bind(done);
      // each binary64 lane takes its image in both words, which puts the
      // sign at bit 63
      stubs.add(() {
        a.bind(top);
        a.movdqaRR(4, 0);
        for (var half = 0; half < homes.length; half++) {
          final h = half * 2;
          a.pshufd(0, 4, h | h << 2 | (h + 1) << 4 | (h + 1) << 6);
          a.movdqaRR(1, 0);
          a.sseRL(0x66, pand, 1, lanes64(0x7fffffff));
          a.shiftQI(6, 1, 29);
          a.sseRL(0x66, paddq, 1, lanes64(896 << 52));
          a.movdqaRR(2, 0);
          a.sseRL(0x66, pand, 2, lanes64(-0x8000000000000000));
          a.sseRR(0x66, por, 1, 2);
          a.movdqaRR(3, 0);
          a.sseRL(0x66, pand, 3, lanes64(0x7f800000));
          a.sseRR(0x66, pxor, 2, 2);
          a.sseRR(0x66, pcmpeqd, 3, 2);
          a.pshufd(3, 3, 0xa0);
          a.sseRR(0x66, pandn, 3, 1);
          a.movdqaRR(homes[half], 3);
        }
        a.jmp(done);
      });
    }

    /// The forms and the flags of the vector unit result [i], from its
    /// binary64 lanes in XMM0 (lanes 0 and 1) and XMM1 (lanes 2 and 3).
    void vuResult(int i) {
      final decoded = needDecoded(i), bits = needBits(i);
      final flagUse = lastFlagUse[i];
      final flags = flagUse >= 0;
      if (!decoded && !bits && !flags) return;
      // the decoded halves are truncated in their homes; a decoded value
      // has a later use, so it has homes
      final homes = [
        if (decoded)
          for (var half = 0; half < 2; half++) claimDecoded(i, half)
      ];
      if (decoded) {
        a.movdqaRR(homes[0], 0);
        a.movdqaRR(homes[1], 1);
      }
      // the flags read the masks in reverse lane order
      final reversed = flags && !bits;
      encodeLanes(bits: bits, flags: flags);
      if (bits) encodedImages(i);
      if (decoded) {
        // the lanes of half [half] of a mask in XMM [x], to binary64 lanes
        int expand(int half) {
          final k = reversed ? 3 - 2 * half : 2 * half;
          final m = reversed ? k - 1 : k + 1;
          return k | k << 2 | m << 4 | m << 6;
        }

        // the zeros are +0, and the bits below single precision dropped
        for (var half = 0; half < 2; half++) {
          final h = homes[half];
          a.pshufd(1, 4, expand(half));
          a.sseRL(0x66, pandn, 1, lanes64(-1 << 29));
          a.sseRR(0x66, pand, h, 1);
        }
        // an overflow is the largest magnitude of its sign
        a.movmskps(R.rcx, 5);
        a.testRR(R.rcx, R.rcx);
        final over = label(), back = label();
        a.jcc(Cc.ne, over);
        a.bind(back);
        stubs.add(() {
          a.bind(over);
          for (var half = 0; half < 2; half++) {
            final h = homes[half];
            a.pshufd(1, 5, expand(half));
            a.sseRL(0x66, pand, 1, lanes64(0x7fffffffffffffff));
            a.sseRR(0x66, pandn, 1, h);
            a.pshufd(0, 5, expand(half));
            a.sseRL(0x66, pand, 0, lanes64(0x47ffffffe0000000));
            a.sseRR(0x66, por, 0, 1);
            a.movdqaRR(h, 0);
          }
          a.jmp(back);
        });
      }
      if (flags) {
        // the masks packed with signed saturation keep their signs: the
        // bytes of XMM4 are the zero, sign, underflow and overflow lanes
        const packssdw = 0x6b, packsswb = 0x63;
        a.sseRR(0x66, packssdw, 4, 2);
        a.sseRR(0x66, packssdw, 3, 5);
        if (!reversed) {
          for (final x in const [3, 4]) {
            a.pshuflw(x, x, 0x1b);
            a.pshufhw(x, x, 0x1b);
          }
        }
        a.sseRR(0x66, packsswb, 4, 3);
        if (flagUse == i + 1) {
          // The next instruction reads the flags, so define its result here.
          final dst = registers[flagUse] >= 0 ? registers[flagUse] : R.rax;
          a.pmovmskb(dst, 4);
          save(flagUse, dst);
        } else {
          a.pmovmskb(R.rax, 4);
          a.movMR(flagSlot(i), R.rax);
        }
      }
    }

    /// The vector unit operation [i]: the binary64 results of the halves,
    /// then the forms and the flags that its uses need.
    void vuArithmetic(int i) {
      final inst = insts[i];
      final aLanes = inst.imm & 0xff, bLanes = inst.imm >> 8;
      // b in XMM2, shared by the halves when they select the same lanes
      final shared = bLanes & 15 == bLanes >> 4;
      if (shared) decodedLanes(2, inst.b, bLanes, 0);
      for (var half = 0; half < 2; half++) {
        final r = half;
        const addpd = 0x58, mulpd = 0x59, subpd = 0x5c;
        switch (inst.op) {
          case IrOp.vuAdd || IrOp.vuSub || IrOp.vuMul:
            decodedLanes(r, inst.a, aLanes, half);
            final op = switch (inst.op) {
              IrOp.vuAdd => addpd,
              IrOp.vuSub => subpd,
              _ => mulpd,
            };
            final lanes = (bLanes >> (4 * half)) & 15;
            if (!shared && (lanes == 4 || lanes == 14)) {
              // An intact half is already in arithmetic operand order.
              final form = lanes == 4 ? 1 : 2;
              final source = home(inst.b, form);
              if (source != null) {
                a.sseRR(0x66, op, r, source);
              } else if (lastDecodedUse[inst.b] == i) {
                a.sseRM(0x66, op, r, formSlot(inst.b, form));
              } else {
                fetch(2, inst.b, form);
                a.sseRR(0x66, op, r, 2);
              }
            } else {
              if (!shared) decodedLanes(2, inst.b, bLanes, half);
              a.sseRR(0x66, op, r, 2);
            }
          default:
            if (!shared) decodedLanes(2, inst.b, bLanes, half);
            decodedLanes(4, inst.a, aLanes, half);
            a.sseRR(0x66, mulpd, 4, 2);
            fetch(r, inst.c, 1 + half);
            a.sseRR(0x66, inst.op == IrOp.vuMadd ? addpd : subpd, r, 4);
        }
      }
      vuResult(i);
    }


    late final void Function(int) emitInst;

    // the calculations that only the exit of instruction i needs
    void Function()? deferred(int i) {
      final values = allocation.exitValues[i];
      return values == null ? null : () => values.forEach(emitInst);
    }

    emitInst = (int i) {
      final inst = insts[i];
      at = i;
      final w = inst.type == IrType.i64;
      void binary(void Function(int) op) {
        final dst = registers[i] >= 0 ? registers[i] : R.rax;
        load(dst, inst.a);
        op(dst);
        save(i, dst);
      }

      void compare(int cc) => binary((dst) {
            aluValue(Alu.cmp, dst, inst.b, w: wide(inst.a));
            a.setcc(cc, dst);
            a.movzx8RR(dst, dst);
          });

      void shift(int kind) => binary((dst) {
            final count = constant(inst.b);
            if (count != null) {
              a.shiftRI(kind, dst, count & (w ? 63 : 31), w: w);
            } else {
              load(R.rcx, inst.b);
              a.shiftRCl(kind, dst, w: w);
            }
          });

      void alu(int op) => binary((dst) => aluValue(op, dst, inst.b, w: w));

      switch (inst.op) {
        case IrOp.sext32:
          load(R.rax, inst.a);
          a.movsxdRR(R.rax, R.rax);
          save(i, R.rax);
        case IrOp.zext32 || IrOp.trunc32:
          // a 32-bit move clears the upper half
          final dst = registers[i] >= 0 ? registers[i] : R.rax;
          final c = constant(inst.a), reg = registers[inst.a];
          if (c != null) {
            a.movRI(dst, c & 0xffffffff);
          } else if (reg >= 0) {
            a.movRR(dst, reg);
          } else {
            a.movRM(dst, slot(inst.a));
          }
          save(i, dst);
        case IrOp.constant:
          break; // Constants are materialized at their uses.
        case IrOp.ctxLoad when inst.type == IrType.v128:
          final dst = rawTarget(i);
          loadVector(dst, _ctx(inst.imm));
          decodeAt(i, dst);
        case IrOp.ctxStore when inst.type == IrType.v128:
          storeVector(_ctx(inst.imm), rawSource(inst.a, 0));
        case IrOp.vSplat:
          final image = constant(inst.a);
          if (ymm && image != null) {
            if (needBits(i)) {
              a.vmovdquRL(rawTarget(i), lanes32(image), y: false);
            }
            if (needDecoded(i)) {
              final magnitude = image & 0x7fffffff;
              final decoded = magnitude & 0x7f800000 == 0 ? 0
                  : ((image & 0x80000000) << 32) |
                      ((magnitude << 29) + (896 << 52));
              a.vmovdquRL(claimDecoded(i, 0), ymmLanes64(decoded));
            }
            break;
          }
          final dst = rawTarget(i);
          final source = registers[inst.a];
          if (!ymm || source < 0) load(R.rax, inst.a);
          if (ymm) {
            a.vmovdXR(dst, source < 0 ? R.rax : source);
            a.vpbroadcastdRR(dst, dst, y: false);
          } else {
            a.movdXR(dst, R.rax);
            a.pshufd(dst, dst, 0);
          }
          decodeAt(i, dst);
        case IrOp.vExtract:
          final dst = registers[i] >= 0 ? registers[i] : R.rax;
          final src = home(inst.a, 0);
          if (src == null) {
            a.movRM(dst, vectorSlot(inst.a, inst.imm * 4));
          } else {
            if (inst.imm != 0) rawShuffle(0, src, inst.imm);
            final lane = inst.imm == 0 ? src : 0;
            if (ymm) {
              a.vmovdRX(dst, lane);
            } else {
              a.movdRX(dst, lane);
            }
          }
          save(i, dst);
        case IrOp.vInsert:
          final dst = rawTarget(i);
          fetch(dst, inst.a, 0, keepCopy: false);
          load(R.rax, inst.b);
          if (ymm) {
            a.vexRR(1, 3, 0x22, dst, dst, R.rax, y: false); // VPINSRD
            a.u8(inst.imm);
          } else {
            a.movdXR(1, R.rax);
            if (inst.imm == 0) {
              a.sseRR(0xf3, 0x10, dst, 1); // MOVSS, retaining the upper lanes
            } else {
              a.shiftQI(7, 1, 4 * inst.imm); // PSLLDQ, keeping other lanes zero
              a.sseRL(0x66, pand, dst, laneMask(15 ^ (1 << inst.imm)));
              a.sseRR(0x66, por, dst, 1);
            }
          }
          decodeAt(i, dst);
        case IrOp.vShuffle:
          if (needBits(i)) {
            final dst = rawTarget(i);
            rawShuffle(dst, rawSource(inst.a, 0), inst.imm);
          }
          if (needDecoded(i) && ymm) {
            final dst = claimDecoded(i, 0);
            a.vpermqRR(dst, ymmSource(inst.a, 0), inst.imm);
          } else if (needDecoded(i)) {
            for (var half = 0; half < 2; half++) {
              decodedLanes(claimDecoded(i, half), inst.a, inst.imm, half,
                  keepCopy: false);
            }
          }
        case IrOp.vBlend:
          if (needBits(i)) {
            final dst = rawTarget(i);
            final left = rawSource(inst.a, 0);
            final right = rawSource(inst.b, 1);
            if (ymm) {
              a.vpblenddRR(dst, left, right, inst.imm);
            } else {
              switch (inst.imm) {
                case 0 || 15:
                  a.movdqaRR(dst, inst.imm == 0 ? left : right);
                case 1 || 14:
                  a.movdqaRR(dst, inst.imm == 1 ? left : right);
                  a.sseRR(0xf3, 0x10, dst, inst.imm == 1 ? right : left);
                case 3 || 12:
                  a.movdqaRR(dst, inst.imm == 12 ? left : right);
                  a.shufps(dst, inst.imm == 12 ? right : left, 0xe4);
                default:
                  a.movdqaRR(dst, right);
                  a.sseRR(0x66, pxor, dst, left);
                  a.sseRL(0x66, pand, dst, laneMask(inst.imm));
                  a.sseRR(0x66, pxor, dst, left);
              }
            }
          }
          if (needDecoded(i) && ymm) {
            var mask = 0;
            for (var lane = 0; lane < 4; lane++) {
              if (inst.imm & (1 << lane) != 0) mask |= 3 << (2 * lane);
            }
            final dst = claimDecoded(i, 0);
            a.vpblenddRR(dst, ymmSource(inst.a, 0), ymmSource(inst.b, 1),
                mask, y: true);
          } else if (needDecoded(i)) {
            for (var half = 0; half < 2; half++) {
              final (low, high) = switch ((inst.imm >> 2 * half) & 3) {
                0 => (inst.a, inst.a),
                1 => (inst.b, inst.a),
                2 => (inst.a, inst.b),
                _ => (inst.b, inst.b),
              };
              final dst = claimDecoded(i, half);
              fetch(dst, low, 1 + half, keepCopy: false);
              if (low != high) shufpdForm(dst, high, 1 + half, 2);
            }
          }
        case IrOp.vuAdd ||
              IrOp.vuSub ||
              IrOp.vuMul ||
              IrOp.vuMadd ||
              IrOp.vuMsub:
          if (ymm) {
            arithmeticYmm(i);
          } else {
            vuArithmetic(i);
          }
        case IrOp.vuMac:
          if (lastFlagUse[inst.a] == inst.a + 1) break;
          final dst = registers[i] >= 0 ? registers[i] : R.rax;
          a.movRM(dst, flagSlot(inst.a));
          save(i, dst);
        case IrOp.vuItof when single:
          a.vexRR(0, 1, 0x5b, 0, 0, rawSource(inst.a, 0), y: false); // VCVTDQ2PS
          if (inst.imm != 0) {
            a.vexRL(0, 1, 0x59, 0, 0, lanes32((127 - inst.imm) << 23),
                y: false);
          }
          vsave(i, 0);
        case IrOp.vuItof:
          if (ymm) {
            a.vcvtdq2pdRR(0, rawSource(inst.a, 0));
            if (inst.imm != 0) {
              a.vexRL(1, 1, 0x59, 0, 0, ymmLanes64((1023 - inst.imm) << 52));
            }
            resultYmm(i);
            break;
          }
          vload(0, inst.a);
          a.pshufd(1, 0, 0x0e);
          a.cvtdq2pd(0, 0);
          a.cvtdq2pd(1, 1);
          if (inst.imm != 0) {
            final scale = lanes64((1023 - inst.imm) << 52);
            a.sseRL(0x66, 0x59, 0, scale); // MULPD
            a.sseRL(0x66, 0x59, 1, scale);
          }
          vuResult(i);
        case IrOp.vuFtoi when single:
          final src = rawSource(inst.a, 1);
          var scaled = src;
          if (inst.imm != 0) {
            a.vexRL(0, 1, 0x59, scaled = 0, src,
                lanes32((127 + inst.imm) << 23), y: false);
          }
          a.vexRR(2, 1, 0x5b, 0, 0, scaled, y: false); // VCVTTPS2DQ
          // A value out of range gives 0x80000000, which the complement of
          // the sign mask turns into 0x7fffffff for a positive one.
          a.vexRL(1, 1, pcmpeqd, 2, 0, lanes32(0x80000000), y: false);
          a.vshiftDI(4, 3, src, 31, y: false);
          a.vpandnRR(2, 3, 2, y: false);
          a.vpxorRR(0, 0, 2, y: false);
          vsave(i, 0);
        case IrOp.vuFtoi:
          if (ymm) {
            final src = ymmSource(inst.a, 0);
            final int scaled;
            if (inst.imm != 0) {
              a.vexRL(1, 1, 0x59, 0, src,
                  ymmLanes64((1023 + inst.imm) << 52));
              scaled = 0;
            } else {
              scaled = src;
            }
            a.vmovdquRL(1, ymmLanes64((1023 + 31) << 52));
            a.vcmppdRR(1, 1, scaled, 2);
            gatherWords(1, 1, 2, 0x88);
            a.vcvttpd2dqRR(0, scaled);
            a.vpxorRR(0, 0, 1, y: false);
            vsave(i, 0);
            decodeAt(i, 0);
            break;
          }
          for (var half = 0; half < 2; half++) {
            fetch(half, inst.a, 1 + half);
            if (inst.imm != 0) {
              a.sseRL(0x66, 0x59, half, lanes64((1023 + inst.imm) << 52));
            }
            // 2^31 and above give 0x80000000, which the mask turns into
            // 0x7fffffff
            a.movdqaRL(2, lanes64((1023 + 31) << 52));
            a.cmppd(2, half, 2);
            a.cvttpd2dq(half, half);
            a.pshufd(2, 2, 0x08);
            a.sseRR(0x66, pxor, half, 2);
          }
          a.punpcklqdq(0, 1);
          vsave(i, 0);
          decodeAt(i, 0);
        case IrOp.vuMax || IrOp.vuMin when single:
          // Flipping the magnitude of a negative image sorts the images as
          // signed integers.
          final x = rawSource(inst.a, 0), y = rawSource(inst.b, 1);
          for (final (key, image) in [(2, x), (3, y)]) {
            a.vshiftDI(4, key, image, 31, y: false);
            a.vshiftDI(2, key, key, 1, y: false);
            a.vpxorRR(key, key, image, y: false);
          }
          final max = inst.op == IrOp.vuMax;
          a.vpcmpgtdRR(2, max ? 3 : 2, max ? 2 : 3, y: false);
          a.vexRR(1, 3, 0x4c, 0, x, y, y: false); // VPBLENDVB
          a.u8(2 << 4);
          vsave(i, 0);
        case IrOp.vuMax || IrOp.vuMin:
          vload(0, inst.a);
          vload(1, inst.b);
          imageKey(2, 0, 4);
          imageKey(3, 1, 4);
          // the lanes that take b
          final take = inst.op == IrOp.vuMax ? 3 : 2;
          rawBinary(pcmpgtd, take, take == 3 ? 2 : 3);
          moveVector(4, take);
          rawBinary(pand, 4, 1);
          rawBinary(pandn, take, 0);
          rawBinary(por, take, 4);
          vsave(i, take);
          decodeAt(i, take);
        case IrOp.vuClip:
          final dst = registers[i] >= 0 ? registers[i] : R.rax;
          vload(0, inst.a);
          vload(1, inst.b);
          rawShuffle(1, 1, 0xff);
          moveVector(2, 1);
          rawConstant(pand, 2, lanes32(0x7fffffff));
          moveVector(3, 1);
          rawConstant(pand, 3, lanes32(0x7f800000));
          rawConstant(pcmpeqd, 3, lanes32(0));
          rawBinary(pandn, 3, 2);
          imageKey(2, 0, 4);
          rawBinary(pxor, 4, 4);
          rawBinary(psubd, 4, 3);
          moveVector(5, 2);
          rawBinary(pcmpgtd, 5, 3);
          rawBinary(pcmpgtd, 4, 2);
          // above and below interleaved by lane
          moveVector(1, 5);
          rawBinary(0x62, 1, 4); // PUNPCKLDQ
          rawBinary(0x6a, 5, 4); // PUNPCKHDQ
          if (ymm) {
            a.vmovmskps(dst, 1);
            a.vmovmskps(R.rcx, 5);
          } else {
            a.movmskps(dst, 1);
            a.movmskps(R.rcx, 5);
          }
          a.aluRI(Alu.and, R.rcx, 3);
          a.shiftRI(Shift.shl, R.rcx, 4);
          a.aluRR(Alu.or, dst, R.rcx);
          save(i, dst);
        case IrOp.ctxLoad:
          final dst = registers[i] >= 0 ? registers[i] : R.rax;
          a.movRM(dst, _ctx(inst.imm), w: w);
          save(i, dst);
        case IrOp.ctxStore:
          final value = constant(inst.a), reg = registers[inst.a];
          if (value != null && !w) {
            a.movMI(_ctx(inst.imm), value);
          } else if (reg >= 0) {
            a.movMR(_ctx(inst.imm), reg, w: w);
          } else {
            load(R.rax, inst.a);
            a.movMR(_ctx(inst.imm), R.rax, w: w);
          }
        case IrOp.add:
          final dst = registers[i], x = registers[inst.a], y = registers[inst.b];
          final c = constant(inst.b);
          if (dst >= 0 && x >= 0 && dst != x && c != null && immediate(c, w)) {
            a.lea(dst, Mem(x, disp: c), w: w);
          } else if (dst >= 0 && x >= 0 && dst != x && c == null && y >= 0) {
            a.lea(dst, Mem(x, index: y), w: w);
          } else {
            alu(Alu.add);
          }
        case IrOp.sub:
          alu(Alu.sub);
        case IrOp.and:
          if (fused[i] >= 0) break;
          final dst = registers[i], x = registers[inst.a];
          if (dst >= 0 && x >= 0 && constant(inst.b) == 0xffff) {
            a.movzx16RR(dst, x);
          } else {
            alu(Alu.and);
          }
        case IrOp.or:
          alu(Alu.or);
        case IrOp.xor:
          alu(Alu.xor);
        case IrOp.mul:
          binary((dst) {
            final c = constant(inst.b), reg = registers[inst.b];
            if (c != null && immediate(c, w)) {
              a.imulRI(dst, c, w: w);
            } else if (c != null) {
              load(R.rcx, inst.b);
              a.imulRR(dst, R.rcx, w: w);
            } else if (reg >= 0) {
              a.imulRR(dst, reg, w: w);
            } else {
              a.imulRM(dst, slot(inst.b), w: w);
            }
          });
        case IrOp.divS || IrOp.divU || IrOp.remS || IrOp.remU:
          final signed = inst.op == IrOp.divS || inst.op == IrOp.remS;
          final remainder = inst.op == IrOp.remS || inst.op == IrOp.remU;
          final zeroDivisor = label(), normal = label(), done = label();
          load(R.rcx, inst.b);
          load(R.rax, inst.a);
          a.aluRI(Alu.cmp, R.rcx, 0, w: w);
          a.jcc(Cc.e, zeroDivisor);
          if (signed) {
            // x86 IDIV also traps on MIN / -1. That guest-visible result
            // wraps to MIN with a zero remainder under our IR contract.
            a.aluRI(Alu.cmp, R.rcx, -1, w: w);
            a.jcc(Cc.ne, normal);
            if (w) {
              a.movRI64(R.rdx, -0x8000000000000000);
              a.aluRR(Alu.cmp, R.rax, R.rdx, w: true);
            } else {
              a.aluRI(Alu.cmp, R.rax, 0x80000000);
            }
            a.jcc(Cc.ne, normal);
            a.movRI(R.rdx, 0);
            a.jmp(done);
          }
          a.bind(normal);
          if (signed) {
            a.signExtendDiv(w: w);
          } else {
            a.movRI(R.rdx, 0);
          }
          a.divR(R.rcx, signed: signed, w: w);
          a.jmp(done);
          a.bind(zeroDivisor);
          a.movRI(R.rax, 0);
          a.movRI(R.rdx, 0);
          a.bind(done);
          save(i, remainder ? R.rdx : R.rax);
        case IrOp.mulHiS || IrOp.mulHiU:
          load(R.rax, inst.a);
          if (registers[inst.b] >= 0 || constant(inst.b) != null) {
            load(R.rcx, inst.b);
            inst.op == IrOp.mulHiS
                ? a.imul1R(R.rcx, w: w)
                : a.mul1R(R.rcx, w: w);
          } else {
            inst.op == IrOp.mulHiS
                ? a.imul1M(slot(inst.b), w: w)
                : a.mul1M(slot(inst.b), w: w);
          }
          save(i, R.rdx);
        case IrOp.shl:
          shift(Shift.shl);
        case IrOp.shrU:
          shift(Shift.shr);
        case IrOp.shrS:
          shift(Shift.sar);
        case IrOp.eq:
          if (fused[i] < 0) compare(Cc.e);
        case IrOp.ne:
          if (fused[i] < 0) compare(Cc.ne);
        case IrOp.ltS:
          if (fused[i] < 0) compare(Cc.l);
        case IrOp.ltU:
          if (fused[i] < 0) compare(Cc.b);
        case IrOp.select:
          // Compare before reusing a dying arm. MOVs preserve the flags.
          final cc = condition(inst.a);
          final dst = registers[i] >= 0 ? registers[i] : R.rax;
          final reuseFalse = registers[inst.c] == dst;
          load(dst, reuseFalse ? inst.c : inst.b);
          final other = reuseFalse ? inst.b : inst.c;
          final selectCc = reuseFalse ? cc : cc ^ 1;
          final reg = registers[other];
          if (constant(other) == null && reg >= 0) {
            a.cmovRR(selectCc, dst, reg, w: w);
          } else if (constant(other) == null) {
            a.cmovRM(selectCc, dst, slot(other), w: w);
          } else {
            load(R.rcx, other);
            a.cmovRR(selectCc, dst, R.rcx, w: w);
          }
          save(i, dst);
        case IrOp.sext8:
          if (registers[inst.a] >= 0 || constant(inst.a) != null) {
            load(R.rax, inst.a);
            a.movsx8RR(R.rax, R.rax, w: w);
          } else {
            a.movsx8RM(R.rax, slot(inst.a), w: w);
          }
          save(i, R.rax);
        case IrOp.sext16:
          if (registers[inst.a] >= 0 || constant(inst.a) != null) {
            load(R.rax, inst.a);
            a.movsx16RR(R.rax, R.rax, w: w);
          } else {
            a.movsx16RM(R.rax, slot(inst.a), w: w);
          }
          save(i, R.rax);
        case IrOp.zext8:
          if (registers[inst.a] >= 0 || constant(inst.a) != null) {
            load(R.rax, inst.a);
            a.movzx8RR(R.rax, R.rax);
          } else {
            a.movzx8RM(R.rax, slot(inst.a));
          }
          save(i, R.rax);
        case IrOp.zext16:
          if (registers[inst.a] >= 0 || constant(inst.a) != null) {
            load(R.rax, inst.a);
            a.movzx16RR(R.rax, R.rax);
          } else {
            a.movzx16RM(R.rax, slot(inst.a));
          }
          save(i, R.rax);
        case IrOp.load when inst.local:
          final mem = localAccess(inst);
          if (inst.type == IrType.v128) {
            final dst = rawTarget(i);
            loadVector(dst, mem);
            decodeAt(i, dst);
          } else {
            final dst = registers[i] >= 0 ? registers[i] : R.rax;
            a.movRM(dst, mem);
            save(i, dst);
          }
        case IrOp.store when inst.local:
          final mem = localAccess(inst);
          if (inst.type == IrType.v128) {
            storeVector(mem, rawSource(inst.b, 0));
          } else {
            final reg = registers[inst.b];
            if (reg < 0) load(R.rax, inst.b);
            a.movMR(mem, reg >= 0 ? reg : R.rax);
          }
        case IrOp.load when inst.type == IrType.v128:
          // the callbacks read the words into the slot
          final done = label();
          final (spill, reload) = homeCallSaves();
          late final int dst;
          final slow = inst.exit >= 0
              ? sideExit(block.exits[inst.exit], fault: true, prepare: deferred(i))
              : stub(() {
                  spill();
                  a.movMR(_scratch(0), R.rax);
                  for (var k = 0; k < 4; k++) {
                    a.movRM(arg0, _scratch(0));
                    if (k != 0) a.aluRI(Alu.add, arg0, 4 * k);
                    a.movRI(arg1, 4);
                    a.movRI(arg2, 0);
                    a.movRI64(R.rax, env.readFn);
                    hostCall();
                    a.movMR(vectorSlot(i, 4 * k), R.rax);
                  }
                  reload();
                  loadVector(dst, vectorSlot(i));
                  a.jmp(done);
                });
          dst = rawTarget(i);
          load(R.rax, inst.a);
          lookup(env.readTableOffset);
          a.testRR64(R.rdx, R.rdx);
          a.jcc(Cc.e, slow);
          a.aluRI(Alu.and, R.rcx, (1 << env.pageShift) - 1);
          loadVector(dst, Mem(R.rdx, index: R.rcx));
          a.bind(done);
          decodeAt(i, dst);
        case IrOp.store when insts[inst.b].type == IrType.v128:
          final done = label();
          // the value is fetched before the jump, so both ways keep the
          // same homes
          final src = rawSource(inst.b, 0);
          final (spill, reload) = homeCallSaves();
          final slow = inst.exit >= 0
              ? sideExit(block.exits[inst.exit], fault: true, prepare: deferred(i))
              : stub(() {
                  spill();
                  storeVector(vectorSlot(inst.b), src);
                  a.movMR(_scratch(0), R.rax);
                  for (var k = 0; k < 4; k++) {
                    a.movRM(arg0, _scratch(0));
                    if (k != 0) a.aluRI(Alu.add, arg0, 4 * k);
                    a.movRM(arg1, vectorSlot(inst.b, 4 * k));
                    a.movRI(arg2, 4);
                    a.movRI64(R.rax, env.writeFn);
                    hostCall();
                  }
                  reload();
                  a.jmp(done);
                });
          load(R.rax, inst.a);
          lookup(env.writeTableOffset);
          a.testRR64(R.rdx, R.rdx);
          a.jcc(Cc.e, slow);
          a.aluRI(Alu.and, R.rcx, (1 << env.pageShift) - 1);
          storeVector(Mem(R.rdx, index: R.rcx), src);
          a.bind(done);
        case IrOp.load:
          final done = label();
          final (spill, reload) = homeCallSaves();
          // A plain word goes straight to the register of the value.
          final direct = registers[i] >= 0 &&
              inst.endian == IrEndian.little &&
              (inst.imm == 8 || inst.imm == 4 && !(w && inst.aux != 0));
          final dst = direct ? registers[i] : R.rax;
          final slow = inst.exit >= 0
              ? sideExit(block.exits[inst.exit], fault: true, prepare: deferred(i))
              : stub(() {
                  spill();
                  readCallback(inst);
                  reload();
                  if (direct) a.movRR(dst, R.rax, w: true);
                  a.jmp(done);
                });
          load(R.rax, inst.a);
          final Mem m;
          final address = wide(inst.a) ? null : constant(inst.a);
          if (inst.translation >= 0) {
            if (address != null) {
              m = constTranslatedLookup(inst, address, env.readTableOffset, slow);
            } else {
              translatedLookup(inst, env.readTableOffset, slow);
              a.aluRI(Alu.and, R.rcx, (1 << env.pageShift) - 1);
              m = Mem(R.rdx, index: R.rcx);
            }
          } else if (address != null) {
            // The page and the offset are known when the code is generated.
            final mapped = address.toUnsigned(32) & env.addrMask;
            a.movRM64(R.rdx,
                Mem(R.rbx, disp: env.readTableOffset + 8 * (mapped >>> env.pageShift)));
            a.testRR64(R.rdx, R.rdx);
            a.jcc(Cc.e, slow);
            m = Mem(R.rdx, disp: mapped & ((1 << env.pageShift) - 1));
          } else {
            lookup(env.readTableOffset);
            a.testRR64(R.rdx, R.rdx);
            a.jcc(Cc.e, slow);
            a.aluRI(Alu.and, R.rcx, (1 << env.pageShift) - 1);
            m = Mem(R.rdx, index: R.rcx);
          }
          switch (inst.imm) {
            case 1:
              a.movzx8RM(R.rax, m);
            case 2:
              a.movzx16RM(R.rax, m);
            case 4:
              a.movRM(dst, m);
            case 8:
              a.movRM64(dst, m);
          }
          a.bind(done);
          if (!direct) {
            finishLoad(inst);
            save(i, R.rax);
          }
        case IrOp.store:
          final done = label();
          final (spill, reload) = homeCallSaves();
          final slow = inst.exit >= 0
              ? sideExit(block.exits[inst.exit], fault: true, prepare: deferred(i))
              : stub(() {
                  spill();
                  writeCallback(inst);
                  reload();
                  a.jmp(done);
                });
          load(R.rax, inst.a);
          final Mem m;
          final address = wide(inst.a) ? null : constant(inst.a);
          if (inst.translation >= 0) {
            if (address != null) {
              m = constTranslatedLookup(inst, address, env.writeTableOffset, slow);
            } else {
              translatedLookup(inst, env.writeTableOffset, slow);
              a.aluRI(Alu.and, R.rcx, (1 << env.pageShift) - 1);
              m = Mem(R.rdx, index: R.rcx);
            }
          } else if (address != null) {
            final mapped = address.toUnsigned(32) & env.addrMask;
            a.movRM64(R.rdx,
                Mem(R.rbx, disp: env.writeTableOffset + 8 * (mapped >>> env.pageShift)));
            a.testRR64(R.rdx, R.rdx);
            a.jcc(Cc.e, slow);
            m = Mem(R.rdx, disp: mapped & ((1 << env.pageShift) - 1));
          } else {
            lookup(env.writeTableOffset);
            a.testRR64(R.rdx, R.rdx);
            a.jcc(Cc.e, slow);
            a.aluRI(Alu.and, R.rcx, (1 << env.pageShift) - 1);
            m = Mem(R.rdx, index: R.rcx);
          }
          final direct = registers[inst.b] >= 0 &&
              inst.endian == IrEndian.little && inst.imm >= 4;
          final value = direct ? registers[inst.b] : R.rax;
          if (!direct) {
            load(R.rax, inst.b);
            swap(R.rax, inst.imm, inst.endian);
          }
          switch (inst.imm) {
            case 1:
              a.mov8MR(m, R.rax);
            case 2:
              a.mov16MR(m, R.rax);
            case 4:
              a.movMR(m, value);
            case 8:
              a.movMR(m, value, w: true);
          }
          a.bind(done);
        case IrOp.floatAdd || IrOp.floatSub || IrOp.floatMul || IrOp.floatDiv:
          load(R.rax, inst.a);
          load(R.rcx, inst.b);
          final op = switch (inst.op) {
            IrOp.floatAdd => 0x58,
            IrOp.floatSub => 0x5c,
            IrOp.floatMul => 0x59,
            _ => 0x5e,
          };
          if (ymm) {
            fromDoubleBits(0, R.rax, w);
            fromDoubleBits(1, R.rcx, w);
            a.vexRR(w || !single ? 3 : 2, 1, op, 0, 0, 1, y: false);
            toDoubleBits(0, w);
          } else {
            a.floatBinary(op, wide: w);
          }
          save(i, R.rax);
        case IrOp.floatSqrt:
          load(R.rax, inst.a);
          if (ymm) {
            fromDoubleBits(0, R.rax, w);
            a.vexRR(w || !single ? 3 : 2, 1, 0x51, 0, 0, 0, y: false);
            toDoubleBits(0, w);
          } else {
            a.floatSqrt(wide: w);
          }
          save(i, R.rax);
        case IrOp.floatConvert:
          load(R.rax, inst.a);
          if (ymm) {
            a.vmovdXR(0, R.rax, wide: wide(inst.a));
            a.vexRR(w ? 2 : 3, 1, 0x5a, 0, 0, 0, y: false);
            a.vmovdRX(R.rax, 0, wide: w);
          } else {
            a.floatConvert(fromWide: wide(inst.a));
          }
          save(i, R.rax);
        case IrOp.floatToInt:
          load(R.rax, inst.a);
          final truncate = inst.imm == 1;
          if (ymm) {
            fromDoubleBits(0, R.rax, wide(inst.a));
            a.vexRR(wide(inst.a) || !single ? 3 : 2, 1, truncate ? 0x2c : 0x2d, R.rax, 0, 0, y: false);
          } else {
            a.floatToInt(wide: wide(inst.a), truncate: truncate);
          }
          save(i, R.rax);
        case IrOp.call:
          if (!win64 || ymm) spillAndForgetHomes();
          load(arg0, inst.a);
          load(arg1, inst.b);
          load(arg2, inst.c);
          a.movRI64(R.rax, env.helperFn(inst.imm));
          hostCall();
          save(i, R.rax);
        case IrOp.exitIf:
          final e = block.exits[inst.aux];
          // Scalar-only exits can share a stub. Vector homes can differ
          // between the conditions that branch to the same IR exit.
          final values = allocation.exitValues[i];
          final l = values != null
              ? sideExit(e, prepare: deferred(i))
              : vectorExits[inst.aux]
                  ? sideExit(e)
                  : exitStubs[inst.aux] ??= sideExit(e);
          jumpOnCondition(inst.a, l, whenTrue: true);
        case IrOp.guardMapped:
          final l = sideExit(block.exits[inst.aux], fault: true);
          load(R.rax, inst.a);
          lookup(inst.imm != 0 ? env.writeTableOffset : env.readTableOffset);
          a.testRR64(R.rdx, R.rdx);
          a.jcc(Cc.e, l);
      }
    };

    for (var i = 0; i < insts.length; i++) {
      if (allocation.exitOwners[i] < 0) emitInst(i);
    }

    // jumps to the block (pc, tag) through its link slot

    switch (block.term) {
      case IrJump(:final pc, :final tag):
        linkTo(pc, tag);
      case IrBranch t:
        final notTaken = label();
        jumpOnCondition(t.cond.index, notTaken, whenTrue: false);
        linkTo(t.pcTrue, t.tagTrue);
        a.bind(notTaken);
        linkTo(t.pcFalse, t.tagFalse);
      case IrJumpDyn(pc: final v, :final tag):
        leaveVectorCode();
        final miss = stub(() {
          a.movMR(_ctx(JitCtx.exitPc), R.rax);
          a.movMI(_ctx(JitCtx.exitTag), tag);
          a.movRI(R.rax, JitReason.miss);
          a.jmpAbs(env.exitStub, base);
        });
        final way1 = label();
        load(R.rax, v.index);
        a.movRR(R.rcx, R.rax);
        a.shiftRI(Shift.shr, R.rcx, DynTable.pcShift);
        if (tag != 0) a.aluRI(Alu.xor, R.rcx, tag);
        a.aluRI(Alu.and, R.rcx, DynTable.sets - 1);
        a.shiftRI(Shift.shl, R.rcx, DynTable.setBits);
        a.aluRM(Alu.cmp, R.rax, Mem(R.rbx, index: R.rcx, disp: env.dynOffset));
        a.jcc(Cc.ne, way1);
        a.aluMI(Alu.cmp, Mem(R.rbx, index: R.rcx, disp: env.dynOffset + 4), tag);
        a.jcc(Cc.ne, way1);
        a.movRM64(R.rdx, Mem(R.rbx, index: R.rcx, disp: env.dynOffset + 8));
        a.testRR64(R.rdx, R.rdx);
        a.jcc(Cc.e, way1);
        a.jmpR(R.rdx);
        a.bind(way1);
        a.aluRM(Alu.cmp, R.rax, Mem(R.rbx, index: R.rcx, disp: env.dynOffset + 16));
        a.jcc(Cc.ne, miss);
        a.aluMI(Alu.cmp, Mem(R.rbx, index: R.rcx, disp: env.dynOffset + 20), tag);
        a.jcc(Cc.ne, miss);
        a.movRM64(R.rdx, Mem(R.rbx, index: R.rcx, disp: env.dynOffset + 24));
        a.testRR64(R.rdx, R.rdx);
        a.jcc(Cc.e, miss);
        a.jmpR(R.rdx);
      case IrExitTerm(:final exit) when function:
        exitStores(exit.stores, exitHomes(exit));
        leaveVectorCode();
        if (win64) {
          for (var h = 0; h < _homes; h++) {
            loadVector(_firstHome + h, Mem(R.rsp, disp: _homeSave + 16 * h));
          }
        }
        a.aluRI(Alu.add, R.rsp, frame, w: true);
        a.movRI(R.rax, 0);
        a.ret();
      case IrExitTerm(:final exit):
        exitTo(
          exit.reason,
          exit.pc,
          exit.tag,
          refund: exit.refund(block.cost),
          stores: exit.stores,
          linked: exit.link,
          homes: exitHomes(exit),
        );
    }

    for (var i = 0; i < stubs.length; i++) {
      stubs[i]();
    }
    if (pool.isNotEmpty) {
      while (a.offset & 15 != 0) {
        a.u8(0xcc);
      }
      for (final (l, w) in pool.values) {
        a.bind(l);
        for (final x in w) {
          a.u32(x);
        }
      }
    }
    a.link(labels);
    return a.bytes;
  }

  /// the dynamic table index of (pc, tag), as computed by the code above
  static int dynIndex(int pc, int tag) => DynTable.index(pc, tag);
}
