import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../util/int.dart';

/// These SH-4 blocks require a coherent cache. Unmapped or unaligned memory
/// accesses, exceptions and mode changes exit before effects so the CPU can
/// interpret the instruction.
///
/// With the MMU enabled, P0 reads and instruction fetches use one translation
/// table, and writes use another. Both tables have a direct window for P1 and
/// P2. The CPU fills them from successful TLB translations into main RAM. P0
/// blocks stay within one page and guard physical code. Missing entries cause
/// exits, and remapping retires the block. Tags include FPSCR.SZ, FPSCR.PR,
/// SR.FD and MMU state, plus user mode and the address space key when the MMU
/// is enabled.
final class Sh4Translator {
  static const regs = JitCtx.user;
  static const sr = regs + 16, gbr = sr + 1, pr = sr + 2;
  static const mach = sr + 3, macl = sr + 4, fpul = sr + 5, fpscr = sr + 6;
  static const fr = sr + 7, xf = fr + 16;
  static const vbr = xf + 16, ssr = vbr + 1, spc = vbr + 2;
  static const sgr = vbr + 3, dbr = vbr + 4;

  /// The registers R0 to R7 of the bank that SR does not select.
  static const bank = vbr + 5;

  /// The priority of the highest pending interrupt, 16 for NMI, which the
  /// host writes before a run; it does not change while compiled code runs.
  static const pendingLevel = bank + 8, ctxWords = pendingLevel + 1;
  static const interpret = JitReason.user;

  /// Exits at a load or a store whose page has no slot, with the address
  /// in [JitCtx.faultAddr]; the host checks it for a TLB miss.
  static const readFault = JitReason.user + 1, writeFault = JitReason.user + 2;

  /// Exits after RTE and its NOP slot, which the block counts; the host
  /// restores SR from SSR and the PC from SPC.
  static const exceptionReturn = JitReason.user + 3;
  static const tagSize = 1, tagDouble = 2, tagFpuDisabled = 4, tagMmu = 8;
  static const tagUser = 16, tagSpaceShift = 5;

  /// User-mode blocks may store to the store queues: MMUCR.SQMD is clear.
  static const tagUserQueue = 1 << 14;

  /// The untranslated window of the translation tables: P1 and P2.
  static const directStart = 0x80000000, directEnd = 0xc0000000;

  /// Guest page holding the store queues. Store-queue stores are redirected
  /// here; the reserved area 7 page that it shadows is not used by software.
  /// The P1 address lies in the direct window of the translation tables, so
  /// the redirected stores also skip the tables with the MMU on.
  static const queueAlias = 0x9ffff000;

  /// The block tag for the given status and FPU status registers.
  static int tagOf(int status, int floatStatus, {bool mmu = false}) =>
      ((floatStatus >> 20).mask1) |
      ((floatStatus >> 18) & 2) |
      ((status >> 13) & 4) |
      (mmu ? tagMmu : 0);

  /// The block tag with the MMU on, for user mode or the privileged mode and
  /// the 9-bit address space key: 256 when MMUCR.SV shares privileged
  /// accesses, otherwise PTEH.ASID. In user mode, [queue] tells that the
  /// store queues accept stores.
  static int mmuTag(int status, int floatStatus,
          {required bool user, required int space, bool queue = false}) =>
      tagOf(status, floatStatus, mmu: true) |
      (user ? tagUser | (queue ? tagUserQueue : 0) : 0) |
      (space << tagSpaceShift);

  /// The translation key for accesses under [tag]: bit 11 is always set,
  /// bit 10 marks user mode and bits 0 to 8 hold the address space key.
  static int keyBits(int tag) =>
      0x800 |
      (tag & tagUser != 0 ? 0x400 : 0) |
      ((tag >>> tagSpaceShift).mask9);

  /// Whether an address is in the untranslated P1 or P2 area.
  static bool untranslated(int address) =>
      address >= 0x80000000 && address < 0xc0000000;

  final int? Function(int) fetch;
  final void Function(int) protect;

  /// The physical page of a P0 code address under a tag, or null when the
  /// read table lacks it.
  final int? Function(int address, int tag) codePage;

  /// The runtime's read and write translation tables.
  final int readTable, writeTable;

  /// Helper id for FPU arithmetic, called with the opcode and its PC. It
  /// returns 0 on completion or nonzero when the CPU must interpret it.
  final int fpuHelper;

  /// Helper id for PREF, called with the address. It transfers a store
  /// queue and returns 0, or nonzero when the CPU must interpret it.
  final int prefetchHelper;

  /// Helper ids for a CCN register read, called with the address, and a
  /// write, called with the address and the value, or -1.
  final int registerReadHelper, registerWriteHelper;

  /// Helper id for LDTLB, or -1.
  final int loadTlbHelper;

  /// The value of a context word at the entry of the block being
  /// translated, or null when it is unknown.
  final int? Function(int word) entryValue;
  final int maxInstructions;
  Sh4Translator(
      {required this.fetch,
      required this.protect,
      this.codePage = _noPage,
      this.readTable = 0,
      this.writeTable = 1,
      required this.fpuHelper,
      required this.prefetchHelper,
      this.registerReadHelper = -1,
      this.registerWriteHelper = -1,
      this.loadTlbHelper = -1,
      this.entryValue = _noValue,
      this.maxInstructions = 64});

  static int? _noPage(int _, int __) => null;
  static int? _noValue(int _) => null;

  /// Whether a CCN register access has no side effect beyond the register
  /// and leaves the block's tag unchanged.
  static bool plainRegister(int address, {required bool write}) {
    final offset = address - 0xff000000;
    // PTEL, TTB, TEA and PTEA; reads also PTEH, MMUCR, TRA, EXPEVT and INTEVT.
    return write
        ? const [4, 8, 12, 52].contains(offset)
        : const [0, 4, 8, 12, 16, 32, 36, 40, 52].contains(offset);
  }

  late IrBuilder b;
  final values = <int, IrValue>{};
  final _guarded = <int>{};
  // The context words the block has assigned so far.
  final _written = <int>{};
  final _constants = <int, int>{};
  // The translations of the virtual addresses of loads and stores.
  final _reads = <int, IrTranslation>{}, _writes = <int, IrTranslation>{};
  int spent = 0, tag = 0;

  // FPSCR.PR after an LDS to FPSCR, which ends the block.
  IrValue? _precision;

  // The virtual and physical pages of a P0 block, or -1.
  int _page = -1, _physicalPage = -1;

  IrExit _fault(IrExit exit, {required bool write}) =>
      IrExit(write ? writeFault : readFault, exit.pc,
          tag: exit.tag, spent: exit.spent, stores: exit.stores);

  IrValue c(int x) {
    final value = b.c32(x.mask32);
    _constants[value.index] = x.mask32;
    return value;
  }

  IrValue get(int word) => values[word] ??= b.ctxLoad(word);

  /// The translation of an address checked for a load or a store, if any.
  IrTranslation? via(IrValue address, {bool write = false}) =>
      (write ? _writes : _reads)[address.index];
  void put(int word, IrValue value) {
    _written.add(word);
    values[word] = value;
  }

  IrValue r(int n) => get(regs + n);
  void setR(int n, IrValue value) => put(regs + n, value);
  IrValue get t => b.and(get(sr), c(1));
  void setT(IrValue value) => put(sr, b.or(b.and(get(sr), c(~1)), value));
  IrExit snapshot(int pc, int clocks) => IrExit(interpret, pc,
      tag: tag,
      spent: clocks,
      stores: [for (final e in values.entries) (e.key, e.value)]);

  void flush() {
    for (final e in values.entries) {
      b.ctxStore(e.key, e.value);
    }
  }

  /// The physical address of the instruction at [at], or null outside the
  /// code the block may hold.
  int? _codeAddress(int at) {
    if (tag & tagMmu == 0) return at;
    if (_physicalPage >= 0) {
      return at & 0xfffff000 == _page ? _physicalPage | (at.mask12) : null;
    }
    return tag & tagUser == 0 && untranslated(at) ? at : null;
  }

  /// The instruction word at [at], or null outside the block's code.
  int? fetchAt(int at) {
    final address = _codeAddress(at);
    return address == null ? null : fetch(address);
  }

  bool guard(int at) {
    final aligned = at & ~3;
    if (_guarded.contains(aligned)) return true;
    final lo = fetchAt(aligned), hi = fetchAt((aligned + 2).mask32);
    if (hi == null || lo == null) return false;
    _guarded.add(aligned);
    final physical = _codeAddress(aligned)!;
    b.guard(physical, (hi << 16) | lo);
    protect(physical);
    return true;
  }

  IrBlock? translate(int pc, {int tag = 0}) {
    this.tag = tag;
    values.clear();
    _constants.clear();
    _guarded.clear();
    _written.clear();
    _precision = null;
    _reads.clear();
    _writes.clear();
    spent = 0;
    b = IrBuilder(pc, tag: tag);
    _page = _physicalPage = -1;
    if (tag & tagMmu != 0 && pc < 0x80000000) {
      final physical = codePage(pc, tag);
      if (physical == null) return null;
      _page = pc & 0xfffff000;
      _physicalPage = physical;
      // A missing slot leaves for the CPU, which refills it.
      b.load(2, c(pc),
          unmapped: IrExit(interpret, pc, tag: tag, spent: 0),
          translation: IrTranslation(readTable, keyBits(tag)));
    }
    var at = pc;
    var count = 0;
    for (; count < maxInstructions; count++) {
      final op = fetchAt(at);
      if (op == null) break;
      if (branch(op)) {
        final kind = op >>> 12, n = (op >>> 8).mask4;
        final delayed = kind != 8 || n >= 13;
        final slot = delayed ? fetchAt((at + 2).mask32) : null;
        if (delayed &&
            (slot == null ||
                !supported(slot, tag, slot: true) ||
                branch(slot))) {
          break;
        }
        if (!guard(at) || (delayed && !guard((at + 2).mask32))) break;
        final before = snapshot(at, spent);
        IrValue? condition;
        var branchOnT = true;
        IrValue? dynamicTarget;
        int? target;
        if (kind == 8) {
          // BT/BF use the same masked T bit. Swap the branch targets for
          // BF instead of materializing an inverted boolean.
          branchOnT = n == 9 || n == 13;
          condition = t;
          target = (at + 4 + (op & 255).toSigned(8) * 2).mask32;
        } else if (kind == 10 || kind == 11) {
          target = (at + 4 + (op & 4095).toSigned(12) * 2).mask32;
        } else if (op == 0x000b) {
          dynamicTarget = get(pr);
        } else {
          dynamicTarget = r(n);
          if (kind == 0) dynamicTarget = b.add(c(at + 4), dynamicTarget);
        }
        final call =
            kind == 11 || op & 0xf0ff == 0x0003 || op & 0xf0ff == 0x400b;
        if (call) put(pr, c(at + 4));
        if (delayed) emit(slot!, (at + 2).mask32, before);
        spent += delayed ? 2 : 1;
        flush();
        final next = (at + (delayed ? 4 : 2)).mask32;
        // FSCHG in the slot changes the transfer size for both successors.
        final after = delayed && slot == 0xf3fd ? tag ^ tagSize : tag;
        final IrTerm term = dynamicTarget != null
            ? IrJumpDyn(dynamicTarget, tag: after)
            : condition == null
                ? IrJump(target!, tag: after)
                : IrBranch(condition, branchOnT ? target! : next,
                    branchOnT ? next : target!,
                    tagTrue: after, tagFalse: after);
        return b.finish(term, cost: spent);
      }
      if (op == 0x002b &&
          tag & tagUser == 0 &&
          fetchAt((at + 2).mask32) == 0x0009 &&
          guard(at) &&
          guard((at + 2).mask32)) {
        // SSR and SPC stay with the host, and SR may switch the bank.
        spent += 2;
        flush();
        return b.finish(IrExitTerm(IrExit(exceptionReturn, at, tag: tag)),
            cost: spent);
      }
      if (!supported(op, tag) ||
          op == 0x0038 && loadTlbHelper < 0 ||
          !guard(at)) {
        break;
      }
      emit(op, at, snapshot(at, spent));
      spent++;
      at = (at + 2).mask32;
      if (op == 0x0038) {
        // LDTLB drops translation slots; the next block starts after it.
        flush();
        return b.finish(IrJump(at, tag: tag), cost: spent);
      }
      final precision = _precision;
      if (precision != null) {
        flush();
        return b.finish(
            IrBranch(precision, at, at,
                tagTrue: tag | tagDouble, tagFalse: tag & ~tagDouble),
            cost: spent);
      }
      if (op == 0xf3fd) {
        // FSCHG continues in the block of the other transfer size.
        flush();
        return b.finish(IrJump(at, tag: tag ^ tagSize), cost: spent);
      }
    }
    if (spent == 0) return null;
    flush();
    return b.finish(
        count == maxInstructions
            ? IrJump(at, tag: tag)
            : IrExitTerm(IrExit(interpret, at, tag: tag)),
        cost: spent);
  }

  static bool branch(int op) =>
      (op >>> 12 == 10 || op >>> 12 == 11) ||
      (op >>> 12 == 8 && const [9, 11, 13, 15].contains((op >>> 8).mask4)) ||
      const [0x0003, 0x0023, 0x400b, 0x402b].contains(op & 0xf0ff) ||
      op == 0x000b;

  /// FLOAT, FTRC, FIPR and FTRV, which single-precision blocks run
  /// natively.
  static bool nativeConversion(int op) =>
      const [0xf02d, 0xf03d, 0xf0ed].contains(op & 0xf0ff) ||
      op & 0xf3ff == 0xf1fd;

  /// FPU arithmetic executed through [fpuHelper].
  static bool helperOp(int op, int tag) {
    if (op >>> 12 != 15 || tag & tagFpuDisabled != 0) return false;
    final low = op.mask4;
    if (low <= 5 || low == 14) return true;
    if (low != 13) return false;
    return const [0xf02d, 0xf03d, 0xf06d, 0xf07d, 0xf0ad, 0xf0bd, 0xf0ed]
            .contains(op & 0xf0ff) ||
        op & 0xf3ff == 0xf1fd ||
        op & 0xf1ff == 0xf0fd;
  }

  /// The context word of the privileged control register other than SR that
  /// the LDC or STC [op] accesses, or -1 for any other instruction.
  static int _privilegedControl(int op) {
    final top = op >>> 12, low = op.mask4, index = (op >>> 4).mask4;
    if (top == 0 && low == 10 || top == 4 && (low == 2 || low == 6 || low == 10)) {
      if (index == 15) return dbr;
      // SGR has no load.
      return index == 3 && (top == 0 || low == 2) ? sgr : -1;
    }
    if (top == 0 && low == 2 ||
        top == 4 && (low == 3 || low == 7 || low == 14)) {
      if (index >= 8) return bank + index - 8;
      return index >= 2 && index <= 4 ? vbr + index - 2 : -1;
    }
    return -1;
  }

  /// Whether [op] translates. A delay [slot] excludes PC-relative operands
  /// and helper calls, whose exits could not restore the branch state.
  static bool supported(int op, int tag, {bool slot = false}) {
    final top = op >>> 12, low = op.mask4, n = (op >>> 8).mask4;
    if (const [1, 5, 6, 7, 14].contains(top)) return true;
    if (top == 9 || top == 13) return !slot;
    if (top == 2) return low != 3;
    if (top == 3) return low != 1 && low != 9;
    if (top == 8) return const [0, 1, 4, 5, 8].contains(n);
    if (top == 12) return n != 3 && !(slot && n == 7);
    final fpu = tag & tagFpuDisabled == 0;
    if (top == 15) {
      if (!fpu) return false;
      if (low >= 6 && low <= 12) return true;
      final code = op & 0xf0ff, double = tag & tagDouble != 0;
      // Single arithmetic and comparisons run natively, exiting like loads.
      if (helperOp(op, tag)) {
        return !slot ||
            !double &&
                (low <= 2 ||
                    low == 4 ||
                    low == 5 ||
                    low == 14 ||
                    nativeConversion(op));
      }
      if (code == 0xf00d || code == 0xf01d) return true;
      if (code == 0xf04d || code == 0xf05d) return !double || n.isEven;
      if (code == 0xf08d || code == 0xf09d) return true;
      return (op == 0xfbfd || op == 0xf3fd) &&
          !double &&
          (!slot || op == 0xf3fd);
    }
    if (_privilegedControl(op) >= 0) return tag & tagUser == 0;
    // STC SR,Rn and STC.L SR,@-Rn are privileged.
    if (tag & tagUser != 0 &&
        (op & 0xf0ff == 0x0002 || op & 0xf0ff == 0x4003)) {
      return false;
    }
    if (top == 0) {
      if (const [4, 5, 6, 7, 12, 13, 14].contains(low)) return true;
      final code = op & 0xf0ff;
      if (const [0x0002, 0x0012, 0x000a, 0x001a, 0x002a, 0x0029, 0x0083]
          .contains(code)) {
        return true;
      }
      if (const [0x0093, 0x00a3, 0x00b3, 0x00c3].contains(code)) return true;
      if (code == 0x005a || code == 0x006a) return fpu;
      // LDTLB is privileged.
      if (op == 0x0038) return !slot && tag & tagUser == 0;
      return const [0x0008, 0x0018, 0x0009, 0x0019, 0x0028, 0x0048, 0x0058]
          .contains(op);
    }
    if (top == 4) {
      final kind = op.mask8;
      if (low == 12 || low == 13) return true;
      // LDC Rm,SR is privileged.
      if (kind == 0x0e) return !slot && tag & tagUser == 0;
      // An LDS to FPSCR ends the block, so it stays out of delay slots.
      if (kind == 0x66 || kind == 0x6a) return fpu && !slot;
      if (const [0x52, 0x56, 0x5a, 0x62].contains(kind)) return fpu;
      return const [
        0x00, 0x20, 0x01, 0x21, 0x04, 0x05, 0x24, 0x25, //
        0x08, 0x09, 0x18, 0x19, 0x28, 0x29, 0x10, 0x11, 0x15, 0x1b,
        0x1e, 0x0a, 0x1a, 0x2a, 0x02, 0x12, 0x22, 0x06, 0x16, 0x26,
        0x13, 0x17, 0x03,
      ].contains(kind);
    }
    return false;
  }

  void emit(int op, int at, IrExit exit) {
    final top = op >>> 12,
        n = (op >>> 8).mask4,
        m = (op >>> 4).mask4,
        low = op.mask4;

    IrValue add(IrValue value, int amount) {
      final known = _constants[value.index];
      return known == null ? b.add(value, c(amount)) : c(known + amount);
    }

    final mmu = tag & tagMmu != 0, user = tag & tagUser != 0;
    // [bound] replaces the address in the range check of the access.
    IrValue address(IrValue value, int size,
        {bool write = false, IrValue? bound}) {
      final known = _constants[value.index];
      if (bound == null && known != null && known & (size - 1) == 0) {
        if (mmu ? !user && untranslated(known) : known < 0xc0000000) {
          return value;
        }
        // The entry check covers reads within the block's own page.
        if (!write && _physicalPage >= 0 && known & 0xfffff000 == _page) {
          return c(_physicalPage | (known.mask12));
        }
      }
      // P3 and P4 are never ordinary RAM; unaligned accesses raise errors.
      // In user mode, everything from P1 up raises an address error.
      final outside =
          b.ltU(c(user ? 0x7fffffff : 0xbfffffff), bound ?? value);
      b.exitIf(
          size == 1 ? outside : b.or(outside, b.and(value, c(size - 1))), exit);
      if (mmu) {
        (write ? _writes : _reads)[value.index] =
            IrTranslation(write ? writeTable : readTable, keyBits(tag));
      }
      return value;
    }

    IrValue storeAddress(IrValue value, int size) {
      // The TLB does not translate store-queue stores; only PREF uses it. In
      // user mode they raise an address error when MMUCR.SQMD is set, so the
      // interpreter takes them.
      if (size < 4 || user && tag & tagUserQueue == 0) {
        return address(value, size, write: true);
      }
      final known = _constants[value.index];
      if (known != null) {
        final queue = known - 0xe0000000 < 0x04000000 && known >= 0xe0000000;
        return address(queue ? c(queueAlias | (known.mask6)) : value, size,
            write: true, bound: queue && user ? c(0) : null);
      }
      final queue = b.ltU(b.sub(value, c(0xe0000000)), c(0x04000000));
      return address(
          b.select(queue, b.or(b.and(value, c(63)), c(queueAlias)), value),
          size,
          write: true,
          bound: user ? b.select(queue, c(0), value) : null);
    }

    // The CCN register at [offset] from Rn while Rn holds its entry value,
    // which a guard checks; such registers are reached through helpers.
    int? registerAt(int n, int offset, {required bool write}) {
      final helper = write ? registerWriteHelper : registerReadHelper;
      if (helper < 0 || _written.contains(regs + n)) return null;
      final value = entryValue(regs + n);
      if (value == null) return null;
      final address = (value + offset).mask32;
      if (!plainRegister(address, write: write)) return null;
      b.exitIf(b.ne(r(n), c(value)), exit);
      return address;
    }

    IrValue read(IrValue a, int size) {
      final checked = address(a, size);
      return b.load(size, checked,
          signed: size < 4,
          unmapped: _fault(exit, write: false),
          translation: via(checked));
    }

    void write(IrValue a, IrValue v, int size) {
      final checked = storeAddress(a, size);
      b.store(size, checked, v,
          unmapped: _fault(exit, write: true),
          translation: via(checked, write: true));
    }

    if (top == 14) {
      setR(n, c(op.rel8));
      return;
    }
    if (top == 7) {
      setR(n, add(r(n), op.rel8));
      return;
    }
    if (top == 9 || top == 13) {
      final size = top == 9 ? 2 : 4;
      final literal =
          (((at + 4) & ~(size - 1)) + (op & 255) * size).mask32;
      setR(n, read(c(literal), size));
      return;
    }
    if (top == 1) {
      final register = registerAt(n, low * 4, write: true);
      if (register != null) {
        b.call(registerWriteHelper, c(register), r(m));
      } else {
        write(add(r(n), low * 4), r(m), 4);
      }
      return;
    }
    if (top == 5) {
      final register = registerAt(m, low * 4, write: false);
      setR(
          n,
          register != null
              ? b.call(registerReadHelper, c(register))
              : read(add(r(m), low * 4), 4));
      return;
    }
    if (top == 6) {
      final v = r(m);
      if (low <= 2 || (low >= 4 && low <= 6)) {
        final size = 1 << (low.mask2);
        setR(n, read(v, size));
        if (low >= 4 && n != m) setR(m, add(v, size));
        return;
      }
      if (low == 10) {
        final borrow = t;
        final negated = b.sub(c(0), v);
        setR(n, b.sub(negated, borrow));
        setT(b.or(b.ne(v, c(0)), b.ltU(negated, borrow)));
        return;
      }
      setR(
          n,
          switch (low) {
            3 => v,
            7 => b.xor(v, c(-1)),
            8 => b.or(
                b.and(v, c(0xffff0000)),
                b.or(b.shl(b.and(v, c(255)), c(8)),
                    b.and(b.shrU(v, c(8)), c(255)))),
            9 => b.or(b.shl(v, c(16)), b.shrU(v, c(16))),
            11 => b.sub(c(0), v),
            12 => b.zext8(v),
            13 => b.zext16(v),
            14 => b.sext8(v),
            15 => b.sext16(v),
            _ => throw StateError('unsupported SH-4 operation')
          });
      return;
    }
    if (top == 2) {
      final old = r(n), v = r(m);
      if (low <= 2 || (low >= 4 && low <= 6)) {
        final size = 1 << (low.mask2), a = low >= 4 ? add(old, -size) : old;
        write(a, v, size);
        if (low >= 4) setR(n, a);
        return;
      }
      switch (low) {
        case 7:
          final q = b.shrU(old, c(31)), sign = b.shrU(v, c(31));
          put(
              sr,
              b.or(
                  b.and(get(sr), c(~0x301)),
                  b.or(b.or(b.shl(q, c(8)), b.shl(sign, c(9))),
                      b.xor(q, sign))));
        case 8:
          setT(b.eq(b.and(old, v), c(0)));
        case 9:
          setR(n, b.and(old, v));
        case 10:
          setR(n, b.xor(old, v));
        case 11:
          setR(n, b.or(old, v));
        case 12:
          final x = b.xor(old, v);
          setT(b.or(
              b.or(b.eq(b.and(x, c(0xff)), c(0)),
                  b.eq(b.and(x, c(0xff00)), c(0))),
              b.or(b.eq(b.and(x, c(0xff0000)), c(0)),
                  b.eq(b.and(x, c(0xff000000)), c(0)))));
        case 13:
          setR(n, b.or(b.shl(v, c(16)), b.shrU(old, c(16))));
        case 14:
          put(macl, b.mul(b.zext16(old), b.zext16(v)));
        case 15:
          put(macl, b.mul(b.sext16(old), b.sext16(v)));
      }
      return;
    }
    if (top == 3) {
      final x = r(n), y = r(m);
      switch (low) {
        case 0:
          setT(b.eq(x, y));
        case 2:
          setT(b.eq(b.ltU(x, y), c(0)));
        case 3:
          setT(b.eq(b.ltS(x, y), c(0)));
        case 4:
          final status = get(sr);
          final q = b.and(b.shrU(status, c(8)), c(1));
          final sign = b.and(b.shrU(status, c(9)), c(1));
          final shifted = b.or(b.shl(x, c(1)), t);
          final subtract = b.eq(q, sign);
          final result =
              b.select(subtract, b.sub(shifted, y), b.add(shifted, y));
          final carry = b.select(
              subtract, b.ltU(shifted, result), b.ltU(result, shifted));
          final nextQ = b.xor(b.xor(b.shrU(x, c(31)), carry), sign);
          setR(n, result);
          put(
              sr,
              b.or(b.and(status, c(~0x101)),
                  b.or(b.shl(nextQ, c(8)), b.eq(nextQ, sign))));
        case 5:
          put(macl, b.mul(x, y));
          put(mach, b.mulHiU(x, y));
        case 13:
          put(macl, b.mul(x, y));
          put(mach, b.mulHiS(x, y));
        case 6:
          setT(b.ltU(y, x));
        case 7:
          setT(b.ltS(y, x));
        case 8:
          setR(n, b.sub(x, y));
        case 10:
          final borrow = t;
          final difference = b.sub(x, y);
          setR(n, b.sub(difference, borrow));
          setT(b.or(b.ltU(x, y), b.ltU(difference, borrow)));
        case 11:
          final result = b.sub(x, y);
          setR(n, result);
          setT(b.shrU(b.and(b.xor(x, y), b.xor(x, result)), c(31)));
        case 12:
          setR(n, b.add(x, y));
        case 14:
          final sum = b.add(x, y);
          final result = b.add(sum, t);
          setR(n, result);
          setT(b.or(b.ltU(sum, x), b.ltU(result, sum)));
        case 15:
          final result = b.add(x, y);
          setR(n, result);
          setT(b.shrU(b.and(b.not(b.xor(x, y)), b.xor(x, result)), c(31)));
      }
      return;
    }
    if (top == 8) {
      if (n == 8) {
        setT(b.eq(r(0), c(op.rel8)));
        return;
      }
      final size = !n.bit0 ? 1 : 2;
      if (n < 4) {
        write(add(r(m), low * size), r(0), size);
      } else {
        setR(0, read(add(r(m), low * size), size));
      }
      return;
    }
    if (top == 12) {
      final imm = op.mask8;
      if (n < 3) {
        final size = 1 << n;
        write(add(get(gbr), imm * size), r(0), size);
      } else if (n >= 4 && n <= 6) {
        final size = 1 << (n - 4);
        setR(0, read(add(get(gbr), imm * size), size));
      } else if (n == 7) {
        setR(0, c(((at + 4) & ~3) + imm * 4));
      } else if (n == 8) {
        setT(b.eq(b.and(r(0), c(imm)), c(0)));
      } else if (n == 9) {
        setR(0, b.and(r(0), c(imm)));
      } else if (n == 10) {
        setR(0, b.xor(r(0), c(imm)));
      } else if (n == 11) {
        setR(0, b.or(r(0), c(imm)));
      } else {
        final a = b.add(get(gbr), r(0));
        final value = b.zext8(read(a, 1));
        switch (n) {
          case 12:
            setT(b.eq(b.and(value, c(imm)), c(0)));
          case 13:
            write(a, b.and(value, c(imm)), 1);
          case 14:
            write(a, b.xor(value, c(imm)), 1);
          case 15:
            write(a, b.or(value, c(imm)), 1);
        }
      }
      return;
    }
    if (top == 15) {
      _float(op, at, n, m, low, exit, address, storeAddress);
      return;
    }
    if (top == 0) {
      if (low >= 4 && low <= 6) {
        write(b.add(r(n), r(0)), r(m), 1 << (low - 4));
        return;
      }
      if (low >= 12 && low <= 14) {
        setR(n, read(b.add(r(m), r(0)), 1 << (low - 12)));
        return;
      }
      if (low == 7) {
        put(macl, b.mul(r(n), r(m)));
        return;
      }
      final code = op & 0xf0ff;
      final source = switch (code) {
        0x0002 => sr,
        0x0012 => gbr,
        0x000a => mach,
        0x001a => macl,
        0x002a => pr,
        0x005a => fpul,
        0x006a => fpscr,
        _ => _privilegedControl(op)
      };
      if (source >= 0) {
        setR(n, get(source));
        return;
      }
      switch (code) {
        case 0x0029:
          setR(n, t);
          return;
        case 0x0083:
          // A store-queue burst writes external memory through the bus,
          // which may tick the devices; values go to the context first.
          final address = r(n);
          flush();
          values.clear();
          b.exitIf(b.call(prefetchHelper, address), exit);
          return;
        case 0x0093 || 0x00a3 || 0x00b3:
          // A coherent cache holds no operand lines to operate on.
          return;
        case 0x00c3:
          write(r(n), r(0), 4);
          return;
      }
      switch (op) {
        case 0x0008:
          setT(c(0));
        case 0x0018:
          setT(c(1));
        case 0x0019:
          put(sr, b.and(get(sr), c(~0x301)));
        case 0x0028:
          put(mach, c(0));
          put(macl, c(0));
        case 0x0048:
          put(sr, b.and(get(sr), c(~2)));
        case 0x0058:
          put(sr, b.or(get(sr), c(2)));
        case 0x0038:
          // The helper reads SSR.
          flush();
          b.call(loadTlbHelper);
      }
      return;
    }
    if (top == 4) {
      final kind = op.mask8;
      if (kind == 0x0e) {
        final old = get(sr), next = b.and(r(n), c(0x700083f3));
        // MD and FD select the tag, and RB the register bank.
        b.exitIf(b.ne(b.and(b.xor(next, old), c(0x60008000)), c(0)), exit);
        put(sr, next);
        // The interpreter takes an interrupt that the new SR admits.
        final level = get(pendingLevel);
        final unmasked = b.ltU(b.and(b.shrU(next, c(4)), c(15)), level);
        final unblocked = b.or(
            b.eq(b.and(next, c(0x10000000)), c(0)), b.eq(level, c(16)));
        b.exitIf(b.and(unmasked, unblocked),
            snapshot((at + 2).mask32, spent + 1));
        return;
      }
      if (low == 12 || low == 13) {
        final a = r(n), shift = r(m);
        final count = b.and(shift, c(31));
        final left = b.shl(a, count);
        final zero = b.eq(count, c(0));
        final reverse = b.sub(c(0), count);
        final right = low == 12
            ? b.select(zero, b.shrS(a, c(31)), b.shrS(a, reverse))
            : b.select(zero, c(0), b.shrU(a, reverse));
        setR(n, b.select(b.ltS(shift, c(0)), right, left));
        return;
      }
      if (kind == 0x66 || kind == 0x6a) {
        final pointer = r(n);
        final value = b.and(
            kind == 0x6a ? pointer : read(pointer, 4), c(0x003fffff));
        // FPSCR.FR swaps the banks and SZ selects the tag; the block ends
        // after the load on the tag of the new PR.
        b.exitIf(
            b.ne(b.and(b.xor(value, get(fpscr)), c(0x300000)), c(0)), exit);
        put(fpscr, value);
        if (kind == 0x66) setR(n, add(pointer, 4));
        _precision = b.and(b.shrU(value, c(19)), c(1));
        return;
      }
      final special = switch (kind) {
        0x02 || 0x06 || 0x0a => mach,
        0x12 || 0x16 || 0x1a => macl,
        0x22 || 0x26 || 0x2a => pr,
        0x52 || 0x56 || 0x5a => fpul,
        0x62 => fpscr,
        0x13 || 0x17 || 0x1e => gbr,
        0x03 => sr,
        _ => _privilegedControl(op)
      };
      if (special >= 0) {
        final pointer = r(n);
        if (low == 2 || low == 3) {
          final destination = add(pointer, -4);
          write(destination, get(special), 4);
          setR(n, destination);
        } else if (low == 6 || low == 7) {
          put(special, read(pointer, 4));
          setR(n, add(pointer, 4));
        } else {
          put(special, pointer);
        }
        return;
      }
      final old = r(n);
      switch (kind) {
        case 0 || 0x20:
          setR(n, b.shl(old, c(1)));
          setT(b.shrU(old, c(31)));
        case 1 || 0x21:
          setR(n, kind == 1 ? b.shrU(old, c(1)) : b.shrS(old, c(1)));
          setT(b.and(old, c(1)));
        case 4 || 0x24:
          final carry = kind == 4 ? b.shrU(old, c(31)) : t;
          setR(n, b.or(b.shl(old, c(1)), carry));
          setT(b.shrU(old, c(31)));
        case 5 || 0x25:
          final carry = kind == 5 ? b.and(old, c(1)) : t;
          setR(n, b.or(b.shrU(old, c(1)), b.shl(carry, c(31))));
          setT(b.and(old, c(1)));
        case 8 || 0x18 || 0x28:
          setR(n, b.shl(old, c(const {8: 2, 0x18: 8, 0x28: 16}[kind]!)));
        case 9 || 0x19 || 0x29:
          setR(n, b.shrU(old, c(const {9: 2, 0x19: 8, 0x29: 16}[kind]!)));
        case 0x10:
          final v = add(old, -1);
          setR(n, v);
          setT(b.eq(v, c(0)));
        case 0x11:
          setT(b.eq(b.ltS(old, c(0)), c(0)));
        case 0x15:
          setT(b.ltS(c(0), old));
        case 0x1b:
          final value = b.zext8(read(old, 1));
          write(old, b.or(value, c(0x80)), 1);
          setT(b.eq(value, c(0)));
      }
    }
  }

  /// Single FADD, FSUB, FMUL, FDIV, FMAC, FCMP/EQ and FCMP/GT on host
  /// doubles. Operands must be normal or zero; anything that could round
  /// twice, leave the normal range or raise an exception exits to the CPU.
  bool _nativeFloat(int op, int n, int m, int low, IrExit exit) {
    if (op >>> 12 != 15 || tag & (tagDouble | tagFpuDisabled) != 0) {
      return false;
    }
    if (low == 13) return _nativeConversion(op, n, exit);
    if (!(low <= 5 || low == 14)) return false;
    IrValue magnitude(IrValue x) => b.and(x, c(0x7fffffff));
    IrValue zero(IrValue x) => b.eq(magnitude(x), c(0));
    final special = _special;
    final x = get(fr + n), y = get(fr + m);
    var bad = b.or(special(x), special(y));
    if (low == 4 || low == 5) {
      b.exitIf(bad, exit);
      final IrValue result;
      if (low == 4) {
        result = b.or(b.eq(x, y), b.and(zero(x), zero(y)));
      } else {
        IrValue order(IrValue v) =>
            b.select(b.shrU(v, c(31)), b.sub(c(0), magnitude(v)), magnitude(v));
        result = b.ltS(order(y), order(x));
      }
      setT(result);
      put(fpscr, b.and(get(fpscr), c(~0x3f000)));
      return true;
    }
    final status = get(fpscr);
    // Enabled exceptions and the reserved rounding mode stay with the exact
    // model. Round-to-zero is handled below.
    bad = b.or(bad, b.and(status, c(0xf82)));
    final f0 = low == 14 ? get(fr) : null;
    if (f0 != null) {
      // The exact model owns the sign of a zero sum of zeros.
      bad = b.or(bad, special(f0));
      bad = b.or(bad, b.and(b.or(zero(f0), zero(y)), zero(x)));
    }
    if (low == 3) return _nativeDivide(n, x, y, status, bad, exit);
    b.exitIf(bad, exit);
    final wx = b.floatConvert(x), wy = b.floatConvert(y);
    final IrValue sum, error;
    // Whether the exact value lies on the other side of the rounded result
    // than zero is only needed for a sum, whose error has a sign.
    IrValue errorSign = c(0);
    if (low == 2) {
      // A product of two singles is exact in a double.
      sum = b.floatBinary(IrOp.floatMul, wx, wy);
      error = c(0);
    } else {
      final IrValue left, right;
      if (f0 != null) {
        left = b.floatBinary(IrOp.floatMul, b.floatConvert(f0), wy);
        right = wx;
      } else {
        left = wx;
        right = low == 0 ? wy : b.xor(wy, b.c64Parts(0, 0x80000000));
      }
      // Two-sum: the exact sum is sum + error.
      sum = b.floatBinary(IrOp.floatAdd, left, right);
      final virtual = b.floatBinary(IrOp.floatSub, sum, left);
      final residual = b.floatBinary(
          IrOp.floatAdd,
          b.floatBinary(
              IrOp.floatSub, left, b.floatBinary(IrOp.floatSub, sum, virtual)),
          b.floatBinary(IrOp.floatSub, right, virtual));
      error =
          b.ne(b.and(residual, b.c64Parts(-1, 0x7fffffff)), b.c64Parts(0, 0));
      // The error and the value have opposite signs.
      errorSign = b.ne(b.and(b.xor(residual, sum), b.c64Parts(0, 0x80000000)),
          b.c64Parts(0, 0));
    }
    final nearest = b.floatConvert(sum);
    final rounded = b.floatConvert(nearest);
    final inexact = b.or(b.ne(rounded, sum), error);
    // Round-to-zero steps one unit back when the nearest result lies beyond
    // the exact value in magnitude, or on it with the error toward zero.
    final magnitudeMask = b.c64Parts(-1, 0x7fffffff);
    final sumMagnitude = b.and(sum, magnitudeMask),
        roundedMagnitude = b.and(rounded, magnitudeMask);
    final beyond = b.or(b.ltU(sumMagnitude, roundedMagnitude),
        b.and(b.eq(sumMagnitude, roundedMagnitude), b.and(error, errorSign)));
    final toZero = b.and(b.and(status, c(1)), beyond);
    final result = b.select(toZero, b.sub(nearest, c(1)), nearest);
    // Denormal, infinite or underflowed-to-zero results, and a double on a
    // single midpoint with a nonzero error, take the exact path.
    var unusual = b.or(
        special(result),
        b.and(zero(result),
            b.ne(b.and(sum, b.c64Parts(-1, 0x7fffffff)), b.c64Parts(0, 0))));
    if (low != 2) {
      final midpoint = b.eq(
          b.and(sum, b.c64Parts(0x1fffffff, 0)), b.c64Parts(0x10000000, 0));
      unusual = b.or(unusual, b.and(midpoint, error));
    }
    b.exitIf(unusual, exit);
    put(fr + n, result);
    put(fpscr,
        b.or(b.and(status, c(~0x3f000)), b.select(inexact, c(0x1004), c(0))));
    return true;
  }

  /// FDIV of normal or zero singles, the divisor nonzero. The double
  /// quotient has more than twice the single precision plus two bits, so
  /// rounding it to single gives the correctly rounded quotient. The
  /// product of that single and the divisor is exact in a double, which
  /// decides whether the result is inexact and lies beyond the exact
  /// quotient.
  bool _nativeDivide(
      int n, IrValue x, IrValue y, IrValue status, IrValue bad, IrExit exit) {
    final magnitude = c(0x7fffffff);
    b.exitIf(b.or(bad, b.eq(b.and(y, magnitude), c(0))), exit);
    final wx = b.floatConvert(x), wy = b.floatConvert(y);
    final nearest =
        b.floatConvert(b.floatBinary(IrOp.floatDiv, wx, wy));
    final product = b.floatBinary(IrOp.floatMul, b.floatConvert(nearest), wy);
    final magnitudeMask = b.c64Parts(-1, 0x7fffffff);
    final productMagnitude = b.and(product, magnitudeMask),
        dividendMagnitude = b.and(wx, magnitudeMask);
    final inexact = b.ne(productMagnitude, dividendMagnitude);
    // Round-to-zero steps one unit back when the nearest single lies beyond
    // the exact quotient in magnitude.
    final beyond = b.ltU(dividendMagnitude, productMagnitude);
    final result = b.select(b.and(b.and(status, c(1)), beyond),
        b.sub(nearest, c(1)), nearest);
    // Denormal, infinite or underflowed-to-zero results take the exact path.
    b.exitIf(
        b.or(
            _special(result),
            b.and(b.eq(b.and(result, magnitude), c(0)),
                b.ne(b.and(x, magnitude), c(0)))),
        exit);
    put(fr + n, result);
    put(fpscr,
        b.or(b.and(status, c(~0x3f000)), b.select(inexact, c(0x1004), c(0))));
    return true;
  }

  /// Denormal, infinity or NaN: field 0 or 255 without being zero.
  IrValue _special(IrValue x) => b.and(
      b.ltU(c(253), b.sub(b.and(b.shrU(x, c(23)), c(255)), c(1))),
      b.ne(b.and(x, c(0x7fffffff)), c(0)));

  /// FLOAT, FTRC, FIPR and FTRV on host doubles. Inner products sum the
  /// exact products in double precision and round once more to single,
  /// where the exact model rounds the exact sum once. Round-to-zero applies
  /// to that last rounding only.
  bool _nativeConversion(int op, int n, IrExit exit) {
    if (!nativeConversion(op)) return false;
    final code = op & 0xf0ff, transform = op & 0xf3ff == 0xf1fd;
    final status = get(fpscr);
    if (code == 0xf03d) {
      // From 2^31 in magnitude, and for NaN, the exact model saturates.
      final x = get(fr + n);
      b.exitIf(b.ltU(c(157), b.and(b.shrU(x, c(23)), c(255))), exit);
      put(fpul, b.floatToInt(x, truncate: true));
      put(fpscr, b.and(status, c(~0x3f000)));
      return true;
    }
    // Enabled exceptions and the reserved rounding mode stay with the exact
    // model. Round-to-zero steps back below.
    var bad = b.ne(b.and(status, c(0xf82)), c(0));
    if (code == 0xf02d) {
      b.exitIf(bad, exit);
      // The word biased into a double mantissa at 2^52, minus the bias.
      final wide = b.floatBinary(
          IrOp.floatSub,
          b.or(b.zext32(b.xor(get(fpul), c(0x80000000))),
              b.c64Parts(0, 0x43300000)),
          b.c64Parts(0x80000000, 0x43300000));
      final nearest = b.floatConvert(wide);
      final rounded = b.floatConvert(nearest);
      final inexact = b.ne(rounded, wide);
      final magnitudeMask = b.c64Parts(-1, 0x7fffffff);
      final over =
          b.ltU(b.and(wide, magnitudeMask), b.and(rounded, magnitudeMask));
      // A converted word is exact in a double, so only an overshoot matters.
      final result = b.select(
          b.and(b.and(status, c(1)), over), b.sub(nearest, c(1)), nearest);
      put(fr + n, result);
      put(fpscr,
          b.or(b.and(status, c(~0x3f000)), b.select(inexact, c(0x1004), c(0))));
      return true;
    }
    final destination = ((op >> 10).mask2) * 4;
    final vector = [for (var i = 0; i < 4; i++) get(fr + destination + i)];
    for (final x in vector) {
      bad = b.or(bad, _special(x));
    }
    final wideVector = [for (final x in vector) b.floatConvert(x)];
    IrValue product(List<IrValue> row) {
      for (final x in row) {
        bad = b.or(bad, _special(x));
      }
      var sum =
          b.floatBinary(IrOp.floatMul, wideVector[0], b.floatConvert(row[0]));
      for (var i = 1; i < 4; i++) {
        sum = b.floatBinary(
            IrOp.floatAdd,
            sum,
            b.floatBinary(
                IrOp.floatMul, wideVector[i], b.floatConvert(row[i])));
      }
      // Round-to-zero steps one unit back when the nearest single lies
      // beyond the double sum in magnitude.
      final nearest = b.floatConvert(sum);
      final magnitudeMask = b.c64Parts(-1, 0x7fffffff);
      final beyond = b.ltU(b.and(sum, magnitudeMask),
          b.and(b.floatConvert(nearest), magnitudeMask));
      return b.select(
          b.and(b.and(status, c(1)), beyond), b.sub(nearest, c(1)), nearest);
    }

    final List<IrValue> results;
    if (transform) {
      results = [
        for (var row = 0; row < 4; row++)
          product([for (var i = 0; i < 4; i++) get(xf + row + 4 * i)])
      ];
    } else {
      final source = ((op >> 8).mask2) * 4;
      results = [
        product([for (var i = 0; i < 4; i++) get(fr + source + i)])
      ];
    }
    // Overflowed or denormal results take the exact path.
    for (final result in results) {
      bad = b.or(bad, _special(result));
    }
    b.exitIf(bad, exit);
    for (var i = 0; i < results.length; i++) {
      put(fr + destination + (transform ? i : 3), results[i]);
    }
    // The exact model reports these products as inexact.
    put(fpscr, b.or(b.and(status, c(~0x3f000)), c(0x1004)));
    return true;
  }

  void _float(
      int op,
      int at,
      int n,
      int m,
      int low,
      IrExit exit,
      IrValue Function(IrValue, int) address,
      IrValue Function(IrValue, int) storeAddress) {
    if (_nativeFloat(op, n, m, low, exit)) return;
    if (helperOp(op, tag)) {
      // The helper works on the context, so every pending value goes there.
      flush();
      values.clear();
      final status = b.call(fpuHelper, c(op), c(at));
      b.exitIf(status, IrExit(interpret, at, tag: tag, spent: exit.spent));
      return;
    }
    final code = op & 0xf0ff;
    switch (code) {
      case 0xf00d:
        put(fr + n, get(fpul));
        return;
      case 0xf01d:
        put(fpul, get(fr + n));
        return;
      case 0xf04d:
        put(fr + n, b.xor(get(fr + n), c(0x80000000)));
        return;
      case 0xf05d:
        put(fr + n, b.and(get(fr + n), c(0x7fffffff)));
        return;
      case 0xf08d:
        put(fr + n, c(0));
        return;
      case 0xf09d:
        put(fr + n, c(0x3f800000));
        return;
    }
    if (op == 0xfbfd) {
      // FRCHG swaps the banks; the tag does not record FPSCR.FR.
      for (var i = 0; i < 16; i++) {
        final front = get(fr + i);
        put(fr + i, get(xf + i));
        put(xf + i, front);
      }
      put(fpscr, b.xor(get(fpscr), c(0x200000)));
      return;
    }
    if (op == 0xf3fd) {
      put(fpscr, b.xor(get(fpscr), c(0x100000)));
      return;
    }
    final pair = tag & tagSize != 0;
    int file(int register) =>
        pair ? (register.isOdd ? xf : fr) + (register & ~1) : fr + register;
    if (low == 12) {
      put(file(n), get(file(m)));
      if (pair) put(file(n) + 1, get(file(m) + 1));
      return;
    }
    final size = pair ? 8 : 4;
    final load = low == 6 || low == 8 || low == 9;
    final IrValue a;
    if (load) {
      a = low == 6 ? b.add(r(0), r(m)) : r(m);
    } else {
      a = low == 7
          ? b.add(r(0), r(n))
          : low == 11
              ? b.sub(r(n), c(size))
              : r(n);
    }
    // Both words of an 8-byte access share one page.
    final register = file(load ? n : m);
    if (load) {
      final checked = address(a, size), translation = via(checked);
      if (pair) {
        final pairVal = b.load(8, checked,
            type: IrType.i64,
            unmapped: _fault(exit, write: false),
            translation: translation);
        put(register, b.trunc32(pairVal));
        put(register + 1, b.trunc32(b.shrU(pairVal, c(32))));
      } else {
        final first = b.load(4, checked,
            unmapped: _fault(exit, write: false), translation: translation);
        put(register, first);
      }
      if (low == 9) setR(m, b.add(a, c(size)));
    } else {
      final checked = storeAddress(a, size),
          translation = via(checked, write: true);
      if (pair) {
        final pairVal = b.or(b.zext32(get(register)),
            b.shl(b.zext32(get(register + 1)), c(32)));
        b.store(8, checked, pairVal,
            unmapped: _fault(exit, write: true), translation: translation);
      } else {
        b.store(4, checked, get(register),
            unmapped: _fault(exit, write: true), translation: translation);
      }
      if (low == 11) setR(n, a);
    }
  }
}
