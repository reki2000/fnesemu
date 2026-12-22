import 'dart:typed_data';

import '../../util/int.dart';
import 'r5900/tlb.dart';
import '../../util/bytedata.dart';
import '../../util/uint32list.dart';

/// Device registers in the 0x10000000..0x1fffffff range.
abstract class IoPort {
  bool handles(int address);

  /// reads a register of [size] bytes (4 for the usual word access)
  int read(int address, int size);

  /// returns false for an address without a register
  bool write(int address, int size, int value);
}

/// Physical memory map of the EE as seen by the R5900.
///
/// Only main memory, the scratchpad and the boot ROM are mapped. The TLB is
/// not implemented yet: user and mapped segments are treated as physical
/// addresses. Accesses to anything else read as zero and are counted in
/// [unmappedAccesses].
class Ps2Bus {
  static const ramSize = 32 * 1024 * 1024;
  static const biosBase = 0x1fc00000;
  static const biosSize = 4 * 1024 * 1024;
  static const scratchBase = 0x70000000;
  static const scratchSize = 16 * 1024;

  final Uint8List ram;
  final Uint8List bios;
  final Uint8List scratch;
  final ByteData _ram, _bios, _scratch;

  // Aligned views of the three memories. The accessors below read and
  // write through them when the page tables resolve the address and the
  // address is aligned, which is much cheaper than the ByteData getters
  // and setters of the full path (see tool/dart_aot_tips.md).
  final Uint16List _ram16, _bios16, _scratch16;
  final Uint32List _ram32, _bios32, _scratch32;
  final Int64List _ram64, _bios64, _scratch64;

  IoPort? io;

  /// the TLB used for mapped segments, or null to map them to themselves
  Tlb? _tlb;

  Tlb? get tlb => _tlb;

  set tlb(Tlb? value) {
    _tlb = value;
    value?.onChange = _clearPages;
    _clearPages();
  }

  // Direct tables of the 4 KiB virtual pages that reach memory, for reads
  // and for writes. An entry is 0 when the page takes the full path, else
  // 1 + the offset of the page in [_ram], or in [_scratch] or [_bios] when
  // [_scratchPages] or [_biosPages] is added. They hold the result of the
  // TLB, so a TLB change clears them.
  static const _pageCount = 1 << 20;
  static const _scratchPages = 0x10000000, _biosPages = 0x20000000;
  final _readPages = Uint32List(_pageCount);
  final _writePages = Uint32List(_pageCount);
  final _filled = Uint32List(4096);
  int _filledCount = 0;

  int _fetchEpoch = 0;

  /// bumped whenever the page tables are cleared, so a code page cached
  /// by the CPU can tell that it went stale
  int get fetchEpoch => _fetchEpoch;

  void _clearPages() {
    _fetchEpoch++;
    if (_filledCount > _filled.length) {
      _readPages.fillRange(0, _pageCount, 0);
      _writePages.fillRange(0, _pageCount, 0);
    } else {
      for (var i = 0; i < _filledCount; i++) {
        final page = _filled[i];
        _readPages[page] = 0;
        _writePages[page] = 0;
      }
    }
    _filledCount = 0;
  }

  /// records the page of [vaddr] after the full path found [region]
  void _remember(int vaddr, ByteData region, bool write) {
    final page = (vaddr >> 12) & (_pageCount - 1);
    final base = _offset & ~0xfff;
    final entry = 1 +
        (identical(region, _ram)
            ? base
            : identical(region, _scratch)
                ? _scratchPages + base
                : _biosPages + base);
    (write ? _writePages : _readPages)[page] = entry;
    if (_filledCount < _filled.length) _filled[_filledCount] = page;
    _filledCount++;
  }

  /// the memory of a page entry, with [_offset] set for [vaddr]
  ByteData _paged(int entry, int vaddr) {
    final o = entry - 1;
    if (o < _scratchPages) {
      _offset = o + (vaddr.mask12);
      return _ram;
    }
    if (o < _biosPages) {
      _offset = o - _scratchPages + (vaddr.mask12);
      return _scratch;
    }
    _offset = o - _biosPages + (vaddr.mask12);
    return _bios;
  }

  static const codePageShift = 14;

  /// The pages of main memory whose code compiled blocks hold without
  /// comparing it at their entry: 1 for such a page. A write to one calls
  /// [onCodeWrite] with its address in main memory.
  final codePages = Uint8List(ramSize >> codePageShift);
  void Function(int offset)? onCodeWrite;

  @pragma('vm:prefer-inline')
  void _noteRamWrite(int offset) {
    if (codePages[offset >> codePageShift] != 0) onCodeWrite?.call(offset);
  }

  /// The memory that a write of [size] bytes to [vaddr] refers to, as
  /// [_region]. One that is not aligned can reach the next page.
  ByteData? _writeRegion(int vaddr, int size) {
    final r = _region(vaddr, true);
    if (identical(r, _ram)) {
      final last = _offset + size - 1;
      _noteRamWrite(_offset);
      if (last < ramSize) _noteRamWrite(last);
    }
    return r;
  }

  int unmappedAccesses = 0;
  int lastUnmappedAddress = 0;

  /// [ram] and [scratch] give the main memory and the scratchpad, such as
  /// buffers shared with compiled code; they must hold [ramSize] and
  /// [scratchSize] bytes
  Ps2Bus({Uint8List? ram, Uint8List? scratch})
      : this._(ram ?? Uint8List(ramSize), Uint8List(biosSize),
            scratch ?? Uint8List(scratchSize));

  Ps2Bus._(this.ram, this.bios, this.scratch)
      : _ram = ByteData.sublistView(ram),
        _bios = ByteData.sublistView(bios),
        _scratch = ByteData.sublistView(scratch),
        _ram16 = Uint16List.view(ram.buffer, ram.offsetInBytes),
        _bios16 = Uint16List.view(bios.buffer, bios.offsetInBytes),
        _scratch16 = Uint16List.view(scratch.buffer, scratch.offsetInBytes),
        _ram32 = Uint32List.view(ram.buffer, ram.offsetInBytes),
        _bios32 = Uint32List.view(bios.buffer, bios.offsetInBytes),
        _scratch32 = Uint32List.view(scratch.buffer, scratch.offsetInBytes),
        _ram64 = Int64List.view(ram.buffer, ram.offsetInBytes),
        _bios64 = Int64List.view(bios.buffer, bios.offsetInBytes),
        _scratch64 = Int64List.view(scratch.buffer, scratch.offsetInBytes);

  /// Selects the memory a virtual address refers to. [offset] receives the
  /// offset inside it; null means no device is mapped there.
  ByteData? _region(int vaddr, bool write) {
    final entry =
        (write ? _writePages : _readPages)[(vaddr >> 12) & (_pageCount - 1)];
    if (entry != 0 && !_physical) return _paged(entry, vaddr);
    final r = _fullRegion(vaddr, write);
    if (r != null && !_physical) _remember(vaddr, r, write);
    return r;
  }

  ByteData? _fullRegion(int vaddr, bool write) {
    final a = vaddr.mask32;
    _ioAddress = -1;
    if (a >= scratchBase && a < scratchBase + scratchSize) {
      _offset = a - scratchBase;
      return _scratch;
    }
    int phys;
    if (a >= 0x80000000 && a < 0xc0000000) {
      phys = a & 0x1fffffff;
    } else {
      final t = _physical ? null : tlb;
      phys = t != null && t.active ? t.translate(a, write) : a;
    }
    if (phys < ramSize) {
      _offset = phys;
      return _ram;
    }
    if (!write && phys >= biosBase && phys < biosBase + biosSize) {
      _offset = phys - biosBase;
      return _bios;
    }
    if (phys >= 0x10000000 && phys < 0x20000000) {
      _ioAddress = phys;
      return null;
    }
    _unmapped(a);
    return null;
  }

  /// The physical address of the device register that a read of [vaddr]
  /// reaches, or -1 for memory and for unmapped addresses. Translates
  /// without counting an unmapped access.
  int deviceAddress(int vaddr) {
    final a = vaddr.mask32;
    if (a >= scratchBase && a < scratchBase + scratchSize) return -1;
    int phys;
    if (a >= 0x80000000 && a < 0xc0000000) {
      phys = a & 0x1fffffff;
    } else {
      final t = _physical ? null : tlb;
      phys = t != null && t.active ? t.translate(a, false) : a;
    }
    return phys >= 0x10000000 && phys < 0x20000000 ? phys : -1;
  }

  void _unmapped(int a) {
    unmappedAccesses++;
    lastUnmappedAddress = a;
  }

  int _offset = 0;
  int _ioAddress = -1;
  bool _physical = false;

  /// the region an aligned access resolved to through the page tables:
  /// 0 RAM, 1 scratchpad, 2 BIOS
  int _fastRegion = -1;

  /// When the page tables resolve [addr] without the TLB, sets [_offset]
  /// and [_fastRegion] and returns true. The caller checks the alignment
  /// of its access size, which also keeps the access inside the page.
  @pragma('vm:prefer-inline')
  bool _fastPaged(int addr, bool write) {
    if (_physical) return false;
    final entry =
        (write ? _writePages : _readPages)[(addr >> 12) & (_pageCount - 1)];
    if (entry == 0) return false;
    final o = entry - 1;
    if (o < _scratchPages) {
      _fastRegion = 0;
      _offset = o + (addr.mask12);
    } else if (o < _biosPages) {
      _fastRegion = 1;
      _offset = o - _scratchPages + (addr.mask12);
    } else {
      _fastRegion = 2;
      _offset = o - _biosPages + (addr.mask12);
    }
    return true;
  }

  /// the main memory as 32-bit words, for bulk transfers
  Uint32List get ram32 => _ram32;

  /// reads or writes a quadword half at a physical address (DMA), bypassing
  /// the TLB
  int readPhysical64(int addr) {
    if (addr & 7 == 0) {
      if (addr >= 0 && addr + 8 <= ramSize) return _ram64[addr >> 3];
      final s = addr - scratchBase;
      if (s >= 0 && s + 8 <= scratchSize) return _scratch64[s >> 3];
    }
    _physical = true;
    final v = read64(addr);
    _physical = false;
    return v;
  }

  void writePhysical64(int addr, int value) {
    if (addr & 7 == 0) {
      if (addr >= 0 && addr + 8 <= ramSize) {
        _noteRamWrite(addr);
        _ram64[addr >> 3] = value;
        return;
      }
      final s = addr - scratchBase;
      if (s >= 0 && s + 8 <= scratchSize) {
        _scratch64[s >> 3] = value;
        return;
      }
    }
    _physical = true;
    write64(addr, value);
    _physical = false;
  }

  int _readIo(int size) {
    final a = _ioAddress;
    _ioAddress = -1;
    final port = io;
    if (a < 0) return 0;
    if (port == null || !port.handles(a)) {
      _unmapped(a);
      return 0;
    }
    return port.read(a, size);
  }

  void _writeIo(int size, int value) {
    final a = _ioAddress;
    _ioAddress = -1;
    final port = io;
    if (a < 0) return;
    if (port == null || !port.write(a, size, value)) _unmapped(a);
  }

  int read8(int addr) {
    if (_fastPaged(addr, false)) {
      return switch (_fastRegion) {
        0 => ram[_offset],
        1 => scratch[_offset],
        _ => bios[_offset],
      };
    }
    final r = _region(addr, false);
    return r == null ? _readIo(1).mask8 : r.getUint8(_offset);
  }

  int read16(int addr) {
    if (!addr.bit0 && _fastPaged(addr, false)) {
      return switch (_fastRegion) {
        0 => _ram16[_offset >> 1],
        1 => _scratch16[_offset >> 1],
        _ => _bios16[_offset >> 1],
      };
    }
    final r = _region(addr, false);
    return r == null
        ? _readIo(2).mask16
        : r.getUint16LE(_offset);
  }

  /// The word view and the word index of the page start for the code page
  /// holding [addr], resolved through the read page tables as [read32]
  /// resolves it, or null when the page does not resolve that way. A page
  /// entry never changes target without clearing the tables, which bumps
  /// [fetchEpoch], so a caller may cache the result against that epoch.
  @pragma('vm:prefer-inline')
  (Uint32List, int)? fetchPage(int addr) {
    if ((addr.mask2) != 0 || !_fastPaged(addr, false)) return null;
    final base = (_offset - (addr.mask12)) >> 2;
    return switch (_fastRegion) {
      0 => (_ram32, base),
      1 => (_scratch32, base),
      _ => (_bios32, base),
    };
  }

  int read32(int addr) {
    if ((addr.mask2) == 0 && _fastPaged(addr, false)) {
      return switch (_fastRegion) {
        0 => _ram32.getUint32LE(_offset),
        1 => _scratch32.getUint32LE(_offset),
        _ => _bios32.getUint32LE(_offset),
      };
    }
    final r = _region(addr, false);
    return r == null
        ? _readIo(4).mask32
        : r.getUint32LE(_offset);
  }

  int read64(int addr) {
    if ((addr.mask3) == 0 && _fastPaged(addr, false)) {
      return switch (_fastRegion) {
        0 => _ram64[_offset >> 3],
        1 => _scratch64[_offset >> 3],
        _ => _bios64[_offset >> 3],
      };
    }
    final r = _region(addr, false);
    return r == null ? _readIo(8) : r.getInt64LE(_offset);
  }

  void write8(int addr, int value) {
    if (_fastPaged(addr, true)) {
      switch (_fastRegion) {
        case 0:
          _noteRamWrite(_offset);
          ram[_offset] = value;
        case 1:
          scratch[_offset] = value;
        default:
          bios[_offset] = value;
      }
      return;
    }
    final r = _writeRegion(addr, 1);
    r == null ? _writeIo(1, value.mask8) : r.setUint8(_offset, value);
  }

  void write16(int addr, int value) {
    if (!addr.bit0 && _fastPaged(addr, true)) {
      switch (_fastRegion) {
        case 0:
          _noteRamWrite(_offset);
          _ram16[_offset >> 1] = value;
        case 1:
          _scratch16[_offset >> 1] = value;
        default:
          _bios16[_offset >> 1] = value;
      }
      return;
    }
    final r = _writeRegion(addr, 2);
    r == null
        ? _writeIo(2, value.mask16)
        : r.setUint16LE(_offset, value);
  }

  void write32(int addr, int value) {
    if ((addr.mask2) == 0 && _fastPaged(addr, true)) {
      switch (_fastRegion) {
        case 0:
          _noteRamWrite(_offset);
          _ram32.setUint32LE(_offset, value);
        case 1:
          _scratch32.setUint32LE(_offset, value);
        default:
          _bios32.setUint32LE(_offset, value);
      }
      return;
    }
    final r = _writeRegion(addr, 4);
    r == null
        ? _writeIo(4, value.mask32)
        : r.setUint32LE(_offset, value);
  }

  void write64(int addr, int value) {
    if ((addr.mask3) == 0 && _fastPaged(addr, true)) {
      switch (_fastRegion) {
        case 0:
          _noteRamWrite(_offset);
          _ram64[_offset >> 3] = value;
        case 1:
          _scratch64[_offset >> 3] = value;
        default:
          _bios64[_offset >> 3] = value;
      }
      return;
    }
    final r = _writeRegion(addr, 8);
    r == null ? _writeIo(8, value) : r.setInt64LE(_offset, value);
  }
}
