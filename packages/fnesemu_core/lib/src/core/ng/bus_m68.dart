import 'dart:typed_data';

import '../../components/m68k/bus.dart';
import '../../util/state.dart';
import 'bus_z80.dart';
import 'lspc.dart';
import 'pad.dart';
import 'rtc.dart';

/// Main 68000 memory map and I/O bus.
class NgM68Bus implements M68Bus {
  // 64 KiB Work RAM mirrored across $100000-$1FFFFF.
  final workRam = Uint8List(0x10000);
  // 64 KiB battery-backed SRAM at $D00000-$DFFFFF.
  final backupRam = Uint8List(0x10000);
  // 8 KiB memory card mapped at odd bytes across $800000-$BFFFFF.
  final memCard = Uint8List(0x2000);

  Uint8List pRom = Uint8List(0);
  Uint8List biosRom = Uint8List(0);

  final NgPad pad;
  final Lspc lspc;
  final NgZ80Bus z80Bus;
  final Upd4990a rtc;

  /// When true, `$380000` bit 7 reads 1 (arcade mode) and `$D00000` SRAM is active.
  bool arcadeMode;

  // Latches controlled by $3A0000-$3A001F
  bool useBiosVectors = true;
  bool sramLocked = true;
  int pRomBank = 1;
  int watchdog = 0;

  // Optional callback invoked when the 68000 pulses the Z80 reset line ($3A0013? no, $380051/$3A).
  void Function()? onResetZ80;

  NgM68Bus({
    required this.pad,
    required this.lspc,
    required this.z80Bus,
    required this.rtc,
    this.arcadeMode = true,
  });

  void reset() {
    useBiosVectors = true;
    sramLocked = true;
    pRomBank = pRom.length > 0x100000 ? 1 : 0;
    watchdog = 0;
    lspc.useBoardFix = true;
    lspc.paletteBank = 0;
    lspc.shadowEnabled = false;
    z80Bus.useBoardRom = true;
  }

  int _readRomByte(int offset) {
    if (pRom.isEmpty) return 0xff;
    return pRom[offset % pRom.length];
  }

  int _readBiosByte(int offset) {
    if (biosRom.isEmpty) return 0xff;
    return biosRom[offset % biosRom.length];
  }

  int _readBankedPRomByte(int offset) {
    if (pRom.isEmpty) return 0xff;
    final banked = (pRomBank << 20) + (offset & 0xfffff);
    return pRom[banked % pRom.length];
  }

  int _readBankedPRom16(int offset) {
    final hi = _readBankedPRomByte(offset);
    final lo = _readBankedPRomByte(offset + 1);
    return (hi << 8) | lo;
  }

  @override
  int read8(int address) {
    final addr = address & 0xffffff;
    final region = addr >> 20;

    switch (region) {
      case 0x0:
        if (addr < 0x80 && useBiosVectors && biosRom.isNotEmpty) {
          return _readBiosByte(addr);
        }
        return _readRomByte(addr);
      case 0x1:
        return workRam[addr & 0xffff];
      case 0x2:
        return _readBankedPRomByte(addr);
      case 0x3:
        return _readIo8(addr);
      case 0x4:
      case 0x5:
      case 0x6:
      case 0x7:
        final word = lspc.readPalette16(addr);
        return (addr & 1) == 0 ? (word >> 8) : (word & 0xff);
      case 0x8:
      case 0x9:
      case 0xa:
      case 0xb:
        if ((addr & 1) == 1) {
          return memCard[(addr >> 1) & 0x1fff];
        }
        return 0xff;
      case 0xc:
        return _readBiosByte(addr & 0x1ffff);
      case 0xd:
        return arcadeMode ? backupRam[addr & 0xffff] : 0xff;
      default:
        return 0xff;
    }
  }

  @override
  int read16(int address) {
    final addr = address & 0xfffffe;
    final region = addr >> 20;

    switch (region) {
      case 0x0:
        if (addr < 0x80 && useBiosVectors && biosRom.isNotEmpty) {
          return (_readBiosByte(addr) << 8) | _readBiosByte(addr + 1);
        }
        return (_readRomByte(addr) << 8) | _readRomByte(addr + 1);
      case 0x1:
        final off = addr & 0xffff;
        return (workRam[off] << 8) | workRam[off + 1];
      case 0x2:
        return _readBankedPRom16(addr);
      case 0x3:
        if (addr >= 0x3c0000 && addr < 0x3e0000) {
          return lspc.readReg16(addr);
        }
        return (_readIo8(addr) << 8) | _readIo8(addr + 1);
      case 0x4:
      case 0x5:
      case 0x6:
      case 0x7:
        return lspc.readPalette16(addr);
      case 0x8:
      case 0x9:
      case 0xa:
      case 0xb:
        return 0xff00 | memCard[(addr >> 1) & 0x1fff];
      case 0xc:
        final off = addr & 0x1ffff;
        return (_readBiosByte(off) << 8) | _readBiosByte(off + 1);
      case 0xd:
        if (!arcadeMode) return 0xffff;
        final off = addr & 0xffff;
        return (backupRam[off] << 8) | backupRam[off + 1];
      default:
        return 0xffff;
    }
  }

  @override
  void write8(int address, int value) {
    final addr = address & 0xffffff;
    final v = value & 0xff;
    final region = addr >> 20;

    switch (region) {
      case 0x1:
        workRam[addr & 0xffff] = v;
      case 0x2:
        if (addr >= 0x2ffff0) {
          _setBank(v);
        }
      case 0x3:
        _writeIo8(addr, v);
      case 0x4:
      case 0x5:
      case 0x6:
      case 0x7:
        final prev = lspc.readPalette16(addr);
        final next = (addr & 1) == 0 ? ((v << 8) | (prev & 0xff)) : ((prev & 0xff00) | v);
        lspc.writePalette16(addr, next);
      case 0x8:
      case 0x9:
      case 0xa:
      case 0xb:
        if ((addr & 1) == 1) {
          memCard[(addr >> 1) & 0x1fff] = v;
        }
      case 0xd:
        if (arcadeMode && !sramLocked) {
          backupRam[addr & 0xffff] = v;
        }
    }
  }

  @override
  void write16(int address, int value) {
    final addr = address & 0xfffffe;
    final v = value & 0xffff;
    final region = addr >> 20;

    switch (region) {
      case 0x1:
        final off = addr & 0xffff;
        workRam[off] = v >> 8;
        workRam[off + 1] = v & 0xff;
      case 0x2:
        if (addr >= 0x2ffff0) {
          _setBank(v & 0xff);
        }
      case 0x3:
        if (addr >= 0x3c0000 && addr < 0x3e0000) {
          lspc.writeReg16(addr, v);
        } else {
          _writeIo8(addr, v >> 8);
          _writeIo8(addr + 1, v & 0xff);
        }
      case 0x4:
      case 0x5:
      case 0x6:
      case 0x7:
        lspc.writePalette16(addr, v);
      case 0x8:
      case 0x9:
      case 0xa:
      case 0xb:
        memCard[(addr >> 1) & 0x1fff] = v & 0xff;
      case 0xd:
        if (arcadeMode && !sramLocked) {
          final off = addr & 0xffff;
          backupRam[off] = v >> 8;
          backupRam[off + 1] = v & 0xff;
        }
    }
  }

  void _setBank(int bank) {
    final totalBanks = pRom.length > 0x100000
        ? ((pRom.length - 0x100000) + 0xfffff) >> 20
        : 0;
    if (totalBanks == 0) {
      pRomBank = 0;
    } else {
      // Standard bank register selects among the extra 1 MiB banks
      // starting at offset 0x100000 in the P-ROM.
      pRomBank = 1 + (bank % totalBanks);
    }
  }

  int _readIo8(int addr) {
    switch (addr & 0x3e0000) {
      case 0x300000:
        if ((addr & 0x000081) == 0x000081) {
          // REG_SYSTYPE: bit 7 = Test (active low), bit 6 = 0 (2-slot)
          return 0x80;
        }
        if ((addr & 1) == 0) {
          return pad.readP1();
        }
        // REG_DIPSW (active low, all off = 0xFF)
        return 0xff;
      case 0x320000:
        if ((addr & 1) == 0) {
          return z80Bus.soundReply;
        }
        // REG_STATUS_A: bit 7 = RTC data, bit 6 = RTC pulse, bits 4..0 = coins/service
        return (rtc.dataOut << 7) |
            (rtc.timePulse << 6) |
            0x20 |
            pad.readStatusACoins();
      case 0x340000:
        return (addr & 1) == 0 ? pad.readP2() : 0xff;
      case 0x380000:
        if ((addr & 1) == 0) {
          // REG_STATUS_B: bit 7 = arcade (1) or console (0), bits 6..4 = memcard status (not inserted = 111)
          return (arcadeMode ? 0x80 : 0x00) | 0x70 | pad.readStatusBButtons();
        }
        return 0xff;
      case 0x3c0000:
        final word = lspc.readReg16(addr);
        return (addr & 1) == 0 ? (word >> 8) : (word & 0xff);
      default:
        return 0xff;
    }
  }

  void _writeIo8(int addr, int value) {
    switch (addr & 0x3e0000) {
      case 0x300000:
        // REG_WATCHDOG ($300001)
        if ((addr & 1) == 1) watchdog = 0;
      case 0x320000:
        // REG_SOUND ($320000)
        if ((addr & 1) == 0) {
          z80Bus.writeCommandFromM68(value);
        }
      case 0x380000:
        // REG_RTCCTRL ($380051)
        if ((addr & 0x00007f) == 0x000051) {
          rtc.writeControl(value);
        }
      case 0x3a0000:
        _writeSystemLatch(addr & 0x1f);
      case 0x3c0000:
        final prev = lspc.readReg16(addr);
        final next = (addr & 1) == 0
            ? ((value << 8) | (prev & 0xff))
            : ((prev & 0xff00) | value);
        lspc.writeReg16(addr, next);
    }
  }

  void _writeSystemLatch(int offset) {
    switch (offset) {
      case 0x01:
        lspc.shadowEnabled = false; // REG_NOSHADOW
      case 0x11:
        lspc.shadowEnabled = true; // REG_SHADOW
      case 0x03:
        useBiosVectors = true; // REG_SWPBIOS
      case 0x13:
        useBiosVectors = false; // REG_SWPROM
      case 0x0b:
        lspc.useBoardFix = true; // REG_BRDFIX
        z80Bus.useBoardRom = true;
      case 0x1b:
        lspc.useBoardFix = false; // REG_CRTFIX
        z80Bus.useBoardRom = false;
      case 0x0d:
        sramLocked = true; // REG_SRAMLOCK
      case 0x1d:
        sramLocked = false; // REG_SRAMUNLOCK
      case 0x0f:
        lspc.paletteBank = 1; // REG_PALBANK1
      case 0x1f:
        lspc.paletteBank = 0; // REG_PALBANK0
    }
  }

  void saveState(StateWriter w) {
    w.section('ng.m68bus');
    w.bytes(workRam);
    w.bytes(backupRam);
    w.bytes(memCard);
    w.boolean(arcadeMode);
    w.boolean(useBiosVectors);
    w.boolean(sramLocked);
    w.int32(pRomBank);
    w.int32(watchdog);
  }

  void loadState(StateReader s) {
    s.section('ng.m68bus');
    workRam.setAll(0, s.bytes());
    backupRam.setAll(0, s.bytes());
    memCard.setAll(0, s.bytes());
    arcadeMode = s.boolean();
    useBiosVectors = s.boolean();
    sramLocked = s.boolean();
    pRomBank = s.int32();
    watchdog = s.int32();
  }
}
