import 'dart:typed_data';

import '../bus.dart';
import '../state.dart';
import '../vu.dart';
import 'cop2.dart';
import 'fpu.dart';
import 'mmi.dart';
import 'tlb.dart';

/// The EE core. General registers are 128 bits wide and are stored as two
/// adjacent 64-bit words: register `n` occupies `gpr[2n]` (bits 63..0) and
/// `gpr[2n + 1]` (bits 127..64). Most instructions touch only the low word.
///
/// Not implemented yet: the scratchpad mapping bit of the TLB, the
/// user and supervisor modes, and timing beyond one clock per instruction.
class R5900 {
  static const resetVector = 0xbfc00000;
  static const _signBit = -0x8000000000000000;

  // COP0 registers and bits
  static const cop0Index = 0, cop0Random = 1, cop0EntryLo0 = 2;
  static const cop0EntryLo1 = 3, cop0Context = 4, cop0PageMask = 5;
  static const cop0Wired = 6, cop0BadVAddr = 8, cop0EntryHi = 10;
  static const cop0Count = 9,
      cop0Compare = 11,
      cop0Status = 12,
      cop0Cause = 13,
      cop0Epc = 14;
  static const cop0ErrorEpc = 30;
  static const _statusExl = 1 << 1, _statusErl = 1 << 2, _statusBev = 1 << 22;
  static const _statusEie = 1 << 16;
  static const _causeBd = 1 << 31;

  /// Cause.IP2 and IP3 carry the INTC and DMAC interrupts, IP7 the timer
  static const ipIntc = 1 << 10, ipDmac = 1 << 11, ipTimer = 1 << 15;

  // exception codes
  static const excInterrupt = 0, excOverflow = 12, excSyscall = 8;
  static const excBreak = 9, excTrap = 13, excUnusable = 11;

  final Ps2Bus bus;
  final Tlb tlb = Tlb();

  /// VU0, which COP2 instructions operate on
  Vu? vu0;

  /// the COP0 condition line, which the DMAC drives
  bool Function()? cpCond0;
  final Int64List gpr;

  /// HI, LO, HI1 and LO1, in storage that compiled code may share
  final Int64List _multiply;
  int get hi => _multiply[0];
  set hi(int value) => _multiply[0] = value;
  int get lo => _multiply[1];
  set lo(int value) => _multiply[1] = value;
  int get hi1 => _multiply[2];
  set hi1(int value) => _multiply[2] = value;
  int get lo1 => _multiply[3];
  set lo1(int value) => _multiply[3] = value;
  int sa = 0;
  int pc = resetVector;
  int nextPc = resetVector + 4;
  final Uint32List cop0 = Uint32List(32);

  /// COP1 registers: 32 single precision images, the accumulator and FCR31
  final Uint32List fpr;

  /// the COP1 accumulator and FCR31, in storage that compiled code may share
  final Uint32List _fpuControl;
  int get facc => _fpuControl[0];
  set facc(int value) => _fpuControl[0] = value;
  int get fcr31 => _fpuControl[1];
  set fcr31(int value) => _fpuControl[1] = value;

  /// Byte view of [gpr] for lane-wise MMI accesses without per-call allocation.
  late final ByteData gprBytes = ByteData.sublistView(gpr);

  /// elapsed clocks
  int clocks = 0;

  /// set when an instruction this core does not implement was fetched
  int? unimplementedInstruction;
  int unimplementedPc = 0;

  bool _branchPending = false;
  bool _inDelaySlot = false;

  /// [gpr] gives the register storage, such as a view shared with compiled
  /// code; it must hold 64 words. [fpr] does the same for the COP1 register
  /// images and must hold 32 words, [multiply] for HI, LO, HI1 and LO1 (4
  /// words), and [fpuControl] for the COP1 accumulator and FCR31 (2 words).
  R5900(this.bus,
      {Int64List? gpr,
      Uint32List? fpr,
      Int64List? multiply,
      Uint32List? fpuControl})
      : gpr = gpr ?? Int64List(64),
        fpr = fpr ?? Uint32List(32),
        _multiply = multiply ?? Int64List(4),
        _fpuControl = fpuControl ?? Uint32List(2) {
    bus.tlb = tlb;
    reset();
  }

  void reset() {
    gpr.fillRange(0, gpr.length, 0);
    hi = lo = hi1 = lo1 = sa = 0;
    pc = resetVector;
    nextPc = resetVector + 4;
    cop0.fillRange(0, 32, 0);
    cop0[15] = 0x2e20; // PRId
    cop0[16] = 0x440; // Config
    cop0[cop0Random] = Tlb.entryCount - 1;
    tlb.clear();
    fpr.fillRange(0, 32, 0);
    facc = fcr31 = 0;
    cop0[cop0Status] = _statusBev | _statusErl | 0x70000000;
    clocks = 0;
    _branchPending = _inDelaySlot = false;
    unimplementedInstruction = null;
  }

  void saveState(StateWriter w) {
    w.section('r5900');
    w.typed(gpr);
    w.typed(cop0);
    w.typed(fpr);
    w.ints([hi, lo, hi1, lo1, sa, pc, nextPc, facc, fcr31, clocks]);
    w.boolean(_branchPending);
    w.boolean(_inDelaySlot);
    tlb.saveState(w);
  }

  void loadState(StateReader s) {
    s.section('r5900');
    s.typed(gpr);
    s.typed(cop0);
    s.typed(fpr);
    final v = s.fields(10, 'r5900');
    hi = v[0];
    lo = v[1];
    hi1 = v[2];
    lo1 = v[3];
    sa = v[4];
    pc = v[5];
    nextPc = v[6];
    facc = v[7];
    fcr31 = v[8];
    clocks = v[9];
    _branchPending = s.boolean();
    _inDelaySlot = s.boolean();
    unimplementedInstruction = null;
    tlb.loadState(s);
  }

  /// the low 64 bits of register [n]
  int reg(int n) => gpr[n * 2];

  void setReg(int n, int value) {
    if (n != 0) gpr[n * 2] = value;
  }

  void jumpTo(int address) {
    pc = address;
    nextPc = address + 4;
    _branchPending = false;
  }

  /// Runs one instruction. Returns false when it is not implemented; the
  /// state then still points at it.
  bool step() {
    try {
      return _step();
    } on Ps2Fault catch (fault) {
      _fault(fault);
      return true;
    }
  }

  // The code page the recent fetches came from: the bus word view and the
  // word index of its page start, valid while the bus fetch epoch holds.
  // The view is the bus memory itself, so writes to the page are seen.
  Uint32List? _codePage;
  int _codePageBase = 0;
  int _codePageAddr = 0;
  int _codeEpoch = -1;

  int _fetch(int at) {
    final page = _codePage;
    if (page != null &&
        at & 3 == 0 &&
        _codeEpoch == bus.fetchEpoch &&
        (at & ~0xfff) == _codePageAddr) {
      return page[_codePageBase + ((at & 0xfff) >> 2)];
    }
    final resolved = bus.fetchPage(at);
    if (resolved == null) return bus.read32(at);
    _codePage = resolved.$1;
    _codePageBase = resolved.$2;
    _codePageAddr = at & ~0xfff;
    _codeEpoch = bus.fetchEpoch;
    return resolved.$1[resolved.$2 + ((at & 0xfff) >> 2)];
  }

  int _faultPc = 0;

  /// Raises the COP0 exception for an address fault of the running
  /// instruction. Nothing of the instruction has taken effect.
  void _fault(Ps2Fault fault) {
    final at = _faultPc;
    cop0[cop0BadVAddr] = fault.address;
    cop0[cop0EntryHi] =
        (cop0[cop0EntryHi] & 0xff) | (fault.address & 0xffffe000);
    cop0[cop0Context] = (cop0[cop0Context] & 0xff800000) |
        (((fault.address >> 13) & 0x7ffff) << 4);
    final exl = cop0[cop0Status] & _statusExl != 0;
    _exception(fault.code, at, vector: fault.refill && !exl ? 0 : 0x180);
  }

  bool _step() {
    if (_interruptReady()) {
      _inDelaySlot = _branchPending;
      _exception(excInterrupt, pc);
    }
    final at = pc;
    _faultPc = at;
    _inDelaySlot = _branchPending;
    final ir = _fetch(at);
    _branchPending = false;
    pc = nextPc;
    nextPc = pc + 4;
    clocks++;
    if (++cop0[cop0Count] == cop0[cop0Compare]) cop0[cop0Cause] |= ipTimer;
    final ok = _execute(ir, at);
    gpr[0] = 0;
    gpr[1] = 0;
    if (!ok) {
      unimplementedInstruction = ir;
      unimplementedPc = at;
      pc = at;
      nextPc = at + 4;
      clocks--;
      _branchPending = _inDelaySlot;
    }
    return ok;
  }

  /// Whether compiled code may run from [pc]: no delay slot is pending and
  /// no interrupt is ready to be taken.
  bool prepareCompiled() =>
      !_branchPending && nextPc == pc + 4 && !_interruptReady();

  /// Whether COP1 is usable (Status.CU1). The JIT keys its blocks on
  /// this: a block translated while it is clear contains no COP1
  /// instructions, so the coprocessor unusable exception is never
  /// skipped.
  bool get cop1Usable => cop0[cop0Status] & (1 << 29) != 0;

  /// the instructions left before Count reaches Compare, or 0 when that is
  /// a full turn of the counter away
  int get instructionsUntilCompare =>
      (cop0[cop0Compare] - cop0[cop0Count]) & 0xffffffff;

  /// Accounts [spent] instructions that compiled code ran, and continues at
  /// [address].
  void finishCompiled(int spent, int address) {
    final until = instructionsUntilCompare;
    clocks += spent;
    cop0[cop0Count] += spent;
    if (until != 0 && spent >= until) cop0[cop0Cause] |= ipTimer;
    pc = address;
    nextPc = (address + 4) & 0xffffffff;
  }

  /// Accounts [spent] instructions of a loop that the core skips. The
  /// caller keeps them short of Count reaching Compare.
  void idle(int spent) {
    clocks += spent;
    cop0[cop0Count] += spent;
  }

  /// Sets or clears a Cause.IP bit that follows an external interrupt line.
  void setInterruptLine(int ipBit, bool asserted) {
    if (asserted) {
      cop0[cop0Cause] |= ipBit;
    } else {
      cop0[cop0Cause] &= ~ipBit;
    }
  }

  bool _interruptReady() {
    final status = cop0[cop0Status];
    return status & 0x10007 == 0x10001 &&
        cop0[cop0Cause] & status & 0xff00 != 0;
  }

  void _exception(int code, int at, {int? vector}) {
    final status = cop0[cop0Status];
    var cause = cop0[cop0Cause] & ~(0x1f << 2) & ~_causeBd;
    cause |= code << 2;
    if (status & _statusExl == 0) {
      cop0[cop0Epc] = _inDelaySlot ? at - 4 : at;
      if (_inDelaySlot) cause |= _causeBd;
    }
    cop0[cop0Cause] = cause;
    cop0[cop0Status] = status | _statusExl;
    final offset = vector ?? (code == excInterrupt ? 0x200 : 0x180);
    jumpTo(
        status & _statusBev != 0 ? 0xbfc00200 + offset : 0x80000000 + offset);
    _branchPending = false;
  }

  void _branch(bool taken, int at, int imm) {
    _branchPending = true;
    if (taken) nextPc = (at + 4 + (imm.toSigned(16) << 2)) & 0xffffffff;
  }

  /// branch likely: a not-taken branch skips its delay slot
  void _branchLikely(bool taken, int at, int imm) {
    if (taken) {
      _branch(true, at, imm);
    } else {
      pc = nextPc;
      nextPc = pc + 4;
    }
  }

  /// the effective address of an access that must be aligned by [mask]
  int _ea(int rs, int offset, int mask, bool store) {
    final address = reg(rs) + offset;
    if (address & mask != 0) {
      throw Ps2Fault(store ? Ps2Fault.addressStore : Ps2Fault.addressLoad,
          address & 0xffffffff);
    }
    return address;
  }

  void _trap(bool condition, int at) {
    if (condition) _exception(excTrap, at);
  }

  bool _lessUnsigned(int a, int b) => (a ^ _signBit) < (b ^ _signBit);

  int _signExtend32(int v) => v.toSigned(32);

  /// Raises Coprocessor Unusable when the instruction [op] belongs to a
  /// coprocessor whose CU bit of Status is clear. COP0 is also usable in
  /// kernel mode.
  bool _unusable(int op, int at) {
    final unit = switch (op) {
      16 => 0,
      17 || 49 || 57 => 1,
      18 || 54 || 62 => 2,
      _ => -1,
    };
    if (unit < 0) return false;
    final status = cop0[cop0Status];
    if (status & (1 << (28 + unit)) != 0) return false;
    if (unit == 0 && (status & 0x6 != 0 || status & 0x18 == 0)) return false;
    _exception(excUnusable, at);
    cop0[cop0Cause] = (cop0[cop0Cause] & ~(3 << 28)) | (unit << 28);
    return true;
  }

  bool _execute(int ir, int at) {
    final op = ir >>> 26;
    final rs = (ir >>> 21) & 31, rt = (ir >>> 16) & 31, rd = (ir >>> 11) & 31;
    final imm = ir & 0xffff;
    final simm = imm.toSigned(16);
    switch (op) {
      case 0:
        return _special(ir, at, rs, rt, rd);
      case 1:
        return _regimm(at, rs, rt, imm);
      case 2:
        _branchPending = true;
        nextPc = (at & 0xf0000000) | ((ir & 0x3ffffff) << 2);
      case 3:
        setReg(31, _signExtend32(at + 8));
        _branchPending = true;
        nextPc = (at & 0xf0000000) | ((ir & 0x3ffffff) << 2);
      case 4:
        _branch(reg(rs) == reg(rt), at, imm);
      case 5:
        _branch(reg(rs) != reg(rt), at, imm);
      case 6:
        _branch(reg(rs) <= 0, at, imm);
      case 7:
        _branch(reg(rs) > 0, at, imm);
      case 8: // ADDI: on the low word, as ADD
        final r = _signExtend32(reg(rs)) + simm;
        if (r != r.toSigned(32)) {
          _exception(excOverflow, at);
        } else {
          setReg(rt, r);
        }
      case 9: // ADDIU
        setReg(rt, _signExtend32(reg(rs) + simm));
      case 10:
        setReg(rt, reg(rs) < simm ? 1 : 0);
      case 11:
        setReg(rt, _lessUnsigned(reg(rs), simm) ? 1 : 0);
      case 12:
        setReg(rt, reg(rs) & imm);
      case 13:
        setReg(rt, reg(rs) | imm);
      case 14:
        setReg(rt, reg(rs) ^ imm);
      case 15:
        setReg(rt, _signExtend32(imm << 16));
      case 16:
        if (_unusable(op, at)) return true;
        return _cop0(ir, at, rs, rt, rd);
      case 28:
        return executeMmi(ir, at);
      case 17:
        if (_unusable(op, at)) return true;
        if (rs == 8) {
          final c = fcr31 & R5900Fpu.conditionBit != 0;
          switch (rt) {
            case 0:
              _branch(!c, at, imm);
            case 1:
              _branch(c, at, imm);
            case 2:
              _branchLikely(!c, at, imm);
            case 3:
              _branchLikely(c, at, imm);
            default:
              return false;
          }
          break;
        }
        return executeCop1(ir);
      case 18:
        if (_unusable(op, at)) return true;
        if (rs == 8) {
          final c = vu0?.running ?? false;
          switch (rt) {
            case 0:
              _branch(!c, at, imm);
            case 1:
              _branch(c, at, imm);
            case 2:
              _branchLikely(!c, at, imm);
            case 3:
              _branchLikely(c, at, imm);
            default:
              return false;
          }
          break;
        }
        return executeCop2(ir);
      case 54: // LQC2
        if (_unusable(op, at)) return true;
        loadQuadToVf(rt, _ea(rs, simm, 15, false));
      case 62: // SQC2
        if (_unusable(op, at)) return true;
        storeQuadFromVf(rt, _ea(rs, simm, 15, true));
      case 49: // LWC1
        if (_unusable(op, at)) return true;
        fpr[rt] = bus.read32(_ea(rs, simm, 3, false));
      case 57: // SWC1
        if (_unusable(op, at)) return true;
        bus.write32(_ea(rs, simm, 3, true), fpr[rt]);
      case 20:
        _branchLikely(reg(rs) == reg(rt), at, imm);
      case 21:
        _branchLikely(reg(rs) != reg(rt), at, imm);
      case 22:
        _branchLikely(reg(rs) <= 0, at, imm);
      case 23:
        _branchLikely(reg(rs) > 0, at, imm);
      case 24: // DADDI
        final a = reg(rs), r = a + simm;
        if (((a ^ r) & (simm ^ r)) < 0) {
          _exception(excOverflow, at);
        } else {
          setReg(rt, r);
        }
      case 25:
        setReg(rt, reg(rs) + simm);
      case 26:
        setReg(rt, _loadLeftRight(reg(rs) + simm, 8, true, reg(rt)));
      case 27:
        setReg(rt, _loadLeftRight(reg(rs) + simm, 8, false, reg(rt)));
      case 32:
        setReg(rt, bus.read8(reg(rs) + simm).toSigned(8));
      case 33:
        setReg(rt, bus.read16(_ea(rs, simm, 1, false)).toSigned(16));
      case 34:
        setReg(rt,
            _signExtend32(_loadLeftRight(reg(rs) + simm, 4, true, reg(rt))));
      case 35:
        setReg(rt, _signExtend32(bus.read32(_ea(rs, simm, 3, false))));
      case 36:
        setReg(rt, bus.read8(reg(rs) + simm));
      case 37:
        setReg(rt, bus.read16(_ea(rs, simm, 1, false)));
      case 38:
        final addr = reg(rs) + simm;
        final v = _loadLeftRight(addr, 4, false, reg(rt));
        setReg(
            rt,
            addr & 3 == 0
                ? _signExtend32(v)
                : (reg(rt) & ~0xffffffff) | (v & 0xffffffff));
      case 39:
        setReg(rt, bus.read32(_ea(rs, simm, 3, false)));
      case 40:
        bus.write8(reg(rs) + simm, reg(rt));
      case 41:
        bus.write16(_ea(rs, simm, 1, true), reg(rt));
      case 42:
        _storeLeftRight(reg(rs) + simm, 4, true, reg(rt));
      case 43:
        bus.write32(_ea(rs, simm, 3, true), reg(rt));
      case 44:
        _storeLeftRight(reg(rs) + simm, 8, true, reg(rt));
      case 45:
        _storeLeftRight(reg(rs) + simm, 8, false, reg(rt));
      case 46:
        _storeLeftRight(reg(rs) + simm, 4, false, reg(rt));
      case 47: // CACHE
        break;
      case 51: // PREF
        break;
      case 30: // LQ
        final addr = (reg(rs) + simm) & ~15;
        setReg(rt, bus.read64(addr));
        if (rt != 0) gpr[rt * 2 + 1] = bus.read64(addr + 8);
      case 31: // SQ
        final addr = (reg(rs) + simm) & ~15;
        bus.write64(addr, reg(rt));
        bus.write64(addr + 8, gpr[rt * 2 + 1]);
      case 55:
        setReg(rt, bus.read64(_ea(rs, simm, 7, false)));
      case 63:
        bus.write64(_ea(rs, simm, 7, true), reg(rt));
      default:
        return false;
    }
    return true;
  }

  bool _special(int ir, int at, int rs, int rt, int rd) {
    final fn = ir & 63;
    final shift = (ir >>> 6) & 31;
    final a = reg(rs), b = reg(rt);
    switch (fn) {
      case 0:
        setReg(rd, _signExtend32(b << shift));
      case 2:
        setReg(rd, _signExtend32((b & 0xffffffff) >>> shift));
      case 3:
        setReg(rd, _signExtend32(b) >> shift);
      case 4:
        setReg(rd, _signExtend32(b << (a & 31)));
      case 6:
        setReg(rd, _signExtend32((b & 0xffffffff) >>> (a & 31)));
      case 7:
        setReg(rd, _signExtend32(b) >> (a & 31));
      case 8:
        _branchPending = true;
        nextPc = a & 0xffffffff;
      case 9:
        final target = a & 0xffffffff;
        setReg(rd, _signExtend32(at + 8));
        _branchPending = true;
        nextPc = target;
      case 10:
        if (b == 0) setReg(rd, a);
      case 11:
        if (b != 0) setReg(rd, a);
      case 12:
        _exception(excSyscall, at);
      case 13:
        _exception(excBreak, at);
      case 15: // SYNC
        break;
      case 16:
        setReg(rd, hi);
      case 17:
        hi = a;
      case 18:
        setReg(rd, lo);
      case 19:
        lo = a;
      case 20:
        setReg(rd, b << (a & 63));
      case 22:
        setReg(rd, b >>> (a & 63));
      case 23:
        setReg(rd, b >> (a & 63));
      case 24: // MULT; the R5900 also writes the low word to rd
        final p = _signExtend32(a) * _signExtend32(b);
        lo = _signExtend32(p);
        hi = p >> 32;
        setReg(rd, lo);
      case 25: // MULTU
        final p = (a & 0xffffffff) * (b & 0xffffffff);
        lo = _signExtend32(p);
        hi = _signExtend32(p >> 32);
        setReg(rd, lo);
      case 26:
        _divide(a, b);
      case 27:
        _divideUnsigned(a, b);
      case 32:
        final r = _signExtend32(a) + _signExtend32(b);
        if (r != r.toSigned(32)) {
          _exception(excOverflow, at);
        } else {
          setReg(rd, r);
        }
      case 33:
        setReg(rd, _signExtend32(a + b));
      case 34:
        final r = _signExtend32(a) - _signExtend32(b);
        if (r != r.toSigned(32)) {
          _exception(excOverflow, at);
        } else {
          setReg(rd, r);
        }
      case 35:
        setReg(rd, _signExtend32(a - b));
      case 36:
        setReg(rd, a & b);
      case 37:
        setReg(rd, a | b);
      case 38:
        setReg(rd, a ^ b);
      case 39:
        setReg(rd, ~(a | b));
      case 40: // MFSA
        setReg(rd, sa);
      case 41: // MTSA
        sa = a & 15;
      case 42:
        setReg(rd, a < b ? 1 : 0);
      case 43:
        setReg(rd, _lessUnsigned(a, b) ? 1 : 0);
      case 44:
        final r = a + b;
        if (((a ^ r) & (b ^ r)) < 0) {
          _exception(excOverflow, at);
        } else {
          setReg(rd, r);
        }
      case 45:
        setReg(rd, a + b);
      case 46:
        final r = a - b;
        if (((a ^ b) & (a ^ r)) < 0) {
          _exception(excOverflow, at);
        } else {
          setReg(rd, r);
        }
      case 47:
        setReg(rd, a - b);
      case 48:
        _trap(a >= b, at);
      case 49:
        _trap(!_lessUnsigned(a, b), at);
      case 50:
        _trap(a < b, at);
      case 51:
        _trap(_lessUnsigned(a, b), at);
      case 52:
        _trap(a == b, at);
      case 54:
        _trap(a != b, at);
      case 56:
        setReg(rd, b << shift);
      case 58:
        setReg(rd, b >>> shift);
      case 59:
        setReg(rd, b >> shift);
      case 60:
        setReg(rd, b << (shift + 32));
      case 62:
        setReg(rd, b >>> (shift + 32));
      case 63:
        setReg(rd, b >> (shift + 32));
      default:
        return false;
    }
    return true;
  }

  void _divide(int a, int b) {
    final n = _signExtend32(a), d = _signExtend32(b);
    if (d == 0) {
      lo = n < 0 ? 1 : -1;
      hi = n;
    } else if (n == -0x80000000 && d == -1) {
      lo = n;
      hi = 0;
    } else {
      lo = n ~/ d;
      hi = n.remainder(d);
    }
  }

  void _divideUnsigned(int a, int b) {
    final n = a & 0xffffffff, d = b & 0xffffffff;
    if (d == 0) {
      lo = -1;
      hi = _signExtend32(n);
    } else {
      lo = _signExtend32(n ~/ d);
      hi = _signExtend32(n % d);
    }
  }

  bool _regimm(int at, int rs, int rt, int imm) {
    final a = reg(rs);
    final simm = imm.toSigned(16);
    switch (rt) {
      case 8:
        _trap(a >= simm, at);
      case 9:
        _trap(!_lessUnsigned(a, simm), at);
      case 10:
        _trap(a < simm, at);
      case 11:
        _trap(_lessUnsigned(a, simm), at);
      case 12:
        _trap(a == simm, at);
      case 14:
        _trap(a != simm, at);
      case 0:
        _branch(a < 0, at, imm);
      case 1:
        _branch(a >= 0, at, imm);
      case 2:
        _branchLikely(a < 0, at, imm);
      case 3:
        _branchLikely(a >= 0, at, imm);
      case 16:
        setReg(31, _signExtend32(at + 8));
        _branch(a < 0, at, imm);
      case 17:
        setReg(31, _signExtend32(at + 8));
        _branch(a >= 0, at, imm);
      case 18:
        setReg(31, _signExtend32(at + 8));
        _branchLikely(a < 0, at, imm);
      case 19:
        setReg(31, _signExtend32(at + 8));
        _branchLikely(a >= 0, at, imm);
      case 24: // MTSAB: SA in bytes, as MTSA stores it
        sa = (a ^ imm) & 15;
      case 25: // MTSAH: a halfword count
        sa = ((a ^ imm) & 7) * 2;
      default:
        return false;
    }
    return true;
  }

  bool _cop0(int ir, int at, int rs, int rt, int rd) {
    switch (rs) {
      case 0:
        setReg(rt, _signExtend32(_readCop0(rd)));
      case 4:
        _writeCop0(rd, reg(rt));
      case 8:
        final c = cpCond0?.call() ?? true;
        final imm = ir & 0xffff;
        switch (rt) {
          case 0:
            _branch(!c, at, imm);
          case 1:
            _branch(c, at, imm);
          case 2:
            _branchLikely(!c, at, imm);
          case 3:
            _branchLikely(c, at, imm);
          default:
            return false;
        }
      case 16:
        switch (ir & 63) {
          case 0x18: // ERET
            final status = cop0[cop0Status];
            if (status & _statusErl != 0) {
              cop0[cop0Status] = status & ~_statusErl;
              jumpTo(cop0[cop0ErrorEpc]);
            } else {
              cop0[cop0Status] = status & ~_statusExl;
              jumpTo(cop0[cop0Epc]);
            }
          case 0x01: // TLBR
            final e = tlb.entries[cop0[cop0Index] % Tlb.entryCount];
            cop0[cop0PageMask] = e.mask;
            cop0[cop0EntryHi] = e.vpn2 | e.asid;
            cop0[cop0EntryLo0] = (e.lo0 & ~1) | (e.global ? 1 : 0);
            cop0[cop0EntryLo1] = (e.lo1 & ~1) | (e.global ? 1 : 0);
          case 0x02: // TLBWI
            _writeTlb(cop0[cop0Index] & 0x3f);
          case 0x06: // TLBWR
            _writeTlb(_readCop0(cop0Random));
          case 0x08: // TLBP
            final found = tlb.probe(cop0[cop0EntryHi]);
            cop0[cop0Index] = found < 0 ? 0x80000000 : found;
          case 0x38: // EI
            cop0[cop0Status] |= _statusEie;
          case 0x39: // DI
            cop0[cop0Status] &= ~_statusEie;
          default:
            return false;
        }
      default:
        return false;
    }
    return true;
  }

  int _readCop0(int rd) {
    if (rd == cop0Random) {
      final wired = cop0[cop0Wired];
      return Tlb.entryCount - 1 - clocks % (Tlb.entryCount - wired);
    }
    return cop0[rd];
  }

  void _writeTlb(int index) {
    if (index >= Tlb.entryCount) return;
    tlb.write(index, cop0[cop0PageMask], cop0[cop0EntryHi], cop0[cop0EntryLo0],
        cop0[cop0EntryLo1]);
  }

  void _writeCop0(int rd, int value) {
    switch (rd) {
      case cop0Index:
        cop0[rd] = value & 0x8000003f;
      case cop0Wired:
        cop0[rd] = value & 0x3f;
      case cop0PageMask:
        cop0[rd] = value & 0x1ffe000;
      case cop0EntryHi:
        cop0[rd] = value;
        tlb.setAsid(value);
      case cop0BadVAddr || cop0Random:
        break;
      case cop0Compare:
        cop0[rd] = value;
        cop0[cop0Cause] &= ~ipTimer;
      case cop0Cause:
        // only the software interrupt bits are writable
        cop0[rd] = (cop0[rd] & ~0x300) | (value & 0x300);
      case 15: // PRId
        break;
      default:
        cop0[rd] = value;
    }
  }

  /// LDL/LDR/LWL/LWR: merges the bytes from [addr] to the end of its aligned
  /// [size]-byte unit into [current]
  int _loadLeftRight(int addr, int size, bool left, int current) {
    final k = addr & (size - 1);
    final aligned = addr - k;
    var result = current;
    if (left) {
      for (var j = 0; j <= k; j++) {
        final shift = (size - 1 - k + j) * 8;
        result =
            (result & ~(0xff << shift)) | (bus.read8(aligned + j) << shift);
      }
    } else {
      for (var j = 0; j < size - k; j++) {
        result =
            (result & ~(0xff << (j * 8))) | (bus.read8(addr + j) << (j * 8));
      }
    }
    return result;
  }

  void _storeLeftRight(int addr, int size, bool left, int value) {
    final k = addr & (size - 1);
    final aligned = addr - k;
    if (left) {
      for (var j = 0; j <= k; j++) {
        bus.write8(aligned + j, value >>> ((size - 1 - k + j) * 8));
      }
    } else {
      for (var j = 0; j < size - k; j++) {
        bus.write8(addr + j, value >>> (j * 8));
      }
    }
  }
}
