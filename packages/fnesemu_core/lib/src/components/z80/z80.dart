import 'dart:typed_data';

import '../../util/int.dart';
import '../../util/state.dart';
import 'bus.dart';
import 'op_00_3f.dart';
import 'op_40_bf.dart';
import 'op_c0_ff.dart';
import 'op_cb.dart';
import 'op_ddfd.dart';
import 'op_ed.dart';

class Regs {
  final r8 = Int32List(8); // b,c,d,e,h,l,_,a;

  int f = 0;
  int i = 0;
  int r = 0;

  final ixiy = Int32List(2);

  int pc = 0;
  int sp = 0;

  int af2 = 0;
  int bc2 = 0;
  int de2 = 0;
  int hl2 = 0;

  int get b => r8[0];
  set b(int val) => r8[0] = val;

  int get c => r8[1];
  set c(int val) => r8[1] = val;

  int get d => r8[2];
  set d(int val) => r8[2] = val;

  int get e => r8[3];
  set e(int val) => r8[3] = val;

  int get h => r8[4];
  set h(int val) => r8[4] = val;

  int get l => r8[5];
  set l(int val) => r8[5] = val;

  int get a => r8[7];
  set a(int val) => r8[7] = val;

  int get af => r8[7].shl8 | f;
  set af(int val) {
    r8[7] = val.shr8;
    f = val.mask8;
  }

  int get bc => r8[0].shl8 | r8[1];
  set bc(int val) {
    r8[0] = val.shr8;
    r8[1] = val.mask8;
  }

  int get de => r8[2].shl8 | r8[3];
  set de(int val) {
    r8[2] = val.shr8;
    r8[3] = val.mask8;
  }

  int get hl => r8[4].shl8 | r8[5];
  set hl(int val) {
    r8[4] = val.shr8;
    r8[5] = val.mask8;
  }

  int get ix => ixiy[0];
  set ix(int val) => ixiy[0] = val;

  int get iy => ixiy[1];
  set iy(int val) => ixiy[1] = val;

  static const S = 0x80;
  bool get sf => (f & S) != 0;
  set sf(bool on) => f = (on ? S : 0) | f & ~S;

  static const Z = 0x40;
  bool get zf => (f & Z) != 0;
  set zf(bool on) => f = (on ? Z : 0) | f & ~Z;

  static const H = 0x10;
  bool get hf => (f & H) != 0;
  set hf(bool on) => f = (on ? H : 0) | f & ~H;

  static const P = 0x04;
  static const V = 0x04;
  bool get pvf => (f & P) != 0;
  set pvf(bool on) => f = (on ? P : 0) | f & ~P;

  static const N = 0x02;
  bool get nf => (f & N) != 0;
  set nf(bool on) => f = (on ? N : 0) | f & ~N;

  static const C = 0x01;
  bool get cf => (f & C) != 0;
  set cf(bool on) => f = (on ? C : 0) | f & ~C;

  void setSZ(int result) {
    f = ((result == 0) ? Z : (result & 0x80)) | f & ~(Z | S);
  }

  void setV(int oldVal, int val, int newVal, {bool sub = false}) {
    pvf = sub
        ? ((oldVal ^ val) & (oldVal ^ newVal)).bit7
        : ((oldVal ^ val ^ 0x80) & (val ^ newVal)).bit7;
  }

  void setP(int result) {
    int count = result ^ result.shr1;
    count = count ^ count.shr2;
    count = count ^ count.shr4;
    pvf = !count.bit0;
  }
}

class Z80 {
  final Z80Bus bus;

  int get clocks => cycles;
  int cycles = 0;

  final r = Regs();

  bool iff1 = false;
  bool iff2 = false;
  int im = imRst38;
  static const im8080 = 0;
  static const imRst38 = 1;
  static const imVector = 2;

  bool _intAsserted = false;
  bool eiDelay = false; // set by EI: no interrupt before the next instruction

  bool halted = false; // HALT instruction
  bool busReq = false; // BUSREQ: the bus is owned by another master

  bool _nmiPending = false;

  Z80(this.bus);

  void assertInt() {
    _intAsserted = true;
  }

  void deassertInt() {
    _intAsserted = false;
  }

  /// latches a falling edge of the NMI line
  void triggerNmi() {
    _nmiPending = true;
  }

  bool exec() {
    // stopped while m68 owns the bus
    if (busReq) {
      cycles += 4;
      return true;
    }

    if (_nmiPending) {
      _nmiPending = false;
      eiDelay = false;
      iff2 = iff1;
      iff1 = false;
      _leaveHalt();
      push(r.pc);
      r.pc = 0x66;
      cycles += 11;
      return true;
    }

    // interrupt
    if (_intAsserted && iff1 && !eiDelay) {
      _intAsserted = false;
      iff1 = false;
      iff2 = false;
      _leaveHalt();
      push(r.pc);
      if (im == imVector) {
        // the data bus floats high: the vector is read from (I << 8) | 0xff
        final addr = r.i.shl8 | 0xff;
        r.pc = read(addr) | read(addr.inc.mask16).shl8;
        cycles += 12;
      } else {
        r.pc = 0x38;
        cycles += 6;
      }
      return true;
    }

    // EI enables interrupts after the next instruction
    eiDelay = false;

    // halt
    if (halted) {
      r.r = r.r.inc.mask7 | r.r & 0x80;
      cycles += 4;
      return true;
    }

    // _log.debugc(() => dump().replaceAll("\n", " "));
    final op = next();

    if (op < 0x40) {
      return exec003f(op);
    }

    if (op < 0xc0) {
      return exec40bf(op);
    }

    return switch (op) {
      0xfd => execDdFd(next(), 1),
      0xdd => execDdFd(next(), 0),
      0xed => execEd(next()),
      0xcb => execCb(next()),
      _ => execC0ff(op)
    };
  }

  void _leaveHalt() {
    if (halted) {
      // resume from the instruction next to HALT
      halted = false;
      r.pc = r.pc.inc.mask16;
    }
  }

  int read(int addr) => bus.read(addr);
  void write(int addr, int data) => bus.write(addr, data);

  int input(int port) => bus.input(port);
  void output(int port, int data) => bus.output(port, data);

  int next() {
    final d = read(r.pc);
    cycles += 4;
    r.pc = r.pc.inc.mask16;
    r.r = r.r.inc.mask7 | r.r & 0x80;
    return d;
  }

  int pc8() {
    final d = read(r.pc);
    cycles += 3;
    r.pc = r.pc.inc.mask16;
    return d;
  }

  int pc16() {
    final d0 = read(r.pc);
    final d1 = read(r.pc.inc.mask16);
    cycles += 6;
    r.pc = r.pc.inc2.mask16;
    return d0 | d1.shl8;
  }

  int rel8() {
    final d = pc8();
    return d.bit7 ? d - 0x100 : d;
  }

  int pop() {
    final d = read(r.sp).setH8(read(r.sp.inc.mask16));
    cycles += 6;
    r.sp = r.sp.inc2.mask16;
    return d;
  }

  void push(int d) {
    r.sp = r.sp.dec2.mask16;
    write(r.sp, d.mask8);
    write(r.sp.inc.mask16, d.shr8);
    cycles += 7;
  }

  int readReg(int reg) {
    if (reg == 6) {
      cycles += 3;
      return read(r.hl);
    } else {
      return r.r8[reg];
    }
  }

  int readRegXY(int reg, int xy, int rel) {
    if (reg == 6) {
      cycles += 3;
      return read(r.ixiy[xy] + rel);
    } else if (reg == 4) {
      return r.ixiy[xy].shr8;
    } else if (reg == 5) {
      return r.ixiy[xy].mask8;
    } else {
      return r.r8[reg];
    }
  }

  void writeReg(int reg, int data) {
    if (reg == 6) {
      write(r.hl, data);
      cycles += 3;
    } else {
      r.r8[reg] = data;
    }
  }

  void writeRegXY(int reg, int xy, int rel, int data) {
    if (reg == 6) {
      write(r.ixiy[xy] + rel, data);
      cycles += 3;
    } else if (reg == 4) {
      r.ixiy[xy] = r.ixiy[xy].setH8(data);
    } else if (reg == 5) {
      r.ixiy[xy] = r.ixiy[xy].setL8(data);
    } else {
      r.r8[reg] = data;
    }
  }

  int add16(int org, int val, {int c = 0}) {
    final result = org + val + c;
    r.hf = org.mask12 + val.mask12 + c > 0xfff;
    r.cf = result > 0xffff;
    r.nf = false;
    cycles += 7;
    return result.mask16;
  }

  int sbc16(int org, int val) {
    final result = org - val - (r.cf ? 1 : 0);
    r.hf = org.mask12 - val.mask12 - (r.cf ? 1 : 0) < 0;
    r.cf = result < 0;
    r.nf = true;
    cycles += 7;
    return result.mask16;
  }

  int inc8(int val) {
    final result = (val + 1).mask8;
    r.setSZ(result);
    r.pvf = val == 0x7f;
    r.hf = val.mask4 == 0x0f;
    r.nf = false;
    return result;
  }

  int dec8(int val) {
    final result = (val - 1).mask8;
    r.setSZ(result);
    r.pvf = val == 0x80;
    r.hf = val.mask4 == 0x00;
    r.nf = true;
    return result.mask8;
  }

  void add8(int val, int c) {
    final result = r.a + val + c;
    r.setSZ(result.mask8);
    r.setV(r.a, val, result);
    r.hf = r.a.mask4 + val.mask4 + c > 0xf;
    r.nf = false;
    r.cf = result > 0xff;
    r.a = result.mask8;
  }

  void sub8(int val, int c) {
    final result = r.a - val - c;
    r.setSZ(result.mask8);
    r.setV(r.a, val, result, sub: true);
    r.hf = r.a.mask4 - val.mask4 - c < 0;
    r.nf = true;
    r.cf = result < 0;
    r.a = result.mask8;
  }

  void and8(int val) {
    r.a &= val;
    r.setSZ(r.a);
    r.setP(r.a);
    r.hf = true;
    r.nf = r.cf = false;
  }

  void or8(int val) {
    r.a |= val;
    r.setSZ(r.a);
    r.setP(r.a);
    r.hf = r.nf = r.cf = false;
  }

  void xor8(int val) {
    r.a ^= val;
    r.setSZ(r.a);
    r.setP(r.a);
    r.hf = r.nf = r.cf = false;
  }

  void cp8(int val) {
    final result = r.a - val;
    r.setSZ(result.mask8);
    r.setV(r.a, val, result, sub: true);
    r.hf = r.a.mask4 - val.mask4 < 0;
    r.nf = true;
    r.cf = result < 0;
  }

  int rl8(int val, {bool setSZP = true}) {
    final c = r.cf ? 1 : 0;
    r.cf = val.bit7;
    val = (val.shl1 | c).mask8;
    r.hf = r.nf = false;
    if (!setSZP) return val;
    r.setSZ(val);
    r.setP(val);
    return val;
  }

  int rlc8(int val, {bool setSZP = true}) {
    r.cf = val.bit7;
    val = (val.shl1 | val.shr7).mask8;
    r.hf = r.nf = false;
    if (!setSZP) return val;
    r.setSZ(val);
    r.setP(val);
    return val;
  }

  int rr8(int val, {bool setSZP = true}) {
    final c = r.cf ? 0x80 : 0;
    r.cf = val.bit0;
    val = val.shr1 | c;
    r.hf = r.nf = false;
    if (!setSZP) return val;
    r.setSZ(val);
    r.setP(val);
    return val;
  }

  int rrc8(int val, {bool setSZP = true}) {
    r.cf = val.bit0;
    val = val.shr1 | val.mask1.shl7;
    r.hf = r.nf = false;
    if (!setSZP) return val;
    r.setSZ(val);
    r.setP(val);
    return val;
  }

  int sla8(int val) {
    r.cf = val.bit7;
    val = val.shl1.mask8;
    r.setSZ(val);
    r.setP(val);
    r.hf = r.nf = false;
    return val.mask8;
  }

  int sra8(int val) {
    r.cf = val.bit0;
    val = (val & 0x80) | val.shr1;
    r.setSZ(val);
    r.setP(val);
    r.hf = r.nf = false;
    return val;
  }

  int sll8(int val) {
    r.cf = val.bit7;
    val = (val.shl1 | 1).mask8;
    r.setSZ(val);
    r.setP(val);
    r.hf = r.nf = false;
    return val;
  }

  int srl8(int val) {
    r.cf = val.bit0;
    val >>= 1;
    r.setSZ(val);
    r.setP(val);
    r.hf = r.nf = false;
    return val;
  }

  /// Saves logical CPU state; the owning adapter saves its bus and memory.
  void saveState(StateWriter w) {
    w.section('z80');
    w.ints(r.r8);
    w.int32(r.f);
    w.int32(r.i);
    w.int32(r.r);
    w.ints(r.ixiy);
    w.int32(r.pc);
    w.int32(r.sp);
    w.int32(r.af2);
    w.int32(r.bc2);
    w.int32(r.de2);
    w.int32(r.hl2);
    w.int64(cycles);
    w.boolean(iff1);
    w.boolean(iff2);
    w.int32(im);
    w.boolean(_intAsserted);
    w.boolean(_nmiPending);
    w.boolean(eiDelay);
    w.boolean(halted);
    w.boolean(busReq);
  }

  /// Restores into the existing CPU and keeps its adapter's bus reference.
  void loadState(StateReader s) {
    s.section('z80');
    s.intsInto(r.r8);
    r.f = s.int32();
    r.i = s.int32();
    r.r = s.int32();
    s.intsInto(r.ixiy);
    r.pc = s.int32();
    r.sp = s.int32();
    r.af2 = s.int32();
    r.bc2 = s.int32();
    r.de2 = s.int32();
    r.hl2 = s.int32();
    cycles = s.int64();
    iff1 = s.boolean();
    iff2 = s.boolean();
    im = s.int32();
    _intAsserted = s.boolean();
    _nmiPending = s.boolean();
    eiDelay = s.boolean();
    halted = s.boolean();
    busReq = s.boolean();
  }

  void reset({bool keepCycles = false}) {
    r.pc = 0;
    r.sp = 0;
    r.i = 0;
    r.r = 0;
    iff1 = false;
    iff2 = false;
    im = 0;
    halted = false;
    eiDelay = false;
    _nmiPending = false;
    _intAsserted = false;
    r.r8.fillRange(0, 8, 0);
    r.ixiy.fillRange(0, 2, 0);
    r.af2 = 0;
    r.bc2 = 0;
    r.de2 = 0;
    r.hl2 = 0;

    if (!keepCycles) {
      cycles = 0;
    }
  }

  String dump() {
    final res1 =
        "af:${(r.af & 0xffd7).x4} bc:${r.bc.x4} de:${r.de.x4} hl:${r.hl.x4}";
    final res2 =
        "af':${(r.af2 & 0xffd7).x4} bc':${r.bc2.x4} de':${r.de2.x4} hl':${r.hl2.x4}";
    final res3 =
        "ix:${r.ixiy[0].x4} iy:${r.ixiy[1].x4} sp:${r.sp.x4} pc:${r.pc.x4}";
    final regs4 =
        ("i:${r.i.x2} r:${r.r.x2} iff:${iff1 ? 1 : 0}${iff2 ? 1 : 0} im:$im ${halted ? "H" : "-"}");

    const f = "SZ-H-PNC";
    final flags = List.generate(
        f.length,
        (i) => "$f${f.toLowerCase()}"[
            (r.f << i & (1 << f.length - 1)) != 0 ? i : f.length + i]).join();

    return "$flags $res1 $res2\n$res3 $regs4";
  }
}
