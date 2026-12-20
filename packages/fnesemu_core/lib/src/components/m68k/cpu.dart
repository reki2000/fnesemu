import 'dart:typed_data';

import '../../util/int.dart';
import '../../util/state.dart';

import 'bus.dart';

part 'op.dart';
part 'alu.dart';
part 'op_0.dart';
part 'op_4.dart';
part 'op_8.dart';
part 'op_c.dart';
part 'op_e.dart';

// Encoded instruction size to byte count; 0 denotes an unused encoding.
// Two-bit size field: byte, word, long, unused.
const _bytesBySizeField = [1, 2, 4, 0];
// Single word/long bit: word, long.
const _bytesByWordLongBit = [2, 4];
// MOVE opcode nibble: unused, byte, long, word.
const _bytesByMoveOpcode = [0, 1, 4, 2];

class BusError implements Exception {
  final bool read;
  final bool inst;
  final int addr;
  final int pc;
  const BusError(this.addr, this.pc, this.read, this.inst);
}

class _AddressReg {
  final a = Int64List(7); // a0 - a6
  int ssp = 0;
  int usp = 0;
  bool sf = false;

  int operator [](int index) => index != 7 ? a[index] : (sf ? ssp : usp);

  void operator []=(int index, int value) =>
      (index != 7) ? a[index] = value : (sf ? ssp = value : usp = value);

  map(Function(int) func) => List.generate(8, (i) => func(this[i]));
}

class M68 {
  M68Bus bus;

  M68(this.bus);

  int clocks = 0;
  // int cycles = 0;

  // registers
  final a = _AddressReg();
  final d = Int64List(8);
  int _pc = 0;

  int pc0 = 0; // pc at every instruction
  int op0 = 0;

  int _sr = 0;

  int get pc => _pc;
  set pc(int v) {
    if (v.bit0) {
      throw BusError(v, v.dec4.mask32, true, true);
    } else {
      _pc = v.mask32;
    }
  }

  int get usp => a.usp;
  int get ssp => a.ssp;
  set usp(int v) => a.usp = v;
  set ssp(int v) => a.ssp = v;

  int get ccr => _sr.mask8;

  int get sr => _sr;
  set sr(int val) {
    sf = (val & bitS) != 0;
    _sr = val & 0xa71f;
  }

  // flags
  static const int bitC = 0x01;
  static const int bitV = 0x02;
  static const int bitZ = 0x04;
  static const int bitN = 0x08;
  static const int bitX = 0x10;

  static const int bitI0 = 0x100;
  static const int bitI1 = 0x200;
  static const int bitI2 = 0x400;
  static const int bitS = 0x2000;
  static const int bitT = 0x8000;

  bool get cf => _sr & bitC != 0;
  bool get vf => _sr & bitV != 0;
  bool get zf => _sr & bitZ != 0;
  bool get nf => _sr & bitN != 0;
  bool get xf => _sr & bitX != 0;

  set cf(bool on) => on ? _sr |= bitC : _sr &= ~bitC;
  set vf(bool on) => on ? _sr |= bitV : _sr &= ~bitV;
  set zf(bool on) => on ? _sr |= bitZ : _sr &= ~bitZ;
  set nf(bool on) => on ? _sr |= bitN : _sr &= ~bitN;
  set xf(bool on) => on ? _sr |= bitX : _sr &= ~bitX;

  int get maskedIntLevel => _sr.shr8.mask3;

  bool get sf => _sr & bitS != 0;
  bool get tf => _sr & bitT != 0;

  set sf(bool on) {
    a.sf = on;
    on ? _sr |= bitS : _sr &= ~bitS;
  }

  set tf(bool on) => on ? sr |= bitT : sr &= ~bitT;

  // interrupt
  int _assertedIntLevel = 0; // the highest pending level
  int _pendingIntLevels = 0; // bit n: level n is pending until it is taken
  bool _halt = false;

  // memory access
  int read8(int addr) {
    clocks += 4;
    return bus.read8(addr.mask24);
  }

  void write8(int addr, int data) {
    clocks += 4;
    bus.write8(addr.mask24, data.mask8);
  }

  int read16(int addr) {
    clocks += 4;

    if (addr.bit0) {
      throw BusError(addr, _pc.dec2.mask32, true, false);
    }

    return bus.read16(addr.mask24);
  }

  void write16(int addr, int data) {
    clocks += 4;

    if (addr.bit0) {
      throw BusError(addr, _pc, false, false);
    }

    bus.write16(addr.mask24, data);
  }

  int read32(int addr) {
    final d32 = read16(addr);
    final d10 = read16(addr + 2);
    return d32.shl16 | d10;
  }

  void write32(int addr, int data) {
    write16(addr, data.shr16);
    write16(addr.inc2, data);
  }

  int read(int addr, int size) {
    return switch (size) {
      1 => read8(addr),
      2 => read16(addr),
      4 => read32(addr),
      _ => throw const IllegalInstruction(),
    };
  }

  void write(int addr, int size, int data) {
    switch (size) {
      case 1:
        write8(addr, data);
        return;
      case 2:
        write16(addr, data);
        return;
      case 4:
        write32(addr, data);
        return;
      default:
        throw const IllegalInstruction();
    }
  }

  int pc16() {
    clocks += 4;

    final d0 = bus.read16(_pc.mask24);
    _pc = _pc.inc2;
    return d0;
  }

  int pc32() {
    final d01 = pc16();
    final d23 = pc16();
    return d01.shl16 | d23;
  }

  int immed(int size) => switch (size) {
        1 => pc16().mask8,
        2 => pc16(),
        4 => pc32(),
        _ => throw const IllegalInstruction(),
      };

  // addressing modes
  int addressing(int size, int mode, int reg) {
    return switch (mode) {
      2 => a[reg],
      3 => a[reg],
      4 => preDec(reg, size),
      5 => a[reg] + pc16().rel16,
      6 => a[reg] + addressingEx(mode),
      7 => switch (reg) {
          0 => pc16().rel16,
          1 => pc32(),
          2 => pc + pc16().rel16,
          3 => pc + addressingEx(mode),
          _ => throw const IllegalInstruction()
        },
      _ => throw const IllegalInstruction(),
    };
  }

  int preDec(int reg, int size) => switch (size) {
        4 => a[reg] = a[reg].dec4.mask32,
        2 => a[reg] = a[reg].dec2.mask32,
        1 when reg == 7 => a[reg] = a[reg].dec2.mask32,
        1 => a[reg] = a[reg].dec.mask32,
        _ => throw ("invalid size:$size"),
      };

  int postInc(int reg, int size) {
    final r = a[reg];

    final _ = switch (size) {
      4 => a[reg] = a[reg].inc4.mask32,
      2 => a[reg] = a[reg].inc2.mask32,
      1 when reg == 7 => a[reg] = a[reg].inc2.mask32,
      1 => a[reg] = a[reg].inc.mask32,
      _ => throw ("invalid size:$size"),
    };

    return r;
  }

  int addressingEx(int mod) {
    clocks += 2;
    final ex = pc16();
    final modeAn = ex.bit15;
    final xn = ex.shr12.mask3;
    final size = _bytesByWordLongBit[ex.shr11.mask1];
    final x = modeAn ? a[xn] : d[xn];
    final disp = ex.rel8;
    // debug(
    //     "Ex:${ex.x4}, ${modeAn ? "A$xn" : "X$xn"}, $size, ${x.x8}, ${ex.mask8.x2}");
    return disp + ((size == 2) ? x.rel16 : x);
  }

  // preserved the address calulated by readAddr, used by writeAddr
  int addr0 = 0;

  int readAddr(int size, int mod, int reg) {
    switch (mod) {
      case 0:
        return d[reg].mask(size);
      case 1:
        return a[reg].mask(size);
      case 7:
        if (reg == 4) {
          return immed(size);
        }
    }

    addr0 = addressing(size, mod, reg);

    if (mod == 3) postInc(reg, size);

    final val = read(addr0, size);
    if (mod == 4) {
      clocks += 2;
    }

    return val;
  }

  void writeAddr(int size, int mod, int reg, int data) {
    switch (mod) {
      case 0:
        d[reg] = d[reg].setL(data, size);
        return;
      case 1:
        a[reg] = a[reg].setL(data, size);
        return;
    }

    write(addr0, size, data);
  }

  void push16(int data) {
    a[7] = a[7].dec2.mask32;
    write16(a[7], data);
  }

  void push32(int data) {
    push16(data);
    push16(data.shr16);
  }

  int pop16() {
    final val = read16(a[7]);
    a[7] = a[7].inc2.mask32;
    return val;
  }

  int pop32() {
    final d01 = pop16();
    final d23 = pop16();
    return d01.shl16 | d23;
  }

  bool cond(int cond) => switch (cond) {
        0x00 => true,
        0x01 => false,
        0x02 => !cf && !zf, // hi
        0x03 => cf || zf, // low or same
        0x04 => !cf, // cc
        0x05 => cf, // cs
        0x06 => !zf, // ne
        0x07 => zf, // eq
        0x08 => !vf, // vc
        0x09 => vf, // vs
        0x0a => !nf, // pl
        0x0b => nf, // mi
        0x0c => (nf && vf) || (!nf && !vf), // ge
        0x0d => (nf && !vf) || (!nf && vf), // lt
        0x0e => !zf && ((nf && vf) || (!nf && !vf)), // gt
        0x0f => zf || (nf && !vf) || (!nf && vf), // le
        _ => throw "invalid cond: $cond",
      };

  void busError(int addr, int pc, int op, bool read, bool inst) {
    // debug(
    //     "bus error: clock:$clocks addr:${addr.x6} pc:${pc.x6} op:${op.x4} read:$read inst:$inst a7:${a[7].x6} ssp:${_ssp.x6} usp:${_usp.x6}"); // +44 clocks
    final fc = (sf ? 0x4 : 0) | (inst ? 0x2 : 0x1);
    sf = true;
    push32(pc); // +8
    push16(sr.mask16); // +4 : +12
    push16(op); // +4 : +16
    push32(addr); // +8 : +24

    push16(
        (read ? 0x10 : 0) | (inst ? 0x08 : 0) | fc | op & 0xffe0); // +4 : +28
    _pc = read32(0x0c); // +8 : 36

    clocks += 8; // 2 prefetch : 44
  }

  /// the illegal instruction exception: line A and line F opcodes have their
  /// own vectors. The pushed PC is the address of the instruction.
  void illegalInstruction() {
    final vector = switch (op0.shr12) { 0xa => 0x28, 0xf => 0x2c, _ => 0x10 };
    _pc = pc0;
    trap(vector, sr);
    clocks += 26;
  }

  void trap(int vector, int newSr) {
    // debug(
    //     "trap vector:${vector.x8} pc:${pc.x8} sr:${sr.x4} a7:${a[7].x8} ssp:${_ssp.x8} usp:${_usp.x8}");
    final oldSr = sr.mask16;
    sr = newSr;
    sf = true;
    push32(pc); // +8
    push16(oldSr); // +4 : +12
    _pc = read32(vector); // +8 : 32
    clocks += 8; // 2 prefetch : 40
  }

  /// asserts interrupt [level]. each level stays pending until it is taken,
  /// so a lower level asserted together with a higher one is not lost
  void interrupt(int level) {
    _pendingIntLevels |= 1 << level;
    if (_assertedIntLevel < level) {
      _assertedIntLevel = level;
    }
  }

  /// clears a pending interrupt [level] before it is taken
  void clearInterrupt(int level) {
    _takeInterrupt(level);
  }

  /// takes the highest pending level, leaving the others pending
  void _takeInterrupt(int level) {
    _pendingIntLevels &= ~(1 << level);
    _assertedIntLevel =
        _pendingIntLevels == 0 ? 0 : _pendingIntLevels.bitLength - 1;
  }

  void reset() {
    // debug("reset");
    sr = 0x2700;
    ssp = read32(0x00);
    _pc = read32(0x04);
    clocks = 0;
    _assertedIntLevel = 0;
    _pendingIntLevels = 0;
    _halt = false;
  }

  /// Saves logical CPU state; the owning adapter saves its bus and memory.
  void saveState(StateWriter w) {
    w.section('m68k');
    w.ints(d);
    w.ints(a.a);
    w.int64(a.ssp);
    w.int64(a.usp);
    w.boolean(a.sf);
    w.int64(_pc);
    w.int64(pc0);
    w.int64(op0);
    w.int64(addr0);
    w.int32(_sr);
    w.int64(clocks);
    w.int32(_assertedIntLevel);
    w.int32(_pendingIntLevels);
    w.boolean(_halt);
  }

  /// Restores into the existing CPU and keeps the adapter's bus reference.
  void loadState(StateReader s) {
    s.section('m68k');
    s.intsInto(d);
    s.intsInto(a.a);
    a.ssp = s.int64();
    a.usp = s.int64();
    a.sf = s.boolean();
    _pc = s.int64();
    pc0 = s.int64();
    op0 = s.int64();
    addr0 = s.int64();
    _sr = s.int32();
    clocks = s.int64();
    _assertedIntLevel = s.int32();
    _pendingIntLevels = s.int32();
    _halt = s.boolean();
  }

  String dump() {
    final rega = [for (var i = 0; i < 8; i++) 'a$i:${a[i].x8}'].join(' ');
    final regd = [for (var i = 0; i < 8; i++) 'd$i:${d[i].x8}'].join(' ');
    final regs = 'sr:${sr.x8} usp:${usp.x8} ssp:${ssp.x8} pc:${pc.x8}';

    const f = "XNZVC";
    final flags = List.generate(
        f.length,
        (i) => "$f${f.toLowerCase()}"[
            (sr << i & (1 << f.length - 1) != 0) ? i : f.length + i]).join();
    return '$regd\n$rega\n$flags $regs';
  }
}

/// thrown while decoding an opcode with an invalid size or addressing mode
class IllegalInstruction implements Exception {
  const IllegalInstruction();
}
