import 'dart:math' as math;
import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../state.dart';
import '../../util/bytedata.dart';
import '../../util/int.dart';
import '../../util/jit_adapter.dart';
import '../../util/uint8list.dart';
import 'bus.dart';
import 'cache.dart';
import 'fault.dart';
import 'float.dart';
import 'sh4_translator.dart';

part 'sh4_integer.dart';
part 'sh4_fpu.dart';
part 'sh4_jit.dart';

/// SH-4 bring-up interpreter.
/// One step executes an instruction, a separately stepped delay slot, or an interrupt entry.
/// Timing is not modeled; unsupported operations remain development stops rather than guest illegal instructions.
class Sh4 {
  /// With [jit], the general, floating-point and exception control registers
  /// live in its context.
  Sh4(this.bus, {this.jit})
      : r = jit?._view(Sh4Translator.regs) ?? Uint32List(16),
        fr = jit?._view(Sh4Translator.fr) ?? Uint32List(16),
        xf = jit?._view(Sh4Translator.xf) ?? Uint32List(16),
        bank = jit?._view(Sh4Translator.bank, 8) ?? Uint32List(8),
        _control = jit?._view(Sh4Translator.vbr, 5) ?? Uint32List(5) {
    jit?._attach(this);
    reset();
  }

  final DcBus bus;
  final Sh4Jit? jit;
  final Uint32List r;
  final Uint32List bank;

  /// VBR, SSR, SPC, SGR and DBR.
  final Uint32List _control;
  int get vbr => _control[0];
  set vbr(int value) => _control[0] = value;
  int get ssr => _control[1];
  set ssr(int value) => _control[1] = value;
  int get spc => _control[2];
  set spc(int value) => _control[2] = value;
  int get sgr => _control[3];
  set sgr(int value) => _control[3] = value;
  int get dbr => _control[4];
  set dbr(int value) => _control[4] = value;
  int pc = 0, pr = 0, gbr = 0;
  int mach = 0, macl = 0;
  final Uint32List fr, xf;
  int fpul = 0;
  int _fpscr = 0;
  int get fpscr => _fpscr;
  set fpscr(int value) {
    final swap = (_fpscr ^ value).bit21;
    _fpscr = value & 0x003fffff;
    if (swap) {
      for (var i = 0; i < 16; i++) {
        final saved = fr[i];
        fr[i] = xf[i];
        xf[i] = saved;
      }
    }
  }

  int _irlPins = 15;
  int get irlPins => _irlPins & bus.systemBus.irlPins;

  /// Encoded IRL3-IRL0 input (IRLM=0): 0 is priority 15, 15 is inactive.
  /// The device driving these pins must deassert them after acknowledgment.
  set irlPins(int value) {
    if (value < 0 || value > 15) throw RangeError.range(value, 0, 15);
    _irlPins = value;
    bus.deviceEpoch++;
  }

  /// Reuse the interrupt scan while [DcBus.deviceEpoch] is unchanged. Only
  /// the frame loop enables this; direct callers may change devices freely.
  bool cacheInterrupts = false;
  int _interruptEpoch = -1, _pendingPriority = 0, _pendingEvent = 0;

  bool sleeping = false;
  bool _instructionExecuted = false;
  bool get instructionExecuted => _instructionExecuted;
  int _sr = 0;
  int get sr => _sr;
  bool get privileged => _sr.bit30;
  bool get _bank1 => privileged && _sr.bit29;
  set sr(int value) {
    final oldBank = _bank1;
    _sr = value & 0x700083f3;
    if (_bank1 != oldBank) {
      for (var i = 0; i < 8; i++) {
        final saved = r[i];
        r[i] = bank[i];
        bank[i] = saved;
      }
    }
  }

  int? _delayedTarget;
  int? _delayedPr;
  bool? _slotFetchPrivileged;
  bool get inDelaySlot => _delayedTarget != null;
  bool get t => sr.bit0;
  // Updating T cannot select a different register bank.
  set t(bool value) => _sr = _sr.setBit(0, value);

  void reset({bool manual = false, bool preserveClockControl = false}) {
    sleeping = false;
    r.fillRange(0, r.length, 0);
    bank.fillRange(0, bank.length, 0);
    _sr = 0;
    pc = 0xa0000000;
    // Defined reset bits; undefined register values use deterministic zero.
    sr = 0x700000f0;
    pr = vbr = gbr = ssr = spc = sgr = dbr = 0;
    mach = macl = 0;
    fr.fillRange(0, 16, 0);
    xf.fillRange(0, 16, 0);
    _fpscr = 0x00040001;
    fpul = 0;
    _instructionExecuted = false;
    _delayedTarget = null;
    _delayedPr = null;
    _slotFetchPrivileged = null;
    bus.resetCpuRegisters(
        manual: manual, preserveClockControl: preserveClockControl);
  }

  /// CPU-only snapshot; memory and on-chip devices belong to the bus owner.
  void saveState(StateWriter writer) {
    writer.section('dc.sh4');
    for (final buffer in [r, bank, fr, xf]) {
      writer.ints(buffer);
    }
    writer.ints([
      pc,
      pr,
      vbr,
      gbr,
      ssr,
      spc,
      sgr,
      dbr,
      mach,
      macl,
      fpul,
      _sr,
      _fpscr,
      _irlPins
    ]);
    writer.boolean(sleeping);
    writer.boolean(_instructionExecuted);
    writer.ints([
      _delayedTarget ?? -1,
      _delayedPr ?? -1,
      _slotFetchPrivileged == null
          ? -1
          : _slotFetchPrivileged!
              ? 1
              : 0
    ]);
  }

  void loadState(StateReader reader) {
    reader.section('dc.sh4');
    final buffers = [r, bank, fr, xf];
    final saved = [for (final _ in buffers) reader.ints()];
    final values = reader.ints();
    final sleep = reader.boolean(), executed = reader.boolean();
    final delay = reader.ints();
    for (var i = 0; i < buffers.length; i++) {
      if (saved[i].length != buffers[i].length ||
          saved[i].any((value) => value < 0 || value > 0xffffffff)) {
        throw const StateMismatch('SH4 register bank');
      }
    }
    if (values.length != 14 ||
        values.any((value) => value < 0 || value > 0xffffffff) ||
        values[11] & ~0x700083f3 != 0 ||
        values[12] & ~0x003fffff != 0 ||
        values[13] > 15 ||
        delay.length != 3 ||
        delay[0] < -1 ||
        delay[0] > 0xffffffff ||
        delay[1] < -1 ||
        delay[1] > 0xffffffff ||
        delay[2] < -1 ||
        delay[2] > 1 ||
        (delay[0] == -1 && (delay[1] != -1 || delay[2] != -1))) {
      throw const StateMismatch('SH4 control or delay state');
    }
    for (var i = 0; i < buffers.length; i++) {
      buffers[i].setAll(0, saved[i]);
    }
    var i = 0;
    pc = values[i++];
    pr = values[i++];
    vbr = values[i++];
    gbr = values[i++];
    ssr = values[i++];
    spc = values[i++];
    sgr = values[i++];
    dbr = values[i++];
    mach = values[i++];
    macl = values[i++];
    fpul = values[i++];
    // The setters swap register banks; restored buffers already have their saved layout.
    _sr = values[i++];
    _fpscr = values[i++];
    _irlPins = values[i++];
    sleeping = sleep;
    _instructionExecuted = executed;
    _delayedTarget = delay[0] == -1 ? null : delay[0];
    _delayedPr = delay[1] == -1 ? null : delay[1];
    _slotFetchPrivileged = delay[2] == -1 ? null : delay[2] == 1;
  }

  void step() {
    _instructionExecuted = false;
    final watchdogReset = bus.cpg.takeReset();
    if (watchdogReset != null) {
      reset(manual: watchdogReset, preserveClockControl: true);
      bus.expevt = watchdogReset ? 0x20 : 0;
      return;
    }
    if (bus.cpg.stabilizing) return;
    if (_acceptInterrupt()) return;
    if (sleeping) return;
    if (!inDelaySlot &&
        !pc.bit0 &&
        (privileged || pc.mask32 < 0x80000000) &&
        bus.mmu.instructionMiss(pc, privileged: privileged)) {
      // An ITLB miss enters its handler without a costly Dart exception.
      _raise(DcCpuException(0x40, address: pc.mask32, vector: 0x400));
      return;
    }
    if (_fetchViolation(pc, _slotFetchPrivileged)) {
      // The address error of the fetch needs no Dart exception.
      _raise(DcCpuException(0x0e0, address: pc.mask32));
      return;
    }
    try {
      _step();
      _instructionExecuted = true;
    } on DcCpuException catch (error) {
      _raise(error);
    }
  }

  /// Raises the UTLB miss of a data access at which compiled code left, as
  /// interpreting the instruction would, unless something else comes first.
  /// Returns whether it raised the miss.
  /// LDTLB. A TLB miss handler loads the entry for TEA and returns to the
  /// access, so the translation is reported at once and compiled code
  /// resumes at the access without leaving again.
  void _loadTlb() {
    bus.mmu
      ..load()
      ..prime(bus.tea, privileged: ssr.bit30);
  }

  bool _raiseDataMiss(int address, {required bool write}) {
    if (sr.bit28 ||
        inDelaySlot ||
        bus.cpg.stabilizing ||
        bus.cpg.resetPending ||
        _interruptDue() ||
        !bus.mmu.dataMiss(address, privileged: privileged)) {
      return false;
    }
    _raise(
        DcCpuException(write ? 0x60 : 0x40, address: address, vector: 0x400));
    return true;
  }

  void _raise(DcCpuException error) {
    if (sr.bit28 || error.reset) {
      // A general exception with BL set causes a CPU/on-chip manual reset.
      // External RAM and ROM remain connected and retain their contents.
      reset(manual: true);
      bus.expevt = error.reset ? error.event : 0x20;
      if (error.reset && error.address != null) bus.tea = error.address!;
      return;
    }
    final inSlot = inDelaySlot;
    if (inSlot && _delayedPr != null) pr = _delayedPr!;
    ssr = sr;
    spc = (error.completed ? pc + 2 : (inSlot ? pc - 2 : pc)).mask32;
    sgr = r[15];
    if (error.address != null) {
      bus.tea = error.address!;
      bus.pteh = (bus.pteh.mask8) | (error.address! & 0xfffffc00);
    }
    if (error.trap != null) bus.tra = error.trap! * 4;
    bus.expevt = error.event;
    sr |= 0x70000000;
    pc = (vbr + error.vector).mask32;
    _delayedTarget = null;
    _delayedPr = null;
    _slotFetchPrivileged = null;
    _instructionExecuted = error.completed;
  }

  /// Whether an interrupt is accepted before the next instruction.
  bool _interruptDue() {
    if (!cacheInterrupts || _interruptEpoch != bus.deviceEpoch) {
      final (priority, event) = bus.intc.pending(irlPins, bus.tmu,
          dma: bus.dma,
          scif: bus.scif,
          cpg: bus.cpg,
          sci: bus.sci,
          bsc: bus.bsc,
          gpio: bus.gpio);
      _pendingPriority = priority;
      _pendingEvent = event;
      _interruptEpoch = bus.deviceEpoch;
    }
    final priority = _pendingPriority;
    return !(inDelaySlot ||
        (sr.bit28 &&
            !sleeping &&
            !(priority == 16 && bus.intc.nmiIgnoresBlock)) ||
        priority <= ((sr >> 4).mask4));
  }

  bool _acceptInterrupt() {
    if (!_interruptDue()) return false;
    final priority = _pendingPriority, event = _pendingEvent;
    sleeping = false;
    bus.cpg.deepSleeping = false;
    ssr = sr;
    spc = pc;
    sgr = r[15];
    bus.intevt = event;
    if (priority == 16) bus.intc.acknowledgeNmi();
    _interruptEpoch = -1;
    sr |= 0x70000000;
    pc = (vbr + 0x600).mask32;
    return true;
  }

  /// Runs compiled code for up to [budget] instructions when the next step
  /// is an ordinary instruction: privileged with the MMU off, or with the MMU
  /// on, in P0 or in privileged P1 and P2. Returns the executed instruction
  /// count; 0 leaves the next step to [step].
  int runCompiled(int budget) {
    final compiled = jit;
    if (compiled == null ||
        compiled.suspended ||
        inDelaySlot ||
        sleeping ||
        !(bus.mmu.enabled
            ? pc.mask32 < 0x80000000 ||
                privileged && Sh4Translator.untranslated(pc)
            : privileged) ||
        bus.cpg.stabilizing ||
        bus.cpg.resetPending ||
        _interruptDue()) {
      return 0;
    }
    final steps = compiled._run(budget);
    _instructionExecuted = steps != 0;
    return steps;
  }

  /// Whether fetching an instruction at [address] is an access violation,
  /// as [_checkAccess] would throw it.
  bool _fetchViolation(int address, bool? privileged) {
    address = address.mask32;
    return address.bit0 ||
        (!(privileged ?? this.privileged) &&
            (address >= 0x80000000 ||
                (!bus.mmu.enabled && address & 0x1c000000 == 0x1c000000)));
  }

  void _checkAccess(int address, int size, bool write,
      {bool? privileged, bool instruction = false}) {
    address = address.mask32;
    final userStoreQueue =
        !instruction && DcBus.isStoreQueue(address) && !bus.mmucr.bit9;
    final userCacheRam = !instruction &&
        DcCache.isRamArea(address) &&
        bus.cache.ccr & 0x21 == 0x21;
    if (address & (size - 1) != 0 ||
        (!(privileged ?? this.privileged) &&
            !userStoreQueue &&
            !userCacheRam &&
            (address >= 0x80000000 ||
                (!bus.mmu.enabled && address & 0x1c000000 == 0x1c000000)))) {
      throw DcCpuException(write ? 0x100 : 0x0e0, address: address);
    }
  }

  int _read(int address, int size) {
    _checkAccess(address, size, false);
    return bus.cpuRead(address, size, privileged: privileged);
  }

  void _write(int address, int size, int value) {
    _checkAccess(address, size, true);
    bus.cpuWrite(address, size, value, privileged: privileged);
  }

  Never _illegal() => throw DcCpuException(inDelaySlot ? 0x1a0 : 0x180);

  void _step() {
    final op = bus.fetchInstruction(pc,
        privileged: _slotFetchPrivileged ?? privileged);
    final n = (op >> 8).mask4, m = (op >> 4).mask4;
    final imm = op.mask8;
    final target = _delayedTarget;
    if (target != null) {
      final branch = op >> 12 == 0xa ||
          op >> 12 == 0xb ||
          op & 0xf900 == 0x8900 ||
          switch (op & 0xf0ff) {
            0x0003 || 0x0023 || 0x400b || 0x402b => true,
            _ => false,
          } ||
          op == 0x000b ||
          op == 0x002b ||
          op & 0xff00 == 0xc300 ||
          op & 0xf0ff == 0x400e ||
          op & 0xf0ff == 0x4007;
      final pcRelative =
          op >> 12 == 9 || op >> 12 == 0xd || op & 0xff00 == 0xc700;
      if (branch || pcRelative) _illegal();
    }
    var next = (pc + 2).mask32;
    int? delayed;
    int? previousPr;
    bool? slotFetchPrivileged;
    if (!privileged && (op == 0x0038 || op == 0x001b)) _illegal();
    if (op == 0xfffd) {
      _illegal();
    } else if (op & 0xff00 == 0xc300) {
      throw DcCpuException(0x160, completed: true, trap: imm);
    } else if (op == 0x002b) {
      if (!privileged) _illegal();
      delayed = spc;
      slotFetchPrivileged = privileged;
      sr = ssr;
    } else if (op == 0x0038) {
      _loadTlb();
    } else if (_controlCandidate(op) && _controlOp(op, n)) {
      // The control transfer has already completed.
    } else if (_fpuCandidate(op) && _fpuOp(op, n, m)) {
      // Floating-point instructions share the ordinary delay-slot exit path.
    } else if (op & 0xf0ff == 0x0083) {
      if (DcBus.isStoreQueue(r[n])) {
        // SQ PREF has read-type exception checks, unlike SQ stores.
        _checkAccess(r[n], 1, false);
        bus.transferStoreQueue(r[n], privileged: privileged);
      } else if (privileged || r[n] < 0x80000000) {
        bus.cpuPrefetch(r[n], privileged: privileged);
      }
    } else if ((op & 0xf0ff == 0x0093 ||
        op & 0xf0ff == 0x00a3 ||
        op & 0xf0ff == 0x00b3)) {
      final operation = ((op >> 4).mask4) - 9;
      _checkAccess(r[n], 1, operation == 0);
      bus.cpuCacheOperation(r[n], operation, privileged: privileged);
    } else if (op & 0xf0ff == 0x00c3) {
      _checkAccess(r[n], 4, true);
      bus.cpuWrite(r[n], 4, r[0], allocate: true, privileged: privileged);
    } else if (op == 0x001b) {
      bus.syncDevices();
      if (bus.cpg.standby.bit7) {
        throw DcUnsupported('SH7750 standby entry is unimplemented');
      }
      if (bus.cpg.standby2.bit7) {
        if (bus.dma.hasEnabledTransfers) {
          throw const DcUnsupported(
              'SH7750 deep sleep requires terminated DMA');
        }
        if (bus.bsc.read(20, 4) & 6 != 6) {
          throw const DcUnsupported(
              'SH7750 deep sleep requires SDRAM self-refresh');
        }
        bus.cpg.deepSleeping = true;
      }
      sleeping = true;
    } else if (op == 0x0009) {
      // NOP.
    } else if (op == 0x0008) {
      t = false;
    } else if (op == 0x0018) {
      t = true;
    } else if (op == 0x000b) {
      delayed = pr;
    } else if (op & 0xf0ff == 0x0029) {
      r[n] = t ? 1 : 0;
    } else if (op & 0xf0ff == 0x400b || op & 0xf0ff == 0x402b) {
      delayed = r[n];
      if (op & 0xf0ff == 0x400b) {
        previousPr = pr;
        pr = (pc + 4).mask32;
      }
    } else if (op & 0xf0ff == 0x0003 || op & 0xf0ff == 0x0023) {
      delayed = (pc + 4 + r[n]).mask32;
      if (op & 0xf0ff == 0x0003) {
        previousPr = pr;
        pr = (pc + 4).mask32;
      }
    } else if (op >> 12 == 0xe) {
      r[n] = imm.rel8;
    } else if (op >> 12 == 7) {
      r[n] = (r[n] + imm.rel8).mask32;
    } else if (op >> 12 == 9) {
      r[n] = _read((pc + 4 + imm * 2).mask32, 2).rel16;
    } else if (op >> 12 == 0xd) {
      r[n] = _read(((pc & ~3) + 4 + imm * 4).mask32, 4);
    } else if (op >> 12 == 0xa || op >> 12 == 0xb) {
      final disp = ((op.mask12) ^ 0x800) - 0x800;
      delayed = (pc + 4 + disp * 2).mask32;
      if (op >> 12 == 0xb) {
        previousPr = pr;
        pr = (pc + 4).mask32;
      }
    } else if (op & 0xf900 == 0x8900) {
      final taken = t == (!op.bit9);
      final destination = (pc + 4 + imm.rel8 * 2).mask32;
      if (op.bit10) {
        delayed = taken ? destination : (pc + 4).mask32;
      } else if (taken) {
        next = destination;
      }
    } else if (op & 0xff00 == 0x8800) {
      t = r[0] == imm.rel8.mask32;
    } else if (op & 0xff00 == 0xc700) {
      r[0] = ((pc & ~3) + 4 + imm * 4).mask32;
    } else if (op & 0xff00 == 0xc800) {
      t = r[0] & imm == 0;
    } else if (op & 0xff00 == 0xc900) {
      r[0] &= imm;
    } else if (op & 0xff00 == 0xca00) {
      r[0] ^= imm;
    } else if (op & 0xff00 == 0xcb00) {
      r[0] |= imm;
    } else if (op >> 12 == 1) {
      _write((r[n] + (op.mask4) * 4).mask32, 4, r[m]);
    } else if (op >> 12 == 5) {
      r[n] = _read((r[m] + (op.mask4) * 4).mask32, 4);
    } else {
      _registerOp(op, n, m);
    }
    pc = target ?? next;
    _delayedTarget = delayed;
    _delayedPr = previousPr;
    _slotFetchPrivileged = slotFetchPrivileged;
  }

  int _controlRead(int index) => switch (index) {
        0 => sr,
        1 => gbr,
        2 => vbr,
        3 => ssr,
        4 => spc,
        16 => sgr,
        17 => dbr,
        _ => bank[index - 8],
      };

  void _controlWrite(int index, int value) {
    value = value.mask32;
    switch (index) {
      case 0:
        sr = value;
      case 1:
        gbr = value;
      case 2:
        vbr = value;
      case 3:
        ssr = value;
      case 4:
        spc = value;
      case 17:
        dbr = value;
      default:
        bank[index - 8] = value;
    }
  }

  /// Whether [op] can be a control register load or store, so that the
  /// step dispatch can skip the classification in [_controlOp] for the
  /// rest: every encoding it accepts has top nibble 0 or 4 and bit 1 set.
  /// [_controlOp] matches the exact encodings itself, so this test only
  /// has to cover them.
  bool _controlCandidate(int op) {
    final top = op >> 12;
    return (top == 0 || top == 4) && op.bit1;
  }

  bool _controlOp(int op, int n) {
    final code = op & 0xf0ff;
    final low = op.mask4;
    var index = (op >> 4).mask4;
    final directStore = op & 0xf00f == 0x0002;
    final memoryStore = op & 0xf00f == 0x4003;
    final directLoad = op & 0xf00f == 0x400e;
    final memoryLoad = op & 0xf00f == 0x4007;
    final specialStore =
        code == 0x003a || code == 0x00fa || code == 0x4032 || code == 0x40f2;
    final specialLoad = code == 0x40fa || code == 0x40f6;
    if (specialStore || specialLoad) {
      index = (op & 0x00f0) == 0x0030 ? 16 : 17;
    } else if (!(directStore || memoryStore || directLoad || memoryLoad) ||
        (index > 4 && index < 8)) {
      return false;
    }
    if (index != 1 && !privileged) _illegal();
    final load = directLoad || memoryLoad || specialLoad;
    final memory = memoryStore ||
        memoryLoad ||
        (specialStore && low == 2) ||
        (specialLoad && low == 6);
    if (load) {
      var value = r[n];
      if (memory) {
        value = _read(r[n], 4);
        // Complete the source-bank postincrement before changing SR and banks.
        r[n] = (r[n] + 4).mask32;
      }
      _controlWrite(index, value);
    } else {
      final value = _controlRead(index);
      if (memory) {
        final address = (r[n] - 4).mask32;
        _write(address, 4, value);
        r[n] = address;
      } else {
        r[n] = value;
      }
    }
    return true;
  }

  void _registerOp(int op, int n, int m) {
    switch (op & 0xf00f) {
      case 0x6003:
        r[n] = r[m];
      case 0x300c:
        r[n] = (r[n] + r[m]).mask32;
      case 0x3008:
        r[n] = (r[n] - r[m]).mask32;
      case 0x3000:
        t = r[n] == r[m];
      case 0x3002:
        t = r[n] >= r[m];
      case 0x3003:
        t = r[n].rel32 >= r[m].rel32;
      case 0x3006:
        t = r[n] > r[m];
      case 0x3007:
        t = r[n].rel32 > r[m].rel32;
      case 0x2008:
        t = r[n] & r[m] == 0;
      case 0x2009:
        r[n] &= r[m];
      case 0x200a:
        r[n] ^= r[m];
      case 0x200b:
        r[n] |= r[m];
      case 0x6007:
        r[n] = (~r[m]).mask32;
      case 0x600b:
        r[n] = (-r[m]).mask32;
      case 0x600c:
        r[n] = r[m].mask8;
      case 0x600d:
        r[n] = r[m].mask16;
      case 0x600e:
        r[n] = r[m].rel8;
      case 0x600f:
        r[n] = r[m].rel16;
      case 0x2000:
      case 0x2001:
      case 0x2002:
      case 0x2004:
      case 0x2005:
      case 0x2006:
        final size = 1 << (op.mask2);
        final address = (r[n] - (op.bit2 ? size : 0)).mask32;
        // Read the source before predecrement, including when m == n.
        final value = r[m];
        _write(address, size, value);
        if (op.bit2) r[n] = address;
      case 0x6000:
      case 0x6001:
      case 0x6002:
      case 0x6004:
      case 0x6005:
      case 0x6006:
        final size = 1 << (op.mask2);
        final address = r[m];
        r[n] = switch (size) {
          1 => _read(address, 1).rel8,
          2 => _read(address, 2).rel16,
          _ => _read(address, 4),
        };
        if (op.bit2 && n != m) r[m] = (address + size).mask32;
      default:
        if (op & 0xf0ff == 0x4010) {
          r[n] = (r[n] - 1).mask32;
          t = r[n] == 0;
        } else if (!_integerOp(op, n, m)) {
          throw DcUnsupported('instruction ${op.x4} at ${pc.x8}');
        }
    }
  }
}
