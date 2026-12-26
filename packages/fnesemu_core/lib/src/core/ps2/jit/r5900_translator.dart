import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../../util/int.dart';
import '../vu.dart';
import 'single_float.dart';
import 'vu0_macro.dart';

/// R5900 blocks share register images with the interpreter. Each 128-bit GPR
/// uses four words at [ctxRegs] + 4n, with two 64-bit halves. Word results
/// are truncated and sign-extended. HI, LO, HI1 and LO1 use four more 64-bit
/// slots, followed by COP1 registers, the accumulator and FCR31.
///
/// The translator covers integer arithmetic, shifts, branches, jumps, MOVZ,
/// MOVN, aligned loads and stores through 128 bits, DIV and DIVU, and MMI
/// division. It also translates supported packed MMI operations and VU0 COP2
/// register moves and macros. COP1 supports register and memory moves,
/// arithmetic, comparisons and conversions. BC1 reads the FCR31 condition
/// bit. [_fdecode] and [_fencode] construct exact images around binary64
/// arithmetic so results match the interpreter. Of COP0 it covers the moves
/// without side effects, writes of Status, EI, DI and ERET. TLB instructions
/// and unsupported forms use the interpreter. Faulting accesses, trapping arithmetic and misaligned
/// addresses exit before effects, preserving earlier instructions in the
/// block.
final class R5900Translator {
  static const defaultMaxInstructions = 32;
  static const ctxRegs = JitCtx.user;
  static const ctxHi = ctxRegs + 32 * 4;
  static const ctxLo = ctxHi + 2;
  static const ctxHi1 = ctxLo + 2;
  static const ctxLo1 = ctxHi1 + 2;
  static const ctxFpr = ctxLo1 + 2;
  static const ctxFacc = ctxFpr + 32;
  static const ctxFcr31 = ctxFacc + 1;

  /// VU0 for the COP2 instructions ([Vu0Macro]): the VF registers and the
  /// accumulator, VI0 to VI15 as halfwords, and the scalars of [Vu]
  static const ctxVu0Vf = ctxFcr31 + 1;
  static const ctxVu0Vi = ctxVu0Vf + 33 * 4;
  static const ctxVu0Scalars = ctxVu0Vi + 8;
  static const ctxCop0 = ctxVu0Scalars + Vu.scalarWords;
  static const ctxSa = ctxCop0 + 32;
  static const ctxWords = ctxSa + 1;
  static const interpret = JitReason.user;
  static const storeExit = JitReason.user + 1;

  /// FCR31 cause bits I, D, O, U (bits 17..14), as the interpreter's FPU
  /// extension lays them out.
  static const _flagI = 1 << 17, _flagD = 1 << 16;
  static const _flagO = 1 << 15, _flagU = 1 << 14;
  static const _causeMask = _flagI | _flagD | _flagO | _flagU;
  static const _conditionBit = 1 << 23;

  final int maxInstructions;
  final int? Function(int) fetch;

  /// protects the page of a code word, and returns whether it is protected
  final bool Function(int) protect;
  final bool Function(int)? endsAfterStore;
  late IrBuilder b;
  final _lowRegs = List<IrValue?>.filled(32, null);
  final _wideRegs = List<IrValue?>.filled(32, null);
  final _isWord = List<bool>.filled(32, false);
  final _const32 = List<int?>.filled(32, null);

  /// an offset from each base register that was tested for an alignment
  final _baseAlign = List<(int, int)?>.filled(32, null);
  final _dirty = <int>{};
  final _fregs = List<IrValue?>.filled(32, null);
  final _fdecoded = List<IrValue?>.filled(32, null);
  final _fdirty = <int>{};
  IrValue? _facc;
  IrValue? _faccDecoded;

  /// the vectors with the image of a register or the accumulator in each lane
  IrValue? _faccSplat;
  final _fsplat = List<IrValue?>.filled(32, null);
  bool _faccDirty = false;
  IrValue? _fcr;
  bool _fcrDirty = false;
  final _specialRegs = <int, IrValue>{};
  final _specialDirty = <int>{};

  R5900Translator(
      {required this.fetch,
      required this.protect,
      this.endsAfterStore,
      this.maxInstructions = defaultMaxInstructions,
      this.vectors = false,
      this.single = false,
      this.deferExitStores = false});

  static int _ctxLow(int r) => ctxRegs + r * 4;
  static int _ctxHigh(int r) => ctxRegs + r * 4 + 2;

  IrValue _c(int value) => b.c32(value);
  IrValue _c64(int value) => b.c64Parts(value, value >> 32);
  IrValue _specialReg(int word) =>
      _specialRegs[word] ??= b.ctxLoad(word, type: IrType.i64);
  void _setSpecial(int word, IrValue value) {
    _specialRegs[word] = value;
    _specialDirty.add(word);
  }

  void _divide(int s, int t, {bool signed = true, bool pipe1 = false}) {
    final x = _low(s), y = _low(t), zero = _c(0);
    final byZero = b.eq(y, zero);
    final quotient = signed ? b.divS(x, y) : b.divU(x, y);
    final remainder = signed ? b.remS(x, y) : b.remU(x, y);
    final zeroQuotient = signed
        ? b.select(b.ltS(x, zero), _c(1), _c(-1))
        : _c(-1);
    _setSpecial(pipe1 ? ctxLo1 : ctxLo,
        b.sext32(b.select(byZero, zeroQuotient, quotient)));
    _setSpecial(pipe1 ? ctxHi1 : ctxHi,
        b.sext32(b.select(byZero, x, remainder)));
  }

  /// MULT, MULTU, their pipe 1 forms and MADD/MADDU: the 64-bit product,
  /// added to HI:LO when [accumulate], to LO and HI as sign-extended
  /// words, and its low word to [d]
  void _multiply(int s, int t, int d,
      {required bool signed, bool pipe1 = false, bool accumulate = false}) {
    IrValue wide(int r) => signed ? b.sext32(_low(r)) : b.zext32(_low(r));
    final loWord = pipe1 ? ctxLo1 : ctxLo, hiWord = pipe1 ? ctxHi1 : ctxHi;
    var product = b.mul(wide(s), wide(t));
    if (accumulate) {
      product = b.add(
          b.or(b.shl(_specialReg(hiWord), _c(32)),
              b.zext32(b.trunc32(_specialReg(loWord)))),
          product);
    }
    final lo = b.sext32(b.trunc32(product));
    _setSpecial(loWord, lo);
    _setSpecial(hiWord, b.sext32(b.trunc32(b.shrS(product, _c(32)))));
    _put64(d, lo);
  }

  IrValue _get64(int r) => r == 0
      ? _c64(0)
      : _wideRegs[r] ??= b.ctxLoad(_ctxLow(r), type: IrType.i64);

  void _put64(int r, IrValue value) {
    if (r == 0) return;
    _wideRegs[r] = value;
    _lowRegs[r] = null;
    _isWord[r] = false;
    _const32[r] = null;
    _baseAlign[r] = null;
    _dirty.add(r);
  }

  IrValue _getHigh(int r) =>
      r == 0 ? _c64(0) : b.ctxLoad(_ctxHigh(r), type: IrType.i64);

  void _put128(int r, IrValue low, IrValue high) {
    if (r == 0) return;
    _put64(r, low);
    b.ctxStore(_ctxHigh(r), high);
  }

  IrValue _low(int r) => r == 0 ? _c(0) : _lowRegs[r] ??= b.trunc32(_get64(r));

  void _word(int r, IrValue value) {
    if (r == 0) return;
    _put64(r, b.sext32(value));
    _lowRegs[r] = value;
    _isWord[r] = true;
  }

  IrExit _snapshot(int pc, int spent, {int reason = interpret, bool link = false}) {
    // An exit calculates pending flags for itself when the backend can keep
    // that off the main path, where the flags stay pending.
    if (!deferExitStores) _fcrMaterialize();
    final fcr = _fcrBase != null ? _fcrPending() : _fcrDirty ? _fcr : null;
    return IrExit(reason, pc, tag: b.tag, spent: spent, link: link,
        deferStores: deferExitStores, stores: [
      for (final r in _dirty) (_ctxLow(r), _wideRegs[r]!),
      for (final r in _fdirty) (ctxFpr + r, _fregs[r]!),
      if (_faccDirty) (ctxFacc, _facc!),
      if (fcr != null) (ctxFcr31, fcr),
      for (final word in _specialDirty) (word, _specialRegs[word]!),
      ..._vu0.stores(),
    ]);
  }

  void _flush() {
    _fcrMaterialize();
    for (final r in _dirty) {
      b.ctxStore(_ctxLow(r), _wideRegs[r]!);
    }
    for (final r in _fdirty) {
      b.ctxStore(ctxFpr + r, _fregs[r]!);
    }
    if (_faccDirty) b.ctxStore(ctxFacc, _facc!);
    if (_fcrDirty) b.ctxStore(ctxFcr31, _fcr!);
    for (final word in _specialDirty) {
      b.ctxStore(word, _specialRegs[word]!);
    }
    _vu0.flush();
  }

  static const _loads = [
    26, 27, 30, 32, 33, 34, 35, 36, 37, 38, 39, 49, 54, 55, //
  ];
  static const _stores = [31, 40, 41, 42, 43, 44, 45, 46, 57, 62, 63];

  static bool _memory(int op) {
    final code = op >>> 26;
    return _loads.contains(code) || _stores.contains(code);
  }

  /// BC1F, BC1T, BC1FL and BC1TL, which branch only when COP1 is usable
  bool _bc1(int op) =>
      _cop1Usable && op >>> 26 == 17 && (op >>> 21) & 31 == 8;

  static bool _branch(int op) {
    final code = op >>> 26;
    if (code == 1) {
      return const [0, 1, 2, 3, 16, 17, 18, 19].contains((op >>> 16).mask5);
    }
    return code >= 2 && code <= 7 ||
        code == 0 && const [8, 9].contains(op.mask6) ||
        code >= 20 && code <= 23;
  }

  static const _special = [
    0, 2, 3, 4, 6, 7, 10, 11, 15, 16, 17, 18, 19, 20, 22, 23,
    24, 25, 26, 27, 32, 33, 34, 35, 36, 37, 38, //
    39, 40, 41, 42, 43, 45, 47, 56, 58, 59, 60, 62, 63,
  ];
  static const _immediate = [8, 9, 10, 11, 12, 13, 14, 15, 25, 47, 51];

  /// Whether COP1 was usable for the block being translated (the tag's
  /// low bit, set by the adapter from Status.CU1).
  bool _cop1Usable = false;

  /// Whether COP2 was usable (the tag's bit 1, set by the adapter from
  /// Status.CU2 when VU0 keeps its registers in the context), and the
  /// runtime has the vector operations.
  bool _cop2Usable = false;

  /// Whether the TLB mapped the user addresses from 0x30000000 to main
  /// memory less 0x30000000 (the tag's bit 2, set by the adapter from
  /// [Tlb.ucabIdentity]).
  bool _ucab = false;

  /// Whether COP0 is usable and its registers live in the context (the tag's
  /// bit 3, set by the adapter from Status and shared storage).
  bool _cop0Usable = false;

  /// whether the runtime has the vector operations ([JitRuntime.vectors])
  final bool vectors;

  /// whether COP1 arithmetic uses them ([JitRuntime.singleVectors])
  final bool single;

  /// whether the runtime can calculate the values that only an exit stores
  /// on that exit ([JitRuntime.supportsDeferredExitStores])
  final bool deferExitStores;

  final _vu0 = Vu0Macro(
      vf: ctxVu0Vf, vi: ctxVu0Vi, scalars: ctxVu0Scalars);

  bool _supported(int op) {
    final code = op >>> 26;
    if (code == 0) return _special.contains(op.mask6);
    if (code == 16) return _cop0Usable && _cop0Supported(op);
    if (code == 17) {
      // CVT.S.W converts with the VU0 ITOF operation
      if ((op >>> 21) & 31 == 20) {
        return _cop1Usable && vectors && op & 63 == 0x20;
      }
      return _cop1Usable && _cop1Supported(op);
    }
    if (code == 49 || code == 57) return _cop1Usable;
    if (code == 54 || code == 62) return _cop2Usable;
    if (code == 18) return _cop2Usable && _cop2Supported(op);
    if (code == 28) {
      return _mmiSupported(op);
    }
    if (code == 1) return const [24, 25].contains((op >>> 16).mask5);
    return _immediate.contains(code) || _memory(op);
  }

  /// COP0 forms the translator covers: MFC0 of the registers that do not
  /// depend on clocks, as Random (1) and Count (9) do, MTC0 of Status (12)
  /// and of the plain registers EPC (14), TagLo (28) and ErrorEPC (30), EI
  /// and DI. ERET ends the block.
  static bool _cop0Supported(int op) {
    final rd = (op >>> 11).mask5;
    return switch ((op >>> 21).mask5) {
      0 => rd != 1 && rd != 9,
      4 => rd == 12 || rd == 14 || rd == 28 || rd == 30,
      16 => const [0x38, 0x39].contains(op.mask6),
      _ => false,
    };
  }

  bool _eret(int op) =>
      _cop0Usable && op >>> 26 == 16 && (op >>> 21).mask5 == 16 && op.mask6 == 0x18;

  /// MTC0 of Status and EI, which can let an interrupt in.
  static bool _enablesInterrupts(int op) {
    if (op >>> 26 != 16) return false;
    final rs = (op >>> 21).mask5;
    return rs == 4 && (op >>> 11).mask5 == 12 || rs == 16 && op.mask6 == 0x38;
  }

  static const _exl = 1 << 1, _erl = 1 << 2, _eie = 1 << 16;

  /// Leaves the block before an instruction that sets Status to [status]
  /// when an interrupt would be taken after it, or COP0 would become
  /// unusable. Compiled code can then go on with the same tag.
  void _checkStatus(IrValue status, IrExit exit) {
    final zero = _c(0);
    final waiting = b.and(
        b.and(b.ctxLoad(ctxCop0 + 13), status), _c(0xff00));
    b.exitIf(
        b.and(b.eq(b.and(status, _c(_eie | _erl | _exl | 1)), _c(_eie | 1)),
            b.ne(waiting, zero)),
        exit);
    // usable by CU0, by an exception level or in kernel mode
    b.exitIf(
        b.and(b.eq(b.and(status, _c(1 << 28 | _erl | _exl)), zero),
            b.ne(b.and(status, _c(0x18)), zero)),
        exit);
  }

  void _cop0(int op, int t, int d, IrExit? exit) {
    final status = ctxCop0 + 12;
    switch ((op >>> 21).mask5) {
      case 0: // MFC0
        _word(t, b.ctxLoad(ctxCop0 + d));
      case 4 when d == 12: // MTC0 Status
        final value = _low(t);
        // the tag holds CU1 and CU2
        final changed = b.and(b.xor(b.ctxLoad(status), value), _c(3 << 29));
        b.exitIf(b.ne(changed, _c(0)), exit!);
        _checkStatus(value, exit);
        b.ctxStore(status, value);
      case 4: // MTC0
        b.ctxStore(ctxCop0 + d, _low(t));
      default:
        final old = b.ctxLoad(status);
        if (op.mask6 == 0x39) {
          b.ctxStore(status, b.and(old, _c(~_eie))); // DI
          return;
        }
        final value = b.or(old, _c(_eie)); // EI
        _checkStatus(value, exit!);
        b.ctxStore(status, value);
    }
  }

  /// ERET from an exception. The return from an error level is left to the
  /// interpreter.
  IrTerm _eretTerm(IrExit exit) {
    final old = b.ctxLoad(ctxCop0 + 12);
    b.exitIf(b.ne(b.and(old, _c(_erl)), _c(0)), exit);
    final value = b.and(old, _c(~_exl));
    _checkStatus(value, exit);
    b.ctxStore(ctxCop0 + 12, value);
    return IrJumpDyn(b.ctxLoad(ctxCop0 + 14), tag: b.tag);
  }

  static bool _mmiSupported(int op) {
    final fn = op.mask6;
    if (const [
      0x00, 0x01, 0x04, 0x10, 0x11, 0x12, 0x13, 0x18, 0x19, 0x1a, 0x1b, //
      0x20, 0x21, 0x34, 0x36, 0x3c, 0x3e, 0x3f,
    ].contains(fn)) {
      return true;
    }
    final sa = (op >>> 6).mask5;
    if (fn == 0x08) {
      return const [0x12, 0x13, 0x16, 0x17, 0x1a, 0x1b].contains(sa);
    }
    if (fn == 0x28) return const [0x12, 0x16, 0x1a, 0x1b].contains(sa);
    if (fn == 0x30) return sa == 0;
    if (fn == 0x09 || fn == 0x29) {
      return const [0x08, 0x09, 0x0e, 0x12, 0x13, 0x1b].contains(sa);
    }
    return false;
  }

  /// COP2 forms the translator covers: QMFC2, QMTC2, the control
  /// register moves that stay in the context, and the macro instructions
  /// of [Vu0Macro.supports]. BC2 and VCALLMS start or wait for a micro
  /// program and end the block.
  static bool _cop2Supported(int op) {
    final rs = (op >>> 21).mask5, rd = (op >>> 11).mask5;
    return switch (rs) {
      1 || 5 => true,
      2 => Vu0Macro.control(rd, write: false),
      6 => Vu0Macro.control(rd, write: true),
      >= 16 => Vu0Macro.supports(op),
      _ => false,
    };
  }

  /// COP1 forms the translator covers: the register moves, and of the
  /// single precision functions everything the interpreter implements.
  /// CVT.S.W is checked in [_supported]. BC1 (format 8..11) ends the
  /// block.
  static bool _cop1Supported(int op) {
    final fmt = (op >>> 21).mask5;
    if (fmt == 0 || fmt == 2 || fmt == 4 || fmt == 6) return true;
    if (fmt != 16) return false;
    return const [
      0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x16, //
      0x18, 0x19, 0x1a, 0x1c, 0x1d, 0x1e, 0x1f, 0x24, 0x28, 0x29, //
      0x30, 0x32, 0x34, 0x36,
    ].contains(op.mask6);
  }

  static bool _trapping(int op) =>
      op >>> 26 == 8 || (op >>> 26 == 0 && const [32, 34].contains(op.mask6));

  static bool _mayExit(int op) =>
      _memory(op) || _trapping(op) || _enablesInterrupts(op);

  IrValue _checkedWord(IrValue a, IrValue value, IrExit exit,
      {bool subtract = false}) {
    final result = subtract ? b.sub(a, value) : b.add(a, value);
    final overflow =
        b.and(b.xor(a, result), b.xor(subtract ? a : result, value));
    b.exitIf(b.ltS(overflow, _c(0)), exit);
    return result;
  }

  IrBlock? translate(int pc, {int tag = 0}) {
    // Changes to coprocessor availability or the TLB return to the CPU,
    // so every compiled continuation can use the same tag.
    _cop1Usable = tag.bit0;
    _cop2Usable = tag.bit1 && vectors;
    _ucab = tag.bit2;
    _cop0Usable = tag.bit3;
    b = IrBuilder(pc, tag: tag);
    _vu0.reset(b);
    _wideRegs.fillRange(0, 32, null);
    _lowRegs.fillRange(0, 32, null);
    _isWord.fillRange(0, 32, false);
    _isWord[0] = true;
    _const32.fillRange(0, 32, null);
    _const32[0] = 0;
    _baseAlign.fillRange(0, 32, null);
    _dirty.clear();
    _fregs.fillRange(0, 32, null);
    _fdecoded.fillRange(0, 32, null);
    _fsplat.fillRange(0, 32, null);
    _fdirty.clear();
    _facc = null;
    _faccDecoded = _faccSplat = null;
    _faccDirty = false;
    _fcr = null;
    _fcrDirty = false;
    _fcrBase = null;
    _lastCause = _lastMac = null;
    _causeOr = _macOr = null;
    _fcrCond = null;
    _specialRegs.clear();
    _specialDirty.clear();
    var spent = 0, at = pc;
    var hasStore = false;
    IrBlock? end() => spent == 0
        ? null
        : b.finish(IrExitTerm(_snapshot(at, spent)), cost: spent);
    while (spent < maxInstructions) {
      if (hasStore && (endsAfterStore?.call(at) ?? false)) {
        _flush();
        return b.finish(IrJump(at, tag: tag), cost: spent);
      }
      final op = fetch(at);
      if (op == null) return end();
      if (_branch(op) || _bc1(op)) {
        final slotAt = (at + 4).mask32;
        if (hasStore && (endsAfterStore?.call(slotAt) ?? false)) {
          _flush();
          return b.finish(IrJump(at, tag: tag), cost: spent);
        }
        final slot = fetch(slotAt);
        final code = op >>> 26;
        final likely = code >= 20 && code <= 23 ||
            (code == 1 || code == 17) && (op >>> 16).bit1;
        if (slot != null &&
            likely &&
            slot >>> 26 == 0 &&
            slot.mask6 == 13 &&
            !(code == 1 && (op >>> 16).bit4)) {
          // A compiler puts a BREAK in the slot to catch a division by zero.
          // The branch is not taken and skips it.
          _guard(at, op);
          final taken = _snapshot(at, spent);
          b.exitIf((_branchTerm(op, at) as IrBranch).cond, taken);
          spent++;
          at = (at + 8).mask32;
          continue;
        }
        if (slot == null ||
            !_supported(slot) ||
            _branch(slot) ||
            _bc1(slot)) {
          return end();
        }
        _guard(at, op);
        _guard(slotAt, slot);
        final beforeBranch = _mayExit(slot) ? _snapshot(at, spent) : null;
        final beforeBranchStore = _isStore(slot)
            ? _snapshot(at, spent, reason: storeExit)
            : null;
        final term = _branchTerm(op, at);
        if (likely) {
          b.exitIf(
              b.eq((term as IrBranch).cond, _c(0)),
              _snapshot((at + 8).mask32, spent + 1,
                  reason: JitReason.miss, link: true));
        }
        _execute(slot, beforeBranch, beforeBranchStore);
        _flush();
        return b.finish(term, cost: spent + 2);
      }
      if (_eret(op)) {
        _guard(at, op);
        final term = _eretTerm(_snapshot(at, spent));
        _flush();
        return b.finish(term, cost: spent + 1);
      }
      if (!_supported(op)) return end();
      _guard(at, op);
      final store = _isStore(op);
      _execute(
          op,
          _mayExit(op) ? _snapshot(at, spent) : null,
          store ? _snapshot(at, spent, reason: storeExit) : null);
      if (store) hasStore = true;
      spent++;
      at = (at + 4).mask32;
    }
    _flush();
    return b.finish(IrJump(at, tag: tag), cost: spent);
  }

  /// Guards the code word [op] at [at]. While its page is protected, the bus
  /// tells of each write to it, so the entry of the block does not compare it.
  void _guard(int at, int op) => b.guard(at, op, entry: !protect(at));

  IrTerm _branchTerm(int op, int at) {
    var code = op >>> 26;
    final tag = b.tag;
    final s = (op >>> 21).mask5, t = (op >>> 16).mask5, d = (op >>> 11).mask5;
    final next = (at + 8).mask32;
    final target = (at + 4 + (op & 0xffff).toSigned(16) * 4).mask32;
    if (code == 0) {
      final destination = _low(s);
      if ((op.mask6) == 9) _word(d, _c(next));
      return IrJumpDyn(destination, tag: tag);
    }
    if (code == 2 || code == 3) {
      if (code == 3) _word(31, _c(next));
      return IrJump((at & 0xf0000000) | ((op.mask26) << 2), tag: tag);
    }
    if (code == 17) {
      // the condition bit of FCR31, set for BC1T and BC1TL
      final cond = _fcrCond;
      if (cond != null) {
        return IrBranch(
            t.isOdd ? cond : b.eq(cond, _c(0)), target, next,
            tagTrue: tag, tagFalse: tag);
      }
      final set = b.and(_fcrGet(), _c(_conditionBit));
      return IrBranch(t.isOdd ? b.ne(set, _c(0)) : b.eq(set, _c(0)), target,
          next, tagTrue: tag, tagFalse: tag);
    }
    if (code >= 20 && code <= 23) code -= 16;
    final IrValue condition;
    if (_isWord[s] && (code != 4 && code != 5 || _isWord[t])) {
      final a = _low(s);
      condition = switch (code) {
        1 => t.isEven ? b.ltS(a, _c(0)) : b.ltS(_c(-1), a),
        4 => b.eq(a, _low(t)),
        5 => b.ne(a, _low(t)),
        6 => b.ltS(a, _c(1)),
        _ => b.ltS(_c(0), a),
      };
    } else {
      final a = _get64(s), zero = _c64(0);
      condition = switch (code) {
        1 => t.isEven ? b.ltS(a, zero) : b.ltS(_c64(-1), a),
        4 => b.eq(a, _get64(t)),
        5 => b.ne(a, _get64(t)),
        6 => b.ltS(a, _c64(1)),
        _ => b.ltS(zero, a),
      };
    }
    if (code == 1 && t >= 16) _word(31, _c(next));
    return IrBranch(condition, target, next, tagTrue: tag, tagFalse: tag);
  }

  static const _allStores = {31, 40, 41, 42, 43, 44, 45, 46, 57, 62, 63};
  static bool _isStore(int op) => _allStores.contains(op >>> 26);

  void _execute(int op, IrExit? sideExit, [IrExit? storeSideExit]) {
    final code = op >>> 26, s = (op >>> 21).mask5;
    final t = (op >>> 16).mask5, d = (op >>> 11).mask5;
    final n = (op >>> 6).mask5, imm = op.rel16;
    if (code == 0) {
      final fn = op.mask6;
      if (fn == 15 || op == 0) return;
      switch (fn) {
        case 0:
          _word(d, b.shl(_low(t), _c(n)));
        case 2:
          _word(d, b.shrU(_low(t), _c(n)));
        case 3:
          _word(d, b.shrS(_low(t), _c(n)));
        case 4:
          _word(d, b.shl(_low(t), b.and(_low(s), _c(31))));
        case 6:
          _word(d, b.shrU(_low(t), b.and(_low(s), _c(31))));
        case 7:
          _word(d, b.shrS(_low(t), b.and(_low(s), _c(31))));
        case 10 || 11: // MOVZ, MOVN
          final zero = b.eq(_get64(t), _c64(0));
          _put64(
              d,
              fn == 10
                  ? b.select(zero, _get64(s), _get64(d))
                  : b.select(zero, _get64(d), _get64(s)));
        case 16: // MFHI
          _put64(d, _specialReg(ctxHi));
        case 17: // MTHI
          _setSpecial(ctxHi, _get64(s));
        case 18: // MFLO
          _put64(d, _specialReg(ctxLo));
        case 19: // MTLO
          _setSpecial(ctxLo, _get64(s));
        case 24 || 25: // MULT, MULTU
          _multiply(s, t, d, signed: fn == 24);
        case 26 || 27: // DIV, DIVU
          _divide(s, t, signed: fn == 26);
        case 20 || 22 || 23: // DSLLV, DSRLV, DSRAV
          final shift = b.and(_low(s), _c(63));
          final value = _get64(t);
          _put64(
              d,
              fn == 20
                  ? b.shl(value, shift)
                  : fn == 22
                      ? b.shrU(value, shift)
                      : b.shrS(value, shift));
        case 40: // MFSA
          _word(d, b.ctxLoad(ctxSa));
        case 41: // MTSA
          b.ctxStore(ctxSa, b.and(_low(s), _c(15)));
        case 32:
          _word(d, _checkedWord(_low(s), _low(t), sideExit!));
        case 34:
          _word(d, _checkedWord(_low(s), _low(t), sideExit!, subtract: true));
        case 33:
          _word(d, b.add(_low(s), _low(t)));
        case 35:
          _word(d, b.sub(_low(s), _low(t)));
        case 36:
          _put64(d, b.and(_get64(s), _get64(t)));
        case 37:
          _put64(d, b.or(_get64(s), _get64(t)));
        case 38:
          _put64(d, b.xor(_get64(s), _get64(t)));
        case 39:
          _put64(d, b.not(b.or(_get64(s), _get64(t))));
        case 42:
          _word(
              d,
              _isWord[s] && _isWord[t]
                  ? b.ltS(_low(s), _low(t))
                  : b.ltS(_get64(s), _get64(t)));
        case 43:
          _word(
              d,
              _isWord[s] && _isWord[t]
                  ? b.ltU(_low(s), _low(t))
                  : b.ltU(_get64(s), _get64(t)));
        case 45:
          _put64(d, b.add(_get64(s), _get64(t)));
        case 47:
          _put64(d, b.sub(_get64(s), _get64(t)));
        default:
          final shift = _c(n + (fn >= 60 ? 32 : 0));
          final value = _get64(t);
          _put64(
              d,
              fn == 56 || fn == 60
                  ? b.shl(value, shift)
                  : fn == 59 || fn == 63
                      ? b.shrS(value, shift)
                      : b.shrU(value, shift));
      }
      return;
    }
    switch (code) {
      case 28: // MMI
        _mmi(op, s, t, d, n);
      case 8:
        _word(t, _checkedWord(_low(s), _c(imm), sideExit!));
      case 9:
        final known = _const32[s];
        if (known != null) {
          final val = (known + imm).mask32;
          _word(t, _c(val));
          if (t != 0) _const32[t] = val;
        } else {
          final aligned = s != 0 && s == t ? _baseAlign[s] : null;
          _word(t, b.add(_low(s), _c(imm)));
          if (aligned != null) _baseAlign[s] = (aligned.$1 - imm, aligned.$2);
        }
      case 10:
        _word(
            t,
            _isWord[s]
                ? b.ltS(_low(s), _c(imm))
                : b.ltS(_get64(s), _c64(imm)));
      case 11:
        _word(
            t,
            _isWord[s]
                ? b.ltU(_low(s), _c(imm))
                : b.ltU(_get64(s), _c64(imm)));
      case 12:
        _put64(t, b.and(_get64(s), _c64(op.mask16)));
      case 13:
        final immU = op.mask16;
        final known = _const32[s];
        if (s == 0) {
          _put64(t, _c64(immU));
          if (t != 0) {
            _lowRegs[t] = _c(immU);
            _isWord[t] = true;
            _const32[t] = immU;
          }
        } else {
          _put64(t, b.or(_get64(s), _c64(immU)));
          if (known != null && t != 0) {
            final val = (known | immU).mask32;
            _const32[t] = val;
            _lowRegs[t] = _c(val);
          }
        }
      case 14:
        _put64(t, b.xor(_get64(s), _c64(op.mask16)));
      case 15:
        final val = ((op & 0xffff) << 16).mask32;
        _word(t, _c(val));
        if (t != 0) _const32[t] = val;
      case 25:
        _put64(t, b.add(_get64(s), _c64(imm)));
      case 47 || 51:
        return; // CACHE and PREF have no modeled effect
      case 30 || 31:
        _quad(code == 31, s, t, imm, sideExit!, storeSideExit);
      case 1: // MTSAB, MTSAH
        final amount = b.xor(_low(s), _c(op.mask16));
        b.ctxStore(
            ctxSa,
            t == 24
                ? b.and(amount, _c(15))
                : b.shl(b.and(amount, _c(7)), _c(1)));
      case 16:
        _cop0(op, t, d, sideExit);
      case 17:
        _cop1(op);
      case 49 || 57:
        _accessF(code == 57, s, t, imm, sideExit!, storeSideExit);
      case 54 || 62:
        _quadVf(code == 62, s, t, imm, sideExit!, storeSideExit);
      case 26 || 27 || 34 || 38 || 42 || 44 || 45 || 46:
        _leftRight(code, s, t, imm, sideExit!, storeSideExit);
      case 18:
        _cop2(op);
      default:
        _access(code, s, t, imm, sideExit!, storeSideExit);
    }
  }

  /// the number of bits after the sign bit of [word] that equal it
  IrValue _leadingSigns(IrValue word) {
    var x = b.xor(word, b.shrS(word, _c(31)));
    x = b.or(b.shl(x, _c(1)), _c(1));
    var count = _c(0);
    for (var step = 16; step > 0; step >>= 1) {
      final clear = b.ltU(x, _c(1 << (32 - step)));
      count = b.or(count, b.shl(clear, _c(step.bitLength - 1)));
      x = b.select(clear, b.shl(x, _c(step)), x);
    }
    return count;
  }

  static const _halves = 0x0000ffff0000ffff, _bytes = 0x00ff00ff00ff00ff;

  /// spreads the low four halfwords or bytes of [v] to twice their distance
  IrValue _spread(IrValue v, int size) {
    v = b.zext32(b.trunc32(v));
    v = b.and(b.or(v, b.shl(v, _c(16))), _c64(_halves));
    if (size == 2) return v;
    return b.and(b.or(v, b.shl(v, _c(8))), _c64(_bytes));
  }

  /// gathers the even halfwords or bytes of [v] in its low word
  IrValue _gather(IrValue v, int size) {
    if (size == 1) {
      v = b.and(v, _c64(_bytes));
      v = b.or(v, b.shrU(v, _c(8)));
    }
    v = b.and(v, _c64(_halves));
    return b.zext32(b.trunc32(b.or(v, b.shrU(v, _c(16)))));
  }

  /// PEXTL and PEXTU for halfwords and bytes: the elements of [rt] and [rs]
  /// in turn
  void _interleave(int d, IrValue rs, IrValue rt, int size) {
    IrValue mix(IrValue s, IrValue t) =>
        b.or(_spread(t, size), b.shl(_spread(s, size), _c(size * 8)));
    _put128(
        d, mix(rs, rt), mix(b.shrU(rs, _c(32)), b.shrU(rt, _c(32))));
  }

  /// the packed shifts of halfwords and words by a constant, without PSRAH
  IrValue _packedShift(int fn, IrValue v, int n) {
    if (fn == 0x3f) {
      return b.or(b.and(b.shrS(v, _c(n)), _c64(-0x100000000)),
          b.zext32(b.shrS(b.trunc32(v), _c(n))));
    }
    final halves = fn < 0x38;
    final ones = halves ? 0xffff : 0xffffffff;
    if (halves) n = n.mask4;
    final lane = fn.bit1 ? ones >> n : (ones << n) & ones;
    final wide = lane | lane << 32;
    return b.and(fn.bit1 ? b.shrU(v, _c(n)) : b.shl(v, _c(n)),
        _c64(halves ? wide | wide << 16 : wide));
  }

  /// QFSRV: [s] and [t] as 256 bits, shifted right by the SA bytes
  void _funnelShift(int s, int t, int d) {
    final sa = b.ctxLoad(ctxSa);
    final far = b.ne(b.and(sa, _c(8)), _c(0));
    final words = [_get64(t), _getHigh(t), _get64(s), _getHigh(s)];
    final from = [
      for (var i = 0; i < 3; i++) b.select(far, words[i + 1], words[i]),
    ];
    final bits = b.shl(b.and(sa, _c(7)), _c(3));
    final rest = b.sub(_c(63), bits);
    IrValue join(IrValue low, IrValue high) =>
        b.or(b.shrU(low, bits), b.shl(b.shl(high, _c(1)), rest));
    _put128(d, join(from[0], from[1]), join(from[1], from[2]));
  }

  void _mmi(int op, int s, int t, int d, int sa) {
    final fn = op.mask6;
    switch (fn) {
      case 0x04: // PLZCW
        final value = _get64(s);
        final high = _leadingSigns(b.trunc32(b.shrU(value, _c(32))));
        _put64(
            d,
            b.or(b.zext32(_leadingSigns(b.trunc32(value))),
                b.shl(b.zext32(high), _c(32))));
      case 0x30: // PMFHL.LW
        IrValue pair(int hi, int lo) => b.or(
            b.shl(_specialReg(hi), _c(32)),
            b.zext32(b.trunc32(_specialReg(lo))));
        _put128(d, pair(ctxHi, ctxLo), pair(ctxHi1, ctxLo1));
      case 0x34 || 0x36 || 0x3c || 0x3e || 0x3f:
        _put128(d, _packedShift(fn, _get64(t), sa),
            _packedShift(fn, _getHigh(t), sa));
      case 0x10:
        _put64(d, _specialReg(ctxHi1));
      case 0x11:
        _setSpecial(ctxHi1, _get64(s));
      case 0x12:
        _put64(d, _specialReg(ctxLo1));
      case 0x13:
        _setSpecial(ctxLo1, _get64(s));
      case 0x00 || 0x01: // MADD, MADDU
        _multiply(s, t, d, signed: fn == 0x00, accumulate: true);
      case 0x18 || 0x19: // MULT1, MULTU1
        _multiply(s, t, d, signed: fn == 0x18, pipe1: true);
      case 0x1a || 0x1b:
        _divide(s, t, signed: fn == 0x1a, pipe1: true);
      case 0x20 || 0x21: // MADD1, MADDU1
        _multiply(s, t, d, signed: fn == 0x20, pipe1: true, accumulate: true);
      case 0x08: // MMI0
        switch (sa) {
          case 0x16 || 0x1a: // PEXTLH, PEXTLB
            _interleave(d, _get64(s), _get64(t), sa == 0x16 ? 2 : 1);
          case 0x17 || 0x1b: // PPACH, PPACB
            final size = sa == 0x17 ? 2 : 1;
            IrValue pack(IrValue low, IrValue high) => b.or(
                _gather(low, size), b.shl(_gather(high, size), _c(32)));
            _put128(d, pack(_get64(t), _getHigh(t)),
                pack(_get64(s), _getHigh(s)));
          case 0x12: // PEXTLW
            final rtLo = _get64(t), rsLo = _get64(s);
            _put128(
                d,
                b.or(b.and(rtLo, _c64(0xffffffff)), b.shl(rsLo, _c(32))),
                b.or(b.shrU(rtLo, _c(32)), b.and(rsLo, _c64(-0x100000000))));
          case 0x13: // PPACW
            final rtLo = _get64(t), rtHi = _getHigh(t);
            final rsLo = _get64(s), rsHi = _getHigh(s);
            _put128(
                d,
                b.or(b.and(rtLo, _c64(0xffffffff)), b.shl(rtHi, _c(32))),
                b.or(b.and(rsLo, _c64(0xffffffff)), b.shl(rsHi, _c(32))));
        }
      case 0x28: // MMI1
        if (sa == 0x1b) {
          _funnelShift(s, t, d);
        } else if (sa != 0x12) {
          // PEXTUH, PEXTUB
          _interleave(d, _getHigh(s), _getHigh(t), sa == 0x16 ? 2 : 1);
        } else {
          // PEXTUW
          final rtHi = _getHigh(t), rsHi = _getHigh(s);
          _put128(
              d,
              b.or(b.and(rtHi, _c64(0xffffffff)), b.shl(rsHi, _c(32))),
              b.or(b.shrU(rtHi, _c(32)), b.and(rsHi, _c64(-0x100000000))));
        }
      case 0x09: // MMI2
        switch (sa) {
          case 0x08: // PMFHI
            _put128(d, _specialReg(ctxHi), _specialReg(ctxHi1));
          case 0x09: // PMFLO
            _put128(d, _specialReg(ctxLo), _specialReg(ctxLo1));
          case 0x1b: // PREVH
            IrValue reverse(IrValue v) {
              v = b.or(b.shl(v, _c(32)), b.shrU(v, _c(32)));
              return b.or(b.and(b.shrU(v, _c(16)), _c64(_halves)),
                  b.shl(b.and(v, _c64(_halves)), _c(16)));
            }
            _put128(d, reverse(_get64(t)), reverse(_getHigh(t)));
          case 0x0e: // PCPYLD
            _put128(d, _get64(t), _get64(s));
          case 0x12: // PAND
            _put128(d, b.and(_get64(s), _get64(t)),
                b.and(_getHigh(s), _getHigh(t)));
          case 0x13: // PXOR
            _put128(d, b.xor(_get64(s), _get64(t)),
                b.xor(_getHigh(s), _getHigh(t)));
        }
      case 0x29: // MMI3
        switch (sa) {
          case 0x08: // PMTHI
            _setSpecial(ctxHi, _get64(s));
            _setSpecial(ctxHi1, _getHigh(s));
          case 0x09: // PMTLO
            _setSpecial(ctxLo, _get64(s));
            _setSpecial(ctxLo1, _getHigh(s));
          case 0x1b: // PCPYH
            IrValue copy(IrValue v) => b.mul(
                b.and(v, _c64(0xffff)), _c64(0x0001000100010001));
            _put128(d, copy(_get64(t)), copy(_getHigh(t)));
          case 0x0e: // PCPYUD
            _put128(d, _getHigh(s), _getHigh(t));
          case 0x12: // POR
            if (vectors && d != 0 && (t == 0 || s == 0)) {
              final src = t == 0 ? s : t;
              if (src == 0) {
                b.ctxStore(_ctxLow(d), b.vSplat(_c(0)));
                _wideRegs[d] = _lowRegs[d] = null;
                _isWord[d] = false;
                _const32[d] = null;
                _baseAlign[d] = null;
                _dirty.remove(d);
                return;
              }
              if (src == d) return;
              if (!_dirty.contains(src)) {
                b.ctxStore(_ctxLow(d), b.ctxLoad(_ctxLow(src), type: IrType.v128));
                _wideRegs[d] = _lowRegs[d] = null;
                _isWord[d] = false;
                _const32[d] = null;
                _baseAlign[d] = null;
                _dirty.remove(d);
                return;
              }
            }
            _put128(d, b.or(_get64(s), _get64(t)),
                b.or(_getHigh(s), _getHigh(t)));
          case 0x13: // PNOR
            _put128(d, b.not(b.or(_get64(s), _get64(t))),
                b.not(b.or(_getHigh(s), _getHigh(t))));
        }
    }
  }

  /// Leaves the block when [address] is in the UCAB segment and this block
  /// was not compiled for the identity mapping of it. The page tables of the
  /// runtime map main memory in each segment and the scratchpad, so that an
  /// access to anything else leaves through its own page lookup.
  void _checkSegment(IrValue address, IrExit exit) {
    if (_ucab) return;
    b.exitIf(b.eq(b.shrU(address, _c(28)), _c(3)), exit);
  }

  /// The address `reg[s] + imm`, or `(reg[s] + imm) & ~15` when [aligned16]
  /// is set. Exits unless it is aligned to [size]. A test of the same
  /// unmodified base register covers the offsets that keep its alignment.
  IrValue _checkBase(int s, int imm, int size, IrExit exit,
      {bool aligned16 = false}) {
    final known = _const32[s];
    if (known != null) {
      var address = (known + imm).mask32;
      if (aligned16) address &= ~15;
      if (address & (size - 1) == 0 && (_ucab || address >>> 28 != 3)) {
        return _c(address);
      }
    }
    var address = imm == 0 ? _low(s) : b.add(_low(s), _c(imm));
    if (aligned16) address = b.and(address, _c(~15));
    _checkSegment(address, exit);
    if (size > 1) {
      final cached = _baseAlign[s];
      if (cached == null ||
          cached.$2 < size ||
          (imm - cached.$1) & (size - 1) != 0) {
        b.exitIf(b.ne(b.and(address, _c(size - 1)), _c(0)), exit);
        if (cached == null || cached.$2 < size) _baseAlign[s] = (imm, size);
      }
    }
    return address;
  }

  void _access(int code, int s, int t, int imm, IrExit exit,
      [IrExit? storeExit]) {
    final size = switch (code) {
      32 || 36 || 40 => 1,
      33 || 37 || 41 => 2,
      55 || 63 => 8,
      _ => 4,
    };
    final address = _checkBase(s, imm, size, exit);
    if (_stores.contains(code)) {
      b.store(size, address, size == 8 ? _get64(t) : _low(t),
          unmapped: storeExit ?? exit);
      return;
    }
    final signed = const [32, 33, 35].contains(code);
    _put64(
        t,
        b.load(size, address,
            type: IrType.i64, signed: signed, unmapped: exit));
    if (t != 0 && (signed || code == 36 || code == 37)) {
      _isWord[t] = true;
    }
  }

  /// LQ and SQ ignore the low four address bits
  void _quad(bool store, int s, int t, int imm, IrExit exit,
      [IrExit? storeExit]) {
    final address = _checkBase(s, imm, 1, exit, aligned16: true);
    if (store) {
      final onStore = storeExit ?? exit;
      if (vectors && (t == 0 || !_dirty.contains(t))) {
        final value = t == 0
            ? b.vSplat(_c(0))
            : b.ctxLoad(_ctxLow(t), type: IrType.v128);
        b.store(16, address, value, unmapped: onStore);
        return;
      }
      final high = b.add(address, _c(8));
      b.store(8, address, _get64(t), unmapped: onStore);
      b.store(
          8, high, t == 0 ? _c64(0) : b.ctxLoad(_ctxHigh(t), type: IrType.i64),
          unmapped: onStore);
      return;
    }
    if (vectors) {
      final value = b.load(16, address, type: IrType.v128, unmapped: exit);
      if (t == 0) return;
      b.ctxStore(_ctxLow(t), value);
      _wideRegs[t] = _lowRegs[t] = null;
      _isWord[t] = false;
      _const32[t] = null;
      _baseAlign[t] = null;
      _dirty.remove(t);
      return;
    }
    final high = b.add(address, _c(8));
    final lowValue = b.load(8, address, type: IrType.i64, unmapped: exit);
    final highValue = b.load(8, high, type: IrType.i64, unmapped: exit);
    if (t == 0) return;
    _put64(t, lowValue);
    b.ctxStore(_ctxHigh(t), highValue);
  }

  /// LDL, LDR, LWL, LWR and their stores: a read of the aligned unit
  /// that holds the address, merged with [t] by the byte offset (and, for
  /// the stores, written back whole)
  void _leftRight(int code, int s, int t, int imm, IrExit exit,
      [IrExit? storeExit]) {
    final size = const [26, 27, 44, 45].contains(code) ? 8 : 4;
    final left = const [26, 34, 42, 44].contains(code);
    final wide = size == 8;
    IrValue c(int v) => wide ? _c64(v) : _c(v);
    final ea = b.add(_low(s), _c(imm));
    final address = b.and(ea, _c(~(size - 1)));
    _checkSegment(address, exit);
    final offset = b.and(ea, _c(size - 1));
    // the bits below the merged bytes of a left access, and the bits of
    // the offset of a right access
    final offsetBits = b.shl(offset, _c(3));
    final bits = left ? b.sub(_c(size * 8 - 8), offsetBits) : offsetBits;
    final memory = b.load(size, address,
        type: wide ? IrType.i64 : IrType.i32, unmapped: exit);
    final value = wide ? _get64(t) : _low(t);
    if (code >= 40) {
      final merged = left
          ? b.or(b.and(memory, b.xor(b.shrU(c(-1), bits), c(-1))),
              b.shrU(value, bits))
          : b.or(b.and(memory, b.sub(b.shl(c(1), bits), c(1))),
              b.shl(value, bits));
      b.store(size, address, merged, unmapped: storeExit ?? exit);
      return;
    }
    final merged = left
        ? b.or(b.and(value, b.sub(b.shl(c(1), bits), c(1))),
            b.shl(memory, bits))
        : b.or(b.and(value, b.xor(b.shrU(c(-1), bits), c(-1))),
            b.shrU(memory, bits));
    if (wide) {
      _put64(t, merged);
    } else if (left) {
      _put64(t, b.sext32(merged));
    } else {
      // LWR sign-extends only a whole word and keeps the upper word else
      _put64(
          t,
          b.select(
              b.eq(offset, _c(0)),
              b.sext32(merged),
              b.or(b.and(_get64(t), _c64(-0x100000000)),
                  b.zext32(merged))));
    }
  }

  /// LQC2 and SQC2: [t] names a VF register of VU0. A misaligned address
  /// exits, for the interpreter to raise the address error.
  void _quadVf(bool store, int s, int t, int imm, IrExit exit,
      [IrExit? storeExit]) {
    final address = _checkBase(s, imm, 16, exit);
    if (store) {
      b.store(16, address, _vu0.vfGet(t), unmapped: storeExit ?? exit);
    } else if (t != 0) {
      _vu0.vfSet(
          t, 15, b.load(16, address, type: IrType.v128, unmapped: exit));
    }
  }

  /// the COP2 instructions of [_cop2Supported]
  void _cop2(int op) {
    final rs = (op >>> 21).mask5, t = (op >>> 16).mask5, d = (op >>> 11).mask5;
    switch (rs) {
      case 1: // QMFC2: the four words of VF d to the 128 bits of t
        if (t == 0) return;
        b.ctxStore(_ctxLow(t), _vu0.vfGet(d));
        _wideRegs[t] = _lowRegs[t] = null;
        _isWord[t] = false;
        _const32[t] = null;
        _baseAlign[t] = null;
        _dirty.remove(t);
      case 5: // QMTC2
        if (_dirty.contains(t)) b.ctxStore(_ctxLow(t), _wideRegs[t]!);
        _vu0.vfSet(d, 15, b.ctxLoad(_ctxLow(t), type: IrType.v128));
      case 2: // CFC2
        _word(t, _vu0.readControl(d));
      case 6: // CTC2
        _vu0.writeControl(d, _low(t));
      default:
        _vu0.emit(op);
    }
  }

  /// LWC1 and SWC1: [t] names a COP1 register instead of a general one.
  void _accessF(bool store, int s, int t, int imm, IrExit exit,
      [IrExit? storeExit]) {
    final address = _checkBase(s, imm, 4, exit);
    if (store) {
      b.store(4, address, _fget(t), unmapped: storeExit ?? exit);
      return;
    }
    _fput(t, b.load(4, address, unmapped: exit));
  }

  IrValue _fget(int r) => _fregs[r] ??= b.ctxLoad(ctxFpr + r);

  IrValue _fgetDecoded(int r) => _fdecoded[r] ??= _fdecode(_fget(r));

  void _fput(int r, IrValue value) {
    _fregs[r] = value;
    _fdecoded[r] = _fsplat[r] = null;
    _fdirty.add(r);
  }

  IrValue _faccGet() => _facc ??= b.ctxLoad(ctxFacc);

  IrValue _faccGetDecoded() => _faccDecoded ??= _fdecode(_faccGet());

  void _faccPut(IrValue value) {
    _facc = value;
    _faccDecoded = _faccSplat = null;
    _faccDirty = true;
  }

  /// FCR31 with any pending arithmetic flags folded in (see [_fcrRaise]).
  IrValue _fcrGet() {
    _fcrMaterialize();
    return _fcr ??= b.ctxLoad(ctxFcr31);
  }

  IrValue? _fcrBase;
  IrValue? _lastCause;
  IrValue? _causeOr;
  IrValue? _fcrCond;

  /// The interpreter's _begin: an arithmetic operation clears the cause
  /// bits of FCR31 before it runs. Under the pending scheme below that
  /// clearing is implicit in the fold, so this only opens a sequence.
  void _fcrBegin() {
    _fcrBase ??= _fcr ??= b.ctxLoad(ctxFcr31);
  }

  /// Records an arithmetic operation's flags instead of updating FCR31
  /// in place. A run of arithmetic operations shows only the last one's
  /// cause bits (each operation's _begin clears the previous ones) plus
  /// every operation's sticky mirrors, which nothing clears, so the run
  /// folds into one update when the flags are next observed: at a
  /// compare, a CFC1, a store out of the block, or any other [_fcrGet].
  void _fcrRaise(IrValue cause) {
    _fcrBegin();
    _lastCause = cause;
    _lastMac = null;
    _causeOr = _causeOr == null ? cause : b.or(_causeOr!, cause);
  }

  /// The MAC flags of the operations on vectors, whose lanes are all equal,
  /// until [_fcrMaterialize] turns them into cause bits.
  IrValue? _lastMac, _macOr;

  void _fcrRaiseMac(IrValue mac) {
    _fcrBegin();
    _lastMac = mac;
    _lastCause = null;
    _macOr = _macOr == null ? mac : b.or(_macOr!, mac);
  }

  /// the cause bits O and U of the overflow and the underflow of lane 0
  IrValue _macCause(IrValue mac) => b.or(b.and(mac, _c(_flagO)),
      b.shl(b.and(mac, _c(_flagU >> 3)), _c(3)));

  /// FCR31 with the pending flags, which stay pending.
  IrValue _fcrPending() {
    final cause = _lastMac == null ? _lastCause : _macCause(_lastMac!);
    var causes = _causeOr;
    if (_macOr != null) {
      final raised = _macCause(_macOr!);
      causes = causes == null ? raised : b.or(causes, raised);
    }
    final sticky = causes == null ? null : b.shrU(causes, _c(11));
    final raised = cause == null
        ? (sticky ?? _c(0))
        : (sticky == null ? cause : b.or(cause, sticky));
    return b.or(b.and(_fcrBase!, _c(~_causeMask)), raised);
  }

  void _fcrMaterialize() {
    if (_fcrBase == null) return;
    _fcr = _fcrPending();
    _fcrDirty = true;
    _fcrBase = null;
    _lastCause = _lastMac = null;
    _causeOr = _macOr = null;
  }

  void _fcrSetCondition(IrValue cond) {
    _fcr = b.or(b.and(_fcrGet(), _c(~_conditionBit)), b.shl(cond, _c(23)));
    _fcrCond = cond;
    _fcrDirty = true;
  }

  /// The exact double value of a register image, as binary64 bits. A
  /// normal image (2^23 + fraction) * 2^(exp - 150) is the binary64 with
  /// exponent field exp + 896 and the fraction shifted up by 29 places,
  /// so it is built with integer operations alone; an exponent field of
  /// zero (a denormal image) reads as +0.0, whatever its sign.
  IrValue _fdecode(IrValue bits) {
    final body = b.add(
        b.shl(b.zext32(b.and(bits, _c(0x7fffffff))), _c(29)),
        b.c64Parts(0, 896 << 20));
    final sign = b.shl(b.zext32(b.and(bits, _c(0x80000000))), _c(32));
    return b.select(
        b.eq(b.and(bits, _c(0x7f800000)), _c(0)), _c64(0), b.or(sign, body));
  }

  /// Truncates a binary64 result to a register image, as the interpreter's
  /// encode: returns the image and the cause bits (underflow or overflow)
  /// it raises. An exact zero keeps its sign and raises nothing, and a
  /// nonzero result too small for a normal image flushes to zero.
  (IrValue, IrValue) _fencode(IrValue raw) {
    final hi = b.trunc32(b.shrU(raw, _c(32)));
    final sign = b.and(hi, _c(0x80000000));
    final eeExp = b.sub(b.and(b.shrU(hi, _c(20)), _c(0x7ff)), _c(896));
    final lt1 = b.ltS(eeExp, _c(1));
    final under = b.and(lt1, b.ne(b.shl(raw, _c(1)), _c64(0)));
    final over = b.eq(b.ltS(eeExp, _c(256)), _c(0));
    // For 1 <= eeExp <= 255, (raw >>> 29) holds ((896 + eeExp) << 23) | mant
    // in its low 32 bits; subtracting (896 << 23) mod 2^32 leaves eeExp << 23 | mant.
    final normal = b.or(
        sign, b.sub(b.trunc32(b.shrU(raw, _c(29))), _c(896 << 23)));
    final bits = b.select(
        lt1, sign, b.select(over, b.or(sign, _c(0x7fffffff)), normal));
    final cause = b.select(
        under, _c(_flagU), b.select(over, _c(_flagO), _c(0)));
    return (bits, cause);
  }

  /// Division with the EE zero handling, as the interpreter's _divide: a
  /// zero divisor gives the clamped magnitude with [sign] and raises D,
  /// or I when the dividend is zero too. A divisor is zero when its
  /// exponent field is zero, which is when decode reads it as zero; for
  /// RSQRT the divisor is a square root, whose zero is the same condition
  /// on the original operand, so [yRaw] is that operand's image.
  (IrValue, IrValue) _fdivide(
      IrValue x, IrValue y, IrValue xRaw, IrValue yRaw, IrValue sign) {
    final isY0 = b.eq(b.and(yRaw, _c(0x7f800000)), _c(0));
    final isX0 = b.eq(b.and(xRaw, _c(0x7f800000)), _c(0));
    final (bits, cause) = _fencode(b.floatBinary(IrOp.floatDiv, x, y));
    return (
      b.select(isY0, b.or(sign, _c(0x7fffffff)), bits),
      b.select(isY0, b.select(isX0, _c(_flagI), _c(_flagD)), cause),
    );
  }

  /// [_fdivide] in binary32, or RSQRT when [root] is set.
  (IrValue, IrValue) _fdivideSingle(IrValue xRaw, IrValue yRaw,
      {required bool root}) {
    final isY0 = b.eq(b.and(yRaw, _c(0x7f800000)), _c(0));
    final isX0 = b.eq(b.and(xRaw, _c(0x7f800000)), _c(0));
    final sign =
        b.and(root ? xRaw : b.xor(xRaw, yRaw), _c(0x80000000));
    final x = b.and(xRaw, _c(0x7fffffff)), y = b.and(yRaw, _c(0x7fffffff));
    final magnitude = root ? b.singleDivideRoot(x, y) : b.singleDivide(x, y);
    final cause = b.select(
        b.ltU(_c(0x7f7ffffe), magnitude),
        _c(_flagO),
        b.select(b.or(magnitude, isX0), _c(0), _c(_flagU)));
    return (
      b.or(sign, b.select(isY0, _c(0x7fffffff), magnitude)),
      b.select(isY0, b.select(isX0, _c(_flagI), _c(_flagD)), cause),
    );
  }

  /// The invalid cause a square root raises for a negative nonzero image.
  IrValue _negativeCause(IrValue raw) => b.select(
      b.and(b.shrU(raw, _c(31)), b.ne(b.and(raw, _c(0x7f800000)), _c(0))),
      _c(_flagI),
      _c(0));

  IrValue _fabs(IrValue raw) =>
      b.and(raw, b.c64Parts(0xffffffff, 0x7fffffff));

  /// Encodes [value] into register [fd] and raises the flags of the
  /// encoding and of [extraCause].
  void _fd(int fd, IrValue value, [IrValue? extraCause]) {
    final (bits, cause) = _fencode(value);
    _fcrRaise(extraCause == null ? cause : b.or(cause, extraCause));
    _fput(fd, bits);
  }

  /// Encodes [value] into the accumulator and raises its flags.
  void _faccStore(IrValue value) {
    final (bits, cause) = _fencode(value);
    _fcrRaise(cause);
    _faccPut(bits);
  }

  /// An integer key that orders register images as their values order
  /// under an unsigned comparison: images decode reads as zero collapse
  /// to zero first, then the sign magnitude form maps to an unsigned
  /// order by flipping every bit of a negative image and only the sign
  /// bit of the rest.
  IrValue _forderKey(IrValue bits) {
    final norm = b.select(b.eq(b.and(bits, _c(0x7f800000)), _c(0)), _c(0), bits);
    return b.select(
        b.shrU(norm, _c(31)), b.not(norm), b.or(norm, _c(0x80000000)));
  }

  void _cop1(int op) {
    final fmt = (op >>> 21).mask5, rt = (op >>> 16).mask5;
    final fs = (op >>> 11).mask5, fd = (op >>> 6).mask5;
    switch (fmt) {
      case 0: // MFC1
        _word(rt, _fget(fs));
      case 2: // CFC1
        _word(rt, fs == 31 ? _fcrGet() : _c(fs == 0 ? 0x2e00 : 0));
      case 4: // MTC1
        _fput(fs, _low(rt));
      case 20: // CVT.S.W truncates as VU0 ITOF0 does, and raises nothing
        _fput(fd, b.vExtract(b.vuItof(b.vSplat(_fget(fs)), 0), 0));
      case 6: // CTC1 replaces FCR31 wholesale, pending flags included
        if (fs == 31) {
          _fcrBase = null;
          _lastCause = _lastMac = null;
          _causeOr = _macOr = null;
          _fcrCond = null;
          _fcr = b.and(_low(rt), _c(0x0183ffff));
          _fcrDirty = true;
        }
      default:
        _cop1Single(op.mask6, fs, rt, fd);
    }
  }

  IrValue _fgetSplat(int r) => _fsplat[r] ??= b.vSplat(_fget(r));

  /// The arithmetic of [_cop1Single] on vectors, or false for another
  /// function.
  bool _cop1Vector(int fn, int fs, int ft, int fd) {
    final op = switch (fn) {
      0x00 || 0x18 => IrOp.vuAdd,
      0x01 || 0x19 => IrOp.vuSub,
      0x02 || 0x1a => IrOp.vuMul,
      0x1c || 0x1e => IrOp.vuMadd,
      0x1d || 0x1f => IrOp.vuMsub,
      _ => null,
    };
    if (op == null) return false;
    _fcrBegin();
    final accumulate = op == IrOp.vuMadd || op == IrOp.vuMsub;
    final result = b.vuArithmetic(op, _fgetSplat(fs), _fgetSplat(ft),
        c: accumulate ? _faccSplat ??= b.vSplat(_faccGet()) : null);
    _fcrRaiseMac(b.vuMac(result));
    final bits = b.vExtract(result, 0);
    if (fn == 0x18 || fn == 0x19 || fn == 0x1a || fn >= 0x1e) {
      _faccPut(bits);
      _faccSplat = result;
    } else {
      _fput(fd, bits);
      _fsplat[fd] = result;
    }
    return true;
  }

  void _cop1Single(int fn, int fs, int ft, int fd) {
    if (single && _cop1Vector(fn, fs, ft, fd)) return;
    IrValue a() => _fgetDecoded(fs);
    IrValue c() => _fgetDecoded(ft);
    switch (fn) {
      case 0x00:
        _fcrBegin();
        _fd(fd, b.floatBinary(IrOp.floatAdd, a(), c()));
      case 0x01:
        _fcrBegin();
        _fd(fd, b.floatBinary(IrOp.floatSub, a(), c()));
      case 0x02:
        _fcrBegin();
        _fd(fd, b.floatBinary(IrOp.floatMul, a(), c()));
      case 0x03:
        _fcrBegin();
        final fsRaw = _fget(fs), ftRaw = _fget(ft);
        final (bits, cause) = single
            ? _fdivideSingle(fsRaw, ftRaw, root: false)
            : _fdivide(a(), c(), fsRaw, ftRaw,
                b.and(b.xor(fsRaw, ftRaw), _c(0x80000000)));
        _fcrRaise(cause);
        _fput(fd, bits);
      case 0x04: // SQRT
        _fcrBegin();
        final ftRaw = _fget(ft);
        if (single) {
          _fcrRaise(_negativeCause(ftRaw));
          _fput(fd, b.singleSqrt(b.and(ftRaw, _c(0x7fffffff))));
        } else {
          _fd(fd, b.floatSqrt(_fabs(c())), _negativeCause(ftRaw));
        }
      case 0x05: // ABS
        _fcrBegin();
        _fput(fd, b.and(_fget(fs), _c(0x7fffffff)));
      case 0x06: // MOV
        _fput(fd, _fget(fs));
      case 0x07: // NEG
        _fcrBegin();
        _fput(fd, b.xor(_fget(fs), _c(0x80000000)));
      case 0x16: // RSQRT
        _fcrBegin();
        final fsRaw = _fget(fs), ftRaw = _fget(ft);
        final (bits, cause) = single
            ? _fdivideSingle(fsRaw, ftRaw, root: true)
            : _fdivide(a(), b.floatSqrt(_fabs(c())), fsRaw, ftRaw,
                b.and(fsRaw, _c(0x80000000)));
        _fcrRaise(b.or(cause, _negativeCause(ftRaw)));
        _fput(fd, bits);
      case 0x18:
        _fcrBegin();
        _faccStore(b.floatBinary(IrOp.floatAdd, a(), c()));
      case 0x19:
        _fcrBegin();
        _faccStore(b.floatBinary(IrOp.floatSub, a(), c()));
      case 0x1a:
        _fcrBegin();
        _faccStore(b.floatBinary(IrOp.floatMul, a(), c()));
      case 0x1c: // MADD
        _fcrBegin();
        _fd(
            fd,
            b.floatBinary(IrOp.floatAdd, _faccGetDecoded(),
                b.floatBinary(IrOp.floatMul, a(), c())));
      case 0x1d: // MSUB
        _fcrBegin();
        _fd(
            fd,
            b.floatBinary(IrOp.floatSub, _faccGetDecoded(),
                b.floatBinary(IrOp.floatMul, a(), c())));
      case 0x1e: // MADDA
        _fcrBegin();
        _faccStore(b.floatBinary(IrOp.floatAdd, _faccGetDecoded(),
            b.floatBinary(IrOp.floatMul, a(), c())));
      case 0x1f: // MSUBA
        _fcrBegin();
        _faccStore(b.floatBinary(IrOp.floatSub, _faccGetDecoded(),
            b.floatBinary(IrOp.floatMul, a(), c())));
      case 0x24: // CVT.W.S
        final fsRaw = _fget(fs);
        final exp = b.and(b.shrU(fsRaw, _c(23)), _c(0xff));
        final clamped = b.select(
            b.shrU(fsRaw, _c(31)), _c(0x80000000), _c(0x7fffffff));
        _fput(
            fd,
            b.select(b.eq(b.ltS(exp, _c(158)), _c(0)), clamped,
                b.floatToInt(a(), truncate: true)));
      case 0x28: // MAX: fs when fs >= ft
        final fsRaw = _fget(fs), ftRaw = _fget(ft);
        _fput(
            fd,
            b.select(b.eq(b.ltU(_forderKey(fsRaw), _forderKey(ftRaw)), _c(0)),
                fsRaw, ftRaw));
      case 0x29: // MIN: fs when fs <= ft
        final fsRaw = _fget(fs), ftRaw = _fget(ft);
        _fput(
            fd,
            b.select(b.eq(b.ltU(_forderKey(ftRaw), _forderKey(fsRaw)), _c(0)),
                fsRaw, ftRaw));
      case 0x30: // C.F
        _fcrSetCondition(_c(0));
      case 0x32: // C.EQ
        _fcrSetCondition(b.eq(_forderKey(_fget(fs)), _forderKey(_fget(ft))));
      case 0x34: // C.LT
        _fcrSetCondition(b.ltU(_forderKey(_fget(fs)), _forderKey(_fget(ft))));
      case 0x36: // C.LE
        _fcrSetCondition(
            b.eq(b.ltU(_forderKey(_fget(ft)), _forderKey(_fget(fs))), _c(0)));
    }
  }
}
