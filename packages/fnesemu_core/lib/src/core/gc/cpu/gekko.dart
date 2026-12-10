import 'dart:typed_data';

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

  final GcBus bus;
  final GekkoMmu mmu;

  /// General purpose registers.
  final r = Uint32List(32);

  /// The two halves of each floating point register. ps0 is the scalar
  /// value of the classic FPU instructions.
  final ps0 = Float64List(32), ps1 = Float64List(32);

  /// The special purpose registers that have no field of their own,
  /// indexed by SPR number.
  final spr = Uint32List(1024);

  /// Segment registers; kept for mfsr/mtsr only.
  final sr = Uint32List(16);

  int pc = 0, msr = 0, cr = 0, xer = 0, lr = 0, ctr = 0, fpscr = 0;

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

  Gekko(this.bus, this.mmu);

  void reset(int entry) {
    r.fillRange(0, 32, 0);
    ps0.fillRange(0, 32, 0);
    ps1.fillRange(0, 32, 0);
    spr.fillRange(0, spr.length, 0);
    sr.fillRange(0, 16, 0);
    pc = entry;
    cr = xer = lr = ctr = fpscr = 0;
    reservation = -1;
    clocks = 0;
    _timeBaseOffset = 0;
    _decrementerEnd = 0x7fffffff * timeBaseDivider;
    externalInterrupt = false;
    stopReason = null;
    spr[pvrSpr] = 0x00083214; // Gekko
    setMsr(0);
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
  void step() {
    throw UnimplementedError('Gekko.step');
  }

  /// Executes instructions until [clocks] reaches [until] or execution
  /// stops.
  void run(int until) {
    while (clocks < until && stopReason == null) {
      step();
    }
  }

  /// Enters the exception handler at [vector], saving the state in SRR0
  /// and SRR1 as the programming environments manual describes.
  void exception(int vector, int returnAddress, {int srr1Bits = 0}) {
    spr[srr0Spr] = returnAddress & 0xffffffff;
    spr[srr1Spr] = msr & 0x87c0ffff | srr1Bits;
    final ip = msr & 0x40 != 0; // vectors at 0xfff00000
    // ILE, IP and ME are kept; everything else of the low half clears.
    setMsr(msr & 0x11040);
    pc = (ip ? 0xfff00000 : 0) | vector;
  }

  /// Executes the floating point and paired-single instructions
  /// (primary opcodes 4 and 48..63), see `gekko_float.dart`.
  void float(int op) => executeFloat(this, op);
}
