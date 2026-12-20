import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../../util/int.dart';
import '../cpu/gekko.dart';
import 'gekko_idle.dart';

/// Translates Gekko code to IR blocks. The interpreter in `cpu/gekko.dart`
/// is the reference: a block has the same effects as interpreting its
/// instructions one by one.
///
/// The GPRs, CR, XER, LR and CTR are the first words of [Gekko.state],
/// which lives in the context at [ctxState]. A block keeps them in i32
/// values and stores the changed ones at its end or on an exit.
///
/// Blocks assume the standard BAT mapping ([GekkoMmu.standard]): an
/// effective address with bits 0b10x0 in its top nibble (0x80000000 and
/// 0xc0000000 to 0x8fffffff and 0xcfffffff) reaches the physical address
/// in its low 28 bits, which the runtime masks. Only main memory is mapped
/// there, so device registers and unmapped addresses leave through the
/// unmapped exit of the access. A store that has written to the
/// write-gather pipe ([pipeSites]) instead calls the bus through
/// [pipeHelper] when its address is in the pipe page. Any other effective address and an
/// unaligned access leave before the instruction, and the interpreter
/// executes it.
///
/// Bit 0 of the tag is MSR[FP]. With it the floating point and
/// paired-single instructions are compiled except for the moves to FPSCR
/// (mtfsf, mtfsfi, mtfsb0, mtfsb1 and mcrfs) and dcbz_l. The estimates
/// fres, frsqrte, ps_res and ps_rsqrte give the exact quotient or root
/// rounded to the result, as the interpreter does. The FPRs, as
/// doubles in [Gekko.ps0] and [Gekko.ps1], FPSCR and the GQRs are words
/// of the state, kept in values as the GPRs.
///
/// The interpreter updates the exception bits of FPSCR only for invalid
/// operations and divisions by zero, which need a NaN, an infinity or a
/// zero divisor among the operands, and for out of range conversions. The
/// blocks leave before the instruction for such operands, and also when
/// a result is not finite, because the IR leaves nonfinite values
/// unspecified. Otherwise the arithmetic is the same double operations
/// and roundings to single as in the interpreter, and the block computes
/// FPRF (or FPCC for the compares) from the result and CR1 for the Rc
/// forms as the interpreter does, so that FPSCR stays exact.
///
/// psq_l and psq_st read their GQR at run time. The type of the GQR is
/// the one at translation, which the block checks before the access: a
/// different type leaves with [reasonGqr] so that the adapter can
/// translate the block again.
///
/// A short loop that only polls ([GekkoIdle]) leaves with [reasonIdle]
/// when it branches back to its head, so that the adapter can check it
/// and skip the time it waits.
///
/// A block stays on one page of guest code. The instructions that the
/// translator does not handle end the block with [reasonInterpret] at their
/// address, so the adapter interprets them next.
final class GekkoTranslator {
  static const maxInstructions = 32;
  static const ctxState = JitCtx.user;
  /// The context word after the state: nonzero when an interrupt is
  /// pending at the entry of the run, which an mtmsr that sets MSR[EE]
  /// must leave for.
  static const ctxPending = ctxState + Gekko.stateWords;
  static const ctxWords = ctxPending + 1;

  /// The block left before an instruction that the interpreter executes.
  static const reasonInterpret = JitReason.user;

  /// A store found its page unmapped for writing, as a protected code page
  /// is; the address is in [JitCtx.faultAddr].
  static const reasonStore = JitReason.user + 1;

  /// The type of a GQR differs from the one the block was translated for;
  /// the interpreter executes the instruction at the exit.
  static const reasonGqr = JitReason.user + 2;

  /// The closing branch of an idle loop was taken; the exit is at the
  /// head of the loop.
  static const reasonIdle = JitReason.user + 3;

  /// A load found its page unmapped, as a device register is; the
  /// address is in [JitCtx.faultAddr] and the interpreter executes the
  /// instruction at the exit.
  static const reasonLoad = JitReason.user + 5;

  /// mtmsr has set MSR[EE] with an interrupt pending ([ctxPending]); the
  /// exit is after it, so that the adapter takes the interrupt.
  static const reasonInterrupts = JitReason.user + 4;

  static const _cr = Gekko.crWord,
      _xer = Gekko.xerWord,
      _lr = Gekko.lrWord,
      _ctr = Gekko.ctrWord,
      _fpscr = Gekko.fpscrWord,
      _msr = Gekko.msrWord;
  static const _registers = Gekko.stateWords;

  /// The tag bit of MSR[FP].
  static const tagFp = 1;
  static const _m = 0xffffffff;

  /// The code word at an address, or null when it cannot be compiled.
  final int? Function(int pc) fetch;

  /// Whether the page of an address was released from code protection;
  /// a block there ends after each store so that the next block guards
  /// the words it may have changed.
  final bool Function(int pc) isReleased;
  final int pageBytes;

  /// The current value of GQR[i].
  final int Function(int i) gqr;

  /// Told of each idle loop that a block closes, with its head and its
  /// number of instructions.
  final void Function(int head, int length)? onIdleLoop;

  /// The blocks, by their start, that check a GQR type at an address.
  final gqrChecks = <int, Set<int>>{};

  /// The helper that writes to the write-gather pipe: (physical address,
  /// value, size) to the bus, returning 1 when the write raised an
  /// interrupt; null when the stores always take the generic path.
  final int? pipeHelper;

  /// The addresses of the stores that wrote to the write-gather pipe
  /// ([pipePage]). Such a store calls [pipeHelper] directly, after a check
  /// that its address is in the pipe page; any other address leaves for
  /// the interpreter before the instruction.
  final pipeSites = <int>{};

  /// The helper that reads a device register: (physical address, size) to
  /// the value through the bus; null when loads take the generic path.
  final int? deviceReadHelper;

  /// The loads that read a device register, by address, with the page of
  /// the register in the standard mapping. Such a load calls
  /// [deviceReadHelper] when its address is in that page; any other
  /// address leaves for the interpreter before the instruction.
  final deviceLoadSites = <int, int>{};

  /// The page of the write-gather pipe in the effective address space of
  /// the standard mapping (bits 0b10x0 in the top nibble), and its mask.
  static const pipePage = 0x8c008000, pipePageMask = 0xbffff000;

  GekkoTranslator(this.fetch, this.isReleased, this.pageBytes,
      {int Function(int i)? gqr,
      this.onIdleLoop,
      this.pipeHelper,
      this.deviceReadHelper})
      : gqr = gqr ?? ((_) => 0);

  late IrBuilder b;
  int _tag = 0;
  final _values = List<IrValue?>.filled(_registers, null);
  final _isDirty = List<bool>.filled(_registers, false);
  final _dirty = <int>[];

  /// The address and the index in the block of the instruction lowered.
  int _pc = 0, _spent = 0, _start = 0;
  IrExit? _interpretExit, _storeExit, _loadExit;

  /// Whether the current instruction has checked its pipe address, and
  /// whether one of its pipe writes raised an interrupt (1).
  bool _pipeChecked = false;
  IrValue? _pipeRaised;

  /// The address at which the block goes on after the current
  /// instruction, a branch that it follows ([_follows]), or null for the
  /// next one.
  int? _next;

  /// The conditions of the current instruction under which it leaves for
  /// the interpreter, checked by [_checkBad] before it writes anything.
  IrValue? _bad;
  IrTerm? _term;

  IrValue _c(int v) => b.c32(v & _m);
  IrValue _get(int i) => _values[i] ??= b.ctxLoad(ctxState + i);
  void _put(int i, IrValue v) {
    _values[i] = v;
    if (!_isDirty[i]) {
      _isDirty[i] = true;
      _dirty.add(i);
    }
  }

  /// rA, or zero for r0, as the d(rA) and rA|0 forms read it.
  IrValue _base(int ra) => ra == 0 ? _c(0) : _get(ra);

  IrExit _snapshot(int reason, int pc) =>
      IrExit(reason, pc, tag: _tag, spent: _spent, stores: [
        for (final i in _dirty) (ctxState + i, _values[i]!),
      ]);

  /// The exit before the current instruction, to the interpreter.
  IrExit get _interpret => _interpretExit ??= _snapshot(reasonInterpret, _pc);
  IrExit get _storeFault => _storeExit ??= _snapshot(reasonStore, _pc);
  IrExit get _loadFault => _loadExit ??= _snapshot(reasonLoad, _pc);

  void _flush() {
    for (final i in _dirty) {
      b.ctxStore(ctxState + i, _values[i]!);
    }
  }

  /// The block at [pc], or null when its first instruction is not
  /// handled.
  IrBlock? translate(int pc, int tag) {
    b = IrBuilder(pc, tag: tag);
    _tag = tag;
    _values.fillRange(0, _registers, null);
    _isDirty.fillRange(0, _registers, false);
    _dirty.clear();
    _term = null;
    _spent = 0;
    _start = pc;
    final pageEnd = (pc & -pageBytes) + pageBytes;
    final stopAfterStore = isReleased(pc);
    var at = pc;
    var interpret = false;
    while (at < pageEnd && _spent < maxInstructions) {
      final op = fetch(at);
      _pc = at;
      _interpretExit = _storeExit = _loadExit = null;
      _bad = null;
      _pipeChecked = false;
      _pipeRaised = null;
      _next = null;
      if (op == null || !_lower(op)) {
        interpret = true;
        break;
      }
      b.guard(at, op, endian: IrEndian.big);
      if (_pipeRaised case final raised?) {
        // the device raised an interrupt: leave after the instruction for
        // the adapter to take it
        b.exitIf(
            b.ne(raised, _c(0)),
            IrExit(reasonInterrupts, at + 4 & _m,
                tag: tag,
                spent: _spent + 1,
                stores: [
                  for (final i in _dirty) (ctxState + i, _values[i]!),
                ]));
      }
      if (_term case final term?) {
        _flush();
        return b.finish(term, cost: _spent + 1);
      }
      _spent++;
      at = _next ?? at + 4 & _m;
      if (stopAfterStore && _stores(op)) break;
    }
    if (_spent == 0) return null;
    if (interpret) {
      return b.finish(IrExitTerm(_snapshot(reasonInterpret, at)), cost: _spent);
    }
    _flush();
    return b.finish(IrJump(at, tag: tag), cost: _spent);
  }

  @pragma('vm:prefer-inline')
  static bool _stores(int op) {
    final code = op >>> 26;
    if (code >= 36 && code <= 39 ||
        code == 44 ||
        code == 45 ||
        code == 47 ||
        code >= 52 && code <= 55 ||
        code == 60 ||
        code == 61 ||
        code == 4 && op >> 1 & 31 == 7) {
      return true;
    }
    return code == 31 &&
        const [
          151,
          183,
          215,
          247,
          407,
          439,
          662,
          918,
          1014,
          663,
          695,
          727,
          759,
          983
        ].contains((op >> 1).mask10);
  }

  static int _simm(int op) => (op.mask16 ^ 0x8000) - 0x8000;

  /// The mask of rlwinm, rlwimi and rlwnm.
  static int _mask(int mb, int me) {
    final m1 = _m >> mb, m2 = _m << (31 - me) & _m;
    return mb <= me ? m1 & m2 : m1 | m2;
  }

  // flags

  IrValue _so() => b.shrU(_get(_xer), _c(31));

  /// CR0 from the result [v] and XER[SO].
  void _cr0(IrValue v) {
    final zero = _c(0);
    final f = b.or(
        b.or(b.shl(b.ltS(v, zero), _c(3)), b.shl(b.ltS(zero, v), _c(2))),
        b.or(b.shl(b.eq(v, zero), _c(1)), _so()));
    _put(_cr, b.or(b.and(_get(_cr), _c(0x0fffffff)), b.shl(f, _c(28))));
  }

  void _compare(int field, IrValue x, IrValue y, {required bool signed}) {
    final shift = 28 - (field << 2);
    final lt = signed ? b.ltS(x, y) : b.ltU(x, y);
    final gt = signed ? b.ltS(y, x) : b.ltU(y, x);
    final f = b.or(b.or(b.shl(lt, _c(3)), b.shl(gt, _c(2))),
        b.or(b.shl(b.eq(x, y), _c(1)), _so()));
    _put(_cr, b.or(b.and(_get(_cr), _c(~(15 << shift))), b.shl(f, _c(shift))));
  }

  /// XER[OV] from [ov] (0 or 1), and XER[SO] when it is set.
  void _overflow(IrValue ov) => _put(
      _xer,
      b.or(b.and(_get(_xer), _c(0xbfffffff)),
          b.select(ov, _c(0xc0000000), _c(0))));

  /// XER[CA] from [ca] (0 or 1).
  void _carry(IrValue ca) =>
      _put(_xer, b.or(b.and(_get(_xer), _c(0xdfffffff)), b.shl(ca, _c(29))));

  IrValue _ca() => b.and(b.shrU(_get(_xer), _c(29)), _c(1));

  /// The sum of [x], [y] and [carryIn] with its carry out.
  (IrValue, IrValue) _add(IrValue x, IrValue y, IrValue? carryIn) {
    var w = b.add(b.zext32(x), b.zext32(y));
    if (carryIn != null) w = b.add(w, b.zext32(carryIn));
    return (b.trunc32(w), b.trunc32(b.shrU(w, _c(32))));
  }

  /// Writes the sum [s] of [x] and [y] (and a carry in) to rD with the OE
  /// and Rc forms.
  void _sum(int op, IrValue x, IrValue y, IrValue s) {
    if (op.bit10) {
      _overflow(b.shrU(b.and(b.xor(x, s), b.xor(y, s)), _c(31)));
    }
    _put((op >> 21).mask5, s);
    if (op.bit0) _cr0(s);
  }

  void _sumCarry(int op, IrValue x, IrValue y, IrValue? carryIn) {
    final (s, ca) = _add(x, y, carryIn);
    _carry(ca);
    _sum(op, x, y, s);
  }

  /// Writes a logical result to rA with the Rc form.
  void _logical(int op, IrValue v) {
    _put((op >> 16).mask5, v);
    if (op.bit0) _cr0(v);
  }

  /// The product or quotient result [v] in rD with the Rc form.
  void _result(int op, IrValue v) {
    _put((op >> 21).mask5, v);
    if (op.bit0) _cr0(v);
  }

  IrValue _rotate(IrValue v, int n) =>
      n == 0 ? v : b.or(b.shl(v, _c(n)), b.shrU(v, _c(32 - n)));

  IrValue _crBit(int n) => b.and(b.shrU(_get(_cr), _c(31 - n)), _c(1));

  void _setCrBit(int op, IrValue bit) {
    final shift = 31 - ((op >> 21).mask5);
    _put(
        _cr,
        b.or(b.and(_get(_cr), _c(~(1 << shift))),
            b.shl(b.and(bit, _c(1)), _c(shift))));
  }

  /// The number of leading zeros of [v], by halving the search.
  IrValue _leadingZeros(IrValue v) {
    var x = v;
    IrValue? n;
    for (final (bits, limit) in const [
      (16, 0x10000),
      (8, 0x1000000),
      (4, 0x10000000),
      (2, 0x40000000),
      (1, 0x80000000),
    ]) {
      final shift = b.shl(b.ltU(x, _c(limit)), _c(bits.bitLength - 1));
      x = b.shl(x, shift);
      n = n == null ? shift : b.add(n, shift);
    }
    // zero counts 31 so far
    return b.add(n!, b.eq(v, _c(0)));
  }

  // memory

  /// Leaves before an access of [size] bytes at [ea] outside the standard
  /// segments or not aligned.
  void _check(IrValue ea, int size) => b.exitIf(
      b.ne(b.and(ea, _c(0xb0000000 | size - 1)), _c(0x80000000)), _interpret);

  IrValue _load(int size, IrValue ea,
      {bool signed = false, IrEndian endian = IrEndian.big}) {
    final helper = deviceReadHelper;
    final page = deviceLoadSites[_pc];
    if (helper != null &&
        page != null &&
        size <= 4 &&
        endian == IrEndian.big) {
      // a device register: through the bus when the address is in its page
      b.exitIf(b.ne(b.and(ea, _c(pipePageMask)), _c(page)), _interpret);
      final v = b.call(helper, b.and(ea, _c(0x0fffffff)), _c(size));
      if (!signed || size == 4) return v;
      return size == 1 ? b.sext8(v) : b.sext16(v);
    }
    _check(ea, size);
    return b.load(size, ea,
        signed: signed,
        type: size == 8 ? IrType.i64 : IrType.i32,
        endian: endian,
        unmapped: _loadFault);
  }

  void _store(int size, IrValue ea, IrValue v,
      {IrEndian endian = IrEndian.big}) {
    final helper = pipeHelper;
    if (helper != null &&
        endian == IrEndian.big &&
        pipeSites.contains(_pc)) {
      _pipeStore(helper, size, ea, v);
      return;
    }
    _check(ea, size);
    b.store(size, ea, v, endian: endian, unmapped: _storeFault);
  }

  /// A store of a pipe site: the bus write through [helper] when [ea] is
  /// in the pipe page, else an exit to the interpreter before the
  /// instruction (checked once, at its first store). An 8-byte value is
  /// written as two words, high first, as the interpreter does.
  void _pipeStore(int helper, int size, IrValue ea, IrValue v) {
    if (!_pipeChecked) {
      _pipeChecked = true;
      b.exitIf(b.ne(b.and(ea, _c(pipePageMask)), _c(pipePage)), _interpret);
    }
    final pa = b.and(ea, _c(0x0fffffff));
    IrValue raised;
    if (size == 8) {
      raised = b.or(b.call(helper, pa, _high(v), _c(4)),
          b.call(helper, b.add(pa, _c(4)), b.trunc32(v), _c(4)));
    } else {
      raised = b.call(helper, pa, v, _c(size));
    }
    final before = _pipeRaised;
    _pipeRaised = before == null ? raised : b.or(before, raised);
  }

  /// A load into rD from [ea], writing [ea] to rA for the update forms.
  void _loadTo(int op, IrValue ea, int size,
      {bool signed = false,
      bool update = false,
      IrEndian endian = IrEndian.big}) {
    final v = _load(size, ea, signed: signed, endian: endian);
    _put((op >> 21).mask5, v);
    if (update) _put((op >> 16).mask5, ea);
  }

  void _storeFrom(int op, IrValue ea, int size,
      {bool update = false, IrEndian endian = IrEndian.big}) {
    _store(size, ea, _get((op >> 21).mask5), endian: endian);
    if (update) _put((op >> 16).mask5, ea);
  }

  // branches

  /// The condition of BO and BI, decrementing CTR when BO asks for it and
  /// [decrement] allows it, or null for an unconditional branch.
  IrValue? _condition(int op, {bool decrement = true}) {
    final bo = (op >> 21).mask5, bi = (op >> 16).mask5;
    IrValue? cond;
    if (decrement && !bo.bit2) {
      final ctr = b.sub(_get(_ctr), _c(1));
      _put(_ctr, ctr);
      cond = bo.bit1 ? b.eq(ctr, _c(0)) : b.ne(ctr, _c(0));
    }
    if (!bo.bit4) {
      final bit = b.and(_get(_cr), _c(1 << (31 - bi)));
      final ok = bo.bit3 ? b.ne(bit, _c(0)) : b.eq(bit, _c(0));
      cond = cond == null ? ok : b.and(cond, ok);
    }
    return cond;
  }

  void _link(int op) {
    if (op.bit0) _put(_lr, _c(_pc + 4));
  }

  void _branchTo(IrValue target, IrValue? cond) {
    final next = _pc + 4 & _m;
    _term = IrJumpDyn(cond == null ? target : b.select(cond, target, _c(next)),
        tag: _tag);
  }

  /// Whether the block goes on at the [target] of the branch [op] (taken
  /// or not), leaving through a linked exit when the branch is not taken.
  /// A short forward branch without link, which mostly skips a rarely run
  /// part, is followed when the block stays within [maxInstructions]
  /// words of its start, as [GekkoJit] looks for the blocks holding an
  /// address there.
  bool _follows(int op, int target) =>
      !op.bit0 &&
      target > _pc &&
      target - _pc <= maxSkip * 4 &&
      target < _start + maxInstructions * 4;

  /// The longest forward branch, in instructions, that a block follows.
  static const maxSkip = 8;

  /// Ends the block at the closing branch of an idle loop (to [target]
  /// when [cond] holds, or always) with [reasonIdle], and returns whether
  /// it did.
  bool _closesIdleLoop(int op, int target, IrValue? cond) {
    if (op.bit0 || target > _pc) return false;
    final length = (_pc - target >> 2) + 1;
    if (length > GekkoIdle.maxLength ||
        GekkoIdle.loopAt(target, fetch) != length) {
      return false;
    }
    onIdleLoop?.call(target, length);
    final idle = IrExit(reasonIdle, target,
        tag: _tag,
        spent: _spent + 1,
        stores: [for (final i in _dirty) (ctxState + i, _values[i]!)]);
    if (cond == null) {
      _term = IrExitTerm(idle);
    } else {
      b.exitIf(cond, idle);
      _term = IrJump(_pc + 4 & _m, tag: _tag);
    }
    return true;
  }

  // lowering

  /// Lowers [op], or returns false before emitting anything when the
  /// interpreter must execute it.
  bool _lower(int op) {
    final rd = (op >> 21).mask5, ra = (op >> 16).mask5;
    switch (op >>> 26) {
      case 7: // mulli
        _put(rd, b.mul(_get(ra), _c(_simm(op))));
      case 8: // subfic
        final (s, ca) = _add(b.not(_get(ra)), _c(_simm(op)), _c(1));
        _put(rd, s);
        _carry(ca);
      case 10: // cmpli
        _compare((op >> 23).mask3, _get(ra), _c(op.mask16), signed: false);
      case 11: // cmpi
        _compare((op >> 23).mask3, _get(ra), _c(_simm(op)), signed: true);
      case 12: // addic
      case 13: // addic.
        final (s, ca) = _add(_get(ra), _c(_simm(op)), null);
        _put(rd, s);
        _carry(ca);
        if (op.bit26) _cr0(s);
      case 14: // addi
        _put(rd, ra == 0 ? _c(_simm(op)) : b.add(_get(ra), _c(_simm(op))));
      case 15: // addis
        final v = (op.mask16) << 16;
        _put(rd, ra == 0 ? _c(v) : b.add(_get(ra), _c(v)));
      case 16: // bc
        _link(op);
        final cond = _condition(op);
        final d = (op & 0xfffc ^ 0x8000) - 0x8000;
        final target = (op.bit1 ? d : _pc + d) & _m;
        if (_closesIdleLoop(op, target, cond)) return true;
        if (_follows(op, target)) {
          // the other way leaves through a linked exit
          if (cond != null) {
            b.exitIf(
                b.eq(cond, _c(0)),
                IrExit(reasonInterpret, _pc + 4 & _m,
                    tag: _tag,
                    link: true,
                    spent: _spent + 1,
                    stores: [
                      for (final i in _dirty) (ctxState + i, _values[i]!),
                    ]));
          }
          _next = target;
          return true;
        }
        _term = cond == null
            ? IrJump(target, tag: _tag)
            : IrBranch(cond, target, _pc + 4 & _m,
                tagTrue: _tag, tagFalse: _tag);
      case 18: // b
        _link(op);
        final d = (op & 0x3fffffc ^ 0x2000000) - 0x2000000;
        final target = (op.bit1 ? d : _pc + d) & _m;
        if (_closesIdleLoop(op, target, null)) return true;
        if (_follows(op, target)) {
          _next = target;
          return true;
        }
        _term = IrJump(target, tag: _tag);
      case 19:
        return _lower19(op);
      case 20: // rlwimi
        final m = _mask((op >> 6).mask5, (op >> 1).mask5);
        _logical(
            op,
            b.or(b.and(_rotate(_get(rd), (op >> 11).mask5), _c(m)),
                b.and(_get(ra), _c(~m))));
      case 21: // rlwinm
        final m = _mask((op >> 6).mask5, (op >> 1).mask5);
        _logical(op, b.and(_rotate(_get(rd), (op >> 11).mask5), _c(m)));
      case 23: // rlwnm
        final m = _mask((op >> 6).mask5, (op >> 1).mask5);
        final n = b.and(_get((op >> 11).mask5), _c(31));
        final v = _get(rd);
        // a count of zero shifts right by 32 & 31 = 0, which ORs v with v
        final rotated = b.or(b.shl(v, n), b.shrU(v, b.sub(_c(32), n)));
        _logical(op, b.and(rotated, _c(m)));
      case 24: // ori
        _put(ra, b.or(_get(rd), _c(op.mask16)));
      case 25: // oris
        _put(ra, b.or(_get(rd), _c((op.mask16) << 16)));
      case 26: // xori
        _put(ra, b.xor(_get(rd), _c(op.mask16)));
      case 27: // xoris
        _put(ra, b.xor(_get(rd), _c((op.mask16) << 16)));
      case 28: // andi.
        _logical(op | 1, b.and(_get(rd), _c(op.mask16)));
      case 29: // andis.
        _logical(op | 1, b.and(_get(rd), _c((op.mask16) << 16)));
      case 31:
        return _lower31(op);
      case 32: // lwz
        _loadTo(op, b.add(_base(ra), _c(_simm(op))), 4);
      case 33: // lwzu
        _loadTo(op, b.add(_base(ra), _c(_simm(op))), 4, update: true);
      case 34: // lbz
        _loadTo(op, b.add(_base(ra), _c(_simm(op))), 1);
      case 35: // lbzu
        _loadTo(op, b.add(_base(ra), _c(_simm(op))), 1, update: true);
      case 36: // stw
        _storeFrom(op, b.add(_base(ra), _c(_simm(op))), 4);
      case 37: // stwu
        _storeFrom(op, b.add(_base(ra), _c(_simm(op))), 4, update: true);
      case 38: // stb
        _storeFrom(op, b.add(_base(ra), _c(_simm(op))), 1);
      case 39: // stbu
        _storeFrom(op, b.add(_base(ra), _c(_simm(op))), 1, update: true);
      case 40: // lhz
        _loadTo(op, b.add(_base(ra), _c(_simm(op))), 2);
      case 41: // lhzu
        _loadTo(op, b.add(_base(ra), _c(_simm(op))), 2, update: true);
      case 42: // lha
        _loadTo(op, b.add(_base(ra), _c(_simm(op))), 2, signed: true);
      case 43: // lhau
        _loadTo(op, b.add(_base(ra), _c(_simm(op))), 2,
            signed: true, update: true);
      case 44: // sth
        _storeFrom(op, b.add(_base(ra), _c(_simm(op))), 2);
      case 45: // sthu
        _storeFrom(op, b.add(_base(ra), _c(_simm(op))), 2, update: true);
      case 46: // lmw
        // All words are read before a register changes, so an exit at
        // any of them leaves the state of the instruction's start. An
        // aligned run that leaves its segment passes unmapped pages first.
        final ea = b.add(_base(ra), _c(_simm(op)));
        _check(ea, 4);
        final words = [
          for (var i = rd; i < 32; i++)
            b.load(4, b.add(ea, _c((i - rd) * 4)),
                endian: IrEndian.big, unmapped: _interpret),
        ];
        for (var i = rd; i < 32; i++) {
          _put(i, words[i - rd]);
        }
      case >= 48 && <= 55:
        return _tag & tagFp != 0 && _floatMemory(op);
      case 56 || 57 || 60 || 61:
        return _tag & tagFp != 0 && _quantizedImmediate(op);
      case 59:
        return _tag & tagFp != 0 && _single(op);
      case 63:
        return _tag & tagFp != 0 && _double(op);
      case 4:
        return _tag & tagFp != 0 && _paired(op);
      case 47: // stmw
        // An exit after some words were stored leaves them for the
        // interpreter to store again with the same values.
        final ea = b.add(_base(ra), _c(_simm(op)));
        _check(ea, 4);
        for (var i = rd; i < 32; i++) {
          b.store(4, b.add(ea, _c((i - rd) * 4)), _get(i),
              endian: IrEndian.big, unmapped: _storeFault);
        }
      default:
        return false;
    }
    return true;
  }

  /// Primary opcode 19: the branches to LR and CTR, the CR logic and
  /// isync. rfi is left to the interpreter.
  bool _lower19(int op) {
    switch ((op >> 1).mask10) {
      case 0: // mcrf
        final d = 28 - (op >> 21 & 0x1c), s = 28 - (op >> 16 & 0x1c);
        final cr = _get(_cr);
        _put(
            _cr,
            b.or(b.and(cr, _c(~(15 << d))),
                b.shl(b.and(b.shrU(cr, _c(s)), _c(15)), _c(d))));
      case 16: // bclr
        final target = b.and(_get(_lr), _c(0xfffffffc));
        _link(op);
        _branchTo(target, _condition(op));
      case 528: // bcctr
        _link(op);
        _branchTo(b.and(_get(_ctr), _c(0xfffffffc)),
            _condition(op, decrement: false));
      case 33: // crnor
        _setCrBit(
            op, b.not(b.or(_crBit((op >> 16).mask5), _crBit((op >> 11).mask5))));
      case 129: // crandc
        _setCrBit(
            op, b.and(_crBit((op >> 16).mask5), b.not(_crBit((op >> 11).mask5))));
      case 193: // crxor
        _setCrBit(op, b.xor(_crBit((op >> 16).mask5), _crBit((op >> 11).mask5)));
      case 225: // crnand
        _setCrBit(
            op, b.not(b.and(_crBit((op >> 16).mask5), _crBit((op >> 11).mask5))));
      case 257: // crand
        _setCrBit(op, b.and(_crBit((op >> 16).mask5), _crBit((op >> 11).mask5)));
      case 289: // creqv
        _setCrBit(
            op, b.not(b.xor(_crBit((op >> 16).mask5), _crBit((op >> 11).mask5))));
      case 417: // crorc
        _setCrBit(
            op, b.or(_crBit((op >> 16).mask5), b.not(_crBit((op >> 11).mask5))));
      case 449: // cror
        _setCrBit(op, b.or(_crBit((op >> 16).mask5), _crBit((op >> 11).mask5)));
      case 50: // rfi
        // Compiled when only MSR[EE] and MSR[RI] change, as for mtmsr. When
        // EE turns on with an interrupt pending, the interpreter executes
        // the instruction and takes the interrupt after it.
        const restored = 0x87c0ffff;
        final old = _get(_msr);
        final v = b.or(b.and(old, _c(~restored)),
            b.and(_get(Gekko.srr1Word), _c(restored)));
        _fail(b.ne(b.and(b.xor(v, old), _c(~_msrCompiled)), _c(0)));
        _fail(b.and(b.ne(b.and(b.and(v, b.not(old)), _c(0x8000)), _c(0)),
            b.ne(b.ctxLoad(ctxPending), _c(0))));
        _supervisor();
        _put(_msr, v);
        _branchTo(b.and(_get(Gekko.srr0Word), _c(0xfffffffc)), null);
      case 150: // isync
        break;
      default:
        return false;
    }
    return true;
  }

  /// The MSR bits that compiled mtmsr and rfi may change: EE and RI.
  static const _msrCompiled = 0x8002;

  /// Primary opcode 31: the register forms of the integer instructions,
  /// the indexed loads and stores, dcbz, the cache hints and the moves of
  /// CR, XER, LR and CTR.
  bool _lower31(int op) {
    final rd = (op >> 21).mask5, ra = (op >> 16).mask5, rb = (op >> 11).mask5;
    IrValue indexed() => b.add(_base(ra), _get(rb));
    IrValue updated() => b.add(_get(ra), _get(rb));
    switch ((op >> 1).mask10) {
      case 0: // cmp
        _compare((op >> 23).mask3, _get(ra), _get(rb), signed: true);
      case 32: // cmpl
        _compare((op >> 23).mask3, _get(ra), _get(rb), signed: false);

      // arithmetic; the OE forms are the codes plus 512
      case 266: // add
      case 778:
        final x = _get(ra), y = _get(rb);
        _sum(op, x, y, b.add(x, y));
      case 10: // addc
      case 522:
        _sumCarry(op, _get(ra), _get(rb), null);
      case 138: // adde
      case 650:
        _sumCarry(op, _get(ra), _get(rb), _ca());
      case 202: // addze
      case 714:
        _sumCarry(op, _get(ra), _c(0), _ca());
      case 234: // addme
      case 746:
        _sumCarry(op, _get(ra), _c(_m), _ca());
      case 40: // subf
      case 552:
        final x = b.not(_get(ra)), y = _get(rb);
        _sum(op, x, y, b.add(b.add(x, y), _c(1)));
      case 8: // subfc
      case 520:
        _sumCarry(op, b.not(_get(ra)), _get(rb), _c(1));
      case 136: // subfe
      case 648:
        _sumCarry(op, b.not(_get(ra)), _get(rb), _ca());
      case 200: // subfze
      case 712:
        _sumCarry(op, b.not(_get(ra)), _c(0), _ca());
      case 232: // subfme
      case 744:
        _sumCarry(op, b.not(_get(ra)), _c(_m), _ca());
      case 104: // neg
      case 616:
        final x = b.not(_get(ra));
        _sum(op, x, _c(0), b.add(x, _c(1)));
      case 11: // mulhwu
        _result(op, b.mulHiU(_get(ra), _get(rb)));
      case 75: // mulhw
        _result(op, b.mulHiS(_get(ra), _get(rb)));
      case 235: // mullw
      case 747:
        final x = _get(ra), y = _get(rb);
        final low = b.mul(x, y);
        if (op.bit10) {
          _overflow(b.ne(b.mulHiS(x, y), b.shrS(low, _c(31))));
        }
        _result(op, low);
      case 491: // divw
      case 1003:
        // as the interpreter: the sign of the dividend in every bit for a
        // division by zero and for -2^31 / -1
        final x = _get(ra), y = _get(rb);
        final bad = b.or(
            b.eq(y, _c(0)), b.and(b.eq(x, _c(0x80000000)), b.eq(y, _c(_m))));
        final v = b.select(bad, b.shrS(x, _c(31)), b.divS(x, y));
        if (op.bit10) _overflow(bad);
        _result(op, v);
      case 459: // divwu
      case 971:
        // the IR gives zero for a zero divisor, as the interpreter does
        final y = _get(rb);
        final v = b.divU(_get(ra), y);
        if (op.bit10) _overflow(b.eq(y, _c(0)));
        _result(op, v);

      // logical, shifts and extensions: rS is in the rD field
      case 28: // and
        _logical(op, b.and(_get(rd), _get(rb)));
      case 60: // andc
        _logical(op, b.and(_get(rd), b.not(_get(rb))));
      case 124: // nor
        _logical(op, b.not(b.or(_get(rd), _get(rb))));
      case 284: // eqv
        _logical(op, b.not(b.xor(_get(rd), _get(rb))));
      case 316: // xor
        _logical(op, b.xor(_get(rd), _get(rb)));
      case 412: // orc
        _logical(op, b.or(_get(rd), b.not(_get(rb))));
      case 444: // or
        _logical(op, b.or(_get(rd), _get(rb)));
      case 476: // nand
        _logical(op, b.not(b.and(_get(rd), _get(rb))));
      case 24: // slw
      case 536: // srw
        final n = _get(rb);
        final s = _get(rd);
        final shifted = ((op >> 1).mask10) == 24 ? b.shl(s, n) : b.shrU(s, n);
        _logical(op, b.select(b.and(n, _c(32)), _c(0), shifted));
      case 792: // sraw
        final n = _get(rb), s = _get(rd);
        final big = b.and(n, _c(32));
        final mask = b.select(big, _c(_m), b.sub(b.shl(_c(1), n), _c(1)));
        _carry(b.and(b.ltS(s, _c(0)), b.ne(b.and(s, mask), _c(0))));
        _logical(op, b.select(big, b.shrS(s, _c(31)), b.shrS(s, n)));
      case 824: // srawi
        final s = _get(rd);
        _carry(rb == 0
            ? _c(0)
            : b.and(b.ltS(s, _c(0)), b.ne(b.and(s, _c((1 << rb) - 1)), _c(0))));
        _logical(op, rb == 0 ? s : b.shrS(s, _c(rb)));
      case 26: // cntlzw
        _logical(op, _leadingZeros(_get(rd)));
      case 922: // extsh
        _logical(op, b.sext16(_get(rd)));
      case 954: // extsb
        _logical(op, b.sext8(_get(rd)));

      // condition register
      case 19: // mfcr
        _put(rd, _get(_cr));
      case 144: // mtcrf
        var mask = 0;
        final crm = (op >> 12).mask8;
        for (var i = 0; i < 8; i++) {
          if ((crm >> (7 - i)).bit0) mask |= 0xf << (28 - 4 * i);
        }
        _put(_cr, b.or(b.and(_get(_cr), _c(~mask)), b.and(_get(rd), _c(mask))));
      case 512: // mcrxr
        final shift = 28 - (op >> 21 & 0x1c);
        final xer = _get(_xer);
        _put(
            _cr,
            b.or(b.and(_get(_cr), _c(~(15 << shift))),
                b.shl(b.shrU(xer, _c(28)), _c(shift))));
        _put(_xer, b.and(xer, _c(0x0fffffff)));

      // indexed loads and stores
      case 23: // lwzx
        _loadTo(op, indexed(), 4);
      case 55: // lwzux
        _loadTo(op, updated(), 4, update: true);
      case 87: // lbzx
        _loadTo(op, indexed(), 1);
      case 119: // lbzux
        _loadTo(op, updated(), 1, update: true);
      case 279: // lhzx
        _loadTo(op, indexed(), 2);
      case 311: // lhzux
        _loadTo(op, updated(), 2, update: true);
      case 343: // lhax
        _loadTo(op, indexed(), 2, signed: true);
      case 375: // lhaux
        _loadTo(op, updated(), 2, signed: true, update: true);
      case 151: // stwx
        _storeFrom(op, indexed(), 4);
      case 183: // stwux
        _storeFrom(op, updated(), 4, update: true);
      case 215: // stbx
        _storeFrom(op, indexed(), 1);
      case 247: // stbux
        _storeFrom(op, updated(), 1, update: true);
      case 407: // sthx
        _storeFrom(op, indexed(), 2);
      case 439: // sthux
        _storeFrom(op, updated(), 2, update: true);
      case 534: // lwbrx
        _loadTo(op, indexed(), 4, endian: IrEndian.little);
      case 790: // lhbrx
        _loadTo(op, indexed(), 2, endian: IrEndian.little);
      case 662: // stwbrx
        _storeFrom(op, indexed(), 4, endian: IrEndian.little);
      case 918: // sthbrx
        _storeFrom(op, indexed(), 2, endian: IrEndian.little);
      case 1014: // dcbz
        // a 32-byte block never crosses a page
        final ea = b.and(indexed(), _c(0xffffffe0));
        _check(ea, 4);
        final zero = b.c64Parts(0, 0);
        for (var i = 0; i < 32; i += 8) {
          b.store(8, b.add(ea, _c(i)), zero,
              endian: IrEndian.big, unmapped: _storeFault);
        }

      // cache hints and synchronization, which the interpreter ignores
      case 54: // dcbst
      case 86: // dcbf
      case 246: // dcbtst
      case 278: // dcbt
      case 598: // sync
      case 854: // eieio
        break;

      // floating point loads and stores
      case 535 || 567 || 599 || 631 || 663 || 695 || 727 || 759 || 983:
        return _tag & tagFp != 0 && _floatIndexed(op);

      // the SPRs kept in the state
      case 339: // mfspr
        final n = ra | rb << 5, index = _spr(n);
        if (index == null) return false;
        if (n.bit4) _supervisor();
        _put(rd, _get(index));
      case 467: // mtspr
        final n = ra | rb << 5, index = _spr(n);
        if (index == null) return false;
        if (n.bit4) _supervisor();
        final v = _get(rd);
        _put(index, index == _xer ? b.and(v, _c(0xe000007f)) : v);

      // the MSR
      case 83: // mfmsr
        _supervisor();
        _put(rd, _get(_msr));
      case 146: // mtmsr
        // Only MSR[EE] and MSR[RI] may change here: the other bits select
        // the translation, the tag or the exception behavior, which the
        // interpreter handles.
        final v = _get(rd), old = _get(_msr);
        _fail(b.ne(b.and(b.xor(v, old), _c(~_msrCompiled)), _c(0)));
        _supervisor();
        _put(_msr, v);
        // When EE turns on with an interrupt pending, leave after the
        // instruction for the adapter to take it.
        final enables = b.and(b.and(v, b.not(old)), _c(0x8000));
        b.exitIf(
            b.and(b.ne(enables, _c(0)),
                b.ne(b.ctxLoad(ctxPending), _c(0))),
            IrExit(reasonInterrupts, _pc + 4 & _m,
                tag: _tag,
                spent: _spent + 1,
                stores: [
                  for (final i in _dirty) (ctxState + i, _values[i]!),
                ]));
      default:
        return false;
    }
    return true;
  }

  // floating point

  /// The state word of ps0 (or [ps1]) of FPR [f].
  static int _psWord(int f, bool ps1) =>
      (ps1 ? Gekko.ps1Word : Gekko.ps0Word) + f * 2;

  /// ps0 (or [ps1]) of FPR [f], an i64 of the bits of the double.
  IrValue _fpr(int f, {bool ps1 = false}) {
    final w = _psWord(f, ps1);
    return _values[w] ??= b.ctxLoad(ctxState + w, type: IrType.i64);
  }

  void _setFpr(int f, IrValue v, {bool ps1 = false}) =>
      _put(_psWord(f, ps1), v);

  IrValue _c64(int high, [int low = 0]) => b.c64Parts(low, high);

  /// The high word of a double.
  IrValue _high(IrValue v) => b.trunc32(b.shrU(v, _c(32)));

  /// Leaves for the interpreter before a privileged instruction in user
  /// mode (MSR[PR]), which raises a program exception there.
  void _supervisor() {
    _fail(b.ne(b.and(_get(_msr), _c(0x4000)), _c(0)));
    _checkBad();
  }

  /// Leaves for the interpreter, before the current instruction, when
  /// [cond] holds; checked by [_checkBad].
  void _fail(IrValue cond) {
    final bad = _bad;
    _bad = bad == null ? cond : b.or(bad, cond);
  }

  /// Emits the exit of the conditions of [_fail]; the instruction writes
  /// its results after it.
  void _checkBad() {
    final bad = _bad;
    if (bad != null) b.exitIf(bad, _interpret);
    _bad = null;
  }

  /// 1 when the double [v] is an infinity or a NaN.
  IrValue _nonfinite(IrValue v) {
    final e = _c64(0x7ff00000);
    return b.eq(b.and(v, e), e);
  }

  /// [v], leaving when it is an infinity or a NaN.
  IrValue _finite(IrValue v) {
    _fail(_nonfinite(v));
    return v;
  }

  /// 1 when [v] is not a NaN and is not below zero, as `v >= 0.0`.
  IrValue _notNegative(IrValue v) => b.and(
      b.ltU(b.and(v, _c64(0x7fffffff, _m)), _c64(0x7ff00000, 1)),
      b.ltU(v, _c64(0x80000000, 1)));

  /// The double [v] rounded to single and widened back, as `_single` of
  /// the interpreter, leaving when the single is not finite.
  IrValue _round(IrValue v) {
    final s = b.floatConvert(v);
    final e = _c(0x7f800000);
    _fail(b.eq(b.and(s, e), e));
    return b.floatConvert(s);
  }

  IrValue _negate(IrValue v) => b.xor(v, _c64(0x80000000));

  IrValue _op(IrOp op, IrValue x, IrValue y) => b.floatBinary(op, x, y);

  /// The double arithmetic of the A-form opcode [xo] (its low five bits)
  /// on the operands [x] (fA), [y] (fB) and [z] (fC), which must be
  /// finite, and a divisor not zero; null for another opcode.
  IrValue? _arithmetic(int xo, IrValue Function() x, IrValue Function() y,
      IrValue Function() z) {
    switch (xo) {
      case 18: // div
        final p = _finite(x()), q = _finite(y());
        _fail(b.eq(b.and(q, _c64(0x7fffffff, _m)), _c64(0)));
        return _op(IrOp.floatDiv, p, q);
      case 20: // sub
        return _op(IrOp.floatSub, _finite(x()), _finite(y()));
      case 21: // add
        return _op(IrOp.floatAdd, _finite(x()), _finite(y()));
      case 25: // mul
        return _op(IrOp.floatMul, _finite(x()), _finite(z()));
      case 28 || 29 || 30 || 31: // msub, madd, nmsub, nmadd
        final p = _op(IrOp.floatMul, _finite(x()), _finite(z()));
        final r =
            _op(xo.bit0 ? IrOp.floatAdd : IrOp.floatSub, p, _finite(y()));
        return xo >= 30 ? _negate(r) : r;
    }
    return null;
  }

  /// The quotient 1 / [v], or with [root] 1 / sqrt([v]), in double, for a
  /// finite [v] that is not zero (and with [root] not negative).
  IrValue _reciprocal(IrValue v, {required bool root}) {
    _finite(v);
    _fail(b.eq(b.and(v, _c64(0x7fffffff, _m)), _c64(0)));
    if (root) _fail(b.ltS(_high(v), _c(0)));
    return _op(IrOp.floatDiv, _c64(0x3ff00000), root ? b.floatSqrt(v) : v);
  }

  /// FPRF of FPSCR from the finite double result [v], as `_setFprf`.
  void _fprf(IrValue v) {
    final high = _high(v);
    final negative = b.ltS(high, _c(0));
    final tiny = b.eq(b.and(high, _c(0x7ff00000)), _c(0));
    final nonzero =
        b.ne(b.or(b.and(high, _c(0x7fffffff)), b.trunc32(v)), _c(0));
    IrValue of(int positive, int negativeClass) =>
        b.select(negative, _c(negativeClass << 12), _c(positive << 12));
    final f = b.select(tiny, b.select(nonzero, of(0x14, 0x18), of(0x02, 0x12)),
        of(0x04, 0x08));
    _put(_fpscr, b.or(b.and(_get(_fpscr), _c(~0x1f000)), f));
  }

  /// CR1 from FPSCR for an Rc form.
  void _cr1(int op) {
    if (!op.bit0) return;
    _put(
        _cr,
        b.or(b.and(_get(_cr), _c(0xf0ffffff)),
            b.and(b.shrU(_get(_fpscr), _c(4)), _c(0x0f000000))));
  }

  /// fcmpu, fcmpo and the paired-single compares of [x] and [y]; a NaN,
  /// which raises exceptions, leaves for the interpreter.
  void _compareFloat(int op, IrValue x, IrValue y) {
    final magnitude = _c64(0x7fffffff, _m);
    final infinity = _c64(0x7ff00000);
    _fail(b.ltU(infinity, b.and(x, magnitude)));
    _fail(b.ltU(infinity, b.and(y, magnitude)));
    _checkBad();
    // an order of the unsigned keys: both zeros are +0, a negative value
    // has its bits inverted and a positive one the sign set
    final sign = _c64(0x80000000);
    IrValue key(IrValue v) => b.select(
        b.eq(b.and(v, magnitude), _c64(0)),
        sign,
        b.select(b.ltS(_high(v), _c(0)), b.xor(v, _c64(_m, _m)),
            b.or(v, sign)));
    final kx = key(x), ky = key(y);
    final cc = b.select(
        b.ltU(kx, ky), _c(8), b.select(b.ltU(ky, kx), _c(4), _c(2)));
    final shift = 28 - (op >> 21 & 0x1c);
    _put(_cr,
        b.or(b.and(_get(_cr), _c(~(15 << shift))), b.shl(cc, _c(shift))));
    _put(_fpscr,
        b.or(b.and(_get(_fpscr), _c(~0xf000)), b.shl(cc, _c(12))));
  }

  /// Opcode 59: the single precision arithmetic, whose result goes to
  /// both halves.
  bool _single(int op) {
    final d = (op >> 21).mask5, a = (op >> 16).mask5;
    final fb = (op >> 11).mask5, c = (op >> 6).mask5;
    final xo = (op >> 1).mask5;
    final IrValue r;
    if (xo == 24) {
      // fres
      r = _round(_reciprocal(_fpr(fb), root: false));
    } else {
      final v = _arithmetic(xo, () => _fpr(a), () => _fpr(fb), () => _fpr(c));
      if (v == null) return false;
      r = _round(v);
    }
    _checkBad();
    _setFpr(d, r);
    _setFpr(d, r, ps1: true);
    _fprf(r);
    _cr1(op);
    return true;
  }

  /// Opcode 63: the double precision arithmetic, which writes ps0, fsel,
  /// the compares, frsp, the conversions to integer, mffs and the moves.
  bool _double(int op) {
    final d = (op >> 21).mask5, a = (op >> 16).mask5;
    final fb = (op >> 11).mask5, c = (op >> 6).mask5;
    switch ((op >> 1).mask5) {
      case 18 || 20 || 21 || 25 || 28 || 29 || 30 || 31:
        final r = _arithmetic(
            (op >> 1).mask5, () => _fpr(a), () => _fpr(fb), () => _fpr(c))!;
        _fail(_nonfinite(r));
        _checkBad();
        _setFpr(d, r);
        _fprf(r);
        _cr1(op);
        return true;
      case 23: // fsel
        _setFpr(d, b.select(_notNegative(_fpr(a)), _fpr(c), _fpr(fb)));
        _cr1(op);
        return true;
      case 26: // frsqrte
        final r = _reciprocal(_fpr(fb), root: true);
        _checkBad();
        _setFpr(d, r);
        _fprf(r);
        _cr1(op);
        return true;
    }
    switch ((op >> 1).mask10) {
      case 0 || 32: // fcmpu, fcmpo
        _compareFloat(op, _fpr(a), _fpr(fb));
        return true;
      case 12: // frsp
        final r = _round(_finite(_fpr(fb)));
        _checkBad();
        _setFpr(d, r);
        _setFpr(d, r, ps1: true);
        _fprf(r);
        _cr1(op);
        return true;
      case 14 || 15: // fctiw, fctiwz
        // only below 2^30 in magnitude, where neither the clamp nor the
        // invalid conversion of the interpreter applies
        final v = _fpr(fb);
        final e = b.and(b.shrU(_high(v), _c(20)), _c(0x7ff));
        _fail(b.ltU(_c(1052), e));
        final truncate = op.bit1;
        if (!truncate) _fail(b.ne(b.and(_get(_fpscr), _c(3)), _c(0)));
        _checkBad();
        final i = b.floatToInt(v, truncate: truncate);
        _setFpr(d, b.or(_c64(0xfff80000), b.zext32(i)));
        _cr1(op);
        return true;
      case 583: // mffs
        _setFpr(d, b.or(_c64(0xfff80000), b.zext32(_get(_fpscr))));
        _cr1(op);
        return true;
    }
    return _floatMove(op, false);
  }

  /// Opcode 4: the paired-single instructions but dcbz_l.
  bool _paired(int op) {
    final d = (op >> 21).mask5, a = (op >> 16).mask5;
    final fb = (op >> 11).mask5, c = (op >> 6).mask5;
    final xo = (op >> 1).mask5;
    IrValue fa(bool ps1) => _fpr(a, ps1: ps1);
    IrValue fB(bool ps1) => _fpr(fb, ps1: ps1);
    IrValue fc(bool ps1) => _fpr(c, ps1: ps1);
    // the arithmetic of one half, with fC from [z] when it is given
    IrValue lane(int kind, bool ps1, IrValue? z) => _arithmetic(
        kind, () => fa(ps1), () => fB(ps1), () => z ?? fc(ps1))!;
    final IrValue r0, r1;
    switch (xo) {
      case 6 || 7:
        return _quantizedIndexed(op);
      case 10 || 11: // ps_sum0, ps_sum1
        final r = _round(_op(IrOp.floatAdd, _finite(fa(false)),
            _finite(fB(true))));
        final other = fc(xo == 10);
        _checkBad();
        _setFpr(d, xo == 10 ? r : other);
        _setFpr(d, xo == 10 ? other : r, ps1: true);
        _fprf(r);
        _cr1(op);
        return true;
      case 12 || 13 || 14 || 15: // ps_muls0/1, ps_madds0/1
        final z = fc(xo.bit0);
        r0 = _round(lane(xo < 14 ? 25 : 29, false, z));
        r1 = _round(lane(xo < 14 ? 25 : 29, true, z));
      case 18 || 20 || 21 || 25 || 28 || 29 || 30 || 31:
        r0 = _round(lane(xo, false, null));
        r1 = _round(lane(xo, true, null));
      case 23: // ps_sel
        final s0 = b.select(_notNegative(fa(false)), fc(false), fB(false));
        final s1 = b.select(_notNegative(fa(true)), fc(true), fB(true));
        _setFpr(d, s0);
        _setFpr(d, s1, ps1: true);
        _cr1(op);
        return true;
      case 24 || 26: // ps_res, ps_rsqrte
        r0 = _round(_reciprocal(fB(false), root: xo == 26));
        r1 = _round(_reciprocal(fB(true), root: xo == 26));
      default:
        switch ((op >> 1).mask10) {
          case 0 || 32 || 64 || 96: // ps_cmpu0, ps_cmpo0, ps_cmpu1, ps_cmpo1
            final ps1 = op.bit7;
            _compareFloat(op, fa(ps1), fB(ps1));
            return true;
        }
        return _floatMove(op, true);
    }
    _checkBad();
    _setFpr(d, r0);
    _setFpr(d, r1, ps1: true);
    _fprf(r0);
    _cr1(op);
    return true;
  }

  /// lfs, lfsu, lfd, lfdu, stfs, stfsu, stfd and stfdu. The update forms
  /// add the displacement to rA, also to r0, as the interpreter does.
  bool _floatMemory(int op) {
    final code = op >>> 26, ra = (op >> 16).mask5;
    final update = code.bit0;
    final ea = b.add(update ? _get(ra) : _base(ra), _c(_simm(op)));
    _floatAccess(op, ea, double: code.bit1, store: code >= 52);
    if (update) _put(ra, ea);
    return true;
  }

  /// The indexed forms, whose effective address is rA|0 + rB also for the
  /// update forms, as in the interpreter, and stfiwx.
  bool _floatIndexed(int op) {
    final ra = (op >> 16).mask5;
    final xo = (op >> 1).mask10;
    final ea = b.add(_base(ra), _get((op >> 11).mask5));
    if (xo == 983) {
      // stfiwx: the low word of the bits
      _store(4, ea, b.trunc32(_fpr((op >> 21).mask5)));
      return true;
    }
    _floatAccess(op, ea, double: xo.bit6, store: xo >= 663);
    if (xo.bit5) _put(ra, ea);
    return true;
  }

  void _floatAccess(int op, IrValue ea,
      {required bool double, required bool store}) {
    final f = (op >> 21).mask5;
    if (double) {
      if (store) {
        _store(8, ea, _fpr(f));
      } else {
        _setFpr(f, _load(8, ea));
      }
      return;
    }
    if (store) {
      // A nonfinite double leaves for the interpreter, whose conversion
      // gives the NaN payloads; a finite one rounds to nearest in both.
      final bits = _fpr(f);
      b.exitIf(_nonfinite(bits), _interpret);
      _store(4, ea, b.floatConvert(bits));
      return;
    }
    // A single is widened exactly; a NaN or an infinity leaves before the
    // registers change.
    final word = _load(4, ea);
    b.exitIf(b.eq(b.and(word, _c(0x7f800000)), _c(0x7f800000)), _interpret);
    final v = b.floatConvert(word);
    _setFpr(f, v);
    _setFpr(f, v, ps1: true);
  }

  /// psq_l, psq_lu, psq_st and psq_stu, whose displacement has 12 bits.
  bool _quantizedImmediate(int op) {
    final code = op >>> 26, ra = (op >> 16).mask5;
    final update = code.bit0;
    final ea = b.add(
        update ? _get(ra) : _base(ra), _c((op.mask12 ^ 0x800) - 0x800));
    return _quantized((op >> 21).mask5, ea, (op >> 15).mask1, (op >> 12).mask3,
        store: code >= 60, update: update ? ra : null);
  }

  /// psq_lx, psq_lux, psq_stx and psq_stux, at rA|0 + rB also for the
  /// update forms, as in the interpreter.
  bool _quantizedIndexed(int op) {
    final ra = (op >> 16).mask5;
    final xo = (op >> 1).mask6;
    final ea = b.add(_base(ra), _get((op >> 11).mask5));
    return _quantized((op >> 21).mask5, ea, (op >> 10).mask1, (op >> 7).mask3,
        store: xo.bit0, update: xo.bit5 ? ra : null);
  }

  /// The quantized load or store of FPR [f] at [ea] with GQR [i], one
  /// value with [w], and the update of rA [update].
  ///
  /// The type is the one of the GQR now; the block checks it at run time
  /// and reads the scale there. An integer is converted to double exactly
  /// by the bits of 2^52 plus the integer, a stored value is truncated to
  /// an integer when it is below 2^30 in magnitude and then clamped.
  bool _quantized(int f, IrValue ea, int w, int i,
      {required bool store, int? update}) {
    final word = Gekko.gqrWord + i;
    // a GQR that the block wrote has no type known at translation
    if (_isDirty[word]) return false;
    final current = gqr(i);
    final type = store ? current.mask3 : (current >> 16).mask3;
    final size = switch (type) {
      0 => 4,
      4 || 6 => 1,
      5 || 7 => 2,
      _ => 0,
    };
    if (size == 0) return false;
    final g = _get(word);
    b.exitIf(
        b.ne(b.and(g, _c(store ? 7 : 0x70000)),
            _c(store ? type : type << 16)),
        _snapshot(reasonGqr, _pc));
    (gqrChecks[_pc] ??= {}).add(_start);
    IrValue? scale;
    if (type != 0) {
      final s = b.and(b.shrU(g, _c(store ? 8 : 24)), _c(0x3f));
      final e = b.sub(b.xor(s, _c(0x20)), _c(0x20));
      final exponent = store ? b.add(_c(1023), e) : b.sub(_c(1023), e);
      scale = b.shl(b.zext32(b.shl(exponent, _c(20))), _c(32));
    }
    final second = b.add(ea, _c(size));
    if (!store) {
      IrValue lane(IrValue at) {
        if (type == 0) {
          final bits = _load(4, at);
          _fail(b.eq(b.and(bits, _c(0x7f800000)), _c(0x7f800000)));
          return b.floatConvert(bits);
        }
        final x = _load(size, at, signed: type >= 6);
        final biased = b.or(_c64(0x43300000), b.zext32(b.add(x, _c(0x8000))));
        final v =
            _op(IrOp.floatSub, biased, _c64(0x43300000, 0x8000));
        return _round(_op(IrOp.floatMul, v, scale!));
      }

      final v0 = lane(ea);
      final v1 = w != 0 ? _c64(0x3ff00000) : lane(second);
      _checkBad();
      _setFpr(f, v0);
      _setFpr(f, v1, ps1: true);
    } else {
      final values = [_fpr(f), if (w == 0) _fpr(f, ps1: true)];
      final scaled = [
        for (final v in values)
          if (type == 0)
            _finite(v)
          else
            _op(IrOp.floatMul, v, scale!),
      ];
      if (type != 0) {
        for (final s in scaled) {
          _fail(b.ltU(
              _c(1052), b.and(b.shrU(_high(s), _c(20)), _c(0x7ff))));
        }
      }
      _checkBad();
      final (low, high) = switch (type) {
        4 => (0, 255),
        5 => (0, 65535),
        6 => (-128, 127),
        _ => (-32768, 32767),
      };
      for (var k = 0; k < scaled.length; k++) {
        final at = k == 0 ? ea : second;
        if (type == 0) {
          _store(4, at, b.floatConvert(scaled[k]));
          continue;
        }
        final t = b.floatToInt(scaled[k], truncate: true);
        final clamped = b.select(b.ltS(t, _c(low)), _c(low),
            b.select(b.ltS(_c(high), t), _c(high), t));
        _store(size, at, clamped);
      }
    }
    if (update != null) _put(update, ea);
    return true;
  }

  /// The moves of opcode 63 (fmr, fneg, fabs and fnabs) and, with [paired],
  /// of opcode 4 (ps_mr, ps_neg, ps_abs, ps_nabs and the merges), which
  /// copy the bits, with their Rc forms.
  bool _floatMove(int op, bool paired) {
    final d = (op >> 21).mask5, a = (op >> 16).mask5, fb = (op >> 11).mask5;
    final xo = (op >> 1).mask10;
    final sign = _c64(0x80000000);
    IrValue apply(IrValue v) => switch (xo) {
          40 => b.xor(v, sign), // neg
          136 => b.or(v, sign), // nabs
          264 => b.and(v, _c64(0x7fffffff, _m)), // abs
          _ => v, // mr
        };
    switch (xo) {
      case 40 || 72 || 136 || 264:
        if (!paired) {
          _setFpr(d, apply(_fpr(fb)));
        } else {
          final b0 = _fpr(fb), b1 = _fpr(fb, ps1: true);
          _setFpr(d, apply(b0));
          _setFpr(d, apply(b1), ps1: true);
        }
      case 528 || 560 || 592 || 624 when paired:
        // ps_mergeXY: ps0 from half X of fA, ps1 from half Y of fB
        final x = _fpr(a, ps1: xo.bit6);
        final y = _fpr(fb, ps1: xo.bit5);
        _setFpr(d, x);
        _setFpr(d, y, ps1: true);
      default:
        return false;
    }
    _cr1(op);
    return true;
  }

  static int? _spr(int n) => switch (n) {
        Gekko.xerSpr => _xer,
        Gekko.lrSpr => _lr,
        Gekko.ctrSpr => _ctr,
        Gekko.srr0Spr => Gekko.srr0Word,
        Gekko.srr1Spr => Gekko.srr1Word,
        >= Gekko.gqr0Spr && < Gekko.gqr0Spr + 8 =>
          Gekko.gqrWord + n - Gekko.gqr0Spr,
        _ => null,
      };
}
