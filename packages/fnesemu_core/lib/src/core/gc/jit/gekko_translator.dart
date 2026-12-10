import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../cpu/gekko.dart';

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
/// unmapped exit of the access. Any other effective address and an
/// unaligned access leave before the instruction, and the interpreter
/// executes it.
///
/// Bit 0 of the tag is MSR[FP]. With it the floating point loads and
/// stores and the moves that copy, negate or merge bits are compiled; the
/// FPRs stay in the context, as doubles in [Gekko.ps0] and [Gekko.ps1].
/// The arithmetic, which updates FPSCR, and the Rc forms are left to the
/// interpreter.
///
/// A block stays on one page of guest code. The instructions that the
/// translator does not handle end the block with [reasonInterpret] at their
/// address, so the adapter interprets them next.
final class GekkoTranslator {
  static const maxInstructions = 32;
  static const ctxState = JitCtx.user;
  static const ctxWords = ctxState + Gekko.stateWords;

  /// The block left before an instruction that the interpreter executes.
  static const reasonInterpret = JitReason.user;

  /// A store found its page unmapped for writing, as a protected code page
  /// is; the address is in [JitCtx.faultAddr].
  static const reasonStore = JitReason.user + 1;

  static const _cr = Gekko.crWord,
      _xer = Gekko.xerWord,
      _lr = Gekko.lrWord,
      _ctr = Gekko.ctrWord;
  static const _registers = Gekko.ctrWord + 1;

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

  GekkoTranslator(this.fetch, this.isReleased, this.pageBytes);

  late IrBuilder b;
  int _tag = 0;
  final _values = List<IrValue?>.filled(_registers, null);
  final _isDirty = List<bool>.filled(_registers, false);
  final _dirty = <int>[];

  /// The address and the index in the block of the instruction lowered.
  int _pc = 0, _spent = 0;
  IrExit? _interpretExit, _storeExit;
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
    final pageEnd = (pc & -pageBytes) + pageBytes;
    final stopAfterStore = isReleased(pc);
    var at = pc;
    var interpret = false;
    while (at < pageEnd && _spent < maxInstructions) {
      final op = fetch(at);
      _pc = at;
      _interpretExit = _storeExit = null;
      if (op == null || !_lower(op)) {
        interpret = true;
        break;
      }
      b.guard(at, op, endian: IrEndian.big);
      if (_term case final term?) {
        _flush();
        return b.finish(term, cost: _spent + 1);
      }
      _spent++;
      at = at + 4 & _m;
      if (stopAfterStore && _stores(op)) break;
    }
    if (_spent == 0) return null;
    if (interpret) {
      return b.finish(IrExitTerm(_snapshot(reasonInterpret, at)), cost: _spent);
    }
    _flush();
    return b.finish(IrJump(at, tag: tag), cost: _spent);
  }

  static bool _stores(int op) {
    final code = op >>> 26;
    if (code >= 36 && code <= 39 ||
        code == 44 ||
        code == 45 ||
        code == 47 ||
        code >= 52 && code <= 55) {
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
        ].contains(op >> 1 & 0x3ff);
  }

  static int _simm(int op) => (op & 0xffff ^ 0x8000) - 0x8000;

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
    if (op & 0x400 != 0) {
      _overflow(b.shrU(b.and(b.xor(x, s), b.xor(y, s)), _c(31)));
    }
    _put(op >> 21 & 31, s);
    if (op & 1 != 0) _cr0(s);
  }

  void _sumCarry(int op, IrValue x, IrValue y, IrValue? carryIn) {
    final (s, ca) = _add(x, y, carryIn);
    _carry(ca);
    _sum(op, x, y, s);
  }

  /// Writes a logical result to rA with the Rc form.
  void _logical(int op, IrValue v) {
    _put(op >> 16 & 31, v);
    if (op & 1 != 0) _cr0(v);
  }

  /// The product or quotient result [v] in rD with the Rc form.
  void _result(int op, IrValue v) {
    _put(op >> 21 & 31, v);
    if (op & 1 != 0) _cr0(v);
  }

  IrValue _rotate(IrValue v, int n) =>
      n == 0 ? v : b.or(b.shl(v, _c(n)), b.shrU(v, _c(32 - n)));

  IrValue _crBit(int n) => b.and(b.shrU(_get(_cr), _c(31 - n)), _c(1));

  void _setCrBit(int op, IrValue bit) {
    final shift = 31 - (op >> 21 & 31);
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
    _check(ea, size);
    return b.load(size, ea,
        signed: signed,
        type: size == 8 ? IrType.i64 : IrType.i32,
        endian: endian,
        unmapped: _interpret);
  }

  void _store(int size, IrValue ea, IrValue v,
      {IrEndian endian = IrEndian.big}) {
    _check(ea, size);
    b.store(size, ea, v, endian: endian, unmapped: _storeFault);
  }

  /// A load into rD from [ea], writing [ea] to rA for the update forms.
  void _loadTo(int op, IrValue ea, int size,
      {bool signed = false,
      bool update = false,
      IrEndian endian = IrEndian.big}) {
    final v = _load(size, ea, signed: signed, endian: endian);
    _put(op >> 21 & 31, v);
    if (update) _put(op >> 16 & 31, ea);
  }

  void _storeFrom(int op, IrValue ea, int size,
      {bool update = false, IrEndian endian = IrEndian.big}) {
    _store(size, ea, _get(op >> 21 & 31), endian: endian);
    if (update) _put(op >> 16 & 31, ea);
  }

  // branches

  /// The condition of BO and BI, decrementing CTR when BO asks for it and
  /// [decrement] allows it, or null for an unconditional branch.
  IrValue? _condition(int op, {bool decrement = true}) {
    final bo = op >> 21 & 31, bi = op >> 16 & 31;
    IrValue? cond;
    if (decrement && bo & 4 == 0) {
      final ctr = b.sub(_get(_ctr), _c(1));
      _put(_ctr, ctr);
      cond = bo & 2 != 0 ? b.eq(ctr, _c(0)) : b.ne(ctr, _c(0));
    }
    if (bo & 16 == 0) {
      final bit = b.and(_get(_cr), _c(1 << (31 - bi)));
      final ok = bo & 8 != 0 ? b.ne(bit, _c(0)) : b.eq(bit, _c(0));
      cond = cond == null ? ok : b.and(cond, ok);
    }
    return cond;
  }

  void _link(int op) {
    if (op & 1 != 0) _put(_lr, _c(_pc + 4));
  }

  void _branchTo(IrValue target, IrValue? cond) {
    final next = _pc + 4 & _m;
    _term = IrJumpDyn(cond == null ? target : b.select(cond, target, _c(next)),
        tag: _tag);
  }

  // lowering

  /// Lowers [op], or returns false before emitting anything when the
  /// interpreter must execute it.
  bool _lower(int op) {
    final rd = op >> 21 & 31, ra = op >> 16 & 31;
    switch (op >>> 26) {
      case 7: // mulli
        _put(rd, b.mul(_get(ra), _c(_simm(op))));
      case 8: // subfic
        final (s, ca) = _add(b.not(_get(ra)), _c(_simm(op)), _c(1));
        _put(rd, s);
        _carry(ca);
      case 10: // cmpli
        _compare(op >> 23 & 7, _get(ra), _c(op & 0xffff), signed: false);
      case 11: // cmpi
        _compare(op >> 23 & 7, _get(ra), _c(_simm(op)), signed: true);
      case 12: // addic
      case 13: // addic.
        final (s, ca) = _add(_get(ra), _c(_simm(op)), null);
        _put(rd, s);
        _carry(ca);
        if (op & 0x4000000 != 0) _cr0(s);
      case 14: // addi
        _put(rd, ra == 0 ? _c(_simm(op)) : b.add(_get(ra), _c(_simm(op))));
      case 15: // addis
        final v = (op & 0xffff) << 16;
        _put(rd, ra == 0 ? _c(v) : b.add(_get(ra), _c(v)));
      case 16: // bc
        _link(op);
        final cond = _condition(op);
        final d = (op & 0xfffc ^ 0x8000) - 0x8000;
        final target = (op & 2 != 0 ? d : _pc + d) & _m;
        _term = cond == null
            ? IrJump(target, tag: _tag)
            : IrBranch(cond, target, _pc + 4 & _m,
                tagTrue: _tag, tagFalse: _tag);
      case 18: // b
        _link(op);
        final d = (op & 0x3fffffc ^ 0x2000000) - 0x2000000;
        _term = IrJump((op & 2 != 0 ? d : _pc + d) & _m, tag: _tag);
      case 19:
        return _lower19(op);
      case 20: // rlwimi
        final m = _mask(op >> 6 & 31, op >> 1 & 31);
        _logical(
            op,
            b.or(b.and(_rotate(_get(rd), op >> 11 & 31), _c(m)),
                b.and(_get(ra), _c(~m))));
      case 21: // rlwinm
        final m = _mask(op >> 6 & 31, op >> 1 & 31);
        _logical(op, b.and(_rotate(_get(rd), op >> 11 & 31), _c(m)));
      case 23: // rlwnm
        final m = _mask(op >> 6 & 31, op >> 1 & 31);
        final n = b.and(_get(op >> 11 & 31), _c(31));
        final v = _get(rd);
        // a count of zero shifts right by 32 & 31 = 0, which ORs v with v
        final rotated = b.or(b.shl(v, n), b.shrU(v, b.sub(_c(32), n)));
        _logical(op, b.and(rotated, _c(m)));
      case 24: // ori
        _put(ra, b.or(_get(rd), _c(op & 0xffff)));
      case 25: // oris
        _put(ra, b.or(_get(rd), _c((op & 0xffff) << 16)));
      case 26: // xori
        _put(ra, b.xor(_get(rd), _c(op & 0xffff)));
      case 27: // xoris
        _put(ra, b.xor(_get(rd), _c((op & 0xffff) << 16)));
      case 28: // andi.
        _logical(op | 1, b.and(_get(rd), _c(op & 0xffff)));
      case 29: // andis.
        _logical(op | 1, b.and(_get(rd), _c((op & 0xffff) << 16)));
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
      case 63:
        return _tag & tagFp != 0 && _floatMove(op, false);
      case 4:
        return _tag & tagFp != 0 && _floatMove(op, true);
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
    switch (op >> 1 & 0x3ff) {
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
            op, b.not(b.or(_crBit(op >> 16 & 31), _crBit(op >> 11 & 31))));
      case 129: // crandc
        _setCrBit(
            op, b.and(_crBit(op >> 16 & 31), b.not(_crBit(op >> 11 & 31))));
      case 193: // crxor
        _setCrBit(op, b.xor(_crBit(op >> 16 & 31), _crBit(op >> 11 & 31)));
      case 225: // crnand
        _setCrBit(
            op, b.not(b.and(_crBit(op >> 16 & 31), _crBit(op >> 11 & 31))));
      case 257: // crand
        _setCrBit(op, b.and(_crBit(op >> 16 & 31), _crBit(op >> 11 & 31)));
      case 289: // creqv
        _setCrBit(
            op, b.not(b.xor(_crBit(op >> 16 & 31), _crBit(op >> 11 & 31))));
      case 417: // crorc
        _setCrBit(
            op, b.or(_crBit(op >> 16 & 31), b.not(_crBit(op >> 11 & 31))));
      case 449: // cror
        _setCrBit(op, b.or(_crBit(op >> 16 & 31), _crBit(op >> 11 & 31)));
      case 150: // isync
        break;
      default:
        return false;
    }
    return true;
  }

  /// Primary opcode 31: the register forms of the integer instructions,
  /// the indexed loads and stores, dcbz, the cache hints and the moves of
  /// CR, XER, LR and CTR.
  bool _lower31(int op) {
    final rd = op >> 21 & 31, ra = op >> 16 & 31, rb = op >> 11 & 31;
    IrValue indexed() => b.add(_base(ra), _get(rb));
    IrValue updated() => b.add(_get(ra), _get(rb));
    switch (op >> 1 & 0x3ff) {
      case 0: // cmp
        _compare(op >> 23 & 7, _get(ra), _get(rb), signed: true);
      case 32: // cmpl
        _compare(op >> 23 & 7, _get(ra), _get(rb), signed: false);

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
        if (op & 0x400 != 0) {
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
        if (op & 0x400 != 0) _overflow(bad);
        _result(op, v);
      case 459: // divwu
      case 971:
        // the IR gives zero for a zero divisor, as the interpreter does
        final y = _get(rb);
        final v = b.divU(_get(ra), y);
        if (op & 0x400 != 0) _overflow(b.eq(y, _c(0)));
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
        final shifted = (op >> 1 & 0x3ff) == 24 ? b.shl(s, n) : b.shrU(s, n);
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
        final crm = op >> 12 & 0xff;
        for (var i = 0; i < 8; i++) {
          if (crm >> (7 - i) & 1 != 0) mask |= 0xf << (28 - 4 * i);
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

      // the user-level SPRs
      case 339: // mfspr
        final index = _spr(ra | rb << 5);
        if (index == null) return false;
        _put(rd, _get(index));
      case 467: // mtspr
        final index = _spr(ra | rb << 5);
        if (index == null) return false;
        final v = _get(rd);
        _put(index, index == _xer ? b.and(v, _c(0xe000007f)) : v);
      default:
        return false;
    }
    return true;
  }

  // floating point

  /// The context index of ps0 (or [ps1]) of FPR [f], an i64 of the bits.
  static int _fpr(int f, {bool ps1 = false}) =>
      ctxState + (ps1 ? Gekko.ps1Word : Gekko.ps0Word) + f * 2;

  IrValue _fprLoad(int f, {bool ps1 = false}) =>
      b.ctxLoad(_fpr(f, ps1: ps1), type: IrType.i64);

  void _fprStore(int f, IrValue v, {bool ps1 = false}) =>
      b.ctxStore(_fpr(f, ps1: ps1), v);

  /// lfs, lfsu, lfd, lfdu, stfs, stfsu, stfd and stfdu. The update forms
  /// add the displacement to rA, also to r0, as the interpreter does.
  bool _floatMemory(int op) {
    final code = op >>> 26, ra = op >> 16 & 31;
    final update = code & 1 != 0;
    final ea = b.add(update ? _get(ra) : _base(ra), _c(_simm(op)));
    _floatAccess(op, ea, double: code & 2 != 0, store: code >= 52);
    if (update) _put(ra, ea);
    return true;
  }

  /// The indexed forms, whose effective address is rA|0 + rB also for the
  /// update forms, as in the interpreter, and stfiwx.
  bool _floatIndexed(int op) {
    final ra = op >> 16 & 31;
    final xo = op >> 1 & 0x3ff;
    final ea = b.add(_base(ra), _get(op >> 11 & 31));
    if (xo == 983) {
      // stfiwx: the low word of the bits
      _store(4, ea, b.trunc32(_fprLoad(op >> 21 & 31)));
      return true;
    }
    _floatAccess(op, ea, double: xo & 64 != 0, store: xo >= 663);
    if (xo & 32 != 0) _put(ra, ea);
    return true;
  }

  void _floatAccess(int op, IrValue ea,
      {required bool double, required bool store}) {
    final f = op >> 21 & 31;
    if (double) {
      if (store) {
        _store(8, ea, _fprLoad(f));
      } else {
        _fprStore(f, _load(8, ea));
      }
      return;
    }
    if (store) {
      // A nonfinite double leaves for the interpreter, whose conversion
      // gives the NaN payloads; a finite one rounds to nearest in both.
      final bits = _fprLoad(f);
      final exponent = b.c64Parts(0, 0x7ff00000);
      b.exitIf(b.eq(b.and(bits, exponent), exponent), _interpret);
      _store(4, ea, b.floatConvert(bits));
      return;
    }
    // A single is widened exactly; a NaN or an infinity leaves before the
    // registers change.
    final word = _load(4, ea);
    b.exitIf(b.eq(b.and(word, _c(0x7f800000)), _c(0x7f800000)), _interpret);
    final v = b.floatConvert(word);
    _fprStore(f, v);
    _fprStore(f, v, ps1: true);
  }

  /// The moves of opcode 63 (fmr, fneg, fabs and fnabs) and, with [paired],
  /// of opcode 4 (ps_mr, ps_neg, ps_abs, ps_nabs and the merges), which
  /// copy the bits; not their Rc forms, which set CR1 from FPSCR.
  bool _floatMove(int op, bool paired) {
    if (op & 1 != 0) return false;
    final d = op >> 21 & 31, a = op >> 16 & 31, fb = op >> 11 & 31;
    final xo = op >> 1 & 0x3ff;
    final sign = b.c64Parts(0, 0x80000000);
    IrValue apply(IrValue v) => switch (xo) {
          40 => b.xor(v, sign), // neg
          136 => b.or(v, sign), // nabs
          264 => b.and(v, b.not(sign)), // abs
          _ => v, // mr
        };
    switch (xo) {
      case 40 || 72 || 136 || 264:
        if (!paired) {
          _fprStore(d, apply(_fprLoad(fb)));
          return true;
        }
        final b0 = _fprLoad(fb), b1 = _fprLoad(fb, ps1: true);
        _fprStore(d, apply(b0));
        _fprStore(d, apply(b1), ps1: true);
        return true;
      case 528 || 560 || 592 || 624 when paired:
        // ps_mergeXY: ps0 from half X of fA, ps1 from half Y of fB
        final x = _fprLoad(a, ps1: xo & 64 != 0);
        final y = _fprLoad(fb, ps1: xo & 32 != 0);
        _fprStore(d, x);
        _fprStore(d, y, ps1: true);
        return true;
    }
    return false;
  }

  static int? _spr(int n) => switch (n) {
        Gekko.xerSpr => _xer,
        Gekko.lrSpr => _lr,
        Gekko.ctrSpr => _ctr,
        _ => null,
      };
}
