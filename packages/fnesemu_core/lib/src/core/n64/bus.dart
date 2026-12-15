import 'dart:math';
import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../field_output.dart' show FieldProducer, createFieldOutput;
import '../../pad_button.dart';
import '../../pad_source.dart';
import '../../sram.dart';
import '../../state.dart';
import '../../types.dart';
import '../../util/int.dart';

/// a TLB exception: refill when no entry matches, modified when a valid
/// entry is not writable, invalid otherwise
class N64AddressFault implements Exception {
  final int address;
  final bool write;
  final bool refill;
  final bool modified;
  const N64AddressFault(this.address, this.write,
      {this.refill = false, this.modified = false});
}

/// RDRAM and RCP register bus with synchronous bounded DMA transfers.
class N64Bus {
  final Uint8List ram;

  /// [video] is the output of the interlaced fields, or a new one.
  N64Bus({Uint8List? ram, FieldProducer? video})
      : this._(ram ?? Uint8List(0x800000), video ?? createFieldOutput().producer);

  N64Bus._(this.ram, this._fields) : ramData = ByteData.sublistView(ram);
  final sp = Uint8List(0x2000);
  final ByteData ramData;

  int _watchedStart = 0, _watchedEnd = 0;
  void Function()? _settleRdram;
  void Function(int, int)? _settleRdramRange;
  void Function(int, int)? onRdramWatch;
  void Function()? onRdramUnwatch;

  void watchRdram(int start, int end, void Function() settle,
      {void Function(int, int)? settleRange}) {
    _watchedStart = start;
    _watchedEnd = end;
    _settleRdram = settle;
    _settleRdramRange = settleRange;
    if (start < end) onRdramWatch?.call(start, end);
  }

  void unwatchRdram() {
    _settleRdram = null;
    _settleRdramRange = null;
    _watchedStart = _watchedEnd = 0;
    onRdramUnwatch?.call();
  }

  @pragma('vm:prefer-inline')
  void touchRdram(int start, int size) {
    if (start < _watchedEnd && start + size > _watchedStart) {
      final settle = _settleRdramRange;
      if (settle != null) {
        settle(start, size);
      } else {
        _settleRdram?.call();
      }
    }
  }
  late final spData = ByteData.sublistView(sp);
  final pif = Uint8List(64);
  Uint8List rom = Uint8List(0);
  final vi = Uint32List(14), pi = Uint32List(13), ai = Uint32List(6);
  final ri = Uint32List(8), rdram = Uint32List(10), si = Uint32List(7);
  final spRegs = Uint32List(8), dp = Uint32List(8), mi = Uint32List(4);
  final tlb = List.generate(32, (_) => List<int>.filled(4, 0));
  // where the held buttons and axes are read from, set by the core
  PadSource pad = const NoPadSource();
  Sram? sram;
  // cartridge backup ram (SRAM games). the first 512 bytes of [sram] are the
  // EEPROM, the 32KiB after them hold this SRAM so that it is persisted too
  final cartSram = Uint8List(0x8000);
  final flash = Uint8List(0x20000)..fillRange(0, 0x20000, 255);
  final _flashBuffer = Uint8List(128);
  static const flashOffset = 512 + 0x8000;
  bool _flashActive = false;
  int _flashMode = 0, _flashPage = 0;
  int _flashStatusHigh = 0, _flashStatusLow = 0;
  int _flashRead(int i) =>
      sram != null ? sram!.read8(flashOffset + i) : flash[i];
  void _flashWrite(int i, int value) {
    if (sram != null) {
      sram!.write8(flashOffset + i, value);
    } else {
      flash[i] = value;
    }
  }

  // Flash operations complete synchronously, like the PI DMA that serves them.
  void _flashCommand(int value) {
    _flashActive = true;
    switch (value >>> 24) {
      case 0x3c:
        _flashMode = 0x3c;
      case 0x4b:
        _flashPage = value & 0x3ff;
        _flashMode = 0x4b;
      case 0x78:
        if (_flashMode == 0x4b || _flashMode == 0x3c) {
          final start = _flashMode == 0x3c ? 0 : (_flashPage & ~0x7f) * 128;
          final length = _flashMode == 0x3c ? flash.length : 0x4000;
          for (var i = start; i < start + length; i++) {
            _flashWrite(i, 255);
          }
          _flashStatusHigh = 0x11118008;
          _flashStatusLow = 0x00c2001e;
        }
        _flashMode = 0xd2;
      case 0xa5:
        _flashPage = value & 0x3ff;
        for (var i = 0; i < 128; i++) {
          final address = _flashPage * 128 + i;
          _flashWrite(address, _flashRead(address) & _flashBuffer[i]);
        }
        _flashStatusHigh = 0x11118004;
        _flashStatusLow = 0x00c2001e;
        _flashMode = 0xd2;
      case 0xb4:
        _flashMode = 0xb4;
      case 0xe1:
        _flashMode = 0xe1;
      case 0xf0:
        _flashMode = 0xf0;
      case 0xd2:
        _flashMode = 0xd2;
    }
  }

  int _flashStatusByte(int offset) {
    final high = offset & 4 == 0;
    final word = _flashMode == 0xe1
        ? (high ? 0x11118001 : 0x00c2001e)
        : (high ? _flashStatusHigh : _flashStatusLow);
    return (word >>> ((3 - (offset & 3)) * 8)) & 255;
  }

  static const sramOffset = 512;
  int _sramRead(int i) =>
      sram != null ? sram!.read8(sramOffset + i) : cartSram[i];
  void _sramWrite(int i, int v) {
    if (sram != null) {
      sram!.write8(sramOffset + i, v);
    } else {
      cartSram[i] = v;
    }
  }

  int scanline = 0, spPc = 0;
  int _viField = 0;
  final FieldProducer _fields;

  // SP DMA addresses written last
  final _spNext = Uint32List(2);
  int audioCycles = 0;
  bool taskPending = false;
  void Function()? onTask;
  void Function(int, int)? onDp;
  void Function(AudioBuffer)? onAudio;
  bool get interruptPending => (mi[2] & mi[3]) != 0;

  void completeTask() {
    taskPending = false;
    spRegs[4] |= 0x203; // HALT, BROKE, SIG2: task complete.
    if (spRegs[4].bit6) interrupt(1);
  }

  List<List<int>> get _registerFiles =>
      [vi, pi, ai, ri, rdram, si, spRegs, dp, mi, _spNext];

  /// Saves memory, registers and backup data; the ROM is not part of it.
  void saveState(StateWriter w) {
    w.section('bus');
    w.bytes(ram);
    w.bytes(sp);
    w.bytes(pif);
    _registerFiles.forEach(w.ints);
    for (final entry in tlb) {
      w.ints(entry);
    }
    w.bytes(sram?.data ?? const <int>[]);
    w.bytes(cartSram);
    w.bytes(flash);
    w.bytes(_flashBuffer);
    w.boolean(_flashActive);
    w.int32(_flashMode);
    w.int32(_flashPage);
    w.int32(_viField);
    _fields.saveState(w);
    // Preserve the original little-endian 64-bit field without wide JS ints.
    w.int32(_flashStatusLow);
    w.int32(_flashStatusHigh);
    w.int64(scanline);
    w.int64(spPc);
    w.int64(audioCycles);
  }

  void loadState(StateReader s) {
    s.section('bus');
    s.bytesInto(ram);
    s.bytesInto(sp);
    s.bytesInto(pif);
    for (final file in _registerFiles) {
      s.intsInto(file);
    }
    for (final entry in tlb) {
      s.intsInto(entry);
    }
    final backup = s.bytes();
    if (sram case final sram?) {
      if (backup.length != sram.data.length) {
        throw const StateMismatch('different backup memory size');
      }
      sram.data.setAll(0, backup);
    }
    s.bytesInto(cartSram);
    s.bytesInto(flash);
    s.bytesInto(_flashBuffer);
    _flashActive = s.boolean();
    _flashMode = s.int32();
    _flashPage = s.int32();
    _viField = s.int32();
    _fields.loadState(s);
    _flashStatusLow = s.int32().mask32;
    _flashStatusHigh = s.int32().mask32;
    scanline = s.int64();
    spPc = s.int64();
    audioCycles = s.int64();
    taskPending = false;
  }

  void interrupt(int mask) => mi[2] |= mask;

  void writeTlb(int index, List<int> cp) {
    tlb[index].setAll(0, [cp[10], cp[2], cp[3], cp[5]]);
  }

  void readTlb(int index, List<int> cp) {
    final e = tlb[index];
    cp[10] = e[0];
    cp[2] = e[1];
    cp[3] = e[2];
    cp[5] = e[3];
  }

  int probeTlb(int addr) {
    for (var i = 0; i < 32; i++) {
      final e = tlb[i], mask = e[3] | 0x1fff;
      if ((addr & ~mask) == (e[0] & ~mask) &&
          ((e[1] & e[2].mask1) != 0 || addr.mask8 == e[0].mask8)) {
        return i;
      }
    }
    return 0x80000000;
  }

  int physical(int address, {bool write = false}) {
    final a = address.mask32;
    if (a >= 0x80000000 && a < 0xc0000000) return a & 0x1fffffff;
    // the other segments are mapped by the TLB
    for (final e in tlb) {
      final mask = e[3] | 0x1fff;
      if ((a & ~mask) != (e[0] & ~mask)) continue;
      final page = (mask + 1) ~/ 2;
      final lo = (a & page) != 0 ? e[2] : e[1];
      if (!lo.bit1) throw N64AddressFault(a, write);
      if (write && !lo.bit2) throw N64AddressFault(a, write, modified: true);
      return lo.shr6.shl12 & ~(page - 1) | a & (page - 1);
    }
    throw N64AddressFault(a, write, refill: true);
  }

  Uint32List? registers(int a) => switch (a & 0xfff00000) {
        0x03f00000 => rdram,
        0x04000000 => spRegs,
        0x04100000 => dp,
        0x04300000 => mi,
        0x04400000 => vi,
        0x04500000 => ai,
        0x04600000 => pi,
        0x04700000 => ri,
        0x04800000 => si,
        _ => null,
      };
  int registerIndex(int a) => a.mask16 ~/ 4;
  int read8(int address) {
    final a = physical(address);
    if (a < ram.length) {
      touchRdram(a, 1);
      return ram[a];
    }
    if (a >= 0x04000000 && a < 0x04002000) return sp[a - 0x04000000];
    if (a >= 0x1fc007c0 && a < 0x1fc00800) return pif[a - 0x1fc007c0];
    if (a >= 0x10000000 && a - 0x10000000 < rom.length) {
      return rom[a - 0x10000000];
    }
    if (_flashActive && a >= 0x08000000 && a < 0x08020000) {
      return _flashMode == 0xf0
          ? _flashRead((a - 0x08000000) & 0x1ffff)
          : _flashStatusByte(a);
    }
    if (a >= 0x08000000 && a - 0x08000000 < cartSram.length) {
      return _sramRead(a - 0x08000000);
    }
    // 64DD registers / IPL rom: not connected (games probe for the drive).
    // the open PI bus returns the low 16 bits of each halfword's address
    if (a >= 0x05000000 && a < 0x08000000) {
      final half = a & 0xfffe;
      return a.isEven ? half.shr8 : half.mask8;
    }
    // RDRAM address space beyond the installed memory (games probe its size)
    if (a >= ram.length && a < 0x03f00000) return 0;
    if (a & ~3 == 0x04080000) return spPc.shr((3 - a.mask2) * 8).mask8;
    final regs = registers(a), index = registerIndex(a);
    if (regs != null && index < regs.length) {
      var value = regs[index];
      if (regs == vi && index == 4) value = (scanline * 2) | (vi[0] & 0x40 != 0 ? _viField : 0);
      // PI_STATUS bit 3: the PI interrupt is pending
      if (regs == pi && index == 4) value = (mi[2] & 16) != 0 ? 8 : 0;
      if (regs == spRegs && index == 7) {
        value = spRegs[7];
        spRegs[7] = 1;
      }
      return value.shr((3 - a.mask2) * 8).mask8;
    }
    throw UnsupportedError('N64 bus read 0x${a.hex}');
  }

  // Instruction fetches overwhelmingly use direct-mapped RDRAM. Keep the
  // mapped and device paths in read() so TLB faults and MMIO stay unchanged.
  @pragma('vm:prefer-inline')
  int fetch(int address) {
    final a = address.mask32;
    if (a >= 0x80000000 && a < 0xc0000000) {
      final physicalAddress = a & 0x1fffffff;
      if (physicalAddress + 4 <= ram.length) {
        touchRdram(physicalAddress, 4);
        return ramData.getUint32(physicalAddress);
      }
    }
    return read(address, 4);
  }

  int read(int address, int size) {
    final a = physical(address);
    if (a + size <= ram.length) {
      touchRdram(a, size);
      if (size == 4) return ramData.getUint32(a);
      if (size == 2) return ramData.getUint16(a);
      if (size == 1) return ram[a];
    }
    if (size == 4 && a == 0x04080000) return spPc;
    if (size == 4 && a.mask2 == 0 && a >= 0x04040000) {
      final regs = registers(a), index = registerIndex(a);
      if (regs != null && index < regs.length) {
        if (regs == vi && index == 4) return (scanline * 2) | (vi[0] & 0x40 != 0 ? _viField : 0);
        if (regs == pi && index == 4) return (mi[2] & 16) != 0 ? 8 : 0;
        if (regs == spRegs && index == 7) {
          final old = spRegs[7];
          spRegs[7] = 1;
          return old;
        }
        return regs[index];
      }
    }
    var v = 0;
    for (var i = 0; i < size; i++) {
      v = v.shl8 | read8(address + i);
    }
    return v;
  }

  /// an 8-byte read; direct-mapped RDRAM takes the same fast path as fetch,
  /// anything else reads as the two 4-byte halves
  int read64(int address) {
    final a = address.mask32;
    if (a >= 0x80000000 && a < 0xc0000000) {
      final p = a & 0x1fffffff;
      if (p + 8 <= ram.length) {
        touchRdram(p, 8);
        return ramData.getUint32(p) << 32 | ramData.getUint32(p + 4);
      }
    }
    return read(address, 4) << 32 | read(address + 4, 4);
  }

  /// an 8-byte write; direct-mapped RDRAM takes a fast path, anything else
  /// writes as the two 4-byte halves
  void write64(int address, int value) {
    final a = address.mask32;
    if (a >= 0x80000000 && a < 0xc0000000) {
      final p = a & 0x1fffffff;
      if (p + 8 <= ram.length) {
        touchRdram(p, 8);
        ramData.setUint32(p, value >>> 32);
        ramData.setUint32(p + 4, value & 0xffffffff);
        return;
      }
    }
    write(address, value >>> 32, 4);
    write(address + 4, value.rel32, 4);
  }

  int ramRead(int address, int size) {
    final a = address & 0x7fffff;
    touchRdram(a, size);
    if (size == 4) return ramData.getUint32(a);
    if (size == 2) return ramData.getUint16(a);
    if (size == 1) return ram[a];
    throw ArgumentError('RAM access size $size');
  }

  void ramWrite(int address, int value, int size) {
    final a = address & 0x7fffff;
    touchRdram(a, size);
    if (size == 4) {
      ramData.setUint32(a, value);
      return;
    }
    if (size == 2) {
      ramData.setUint16(a, value);
      return;
    }
    if (size == 1) {
      ram[a] = value;
      return;
    }
    throw ArgumentError('RAM access size $size');
  }

  void write8(int address, int value) {
    final a = physical(address, write: true);
    if (a < ram.length) {
      touchRdram(a, 1);
      ram[a] = value;
      return;
    }
    if (a >= 0x04000000 && a < 0x04002000) {
      sp[a - 0x04000000] = value;
      return;
    }
    if (a >= 0x1fc007c0 && a < 0x1fc00800) {
      pif[a - 0x1fc007c0] = value;
      return;
    }
    if (a >= 0x08000000 && a - 0x08000000 < cartSram.length) {
      _sramWrite(a - 0x08000000, value);
      return;
    }
    if (a >= 0x05000000 && a < 0x08000000) return; // 64DD: not connected
    if (a >= ram.length && a < 0x03f00000) return; // beyond installed RDRAM
    final regs = registers(a);
    if (regs != null) {
      final base = address & ~3, shift = (3 - a.mask2) * 8;
      write(base, read(base, 4) & ~(255 << shift) | value.mask8.shl(shift), 4);
      return;
    }
    throw UnsupportedError('N64 bus byte write 0x${a.hex}');
  }

  void write(int address, int value, int size) {
    final a = physical(address, write: true);
    if (a + size <= ram.length) {
      ramWrite(a, value, size);
      return;
    }
    if (a >= 0x04000000 && a + size <= 0x04002000) {
      for (var i = 0; i < size; i++) {
        sp[a - 0x04000000 + i] = value.shr((size - i - 1) * 8);
      }
      return;
    }
    if (_flashActive && size == 4 && a == 0x08000000 && _flashMode == 0xd2) {
      _flashStatusHigh = _flashStatusLow = 0;
      return;
    }
    if (size == 4 && a == 0x08010000) {
      _flashCommand(value);
      return;
    }
    if (size == 4 && a % 4 == 0) {
      if (a == 0x04080000) {
        spPc = value & 0xffc;
        return;
      }
      final regs = registers(a), index = registerIndex(a);
      if (regs != null && index < regs.length) {
        if (regs == mi) {
          if (index == 0) {
            mi[0] = value.mask7;
            if (value.bit11) mi[2] &= ~32;
          }
          if (index == 3) {
            for (var i = 0; i < 6; i++) {
              if ((value & (1 << (i * 2))) != 0) mi[3] &= ~(1 << i);
              if ((value & (2 << (i * 2))) != 0) mi[3] |= 1 << i;
            }
          }
          return;
        }
        if (regs == vi && index == 4) {
          mi[2] &= ~8;
          return;
        }
        if (regs == pi && index == 4) {
          if (value.bit1) mi[2] &= ~16;
          pi[4] = 0;
          return;
        }
        if (regs == si && index == 6) {
          mi[2] &= ~2;
          si[6] = 0;
          return;
        }
        if (regs == ai && index == 3) {
          mi[2] &= ~4;
          return;
        }
        if (regs == spRegs && index == 7) {
          spRegs[7] = 0;
          return;
        }
        if (regs == spRegs && index == 4) {
          var status = spRegs[4];
          if (value.bit0) status &= ~1;
          if (value.bit1) status |= 1;
          if (value.bit2) status &= ~2;
          if (value.bit3) mi[2] &= ~1;
          if (value.bit4) mi[2] |= 1;
          for (var i = 0; i < 10; i++) {
            final bit = i < 2 ? 5 + i : 7 + i - 2;
            if ((value & (1 << (5 + i * 2))) != 0) status &= ~(1 << bit);
            if ((value & (2 << (5 + i * 2))) != 0) status |= 1 << bit;
          }
          spRegs[4] = status;
          if (!status.bit0 && onTask != null) {
            taskPending = false;
            onTask!();
            if (!taskPending) completeTask();
          }
          return;
        }
        if (regs == dp && index == 3) {
          for (var i = 0; i < 3; i++) {
            if ((value & (1 << (i * 2))) != 0) dp[3] &= ~(1 << i);
            if ((value & (2 << (i * 2))) != 0) dp[3] |= 1 << i;
          }
          return;
        }
        // the SP DMA starts from the written addresses, while the registers
        // read the current addresses, which only a DMA changes
        if (regs == spRegs && index < 2) {
          _spNext[index] = value;
          return;
        }
        if (regs == vi && index == 0 && (regs[index] ^ value) & 0x43 != 0) {
          _fields.reset();
        }
        regs[index] = value;
        if (regs == spRegs && (index == 2 || index == 3)) {
          _spDma(value, index == 2);
        }
        if (regs == pi) {
          // bit 0 of the addresses is fixed to 0, the lengths read as 0x7f
          if (index == 0) pi[0] = value & 0xfffffe;
          if (index == 1) pi[1] = value & 0xfffffffe;
          if (index == 2 || index == 3) {
            _piDma(value, index == 3);
            pi[2] = pi[3] = 0x7f;
          }
        }
        if (regs == si && (index == 1 || index == 4)) {
          final dram = si[0] & 0x7fffff;
          if (dram + 64 > ram.length) throw StateError('SI DMA outside RDRAM');
          touchRdram(dram, 64);
          if (index == 4) {
            pif.setBytes(0, ram, dram, 64);
            _pifCommands();
          } else {
            _pifCommands(); // A repeated SI read polls the cached controller command again.
            ram.setRange(dram, dram + 64, pif);
          }
          si[6] = 0x1000;
          interrupt(2);
        }
        if (regs == dp && index == 0) dp[2] = value;
        if (regs == dp && index == 1) {
          onDp?.call(dp[2], value);
          dp[2] = value;
        }
        if (regs == ai && index == 1 && value != 0) _audio(value);
        return;
      }
    }
    for (var i = 0; i < size; i++) {
      write8(address + i, value.shr((size - i - 1) * 8));
    }
  }

  void _spDma(int value, bool intoSp) {
    final length = (value.mask12 | 7) + 1, count = value.shr12.mask8 + 1;
    // RAM is accessed in 8 bytes, so the skip ignores its low 3 bits
    final skip = value.shr20.mask12 & ~7;
    var mem = _spNext[0] & 0x1ff8, dram = _spNext[1] & 0x7ffff8;
    final bank = mem & 0x1000;
    for (var row = 0; row < count; row++) {
      touchRdram(dram, length);
      for (var i = 0; i < length; i++) {
        final target = bank | (mem + i).mask12;
        if (dram + i >= ram.length) throw StateError('SP DMA outside RDRAM');
        if (intoSp) {
          sp[target] = ram[dram + i];
        } else {
          ram[dram + i] = sp[target];
        }
      }
      mem = bank | (mem + length).mask12;
      dram += length + skip;
    }
    spRegs[0] = mem;
    spRegs[1] = dram - skip;
    // the length counts down past 0 and the count reaches 0
    spRegs[2] = spRegs[3] = skip.shl20 | 0xff8;
  }

  void _piDma(int value, bool intoRam) {
    final length = value.mask24 + 1, dram = pi[0] & 0x7ffffe;
    final cart = pi[1] & 0x1ffffffe;
    if (dram + length > ram.length) throw StateError('PI DMA outside RDRAM');
    touchRdram(dram, length);
    if (cart >= 0x10000000 &&
        intoRam &&
        cart - 0x10000000 + length <= rom.length) {
      _piRomDma(dram, cart, length);
      interrupt(16);
      return;
    } else if (_flashActive && cart >= 0x08000000 && cart < 0x08020000) {
      for (var i = 0; i < length; i++) {
        if (intoRam) {
          ram[dram + i] = _flashMode == 0xf0
              ? _flashRead(((cart - 0x08000000) * 2 + i) & 0x1ffff)
              : _flashStatusByte(i);
        } else if (_flashMode == 0xb4 && i < 128) {
          _flashBuffer[i] = ram[dram + i];
        }
      }
    } else if (cart >= 0x08000000 &&
        cart - 0x08000000 + length <= cartSram.length) {
      // cartridge SRAM (32KiB, domain 2)
      final offset = cart - 0x08000000;
      for (var i = 0; i < length; i++) {
        if (intoRam) {
          ram[dram + i] = _sramRead(offset + i);
        } else {
          _sramWrite(offset + i, ram[dram + i]);
        }
      }
    } else if (cart >= 0x05000000 && cart < 0x10000000) {
      // 64DD / unconnected cartridge domains read as zero
      if (intoRam) ram.fillRange(dram, dram + length, 0);
    } else {
      throw UnsupportedError('PI DMA cartridge address 0x${cart.hex}');
    }
    pi[0] = dram + length;
    pi[1] = cart + length;
    pi[4] = 0;
    interrupt(16);
  }

  // ROM to RAM in blocks of up to 128 bytes, which do not cross a 2KiB RAM
  // page. The first block counts its length from the 8-byte aligned RAM
  // address, so a misaligned destination loses as many bytes at its end, and
  // the RAM address is rounded up to 8 bytes after it. The PI bus reads
  // halfwords, so the later blocks of odd length write one more byte.
  void _piRomDma(int dram, int cart, int length) {
    void copy(int to, int from, int n) {
      final end = min(n, rom.length - from);
      // setRange is slow for wasm_allocated arrays.
      if (end > 0) ram.setBytes(to, rom, from, end);
    }

    var rom0 = cart - 0x10000000;
    final misalign = dram & 7;
    final fill = min(length, min(128 - misalign, 0x800 - dram.mask11));
    if (fill > misalign) copy(dram, rom0, fill - misalign);
    rom0 += fill;
    var rest = length - fill;
    var to = (dram - misalign + fill + 7) & ~7;
    var odd = fill.isOdd;

    while (rest > 0) {
      final block = min(rest, min(128, 0x800 - to.mask11));
      final n = min((block + 1) & ~1, ram.length - to);
      copy(to, rom0, n);
      to += block.isOdd ? block + 1 : block;
      rom0 += block;
      rest -= block;
      odd = block.isOdd;
    }

    // the copies may run a few bytes past the length after a misaligned
    // start or an odd block
    pi[0] = to & 0xfffffe;
    pi[1] = (0x10000000 + rom0 + (odd ? 1 : 0)) & 0xfffffffe;
    pi[4] = 0;
  }

  void _audio(int length) {
    final start = ai[0] & 0x7ffff8, bytes = length & 0x3fff8;
    if (start + bytes > ram.length) throw StateError('AI DMA outside RDRAM');
    final rate = (48681812 ~/ (ai[4] + 1)).clamp(8000, 96000);
    final samples = Float32List(bytes ~/ 2);
    for (var i = 0; i < samples.length; i++) {
      samples[i] = ramRead(start + i * 2, 2).rel16 / 32768;
    }
    onAudio?.call(AudioBuffer(rate, 2, samples));
    ai[3] |= 0x40000000;
    audioCycles += (bytes ~/ 4 * 93750000) ~/ rate;
  }

  void tick(int clocks) {
    if (audioCycles > 0) {
      audioCycles -= clocks;
      if (audioCycles <= 0) {
        ai[1] = 0;
        ai[3] = 0;
        interrupt(4);
      }
    }
  }

  void _pifCommands() {
    if ((pif[63] & 0x30) != 0) {
      pif[63] = 0x80;
      return;
    }
    var channel = 0, pos = 0;
    while (pos < 63) {
      final tx = pif[pos];
      if (tx == 0xfe) break;
      if (tx == 0xff || tx == 0xfd) {
        pos++;
        continue;
      }
      if (tx == 0) {
        channel++;
        pos++;
        continue;
      }
      if (pos + 2 >= 63) break;
      final rx = pif[pos + 1].mask6, send = tx.mask6;
      final response = pos + 2 + send;
      if (send == 0 || response + rx > 63) break;
      final command = pif[pos + 2];
      bool connected = false;
      if (channel < 4 && channel == 0) {
        connected = true;
        if ((command == 0 || command == 255) && rx >= 3) {
          pif[response] = 5;
          pif[response + 1] = 0;
          pif[response + 2] = 0;
        } else if (command == 1 && rx >= 4) {
          var bits = 0;
          for (final (button, bit) in _padBits) {
            if (pad.isPressed(channel, button)) bits |= bit;
          }
          pif[response] = bits.shr8;
          pif[response + 1] = bits;
          // the stick reports +x to the right and +y upwards, within +-80.
          // either stick of the GUI drives it, and the left one has priority
          var x = pad.axis(channel, PadAxis.leftX);
          var y = pad.axis(channel, PadAxis.leftY);
          if (x == 0 && y == 0) {
            x = pad.axis(channel, PadAxis.rightX);
            y = pad.axis(channel, PadAxis.rightY);
          }
          pif[response + 2] = (x * 80).round();
          pif[response + 3] = (-y * 80).round();
        }
      } else if (channel == 4 && sram != null) {
        connected = true;
        if ((command == 0 || command == 255) && rx >= 3) {
          pif[response] = 0;
          pif[response + 1] = 0x80;
          pif[response + 2] = 0;
        } else if (command == 4 && rx >= 8 && send >= 2) {
          final offset = pif[pos + 3] * 8;
          for (var i = 0; i < 8; i++) {
            pif[response + i] = sram!.read8(offset + i);
          }
        } else if (command == 5 && send >= 10 && rx >= 1) {
          final offset = pif[pos + 3] * 8;
          for (var i = 0; i < 8; i++) {
            sram!.write8(offset + i, pif[pos + 4 + i]);
          }
          pif[response] = 0;
        }
      }
      if (!connected) pif[pos + 1] |= 0x80;
      pos = response + rx;
      channel++;
    }
    pif[63] = 0;
  }

  // the buttons in the bits of the controller status word
  static const _padBits = [
    (PadButton('A'), 0x8000),
    (PadButton('B'), 0x4000),
    (PadButton('Z'), 0x2000),
    (PadButton('Start'), 0x1000),
    (PadButton.up, 0x800),
    (PadButton.down, 0x400),
    (PadButton.left, 0x200),
    (PadButton.right, 0x100),
    (PadButton('L'), 0x20),
    (PadButton('R'), 0x10),
    (PadButton('C-up'), 8),
    (PadButton('C-down'), 4),
    (PadButton('C-left'), 2),
    (PadButton('C-right'), 1),
  ];

  void reset() {
    taskPending = false;
    _flashActive = false;
    _flashMode = _flashPage = 0;
    _flashStatusHigh = _flashStatusLow = 0;
    _flashBuffer.fillRange(0, 128, 0);
    ram.fillRange(0, ram.length, 0);
    sp.fillRange(0, sp.length, 0);
    pif.fillRange(0, 64, 0);
    for (final regs in [vi, pi, ai, ri, rdram, si, spRegs, dp, mi]) {
      regs.fillRange(0, regs.length, 0);
    }
    // the entries point to an unmapped segment, so that no address matches
    // them until software writes the TLB
    for (var i = 0; i < tlb.length; i++) {
      tlb[i].fillRange(0, 4, 0);
      tlb[i][0] = 0x80000000 + i * 0x2000;
    }
    scanline = 0;
    _viField = 0;
    _fields.reset();
    spPc = 0;
    _spNext.fillRange(0, 2, 0);
    audioCycles = 0;
    mi[1] = 0x02020102;
    spRegs[4] = 1;
    pi[2] = pi[3] = 0x7f;
  }

  // 5-bit to 8-bit expansion: v << 3 | v >> 2.
  static final _expand5 =
      Uint8List.fromList([for (var v = 0; v < 32; v++) v << 3 | v >> 2]);

  /// Latches the completed field before the next field changes VI registers.
  void finishVideoField() {
    if (vi[0] & 0x40 != 0) {
      _readImage(completed: true);
      _viField ^= 1;
    } else {
      _viField = 0;
      _fields.reset();
    }
  }

  /// Returns the RDRAM byte range (start, size) currently scanned out by VI,
  /// or null when video output is inactive.
  (int, int)? videoOutputRange() {
    final interlaced = vi[0] & 0x40 != 0;
    final mode = vi[0].mask2;
    final stride = vi[2].mask12;
    final hStart = vi[9].shr16.mask10;
    final hEnd = vi[9].mask10;
    final vStart = vi[10].shr16.mask10;
    final vEnd = vi[10].mask10;
    final width = (hEnd - hStart) * vi[12].mask12 ~/ 1024;
    final height = interlaced
        ? (vEnd - vStart) ~/ 2
        : (vEnd - vStart) * vi[13].mask12 ~/ 2048;
    if (mode < 2 ||
        stride == 0 ||
        width <= 0 ||
        height <= 0 ||
        width > 640 ||
        height > 576) {
      return null;
    }
    final origin = vi[1].mask24;
    final size = mode == 2 ? 2 : 4;
    final lastSourceY = interlaced
        ? ((height - 1) * vi[13].mask12 + (vi[13] >> 16 & 0xfff)) ~/ 1024
        : height - 1;
    final sourceWidth = width < stride ? width : stride;
    return (origin, (lastSourceY * stride + sourceWidth) * size);
  }

  /// VI raw scanout, with alternating fields but without video filtering.
  ImageBuffer image() => vi[0] & 0x40 != 0 && _fields.hasImage
      ? _fields.image!
      : _readImage() ?? _fields.image!;

  /// The picture to show.
  ImageBuffer picture() {
    final shown = vi[0] & 0x40 != 0 ? _fields.picture : null;
    return shown ?? _readImage() ?? _fields.image!;
  }

  /// Reads the VI scanout. An interlaced field goes to the field output and
  /// the result is null; any other picture is returned.
  ImageBuffer? _readImage({bool completed = false}) {
    final interlaced = vi[0] & 0x40 != 0;
    final mode = vi[0].mask2;
    final stride = vi[2].mask12;
    final hStart = vi[9].shr16.mask10;
    final hEnd = vi[9].mask10;
    final vStart = vi[10].shr16.mask10;
    final vEnd = vi[10].mask10;
    final width = (hEnd - hStart) * vi[12].mask12 ~/ 1024;
    final height = interlaced
        ? (vEnd - vStart) ~/ 2
        : (vEnd - vStart) * vi[13].mask12 ~/ 2048;
    if (mode < 2 ||
        stride == 0 ||
        width <= 0 ||
        height <= 0 ||
        width > 640 ||
        height > 576) {
      _fields.reset();
      return ImageBuffer(320, 240, hostWords(320 * 240));
    }
    final output = interlaced
        ? _fields.beginField(
            width, height, ((hEnd - hStart) ~/ 2).clamp(1, 4096), height)
        : hostWords(width * height);
    final origin = vi[1].mask24;
    final size = mode == 2 ? 2 : 4;
    // ByteData reads are faster than byte reads, above all on the RDRAM of
    // the Web JIT
    final data = ramData, expand = _expand5, limit = ram.length - size;
    final lastSourceY = interlaced
        ? ((height - 1) * vi[13].mask12 + (vi[13] >> 16 & 0xfff)) ~/ 1024
        : height - 1;
    final sourceWidth = width < stride ? width : stride;
    touchRdram(origin, (lastSourceY * stride + sourceWidth) * size);
    // x is visible while it is inside the stride and the pixel is in RDRAM.
    for (var y = 0; y < height; y++) {
      final sourceY = interlaced
          ? (y * vi[13].mask12 + (vi[13] >> 16 & 0xfff)) ~/ 1024
          : y;
      final row = origin + sourceY * stride * size, out = y * width;
      var end = width < stride ? width : stride;
      final room = limit - row;
      if (room < 0) {
        end = 0;
      } else if ((end - 1) * size > room) {
        end = room ~/ size + 1;
      }
      // a field plane is reused, so the pixels that are not read are cleared
      if (interlaced && end < width) output.fillRange(out + end, out + width, 0);
      if (size == 2) {
        for (var x = 0, source = row; x < end; x++, source += 2) {
          final color = data.getUint16(source);
          output[out + x] = 0xff000000 |
              expand[color >> 11 & 31] |
              expand[color >> 6 & 31] << 8 |
              expand[color >> 1 & 31] << 16;
        }
      } else {
        for (var x = 0, source = row; x < end; x++, source += 4) {
          output[out + x] =
              0xff000000 | data.getUint32(source, Endian.little) & 0xffffff;
        }
      }
    }
    if (!interlaced) {
      _fields.reset();
      return ImageBuffer(width, height, output);
    }
    if (completed) {
      _fields.commitField(_viField);
    } else {
      _fields.publishRawField(_viField);
    }
    return null;
  }
}
