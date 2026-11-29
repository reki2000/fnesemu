import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../state.dart';
import '../../util/int.dart';

import 'bus.dart';
import 'fpu.dart';
import 'registers.dart';

/// Experimental VR4300 integer interpreter. 64-bit registers are plain ints
/// (native and wasm ints are 64-bit and wrap modulo 2^64).
/// Unsupported operations stop explicitly instead of behaving as NOPs.
class Vr4300 {
  final N64Bus bus;
  JitExecutionStats? executionStats;
  final N64Fpu fpu;
  bool _delay = false;
  int? _idleAddress;
  bool get idleLoop =>
      !_delay &&
      pc == _idleAddress &&
      !bus.interruptPending &&
      !_timerIrq &&
      count != cop0[11];
  void idle(int cycles) {
    final untilCompare = (cop0[11] - count).mask32 * 2;
    clocks += untilCompare > 0 && untilCompare < cycles ? untilCompare : cycles;
  }

  bool _ll = false;
  int _countOffset = 0;
  // The timer interrupt is raised when count passes compare. Compiled
  // blocks may overshoot a deadline, so polls check the whole range of
  // counts since the previous poll rather than only the current count.
  int _lastCount = 0;
  bool _timerIrq = false;
  final N64Registers r;
  final cop0 = List<int>.filled(32, 0);
  int pc = 0, nextPc = 4, clocks = 0;
  int get hi => _values[32];
  set hi(int value) => _values[32] = value;
  int get lo => _values[33];
  set lo(int value) => _values[33] = value;
  String? stopReason;

  Vr4300(this.bus, {N64Registers? registers, N64Fpu? fpu})
      : r = registers ?? N64Registers(),
        fpu = fpu ?? N64Fpu();

  void reset(int entry) {
    r.fillRange(0, 32, 0);
    cop0.fillRange(0, 32, 0);
    hi = lo = 0;
    pc = entry;
    nextPc = (entry + 4).mask32;
    clocks = 0;
    stopReason = null;
    _idleAddress = null;
    fpu.reset();
    _delay = _ll = _timerIrq = false;
    _countOffset = 0;
    _lastCount = 0;
    fpu.wide = true;
    // the state the boot code leaves
    cop0[4] = 0x007ffff0; // Context
    cop0[8] = 0xffffffff; // BadVAddr
    cop0[12] = 0x241000e0; // Status: CU1, FR, KX, SX, UX
    cop0[13] = 0x30000000; // Cause: CE = 3
    cop0[14] = 0xffffffff; // EPC
    cop0[30] = 0xffffffff; // ErrorEPC
    cop0[16] = 0x7006e463;
    cop0[15] = 0x00000b22;
    r[29] = 0x807ffff0.rel32;
  }

  /// the register storage behind [r]; the interpreter's hot path works on
  /// it directly and keeps the r0 rule by hand
  late final Int64List _values = r.values;

  void put(int index, int value) {
    if (index != 0) _values[index] = value;
  }

  int lowWord(int index) => _values[index].rel32;

  void putWord(int index, int value) {
    if (index != 0) _values[index] = value.rel32;
  }

  bool equal(int s, int t) => _values[s] == _values[t];
  bool negative(int s) => _values[s] < 0;
  bool nonpositive(int s) => _values[s] <= 0;
  bool lessSigned(int s, int t) => _values[s] < _values[t];
  bool lessUnsigned(int s, int t) => ltu(_values[s], _values[t]);
  int addWord(int s, int value, {bool subtract = false}) {
    final result = subtract ? lowWord(s) - value : lowWord(s) + value;
    if (result < -2147483648 || result > 2147483647) {
      throw const CpuFault(12);
    }
    return result;
  }

  void logic(int d, int s, int t, int fn) {
    final a = _values[s], b = _values[t];
    put(d,
        switch (fn) { 36 => a & b, 37 => a | b, 38 => a ^ b, _ => ~(a | b) });
  }

  int address(int value) => value.mask32;

  /// [size] is always a power of two at the call sites
  void aligned(int address, int size) {
    if (address & (size - 1) != 0) {
      throw UnsupportedError('Unaligned N64 access');
    }
  }

  void exception(int code, int at, bool delay,
      {int? badAddress, bool refill = false}) {
    // BD is kept with EPC while EXL is set
    cop0[13] = cop0[13] & (cop0[12].bit1 ? 0x8000ff00 : 0xff00) | code.shl2;
    // a TLB refill outside of an exception has its own vector
    var vector = 0x180;
    if (refill && !cop0[12].bit1) {
      final a = badAddress!;
      final wide = a < 0x80000000
          ? cop0[12].bit5
          : a < 0xc0000000 || a >= 0xe0000000
              ? cop0[12].bit7
              : cop0[12].bit6;
      vector = wide ? 0x080 : 0x000;
    }
    if (!cop0[12].bit1) {
      cop0[14] = delay ? (at - 4).mask32 : at;
      if (delay) cop0[13] |= 0x80000000;
    }
    if (badAddress != null) {
      cop0[8] = badAddress;
      if (code == 1 || code == 2 || code == 3) {
        final vpn2 = badAddress >>> 13;
        cop0[4] = cop0[4] & ~0x7ffff0 | (vpn2 << 4) & 0x7ffff0;
        cop0[20] = cop0[20] & ~0x7ffffff0 | (vpn2 << 4) & 0x7ffffff0;
        cop0[10] = badAddress & ~0x1fff | cop0[10].mask8;
      }
    }
    cop0[12] |= 2;
    pc = (cop0[12].bit22 ? 0xbfc00200 : 0x80000000) + vector;
    nextPc = (pc + 4).mask32;
    _delay = false;
    _ll = false;
  }

  void saveState(StateWriter w) {
    w.section('vr4300');
    w.ints(r);
    w.ints(cop0);
    for (final v in [pc, nextPc, clocks, hi, lo, _countOffset, _lastCount]) {
      w.int64(v);
    }
    w.int64(_idleAddress ?? -1);
    for (final b in [_delay, _ll, _timerIrq, stopReason != null]) {
      w.boolean(b);
    }
    w.string(stopReason ?? '');
    fpu.saveState(w);
  }

  void loadState(StateReader s) {
    s.section('vr4300');
    final registers = s.ints();
    for (var i = 0; i < 32; i++) {
      r[i] = registers[i];
    }
    s.intsInto(cop0);
    pc = s.int64();
    nextPc = s.int64();
    clocks = s.int64();
    hi = s.int64();
    lo = s.int64();
    _countOffset = s.int64();
    _lastCount = s.int64();
    final idle = s.int64();
    _idleAddress = idle < 0 ? null : idle;
    _delay = s.boolean();
    _ll = s.boolean();
    _timerIrq = s.boolean();
    final stopped = s.boolean();
    final reason = s.string();
    stopReason = stopped ? reason : null;
    fpu.loadState(s);
  }

  int get count => (clocks ~/ 2 + _countOffset).mask32;
  // A deadline for compiled execution; a block may run past it.
  int get clocksUntilCompare {
    final delta = (cop0[11] - count).mask32;
    return delta == 0 ? 0x200000000 : delta * 2 - (clocks & 1);
  }

  bool prepareCompiled() {
    if (stopReason != null || _delay || nextPc != (pc + 4).mask32) return false;
    _pollInterrupts();
    return !(cop0[12].mask3 == 1 && cop0[12] & cop0[13] & 0xff00 != 0);
  }

  void setDelaySlot() {
    _delay = true;
  }

  void _pollInterrupts() {
    final c = count;
    if (c != _lastCount) {
      final passed = (c - _lastCount).mask32;
      final untilCompare = (cop0[11] - _lastCount).mask32;
      if (untilCompare != 0 && untilCompare <= passed) _timerIrq = true;
      _lastCount = c;
    }
    cop0[13] = (cop0[13] & ~0x8400) |
        (bus.interruptPending ? 0x400 : 0) |
        (_timerIrq ? 0x8000 : 0);
  }

  void step() {
    final stats = executionStats;
    if (stats == null) return _step();
    if (stopReason != null) return;
    final at = pc, before = clocks;
    final opcode = stats.opcodeAt(at);
    stats.beginCpuStep();
    try {
      _step();
    } finally {
      stats.endCpuStep();
      stats.recordCpuStep(at, opcode, clocks - before);
    }
  }

  int _read(int address, int size) {
    executionStats?.recordMemory(address, size);
    return bus.read(address, size);
  }

  int _read8(int address) {
    executionStats?.recordMemory(address, 1);
    return bus.read8(address);
  }

  void _write(int address, int value, int size) {
    executionStats?.recordMemory(address, size, write: true);
    bus.write(address, value, size);
  }

  void _write8(int address, int value) {
    executionStats?.recordMemory(address, 1, write: true);
    bus.write8(address, value);
  }

  int _read64(int address) {
    // with stats on, the access records as the two 4-byte halves it replaces
    if (executionStats != null) {
      return _read(address, 4) << 32 | _read(address + 4, 4);
    }
    return bus.read64(address);
  }

  void _write64(int address, int value) {
    if (executionStats != null) {
      _write(address, value >>> 32, 4);
      _write(address + 4, value.rel32, 4);
      return;
    }
    bus.write64(address, value);
  }

  void _branch(int at, int immediate, bool condition, {bool likely = false}) {
    _delay = true;
    if (condition) {
      nextPc = (at + 4 + immediate * 4).mask32;
    } else if (likely) {
      _delay = false;
      pc = nextPc;
      nextPc = (nextPc + 4).mask32;
    }
  }

  Never _unsupported(int op) => throw UnsupportedError(
        'VR4300 instruction 0x${op.x8}',
      );

  int _load64(int a) {
    aligned(a, 8);
    return _read64(a);
  }

  void _loadWord(int a, int t, int size, bool signed) {
    aligned(a, size);
    final value = _read(a, size);
    putWord(t, signed ? value.toSigned(size * 8) : value);
  }

  void _store(int a, int t, int size) {
    aligned(a, size);
    if (size <= 4) {
      _write(a, lowWord(t), size);
    } else {
      _write64(a, _values[t]);
    }
  }

  /// 64-bit add/sub trapping on signed overflow (DADD/DADDI/DSUB)
  int _addTrap(int x, int y, {bool subtract = false}) {
    final result = subtract ? x - y : x + y;
    final overflow =
        subtract ? (x ^ y) & (x ^ result) : (x ^ result) & (y ^ result);
    if (overflow < 0) throw const CpuFault(12);
    return result;
  }

  void _step() {
    if (stopReason != null) return;
    _pollInterrupts();
    if (cop0[12].mask3 == 1 && cop0[12] & cop0[13] & 0xff00 != 0 && !_delay) {
      exception(0, pc, false);
      clocks++;
      return;
    }
    final at = pc;
    final delay = _delay;
    _delay = false;
    try {
      aligned(pc, 4);
      executionStats?.recordMemory(pc, 4, fetch: true);
      final op = bus.fetch(pc);
      pc = nextPc;
      nextPc = (nextPc + 4).mask32;
      if (op == 0) {
        clocks++;
        return;
      }
      final code = op.shr26;
      if ((op == 0x1000ffff ||
              (code == 2 &&
                  (((at + 4) & 0xf0000000) | op.mask26.shl2) == at)) &&
          bus.fetch((at + 4).mask32) == 0) {
        _idleAddress = at;
      }
      final s = op.shr21.mask5, t = op.shr16.mask5;
      final d = op.shr11.mask5, shift = op.shr6.mask5;
      final immediate = op.rel16;
      late final a = (lowWord(s) + immediate).mask32;

      if ((code == 17 ||
              code == 49 ||
              code == 53 ||
              code == 57 ||
              code == 61) &&
          !cop0[12].bit29) {
        throw const CpuFault(11);
      }
      switch (code) {
        case 0:
          switch (op.mask6) {
            case 0:
              putWord(d, lowWord(t).shl(shift));
            case 2:
              putWord(d, lowWord(t).mask32.shr(shift));
            case 3:
              putWord(d, lowWord(t).shr(shift));
            case 4:
              putWord(d, lowWord(t).shl(lowWord(s).mask5));
            case 6:
              putWord(d, lowWord(t).mask32.shr(lowWord(s).mask5));
            case 7:
              putWord(d, lowWord(t).shr(lowWord(s).mask5));
            case 8:
              _delay = true;
              nextPc = lowWord(s).mask32;
            case 9:
              _delay = true;
              final target = lowWord(s).mask32;
              putWord(d, (at + 8).mask32);
              nextPc = target;
            case 12:
              throw const CpuFault(8);
            case 13:
              throw const CpuFault(9);
            case 15:
              break; // SYNC
            case 16:
              put(d, hi);
            case 17:
              hi = r[s];
            case 18:
              put(d, lo);
            case 19:
              lo = r[s];
            case 20:
              put(d, r[t] << r[s].mask6);
            case 22:
              put(d, r[t] >>> r[s].mask6);
            case 23:
              put(d, r[t] >> r[s].mask6);
            case 24:
            case 25:
              final unsigned = op.mask6 == 25;
              final x = unsigned ? r[s].mask32 : lowWord(s);
              final y = unsigned ? r[t].mask32 : lowWord(t);
              final product = x * y; // wraps modulo 2^64: low 64 bits exact
              lo = product.rel32;
              hi = (product >> 32).rel32;
            case 26:
            case 27:
              final unsigned = op.mask6 == 27;
              final x = unsigned ? r[s].mask32 : lowWord(s);
              final y = unsigned ? r[t].mask32 : lowWord(t);
              if (y == 0) {
                lo = unsigned || x >= 0 ? -1 : 1;
                hi = x.rel32;
              } else {
                lo = (x ~/ y).rel32;
                hi = x.remainder(y).rel32;
              }
            case 28:
            case 29:
              final x = r[s], y = r[t];
              lo = x * y;
              hi = op.mask6 == 29 ? mulHiUnsigned(x, y) : mulHiSigned(x, y);
            case 30:
              final x = r[s], y = r[t];
              if (y == 0) {
                lo = x >= 0 ? -1 : 1;
                hi = x;
              } else if (y == -1) {
                lo = -x; // wraps for the minimum value like the hardware
                hi = 0;
              } else {
                lo = x ~/ y;
                hi = x.remainder(y);
              }
            case 31:
              final x = r[s], y = r[t];
              if (y == 0) {
                lo = -1;
                hi = x;
              } else {
                final (q, rem) = divUnsigned(x, y);
                lo = q;
                hi = rem;
              }
            case 32:
              putWord(d, addWord(s, lowWord(t)));
            case 33:
              putWord(d, lowWord(s) + lowWord(t));
            case 34:
              putWord(d, addWord(s, lowWord(t), subtract: true));
            case 35:
              putWord(d, lowWord(s) - lowWord(t));
            case 36:
              logic(d, s, t, 36);
            case 37:
              logic(d, s, t, 37);
            case 38:
              logic(d, s, t, 38);
            case 39:
              logic(d, s, t, 39);
            case 42:
              putWord(d, lessSigned(s, t) ? 1 : 0);
            case 43:
              putWord(d, lessUnsigned(s, t) ? 1 : 0);
            case 44:
              put(d, _addTrap(r[s], r[t]));
            case 45:
              put(d, r[s] + r[t]);
            case 46:
              put(d, _addTrap(r[s], r[t], subtract: true));
            case 47:
              put(d, r[s] - r[t]);
            case 56:
              put(d, r[t] << shift);
            case 58:
              put(d, r[t] >>> shift);
            case 59:
              put(d, r[t] >> shift);
            case 60:
              put(d, r[t] << (shift + 32));
            case 62:
              put(d, r[t] >>> (shift + 32));
            case 63:
              put(d, r[t] >> (shift + 32));
            default:
              _unsupported(op);
          }
        case 1:
          if (!const [0, 1, 2, 3, 16, 17, 18, 19].contains(t)) {
            _unsupported(op);
          }
          if (t >= 16) putWord(31, (at + 8).mask32);
          _branch(at, immediate, 
            !t.bit0 ? negative(s) : !negative(s),
            likely: t.bit1,
          );
        case 2:
        case 3:
          _delay = true;
          if (code == 3) {
            putWord(31, (at + 8).mask32);
          }
          nextPc = (at + 4) & 0xf0000000 | op.mask26.shl2;
        case 4:
          _branch(at, immediate, equal(s, t));
        case 5:
          _branch(at, immediate, !equal(s, t));
        case 6:
          _branch(at, immediate, nonpositive(s));
        case 7:
          _branch(at, immediate, !nonpositive(s));
        case 8:
          putWord(t, addWord(s, immediate));
        case 9:
          putWord(t, lowWord(s) + immediate);
        case 10:
          putWord(t, r[s] < immediate ? 1 : 0);
        case 11:
          putWord(t, ltu(r[s], immediate) ? 1 : 0);
        case 12:
          put(t, r[s] & op.mask16);
        case 13:
          put(t, r[s] | op.mask16);
        case 14:
          put(t, r[s] ^ op.mask16);
        case 15:
          putWord(t, op.mask16.shl16);
        case 16:
          if (s == 0 || s == 1) {
            putWord(t, d == 9 ? count : cop0[d]);
          } else if (s == 4 || s == 5) {
            final v = lowWord(t).mask32;
            if (d == 9) {
              _countOffset = v - clocks ~/ 2;
              // A write is not an increment: the next range starts at the
              // written count, which still matches compare when equal to it.
              _lastCount = (v - 1).mask32;
            }
            if (d == 11) _timerIrq = false;
            if (d == 13) {
              cop0[d] = (cop0[d] & ~0x300) | (v & 0x300);
            } else {
              cop0[d] = v;
            }
            fpu.wide = cop0[12].bit26;
          } else if (s == 16) {
            switch (op.mask6) {
              case 24:
                pc = cop0[12].bit2 ? cop0[30] : cop0[14];
                cop0[12] &= cop0[12].bit2 ? ~4 : ~2;
                nextPc = (pc + 4).mask32;
                _delay = false;
                _ll = false;
              case 2:
                bus.writeTlb(cop0[0].mask5, cop0);
              case 6:
                bus.writeTlb(
                    (clocks % (32 - cop0[6].mask5)) + cop0[6].mask5, cop0);
              case 8:
                cop0[0] = bus.probeTlb(cop0[10]);
              case 1:
                bus.readTlb(cop0[0].mask5, cop0);
              default:
                _unsupported(op);
            }
          } else {
            _unsupported(op);
          }
        case 17:
          final fs = d, fd = shift;
          switch (s) {
            case 0:
              putWord(t, fpu.word(fs));
            case 1:
              put(t, fpu.long(fs));
            case 2:
              putWord(t, fs == 31 ? fpu.control : 0x511);
            case 4:
              fpu.setWord(fs, lowWord(t));
            case 5:
              fpu.setLong(fs, r[t]);
            case 6:
              if (fs == 31) fpu.control = lowWord(t).mask32;
            case 8:
              _branch(at, immediate, t.bit0 ? fpu.condition : !fpu.condition, likely: t.bit1);
            default:
              fpu.execute(s, t, fs, fd, op.mask6);
          }
        case 26:
        case 27:
        case 34:
        case 38:
          final size = code == 26 || code == 27 ? 8 : 4;
          final offset = a % size;
          final left = code == 26 || code == 34;
          final base = a - offset;
          final bytes = List<int>.generate(
              size, (i) => (r[t] >>> (size - 1 - i) * 8).mask8);
          if (left) {
            for (var i = offset; i < size; i++) {
              bytes[i - offset] = _read8(base + i);
            }
          } else {
            for (var i = 0; i <= offset; i++) {
              bytes[size - 1 - offset + i] = _read8(base + i);
            }
          }
          var value = 0;
          for (final b in bytes) {
            value = value.shl8 | b;
          }
          if (size == 4) {
            putWord(t, value);
          } else {
            put(t, value);
          }
        case 20:
          _branch(at, immediate, equal(s, t), likely: true);
        case 21:
          _branch(at, immediate, !equal(s, t), likely: true);
        case 22:
          _branch(at, immediate, nonpositive(s), likely: true);
        case 23:
          _branch(at, immediate, !nonpositive(s), likely: true);
        case 24:
          put(t, _addTrap(r[s], immediate));
        case 25:
          put(t, r[s] + immediate);
        case 32:
          _loadWord(a, t, 1, true);
        case 33:
          _loadWord(a, t, 2, true);
        case 35:
          _loadWord(a, t, 4, true);
        case 36:
          _loadWord(a, t, 1, false);
        case 37:
          _loadWord(a, t, 2, false);
        case 39:
          aligned(a, 4);
          put(t, _read(a, 4).mask32);
        case 42:
        case 46:
        case 44:
        case 45:
          final size = code == 44 || code == 45 ? 8 : 4;
          final offset = a % size;
          final left = code == 42 || code == 44;
          final base = a - offset;
          for (var i = left ? offset : 0; i < (left ? size : offset + 1); i++) {
            final index = left ? i - offset : size - 1 - offset + i;
            _write8(base + i, (r[t] >>> (size - 1 - index) * 8).mask8);
          }
        case 48:
          _loadWord(a, t, 4, true);
          _ll = true;
          cop0[17] = bus.physical(a) >> 4; // LLAddr
        case 52:
          put(t, _load64(a));
          _ll = true;
          cop0[17] = bus.physical(a) >> 4;
        case 56:
        case 60:
          if (_ll) _store(a, t, code == 56 ? 4 : 8);
          putWord(t, _ll ? 1 : 0);
          _ll = false;
        case 49:
          aligned(a, 4);
          fpu.setWord(t, _read(a, 4));
        case 53:
          fpu.setLong(t, _load64(a));
        case 57:
          aligned(a, 4);
          _write(a, fpu.word(t), 4);
        case 61:
          aligned(a, 8);
          for (var i = 0; i < 8; i++) {
            _write8(a + i, (fpu.long(t) >>> (7 - i) * 8).mask8);
          }
        case 40:
          _store(a, t, 1);
        case 41:
          _store(a, t, 2);
        case 43:
          _store(a, t, 4);
        case 47:
          break; // CACHE: bus has no caches.
        case 55:
          put(t, _load64(a));
        case 63:
          _store(a, t, 8);
        default:
          _unsupported(op);
      }
      clocks += 1; // Instruction timing is approximate.
    } on CpuFault catch (fault) {
      exception(fault.code, at, delay);
      if (fault.code == 11) cop0[13] |= 0x10000000;
      clocks++;
    } on N64AddressFault catch (fault) {
      exception(fault.modified ? 1 : (fault.write ? 3 : 2), at, delay,
          badAddress: fault.address, refill: fault.refill);
      clocks++;
    } on UnsupportedError catch (error) {
      pc = at;
      stopReason = error.toString();
    } on StateError catch (error) {
      pc = at;
      stopReason = error.toString();
    }
  }
}

/// unsigned 64-bit less-than
bool ltu(int a, int b) => (a ^ _signBit) < (b ^ _signBit);
const _signBit = 1 << 63;

/// high 64 bits of the unsigned 128-bit product of [x] and [y]
int mulHiUnsigned(int x, int y) {
  final xl = x.mask32, xh = x >>> 32, yl = y.mask32, yh = y >>> 32;
  final t = xh * yl + (xl * yl >>> 32);
  final u = xl * yh + t.mask32;
  return xh * yh + (t >>> 32) + (u >>> 32);
}

/// high 64 bits of the signed 128-bit product of [x] and [y]
int mulHiSigned(int x, int y) =>
    mulHiUnsigned(x, y) - (x < 0 ? y : 0) - (y < 0 ? x : 0);

/// unsigned 64-bit division; [y] must not be zero. Returns (quotient, remainder).
(int, int) divUnsigned(int x, int y) {
  if (x >= 0 && y > 0) return (x ~/ y, x.remainder(y));
  if (y < 0) return ltu(x, y) ? (0, x) : (1, x - y);
  var q = ((x >>> 1) ~/ y).shl1;
  var rem = x - q * y;
  if (!ltu(rem, y)) {
    q++;
    rem -= y;
  }
  return (q, rem);
}

class CpuFault implements Exception {
  final int code;
  const CpuFault(this.code);
}
