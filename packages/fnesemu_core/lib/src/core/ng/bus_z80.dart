import 'dart:typed_data';

import '../../components/z80/bus.dart';
import '../../components/z80/z80.dart';
import '../../util/int.dart';
import '../../util/state.dart';
import 'ym2610.dart';

/// Z80 audio subsystem memory and I/O bus for the NG system.
///
/// Memory map:
///   $0000-$7FFF: Fixed 32 KiB M1/SM1 ROM
///   $8000-$BFFF: Bank 3 (16 KiB, switched via port $0B)
///   $C000-$DFFF: Bank 2 (8 KiB, switched via port $0A)
///   $E000-$EFFF: Bank 1 (4 KiB, switched via port $09)
///   $F000-$F7FF: Bank 0 (2 KiB, switched via port $08)
///   $F800-$FFFF: 2 KiB Work RAM
class NgZ80Bus implements Z80Bus {
  final ram = Uint8List(0x800);
  Uint8List cartMRom = Uint8List(0);
  Uint8List? boardSm1Rom;

  bool useBoardRom = false;
  bool nmiEnabled = false;
  int soundCommand = 0;
  int soundReply = 0;

  // Bank numbers for the four switchable windows (0=2K, 1=4K, 2=8K, 3=16K).
  final banks = Int32List(4);

  Z80? cpu;
  Ym2610? ym2610;

  void reset() {
    ram.fillRange(0, ram.length, 0);
    banks[0] = 0x1e;
    banks[1] = 0x0e;
    banks[2] = 0x06;
    banks[3] = 0x02;
    useBoardRom = false;
    nmiEnabled = false;
    soundCommand = 0;
    soundReply = 0;
  }

  /// Sends a sound command byte from the 68000 and asserts NMI if enabled.
  void writeCommandFromM68(int value) {
    soundCommand = value.mask8;
    if (nmiEnabled) {
      cpu?.triggerNmi();
    }
  }

  Uint8List get _activeRom =>
      (useBoardRom && boardSm1Rom != null) ? boardSm1Rom! : cartMRom;

  @override
  int read(int addr) {
    final a = addr.mask16;
    if (a >= 0xf800) {
      return ram[a.mask11];
    }
    final rom = _activeRom;
    if (rom.isEmpty) return 0xff;

    final int romOffset;
    if (a < 0x8000) {
      romOffset = a;
    } else if (a < 0xc000) {
      romOffset = (banks[3] << 14) | (a.mask14);
    } else if (a < 0xe000) {
      romOffset = (banks[2] << 13) | (a.mask13);
    } else if (a < 0xf000) {
      romOffset = (banks[1] << 12) | (a.mask12);
    } else {
      romOffset = (banks[0] << 11) | (a.mask11);
    }
    return rom[romOffset % rom.length];
  }

  @override
  void write(int addr, int data) {
    final a = addr.mask16;
    if (a >= 0xf800) {
      ram[a.mask11] = data.mask8;
    }
  }

  @override
  int input(int port) {
    final low = port.mask8;
    final high = (port >> 8).mask8;

    switch (low & 0x1c) {
      case 0x00:
        // Port $00: read sound command sent by 68K.
        return soundCommand;
      case 0x04:
        // Ports $04-$07: YM2610 read.
        return ym2610?.read(low.mask2) ?? 0xff;
      case 0x08:
        // Ports $08-$0B: ZMC bank switch + enable NMI.
        nmiEnabled = true;
        banks[low.mask2] = high;
        return 0;
      case 0x18:
        // Ports $18-$1B: ZMC bank switch + disable NMI.
        nmiEnabled = false;
        banks[low.mask2] = high;
        return 0;
      default:
        return 0xff;
    }
  }

  @override
  void output(int port, int data) {
    final low = port.mask8;
    final value = data.mask8;

    switch (low & 0x1c) {
      case 0x00:
        // Acknowledge/clear sound command latch.
        soundCommand = 0;
      case 0x04:
        // Ports $04-$07: YM2610 write.
        ym2610?.write(low.mask2, value);
      case 0x08:
        nmiEnabled = true;
      case 0x0c:
        // Reply byte sent to 68000 (`REG_SOUND` read).
        soundReply = value;
      case 0x18:
        nmiEnabled = false;
    }
  }

  void saveState(StateWriter w) {
    w.section('ng.z80bus');
    w.bytes(ram);
    w.ints(banks);
    w.boolean(useBoardRom);
    w.boolean(nmiEnabled);
    w.int32(soundCommand);
    w.int32(soundReply);
  }

  void loadState(StateReader s) {
    s.section('ng.z80bus');
    ram.setAll(0, s.bytes());
    s.intsInto(banks);
    useBoardRom = s.boolean();
    nmiEnabled = s.boolean();
    soundCommand = s.int32();
    soundReply = s.int32();
  }
}
