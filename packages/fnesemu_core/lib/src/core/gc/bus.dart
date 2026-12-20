import 'dart:typed_data';

import '../../util/int.dart';
import '../../util/bytedata.dart';

/// A memory-mapped register block of the hardware at 0x0c000000.
/// [offset] is relative to the start of the block; [size] is 1, 2 or 4.
abstract class GcDevice {
  int read(int offset, int size);
  void write(int offset, int size, int value);
}

/// A register block of 32-bit registers. A byte or halfword access reads
/// a part of the word; a narrow write merges into the current value.
abstract class GcWordDevice implements GcDevice {
  int readWord(int offset);
  void writeWord(int offset, int value);

  @override
  int read(int offset, int size) {
    if (size == 4) return readWord(offset);
    final shift = (4 - size - (offset.mask2)) * 8;
    return readWord(offset & ~3) >> shift & (1 << size * 8) - 1;
  }

  @override
  void write(int offset, int size, int value) {
    if (size == 4) return writeWord(offset, value);
    final shift = (4 - size - (offset.mask2)) * 8, mask = (1 << size * 8) - 1;
    writeWord(offset & ~3,
        readWord(offset & ~3) & ~(mask << shift) | (value & mask) << shift);
  }
}

/// A register block of 16-bit registers. A word access reads or writes
/// two registers, the one at the lower address in the high half.
abstract class GcHalfDevice implements GcDevice {
  int readHalf(int offset);
  void writeHalf(int offset, int value);

  @override
  int read(int offset, int size) => switch (size) {
        4 => readHalf(offset) << 16 | readHalf(offset + 2),
        2 => readHalf(offset),
        _ => (readHalf(offset & ~1) >> (offset & 1 == 0 ? 8 : 0)).mask8,
      };

  @override
  void write(int offset, int size, int value) {
    switch (size) {
      case 4:
        writeHalf(offset, (value >> 16).mask16);
        writeHalf(offset + 2, value.mask16);
      case 2:
        writeHalf(offset, value);
      default:
        final old = readHalf(offset & ~1);
        writeHalf(offset & ~1, !offset.bit0
            ? old.mask8 | (value.mask8) << 8
            : old & 0xff00 | value.mask8);
    }
  }
}

/// Reads as zero and ignores writes, counting the accesses so that missing
/// hardware shows up in the debugger.
class GcUnmapped implements GcDevice {
  final String name;
  final accesses = <int, int>{};
  GcUnmapped(this.name);

  @override
  int read(int offset, int size) {
    accesses[offset] = (accesses[offset] ?? 0) + 1;
    return 0;
  }

  @override
  void write(int offset, int size, int value) {
    accesses[offset] = (accesses[offset] ?? 0) + 1;
  }
}

/// The physical address space of the console: 24 MiB of main memory at 0,
/// the hardware registers at 0x0c000000 and the 16 KiB of locked L1 cache
/// at 0xe0000000. Values are big-endian. Addresses passed here are
/// physical; the CPU translates effective addresses with its BATs first.
class GcBus {
  static const ramSize = 0x1800000;
  static const lockedCacheBase = 0xe0000000, lockedCacheSize = 0x4000;

  /// Main memory; a recompiler passes its own guest allocation, which its
  /// compiled code accesses directly.
  final Uint8List ram;
  final ByteData _ram;
  final lockedCache = Uint8List(lockedCacheSize);
  late final ByteData _locked = lockedCache.buffer.asByteData();

  GcBus({Uint8List? ram}) : this._(ram ?? Uint8List(ramSize));

  GcBus._(this.ram) : _ram = ByteData.sublistView(ram) {
    if (ram.length != ramSize) throw ArgumentError.value(ram.length, 'ram');
  }

  /// The register blocks by 1 KiB page of 0x0c000000..0x0c00ffff.
  final _devices = List<GcDevice>.generate(64, (i) => GcUnmapped('io$i'));

  /// Accesses outside every mapped range, by address.
  final unmapped = <int, int>{};

  /// The CPU window of the embedded frame buffer at 0x08000000..0x08ffffff
  /// (YAGCD: bits 2-11 select x, bits 12-21 y, bit 22 the depth), or null.
  GcDevice? efb;

  /// Maps the register block at [base] (a multiple of 0x400 in
  /// 0x0c000000..0x0c00ffff) covering [pages] pages of 1 KiB.
  void map(int base, GcDevice device, {int pages = 1}) {
    final first = (base >> 10).mask6;
    for (var i = 0; i < pages; i++) {
      _devices[first + i] = device;
    }
  }

  void reset() {
    ram.fillRange(0, ram.length, 0);
    lockedCache.fillRange(0, lockedCache.length, 0);
    unmapped.clear();
  }

  @pragma('vm:prefer-inline')
  int read8(int pa) => pa < ramSize ? ram[pa] : _read(pa, 1);

  @pragma('vm:prefer-inline')
  int read16(int pa) => pa < ramSize - 1 ? _ram.getUint16BE(pa) : _read(pa, 2);

  @pragma('vm:prefer-inline')
  int read32(int pa) => pa < ramSize - 3 ? _ram.getUint32BE(pa) : _read(pa, 4);

  @pragma('vm:prefer-inline')
  void write8(int pa, int value) {
    if (pa < ramSize) {
      ram[pa] = value;
    } else {
      _write(pa, 1, value.mask8);
    }
  }

  @pragma('vm:prefer-inline')
  void write16(int pa, int value) {
    if (pa < ramSize - 1) {
      _ram.setUint16BE(pa, value);
    } else {
      _write(pa, 2, value.mask16);
    }
  }

  @pragma('vm:prefer-inline')
  void write32(int pa, int value) {
    if (pa < ramSize - 3) {
      _ram.setUint32BE(pa, value);
    } else {
      _write(pa, 4, value.mask32);
    }
  }

  int _read(int pa, int size) {
    if (pa >= 0x0c000000 && pa < 0x0c010000) {
      return _devices[(pa >> 10).mask6].read(pa.mask10, size);
    }
    final efb = this.efb;
    if (efb != null && pa >> 24 == 0x08) {
      return efb.read(pa.mask24, size);
    }
    final locked = pa - lockedCacheBase;
    if (locked >= 0 && locked <= lockedCacheSize - size) {
      return switch (size) {
        1 => lockedCache[locked],
        2 => _locked.getUint16BE(locked),
        _ => _locked.getUint32BE(locked),
      };
    }
    unmapped[pa] = (unmapped[pa] ?? 0) + 1;
    return 0;
  }

  void _write(int pa, int size, int value) {
    if (pa >= 0x0c000000 && pa < 0x0c010000) {
      _devices[(pa >> 10).mask6].write(pa.mask10, size, value);
      return;
    }
    final efb = this.efb;
    if (efb != null && pa >> 24 == 0x08) {
      efb.write(pa.mask24, size, value);
      return;
    }
    final locked = pa - lockedCacheBase;
    if (locked >= 0 && locked <= lockedCacheSize - size) {
      switch (size) {
        case 1:
          lockedCache[locked] = value;
        case 2:
          _locked.setUint16BE(locked, value);
        default:
          _locked.setUint32BE(locked, value);
      }
      return;
    }
    unmapped[pa] = (unmapped[pa] ?? 0) + 1;
  }
}
