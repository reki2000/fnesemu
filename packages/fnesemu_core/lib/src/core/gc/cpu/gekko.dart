import 'dart:typed_data';

import '../../../util/state.dart';
import '../bus.dart';
import 'gekko_float.dart';
import 'mmu.dart';

/// Thrown by a memory access that no BAT maps; the step raises the DSI or
/// ISI exception and continues with the handler.
class GekkoFault {
  final bool instruction;
  final int address;
  final bool store;
  const GekkoFault(this.instruction, this.address, this.store);
}

/// The IBM Gekko: a PowerPC 750 with paired-single floating point, the
/// graphics quantization registers and a write-gather pipe. Big-endian,
/// supervisor mode, no page table translation (see [GekkoMmu]).
///
/// The clock counts CPU cycles at 486 MHz; the time base and the
/// decrementer count at a twelfth of it (the bus clock divided by four).
class Gekko {
  static const clockHz = 486000000;
  static const timeBaseDivider = 12;

  // SPR numbers
  static const xerSpr = 1, lrSpr = 8, ctrSpr = 9, dsisrSpr = 18,
      darSpr = 19, decSpr = 22, sdr1Spr = 25, srr0Spr = 26, srr1Spr = 27,
      sprg0Spr = 272, earSpr = 282, tblSpr = 284, tbuSpr = 285,
      pvrSpr = 287, ibat0uSpr = 528, dbat3lSpr = 543, gqr0Spr = 912,
      hid2Spr = 920, wparSpr = 921, dmauSpr = 922, dmalSpr = 923,
      hid0Spr = 1008, hid1Spr = 1009, l2crSpr = 1017;

  // exception vectors
  static const resetVector = 0x100, machineCheckVector = 0x200,
      dsiVector = 0x300, isiVector = 0x400, externalVector = 0x500,
      alignmentVector = 0x600, programVector = 0x700,
      fpUnavailableVector = 0x800, decrementerVector = 0x900,
      systemCallVector = 0xc00, traceVector = 0xd00,
      performanceVector = 0xf00;

  // The words of [state]: the GPRs, CR, XER, LR, CTR, FPSCR, MSR, SRR0
  // and SRR1, then the two halves of the FPRs as doubles (at an even word,
  // so 8-byte aligned), then GQR0 to GQR7.
  static const crWord = 32, xerWord = 33, lrWord = 34, ctrWord = 35,
      fpscrWord = 36, msrWord = 37, srr0Word = 38, srr1Word = 39,
      ps0Word = 40, ps1Word = 104, gqrWord = 168, stateWords = 176;

  final GcBus bus;
  final GekkoMmu mmu;

  /// The registers that compiled code shares with the interpreter, laid
  /// out as the word constants above. A recompiler passes a view of its
  /// context; otherwise the CPU owns the storage.
  final Uint32List state;

  /// General purpose registers.
  final Uint32List r;

  /// The two halves of each floating point register. ps0 is the scalar
  /// value of the classic FPU instructions.
  final Float64List ps0, ps1;

  /// The graphics quantization registers GQR0 to GQR7, which mfspr and
  /// mtspr reach as SPRs 912 to 919.
  final Uint32List gqr;

  /// The special purpose registers that have no field of their own,
  /// indexed by SPR number.
  final spr = Uint32List(1024);

  /// Segment registers; kept for mfsr/mtsr only.
  final sr = Uint32List(16);

  int pc = 0;

  /// The MSR, in [state] so that compiled code reads and writes it; set it
  /// with [setMsr] for the translation bits to take effect.
  int get msr => state[msrWord];
  set msr(int v) => state[msrWord] = v;

  int get fpscr => state[fpscrWord];
  set fpscr(int v) => state[fpscrWord] = v;

  int get cr => state[crWord];
  set cr(int v) => state[crWord] = v;
  int get xer => state[xerWord];
  set xer(int v) => state[xerWord] = v;
  int get lr => state[lrWord];
  set lr(int v) => state[lrWord] = v;
  int get ctr => state[ctrWord];
  set ctr(int v) => state[ctrWord] = v;

  /// The reservation address of lwarx, or -1.
  int reservation = -1;

  /// Elapsed CPU cycles.
  int clocks = 0;

  /// The cycle at which the decrementer passes zero.
  int _decrementerEnd = 0;
  int _timeBaseOffset = 0;

  /// Set by the PI when an unmasked interrupt is pending.
  bool externalInterrupt = false;

  /// Why execution stopped (an unimplemented instruction), or null.
  String? stopReason;

  /// Called by icbi with the effective address of the invalidated 32-byte
  /// block, so that a recompiler can drop the code compiled from it.
  void Function(int ea)? onInstructionInvalidate;

  /// Called on a write of WPAR, which resets the write-gather pipe.
  void Function()? onWpar;

  /// The CPU cycles counted for each instruction or exception entry.
  static const clocksPerInstruction = 1;

  /// A full turn of the 32-bit decrementer in CPU cycles.
  static const _decrementerPeriod = (1 << 32) * timeBaseDivider;

  static const _m = 0xffffffff;

  /// Set by [exception]; tells [step] that a floating point instruction
  /// entered a handler instead of completing.
  bool _redirected = false;

  /// The masks of rlwinm, rlwimi and rlwnm, indexed by MB << 5 | ME (the
  /// instruction bits 21..30).
  final _masks = Uint32List(1024);

  /// The CR masks of mtcrf, indexed by CRM.
  final _crMasks = Uint32List(256);

  Gekko(GcBus bus, GekkoMmu mmu, {Uint32List? state})
      : this._(bus, mmu, state ?? Uint32List(stateWords));

  Gekko._(this.bus, this.mmu, this.state)
      : r = Uint32List.sublistView(state, 0, 32),
        ps0 = Float64List.view(
            state.buffer, state.offsetInBytes + ps0Word * 4, 32),
        ps1 = Float64List.view(
            state.buffer, state.offsetInBytes + ps1Word * 4, 32),
        gqr = Uint32List.sublistView(state, gqrWord, gqrWord + 8) {
    for (var mb = 0; mb < 32; mb++) {
      for (var me = 0; me < 32; me++) {
        final m1 = _m >> mb, m2 = _m << (31 - me) & _m;
        _masks[mb << 5 | me] = mb <= me ? m1 & m2 : m1 | m2;
      }
    }
    for (var crm = 0; crm < 256; crm++) {
      var mask = 0;
      for (var i = 0; i < 8; i++) {
        if (crm >> (7 - i) & 1 != 0) mask |= 0xf << (28 - 4 * i);
      }
      _crMasks[crm] = mask;
    }
  }

  void reset(int entry) {
    r.fillRange(0, 32, 0);
    ps0.fillRange(0, 32, 0);
    ps1.fillRange(0, 32, 0);
    spr.fillRange(0, spr.length, 0);
    sr.fillRange(0, 16, 0);
    gqr.fillRange(0, 8, 0);
    pc = entry;
    cr = xer = lr = ctr = fpscr = 0;
    state[srr0Word] = state[srr1Word] = 0;
    reservation = -1;
    clocks = 0;
    _timeBaseOffset = 0;
    _decrementerEnd = 0x7fffffff * timeBaseDivider;
    externalInterrupt = false;
    stopReason = null;
    spr[pvrSpr] = 0x00083214; // Gekko
    setMsr(0);
  }

  /// Saves the registers, the time base and the decrementer, and the
  /// BATs of [mmu].
  void save(StateWriter s) {
    s.section('gc-cpu');
    s.bytes(Uint8List.sublistView(state));
    s.ints(spr);
    s.ints(sr);
    s.ints(mmu.bats);
    s.ints([pc, reservation, clocks, _decrementerEnd, _timeBaseOffset]);
    s.boolean(stopReason != null);
    if (stopReason != null) s.string(stopReason!);
  }

  /// Restores a state of [save]; the PI restores [externalInterrupt].
  void load(StateReader s) {
    s.section('gc-cpu');
    s.bytesInto(Uint8List.sublistView(state));
    s.intsInto(spr);
    s.intsInto(sr);
    s.intsInto(mmu.bats);
    final f = s.fields(5, 'gc-cpu');
    pc = f[0];
    reservation = f[1];
    clocks = f[2];
    _decrementerEnd = f[3];
    _timeBaseOffset = f[4];
    stopReason = s.boolean() ? s.string() : null;
    _redirected = false;
    mmu.update(msr);
  }

  void setMsr(int value) {
    final changed = (value ^ msr) & 0x4030;
    msr = value & 0xffffffff;
    if (changed != 0) mmu.update(msr);
  }

  // time base and decrementer

  int get timeBase => clocks ~/ timeBaseDivider + _timeBaseOffset;
  set timeBase(int value) =>
      _timeBaseOffset = value - clocks ~/ timeBaseDivider;

  int get decrementer =>
      ((_decrementerEnd - clocks) ~/ timeBaseDivider) & 0xffffffff;
  set decrementer(int value) => _decrementerEnd =
      clocks + value.toSigned(32) * timeBaseDivider;

  /// The cycles until the decrementer raises its exception.
  int get clocksUntilDecrementer => _decrementerEnd - clocks;

  // memory access by effective address

  @pragma('vm:prefer-inline')
  int _dataAddress(int ea, bool store) {
    final pa = mmu.data(ea & 0xffffffff);
    if (pa < 0) throw GekkoFault(false, ea & 0xffffffff, store);
    return pa;
  }

  @pragma('vm:prefer-inline')
  int load8(int ea) => bus.read8(_dataAddress(ea, false));
  @pragma('vm:prefer-inline')
  int load16(int ea) => bus.read16(_dataAddress(ea, false));
  @pragma('vm:prefer-inline')
  int load32(int ea) => bus.read32(_dataAddress(ea, false));
  int load64(int ea) => load32(ea) << 32 | load32(ea + 4);

  @pragma('vm:prefer-inline')
  void store8(int ea, int v) => bus.write8(_dataAddress(ea, true), v);
  @pragma('vm:prefer-inline')
  void store16(int ea, int v) => bus.write16(_dataAddress(ea, true), v);
  @pragma('vm:prefer-inline')
  void store32(int ea, int v) => bus.write32(_dataAddress(ea, true), v);
  void store64(int ea, int v) {
    store32(ea, v >> 32);
    store32(ea + 4, v);
  }

  @pragma('vm:prefer-inline')
  int fetch(int ea) {
    final pa = mmu.instruction(ea);
    if (pa < 0) throw GekkoFault(true, ea, false);
    return bus.read32(pa);
  }

  // execution

  /// Executes one instruction, or takes a pending exception.
  ///
  /// The decrementer exception is raised once when DEC passes zero. Taking
  /// it moves the end of the count by a full 32-bit turn, which leaves the
  /// value read back unchanged, so it fires again only when DEC wraps
  /// around to zero, or after software writes DEC.
  void step() {
    if (msr & 0x8000 != 0) {
      if (externalInterrupt) {
        clocks += clocksPerInstruction;
        exception(externalVector, pc);
        return;
      }
      if (_decrementerEnd - clocks <= 0) {
        _decrementerEnd += _decrementerPeriod;
        clocks += clocksPerInstruction;
        exception(decrementerVector, pc);
        return;
      }
    }
    clocks += clocksPerInstruction;
    try {
      _execute(fetch(pc));
    } on GekkoFault catch (f) {
      _fault(f);
    }
  }

  void _fault(GekkoFault f) {
    if (f.instruction) {
      exception(isiVector, pc, srr1Bits: 0x40000000);
    } else {
      spr[darSpr] = f.address;
      // translation not found, and the store bit
      spr[dsisrSpr] = f.store ? 0x42000000 : 0x40000000;
      exception(dsiVector, pc);
    }
  }

  void _unimplemented(int op) {
    stopReason = 'unimplemented op 0x${op.toRadixString(16).padLeft(8, '0')}';
  }

  /// A program exception for a defined instruction that the Gekko lacks
  /// (the 64-bit forms).
  void _illegal() => exception(programVector, pc, srr1Bits: 0x80000);

  /// Raises a privileged instruction exception in user mode.
  @pragma('vm:prefer-inline')
  bool _privileged() {
    if (msr & 0x4000 == 0) return false;
    exception(programVector, pc, srr1Bits: 0x40000);
    return true;
  }

  void _float(int op) {
    _redirected = false;
    float(op);
    if (!_redirected && stopReason == null) pc = pc + 4 & _m;
  }

  @pragma('vm:prefer-inline')
  static int _s32(int v) => (v ^ 0x80000000) - 0x80000000;

  @pragma('vm:prefer-inline')
  static int _simm(int op) => (op & 0xffff ^ 0x8000) - 0x8000;

  @pragma('vm:prefer-inline')
  static int _rotl(int v, int n) => (v << n | v >> (32 - n)) & _m;

  /// The effective address of the d(rA) forms.
  @pragma('vm:prefer-inline')
  int _displaced(int op) {
    final ra = op >> 16 & 31;
    return (ra == 0 ? 0 : r[ra]) + _simm(op) & _m;
  }

  /// The effective address of the rA|0 + rB forms.
  @pragma('vm:prefer-inline')
  int _indexed(int op) {
    final ra = op >> 16 & 31;
    return (ra == 0 ? 0 : r[ra]) + r[op >> 11 & 31] & _m;
  }

  /// Sets CR0 from the 32-bit result [v] and XER[SO].
  @pragma('vm:prefer-inline')
  void _cr0(int v) {
    final f = v == 0 ? 2 : (v & 0x80000000 != 0 ? 8 : 4);
    cr = cr & 0x0fffffff | (f | xer >> 31) << 28;
  }

  @pragma('vm:prefer-inline')
  void _compare(int field, int a, int b) {
    final shift = 28 - (field << 2);
    final f = a < b ? 8 : (a > b ? 4 : 2);
    cr = cr & ~(15 << shift) | (f | xer >> 31) << shift;
  }

  @pragma('vm:prefer-inline')
  void _overflow(bool ov) {
    xer = ov ? xer | 0xc0000000 : xer & 0xbfffffff;
  }

  @pragma('vm:prefer-inline')
  void _carry(int c) {
    xer = xer & 0xdfffffff | c << 29;
  }

  /// Writes the sum [s] of [a] and [b] (and a carry in) to rD with the OE
  /// and Rc forms.
  @pragma('vm:prefer-inline')
  void _sum(int op, int a, int b, int s) {
    if (op & 0x400 != 0) _overflow((a ^ s) & (b ^ s) & 0x80000000 != 0);
    final v = s & _m;
    r[op >> 21 & 31] = v;
    if (op & 1 != 0) _cr0(v);
  }

  @pragma('vm:prefer-inline')
  void _sumCarry(int op, int a, int b, int s) {
    _carry(s >> 32 & 1);
    _sum(op, a, b, s);
  }

  /// Writes a logical result to rA with the Rc form.
  @pragma('vm:prefer-inline')
  void _logical(int op, int v) {
    r[op >> 16 & 31] = v;
    if (op & 1 != 0) _cr0(v & _m);
  }

  @pragma('vm:prefer-inline')
  int _crBit(int n) => cr >> (31 - n) & 1;

  @pragma('vm:prefer-inline')
  void _setCrBit(int op, int bit) {
    final shift = 31 - (op >> 21 & 31);
    cr = cr & ~(1 << shift) | (bit & 1) << shift;
  }

  /// Evaluates BO and BI of a conditional branch, decrementing CTR when BO
  /// asks for it.
  @pragma('vm:prefer-inline')
  bool _condition(int op) {
    final bo = op >> 21 & 31;
    if (bo & 4 == 0) {
      ctr = ctr - 1 & _m;
      if ((ctr != 0) == (bo & 2 != 0)) return false;
    }
    return bo & 16 != 0 || _crBit(op >> 16 & 31) == bo >> 3 & 1;
  }

  /// The trap condition of tw and twi.
  bool _trap(int to, int a, int b) {
    final sa = _s32(a), sb = _s32(b);
    return to & 16 != 0 && sa < sb ||
        to & 8 != 0 && sa > sb ||
        to & 4 != 0 && a == b ||
        to & 2 != 0 && a < b ||
        to & 1 != 0 && a > b;
  }

  void _execute(int op) {
    final r = this.r;
    final rd = op >> 21 & 31, ra = op >> 16 & 31;
    switch (op >>> 26) {
      case 2: // tdi
      case 30: // 64-bit rotates
        _illegal();
        return;
      case 3: // twi
        if (_trap(rd, r[ra], _simm(op) & _m)) {
          exception(programVector, pc, srr1Bits: 0x20000);
          return;
        }
      case 4:
        if (op >> 1 & 0x3ff == 1014) {
          // dcbz_l: zero a block of the locked cache
          final locked = bus.lockedCache;
          final o = _indexed(op) & (GcBus.lockedCacheSize - 32);
          for (var i = 0; i < 32; i++) {
            locked[o + i] = 0;
          }
        } else {
          _float(op);
          return;
        }
      case 7: // mulli
        r[rd] = _s32(r[ra]) * _simm(op);
      case 8: // subfic
        final s = (~r[ra] & _m) + (_simm(op) & _m) + 1;
        r[rd] = s;
        _carry(s >> 32 & 1);
      case 10: // cmpli
        _compare(op >> 23 & 7, r[ra], op & 0xffff);
      case 11: // cmpi
        _compare(op >> 23 & 7, _s32(r[ra]), _simm(op));
      case 12: // addic
      case 13: // addic.
        final s = r[ra] + (_simm(op) & _m);
        r[rd] = s;
        _carry(s >> 32 & 1);
        if (op & 0x4000000 != 0) _cr0(s & _m);
      case 14: // addi
        r[rd] = (ra == 0 ? 0 : r[ra]) + _simm(op);
      case 15: // addis
        r[rd] = (ra == 0 ? 0 : r[ra]) + (op << 16);
      case 16: // bc
        if (op & 1 != 0) lr = pc + 4 & _m;
        if (_condition(op)) {
          final d = (op & 0xfffc ^ 0x8000) - 0x8000;
          pc = (op & 2 != 0 ? d : pc + d) & _m;
          return;
        }
      case 17: // sc
        exception(systemCallVector, pc + 4 & _m);
        return;
      case 18: // b
        if (op & 1 != 0) lr = pc + 4 & _m;
        final d = (op & 0x3fffffc ^ 0x2000000) - 0x2000000;
        pc = (op & 2 != 0 ? d : pc + d) & _m;
        return;
      case 19:
        _execute19(op);
        return;
      case 20: // rlwimi
        final m = _masks[op >> 1 & 0x3ff];
        _logical(op, _rotl(r[rd], op >> 11 & 31) & m | r[ra] & ~m);
      case 21: // rlwinm
        _logical(op, _rotl(r[rd], op >> 11 & 31) & _masks[op >> 1 & 0x3ff]);
      case 23: // rlwnm
        _logical(op,
            _rotl(r[rd], r[op >> 11 & 31] & 31) & _masks[op >> 1 & 0x3ff]);
      case 24: // ori
        r[ra] = r[rd] | op & 0xffff;
      case 25: // oris
        r[ra] = r[rd] | (op & 0xffff) << 16;
      case 26: // xori
        r[ra] = r[rd] ^ op & 0xffff;
      case 27: // xoris
        r[ra] = r[rd] ^ (op & 0xffff) << 16;
      case 28: // andi.
        final v = r[rd] & op & 0xffff;
        r[ra] = v;
        _cr0(v);
      case 29: // andis.
        final v = r[rd] & (op & 0xffff) << 16;
        r[ra] = v;
        _cr0(v);
      case 31:
        _execute31(op);
        return;
      case 32: // lwz
        r[rd] = load32(_displaced(op));
      case 33: // lwzu
        final ea = _displaced(op);
        r[rd] = load32(ea);
        r[ra] = ea;
      case 34: // lbz
        r[rd] = load8(_displaced(op));
      case 35: // lbzu
        final ea = _displaced(op);
        r[rd] = load8(ea);
        r[ra] = ea;
      case 36: // stw
        store32(_displaced(op), r[rd]);
      case 37: // stwu
        final ea = _displaced(op);
        store32(ea, r[rd]);
        r[ra] = ea;
      case 38: // stb
        store8(_displaced(op), r[rd] & 0xff);
      case 39: // stbu
        final ea = _displaced(op);
        store8(ea, r[rd] & 0xff);
        r[ra] = ea;
      case 40: // lhz
        r[rd] = load16(_displaced(op));
      case 41: // lhzu
        final ea = _displaced(op);
        r[rd] = load16(ea);
        r[ra] = ea;
      case 42: // lha
        r[rd] = (load16(_displaced(op)) ^ 0x8000) - 0x8000;
      case 43: // lhau
        final ea = _displaced(op);
        r[rd] = (load16(ea) ^ 0x8000) - 0x8000;
        r[ra] = ea;
      case 44: // sth
        store16(_displaced(op), r[rd] & 0xffff);
      case 45: // sthu
        final ea = _displaced(op);
        store16(ea, r[rd] & 0xffff);
        r[ra] = ea;
      case 46: // lmw
        var ea = _displaced(op);
        for (var i = rd; i < 32; i++) {
          r[i] = load32(ea);
          ea += 4;
        }
      case 47: // stmw
        var ea = _displaced(op);
        for (var i = rd; i < 32; i++) {
          store32(ea, r[i]);
          ea += 4;
        }
      case 48:
      case 49:
      case 50:
      case 51:
      case 52:
      case 53:
      case 54:
      case 55:
      case 56:
      case 57:
      case 58:
      case 59:
      case 60:
      case 61:
      case 62:
      case 63:
        _float(op);
        return;
      default:
        _unimplemented(op);
        return;
    }
    pc = pc + 4 & _m;
  }

  /// Primary opcode 19: branches to LR and CTR, CR logic, rfi and isync.
  void _execute19(int op) {
    switch (op >> 1 & 0x3ff) {
      case 0: // mcrf
        final d = 28 - (op >> 21 & 0x1c), s = 28 - (op >> 16 & 0x1c);
        cr = cr & ~(15 << d) | (cr >> s & 15) << d;
      case 16: // bclr
        final target = lr & 0xfffffffc;
        if (op & 1 != 0) lr = pc + 4 & _m;
        if (_condition(op)) {
          pc = target;
          return;
        }
      case 528: // bcctr (BO never decrements CTR here)
        if (op & 1 != 0) lr = pc + 4 & _m;
        final bo = op >> 21 & 31;
        if (bo & 16 != 0 || _crBit(op >> 16 & 31) == bo >> 3 & 1) {
          pc = ctr & 0xfffffffc;
          return;
        }
      case 33: // crnor
        _setCrBit(op, ~(_crBit(op >> 16 & 31) | _crBit(op >> 11 & 31)));
      case 129: // crandc
        _setCrBit(op, _crBit(op >> 16 & 31) & ~_crBit(op >> 11 & 31));
      case 193: // crxor
        _setCrBit(op, _crBit(op >> 16 & 31) ^ _crBit(op >> 11 & 31));
      case 225: // crnand
        _setCrBit(op, ~(_crBit(op >> 16 & 31) & _crBit(op >> 11 & 31)));
      case 257: // crand
        _setCrBit(op, _crBit(op >> 16 & 31) & _crBit(op >> 11 & 31));
      case 289: // creqv
        _setCrBit(op, ~(_crBit(op >> 16 & 31) ^ _crBit(op >> 11 & 31)));
      case 417: // crorc
        _setCrBit(op, _crBit(op >> 16 & 31) | ~_crBit(op >> 11 & 31));
      case 449: // cror
        _setCrBit(op, _crBit(op >> 16 & 31) | _crBit(op >> 11 & 31));
      case 50: // rfi
        if (_privileged()) return;
        // the MSR bits that the exception entry saved in SRR1
        const restored = 0x87c0ffff;
        setMsr(msr & ~restored | state[srr1Word] & restored);
        pc = state[srr0Word] & 0xfffffffc;
        return;
      case 150: // isync
        break;
      default:
        _unimplemented(op);
        return;
    }
    pc = pc + 4 & _m;
  }

  /// Primary opcode 31: the register forms of the integer instructions,
  /// the indexed loads and stores, the cache control and the system
  /// registers.
  void _execute31(int op) {
    final r = this.r;
    final rd = op >> 21 & 31, ra = op >> 16 & 31, rb = op >> 11 & 31;
    switch (op >> 1 & 0x3ff) {
      case 0: // cmp
        _compare(op >> 23 & 7, _s32(r[ra]), _s32(r[rb]));
      case 32: // cmpl
        _compare(op >> 23 & 7, r[ra], r[rb]);
      case 4: // tw
        if (_trap(rd, r[ra], r[rb])) {
          exception(programVector, pc, srr1Bits: 0x20000);
          return;
        }

      // arithmetic; the OE forms are the codes plus 512
      case 266: // add
      case 778:
        final a = r[ra], b = r[rb];
        _sum(op, a, b, a + b);
      case 10: // addc
      case 522:
        final a = r[ra], b = r[rb];
        _sumCarry(op, a, b, a + b);
      case 138: // adde
      case 650:
        final a = r[ra], b = r[rb];
        _sumCarry(op, a, b, a + b + (xer >> 29 & 1));
      case 202: // addze
      case 714:
        final a = r[ra];
        _sumCarry(op, a, 0, a + (xer >> 29 & 1));
      case 234: // addme
      case 746:
        final a = r[ra];
        _sumCarry(op, a, _m, a + _m + (xer >> 29 & 1));
      case 40: // subf
      case 552:
        final a = ~r[ra] & _m, b = r[rb];
        _sum(op, a, b, a + b + 1);
      case 8: // subfc
      case 520:
        final a = ~r[ra] & _m, b = r[rb];
        _sumCarry(op, a, b, a + b + 1);
      case 136: // subfe
      case 648:
        final a = ~r[ra] & _m, b = r[rb];
        _sumCarry(op, a, b, a + b + (xer >> 29 & 1));
      case 200: // subfze
      case 712:
        final a = ~r[ra] & _m;
        _sumCarry(op, a, 0, a + (xer >> 29 & 1));
      case 232: // subfme
      case 744:
        final a = ~r[ra] & _m;
        _sumCarry(op, a, _m, a + _m + (xer >> 29 & 1));
      case 104: // neg
      case 616:
        final a = ~r[ra] & _m;
        _sum(op, a, 0, a + 1);
      case 11: // mulhwu
        final v = (r[ra] * r[rb]) >>> 32;
        r[rd] = v;
        if (op & 1 != 0) _cr0(v);
      case 75: // mulhw
        final v = _s32(r[ra]) * _s32(r[rb]) >> 32 & _m;
        r[rd] = v;
        if (op & 1 != 0) _cr0(v);
      case 235: // mullw
      case 747:
        final p = _s32(r[ra]) * _s32(r[rb]);
        if (op & 0x400 != 0) _overflow(p != _s32(p & _m));
        final v = p & _m;
        r[rd] = v;
        if (op & 1 != 0) _cr0(v);
      case 491: // divw
      case 1003:
        // The quotient of a division by zero or of -2^31 / -1 is
        // undefined; this gives the sign of the dividend in every bit.
        final a = _s32(r[ra]), b = _s32(r[rb]);
        final bad = b == 0 || a == -0x80000000 && b == -1;
        final v = bad ? (a < 0 ? _m : 0) : a ~/ b & _m;
        if (op & 0x400 != 0) _overflow(bad);
        r[rd] = v;
        if (op & 1 != 0) _cr0(v);
      case 459: // divwu
      case 971:
        // a division by zero gives zero (undefined in the manuals)
        final b = r[rb];
        final v = b == 0 ? 0 : r[ra] ~/ b;
        if (op & 0x400 != 0) _overflow(b == 0);
        r[rd] = v;
        if (op & 1 != 0) _cr0(v);

      // logical, shifts and extensions: rS is in the rD field
      case 28: // and
        _logical(op, r[rd] & r[rb]);
      case 60: // andc
        _logical(op, r[rd] & ~r[rb] & _m);
      case 124: // nor
        _logical(op, ~(r[rd] | r[rb]) & _m);
      case 284: // eqv
        _logical(op, ~(r[rd] ^ r[rb]) & _m);
      case 316: // xor
        _logical(op, r[rd] ^ r[rb]);
      case 412: // orc
        _logical(op, (r[rd] | ~r[rb]) & _m);
      case 444: // or
        _logical(op, r[rd] | r[rb]);
      case 476: // nand
        _logical(op, ~(r[rd] & r[rb]) & _m);
      case 24: // slw
        final n = r[rb] & 63;
        _logical(op, n > 31 ? 0 : r[rd] << n & _m);
      case 536: // srw
        final n = r[rb] & 63;
        _logical(op, n > 31 ? 0 : r[rd] >> n);
      case 792: // sraw
        final s = _s32(r[rd]), n = r[rb] & 63;
        if (n > 31) {
          _carry(s < 0 ? 1 : 0);
          _logical(op, s < 0 ? _m : 0);
        } else {
          _carry(s < 0 && s & ((1 << n) - 1) != 0 ? 1 : 0);
          _logical(op, s >> n & _m);
        }
      case 824: // srawi
        final s = _s32(r[rd]);
        _carry(s < 0 && s & ((1 << rb) - 1) != 0 ? 1 : 0);
        _logical(op, s >> rb & _m);
      case 26: // cntlzw
        _logical(op, 32 - r[rd].bitLength);
      case 922: // extsh
        _logical(op, (r[rd] & 0xffff ^ 0x8000) - 0x8000 & _m);
      case 954: // extsb
        _logical(op, (r[rd] & 0xff ^ 0x80) - 0x80 & _m);

      // condition register
      case 19: // mfcr
        r[rd] = cr;
      case 144: // mtcrf
        final mask = _crMasks[op >> 12 & 0xff];
        cr = cr & ~mask | r[rd] & mask;
      case 512: // mcrxr
        final shift = 28 - (op >> 21 & 0x1c);
        cr = cr & ~(15 << shift) | (xer >> 28) << shift;
        xer &= 0x0fffffff;

      // indexed loads and stores
      case 23: // lwzx
        r[rd] = load32(_indexed(op));
      case 55: // lwzux
        final ea = r[ra] + r[rb] & _m;
        r[rd] = load32(ea);
        r[ra] = ea;
      case 87: // lbzx
        r[rd] = load8(_indexed(op));
      case 119: // lbzux
        final ea = r[ra] + r[rb] & _m;
        r[rd] = load8(ea);
        r[ra] = ea;
      case 279: // lhzx
        r[rd] = load16(_indexed(op));
      case 311: // lhzux
        final ea = r[ra] + r[rb] & _m;
        r[rd] = load16(ea);
        r[ra] = ea;
      case 343: // lhax
        r[rd] = (load16(_indexed(op)) ^ 0x8000) - 0x8000;
      case 375: // lhaux
        final ea = r[ra] + r[rb] & _m;
        r[rd] = (load16(ea) ^ 0x8000) - 0x8000;
        r[ra] = ea;
      case 151: // stwx
        store32(_indexed(op), r[rd]);
      case 183: // stwux
        final ea = r[ra] + r[rb] & _m;
        store32(ea, r[rd]);
        r[ra] = ea;
      case 215: // stbx
        store8(_indexed(op), r[rd] & 0xff);
      case 247: // stbux
        final ea = r[ra] + r[rb] & _m;
        store8(ea, r[rd] & 0xff);
        r[ra] = ea;
      case 407: // sthx
        store16(_indexed(op), r[rd] & 0xffff);
      case 439: // sthux
        final ea = r[ra] + r[rb] & _m;
        store16(ea, r[rd] & 0xffff);
        r[ra] = ea;
      case 534: // lwbrx
        r[rd] = _swap32(load32(_indexed(op)));
      case 790: // lhbrx
        final v = load16(_indexed(op));
        r[rd] = (v & 0xff) << 8 | v >> 8;
      case 662: // stwbrx
        store32(_indexed(op), _swap32(r[rd]));
      case 918: // sthbrx
        final v = r[rd];
        store16(_indexed(op), (v & 0xff) << 8 | v >> 8 & 0xff);
      case 597: // lswi
        _loadString(rd, ra == 0 ? 0 : r[ra], rb == 0 ? 32 : rb);
      case 533: // lswx
        _loadString(rd, _indexed(op), xer & 0x7f);
      case 725: // stswi
        _storeString(rd, ra == 0 ? 0 : r[ra], rb == 0 ? 32 : rb);
      case 661: // stswx
        _storeString(rd, _indexed(op), xer & 0x7f);
      case 20: // lwarx
        final ea = _indexed(op);
        r[rd] = load32(ea);
        reservation = ea;
      case 150: // stwcx.
        final ea = _indexed(op);
        // The reservation granule is a 32-byte cache block.
        final ok = reservation >= 0 && (reservation ^ ea) & ~31 == 0;
        if (ok) store32(ea, r[rd]);
        reservation = -1;
        cr = cr & 0x0fffffff | ((ok ? 2 : 0) | xer >> 31) << 28;

      // floating point loads and stores
      case 535: // lfsx
      case 567: // lfsux
      case 599: // lfdx
      case 631: // lfdux
      case 663: // stfsx
      case 695: // stfsux
      case 727: // stfdx
      case 759: // stfdux
      case 983: // stfiwx
        _float(op);
        return;

      // cache control and synchronization; there is no cache model
      case 54: // dcbst
      case 86: // dcbf
      case 246: // dcbtst
      case 278: // dcbt
      case 598: // sync
      case 854: // eieio
        break;
      case 470: // dcbi
      case 306: // tlbie
      case 566: // tlbsync
        if (_privileged()) return;
      case 982: // icbi
        onInstructionInvalidate?.call(_indexed(op) & 0xffffffe0);
      case 1014: // dcbz
        final ea = _indexed(op) & 0xffffffe0;
        for (var i = 0; i < 32; i += 4) {
          store32(ea + i, 0);
        }

      // system registers
      case 83: // mfmsr
        if (_privileged()) return;
        r[rd] = msr;
      case 146: // mtmsr
        if (_privileged()) return;
        setMsr(r[rd]);
      case 339: // mfspr
      case 371: // mftb
        final n = ra | rb << 5;
        if (n & 0x10 != 0 && n != 268 && n != 269 && _privileged()) return;
        r[rd] = _readSpr(n);
      case 467: // mtspr
        final n = ra | rb << 5;
        if (n & 0x10 != 0 && _privileged()) return;
        _writeSpr(n, r[rd]);
      case 595: // mfsr
        if (_privileged()) return;
        r[rd] = sr[ra & 15];
      case 659: // mfsrin
        if (_privileged()) return;
        r[rd] = sr[r[rb] >> 28];
      case 210: // mtsr
        if (_privileged()) return;
        sr[ra & 15] = r[rd];
      case 242: // mtsrin
        if (_privileged()) return;
        sr[r[rb] >> 28] = r[rd];

      // the 64-bit instructions
      case 9: // mulhdu
      case 21: // ldx
      case 27: // sld
      case 53: // ldux
      case 58: // cntlzd
      case 68: // td
      case 73: // mulhd
      case 84: // ldarx
      case 149: // stdx
      case 181: // stdux
      case 214: // stdcx.
      case 233: // mulld
      case 745:
      case 341: // lwax
      case 373: // lwaux
      case 457: // divdu
      case 969:
      case 489: // divd
      case 1001:
      case 539: // srd
      case 794: // srad
      case 826: // sradi
      case 827:
      case 986: // extsw
        _illegal();
        return;
      default:
        _unimplemented(op);
        return;
    }
    pc = pc + 4 & _m;
  }

  @pragma('vm:prefer-inline')
  static int _swap32(int v) =>
      (v & 0xff) << 24 | (v & 0xff00) << 8 | v >> 8 & 0xff00 | v >> 24 & 0xff;

  /// lswi and lswx: [n] bytes into the registers from [rd] up, wrapping
  /// from r31 to r0; the low bytes of the last register are cleared.
  void _loadString(int rd, int ea, int n) {
    var reg = rd - 1;
    for (var i = 0; i < n; i++) {
      final shift = 24 - (i & 3) * 8;
      if (shift == 24) {
        reg = reg + 1 & 31;
        r[reg] = 0;
      }
      r[reg] |= load8(ea + i) << shift;
    }
  }

  /// stswi and stswx: [n] bytes from the registers from [rs] up.
  void _storeString(int rs, int ea, int n) {
    var reg = rs - 1;
    for (var i = 0; i < n; i++) {
      final shift = 24 - (i & 3) * 8;
      if (shift == 24) reg = reg + 1 & 31;
      store8(ea + i, r[reg] >> shift & 0xff);
    }
  }

  int _readSpr(int n) {
    switch (n) {
      case xerSpr:
        return xer;
      case lrSpr:
        return lr;
      case ctrSpr:
        return ctr;
      case srr0Spr:
        return state[srr0Word];
      case srr1Spr:
        return state[srr1Word];
      case decSpr:
        return decrementer;
      case 268: // TBL of mftb
      case tblSpr:
        return timeBase & _m;
      case 269: // TBU of mftb
      case tbuSpr:
        return timeBase >> 32 & _m;
    }
    if (n >= ibat0uSpr && n <= dbat3lSpr) return mmu.bats[n - ibat0uSpr];
    if (n >= gqr0Spr && n < gqr0Spr + 8) return gqr[n - gqr0Spr];
    return spr[n];
  }

  void _writeSpr(int n, int v) {
    switch (n) {
      case xerSpr:
        xer = v & 0xe000007f;
        return;
      case lrSpr:
        lr = v;
        return;
      case ctrSpr:
        ctr = v;
        return;
      case srr0Spr:
        state[srr0Word] = v;
        return;
      case srr1Spr:
        state[srr1Word] = v;
        return;
      case decSpr:
        decrementer = v;
        return;
      case tblSpr:
        timeBase = timeBase >> 32 << 32 | v;
        return;
      case tbuSpr:
        timeBase = v << 32 | timeBase & _m;
        return;
      case dmalSpr:
        spr[dmalSpr] = v;
        _lockedCacheDma();
        return;
      case wparSpr:
        spr[wparSpr] = v;
        onWpar?.call();
        return;
    }
    if (n >= ibat0uSpr && n <= dbat3lSpr) {
      mmu.bats[n - ibat0uSpr] = v;
      mmu.update(msr);
      return;
    }
    if (n >= gqr0Spr && n < gqr0Spr + 8) {
      gqr[n - gqr0Spr] = v;
      return;
    }
    spr[n] = v;
  }

  /// The locked cache DMA of the 750CL, started by a write of DMAL with
  /// the trigger bit. DMAU holds the memory address and the high bits of
  /// the length, DMAL the locked cache address, the direction (load:
  /// memory to cache), the low bits of the length, the trigger and the
  /// flush bit. The length counts 32-byte lines, 0 meaning 128. The
  /// transfer completes at once, so the trigger bit reads back clear.
  ///
  /// The memory address is taken as physical, as the manual describes.
  /// The locked cache address is taken in the window at
  /// [GcBus.lockedCacheBase].
  void _lockedCacheDma() {
    final l = spr[dmalSpr];
    if (l & 1 != 0) {
      // flush: cancel the queued transfers
      spr[dmalSpr] = l & 0xfffffffc;
      return;
    }
    if (l & 2 == 0) return;
    final u = spr[dmauSpr];
    var lines = (u & 0x1f) << 2 | l >> 2 & 3;
    if (lines == 0) lines = 128;
    final memory = u & 0xffffffe0;
    final cache = (l & 0xffffffe0) - GcBus.lockedCacheBase;
    const mask = GcBus.lockedCacheSize - 1;
    final locked = bus.lockedCache;
    final bytes = lines * 32;
    if (l & 0x10 != 0) {
      for (var i = 0; i < bytes; i++) {
        locked[cache + i & mask] = bus.read8(memory + i);
      }
    } else {
      for (var i = 0; i < bytes; i++) {
        bus.write8(memory + i, locked[cache + i & mask]);
      }
    }
    spr[dmalSpr] = l & 0xfffffffd;
  }

  /// Executes instructions until [clocks] reaches [until] or execution
  /// stops.
  void run(int until) {
    while (clocks < until && stopReason == null) {
      step();
    }
  }

  /// Called with each exception taken, for the debugger.
  void Function(int vector, int returnAddress)? onException;

  /// Enters the exception handler at [vector], saving the state in SRR0
  /// and SRR1 as the programming environments manual describes.
  void exception(int vector, int returnAddress, {int srr1Bits = 0}) {
    onException?.call(vector, returnAddress);
    state[srr0Word] = returnAddress & 0xffffffff;
    state[srr1Word] = msr & 0x87c0ffff | srr1Bits;
    final ip = msr & 0x40 != 0; // vectors at 0xfff00000
    // ILE, IP and ME are kept; everything else of the low half clears.
    setMsr(msr & 0x11040);
    pc = (ip ? 0xfff00000 : 0) | vector;
    _redirected = true;
  }

  /// Executes the floating point and paired-single instructions
  /// (primary opcodes 4 and 48..63), see `gekko_float.dart`.
  void float(int op) => executeFloat(this, op);
}
