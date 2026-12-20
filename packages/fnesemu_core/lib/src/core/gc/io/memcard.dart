import 'dart:typed_data';

import '../../../sram.dart';
import '../../../util/int.dart';
import '../../../util/state.dart';

/// GC memory card attached to EXI channel 0 device 0 (Slot A).
///
/// Defaults to Memory Card 59 (512 KiB = 0x80000 bytes, 64 sectors of 8 KiB,
/// device ID 0x00000004) per YAGCD chapter 10.7.
///
/// YAGCD chap10 does not specify the full filesystem header, directory, and
/// block allocation table layout, so a brand-new card is initialized to 0xFF
/// (erased flash) for the guest OS/game to format.
class GcMemCard {
  static const cardSize = 0x80000; // 512 KiB (Memory Card 59)
  static const sectorSize = 0x2000; // 8 KiB erase sector
  static const pageSize = 0x80; // 128-byte program page
  static const cardId = 0x00000004;
  static const sramId = 'memcard_a';

  // Status register bits (YAGCD 10.7)
  static const _statusReady = 0x01;

  // Bit 6 reads as set once the card is unlocked. The memory card library
  // of the disc software reads the status before it unlocks a card,
  // skipping the unlock when bit 6 is set, and fails the mount when bit 6
  // is still clear after the unlock. The card here does not check the
  // unlock: it counts as unlocked from its first read-array command (the
  // unlock starts with one) until a reset (assumption).
  static const _statusUnlocked = 0x40;

  Sram? _sram;

  /// Callback invoked when an erase or program command completes while the
  /// card's interrupt enable (command 0x81) is active.
  ///
  /// Note: YAGCD chap5 defines EXI CSR bit 1 (EXIINT) for device-generated
  /// interrupts such as flash completion and bit 11 (EXTINT) for card
  /// insertion/removal. [GcExi] routes this callback to EXIINT and raises
  /// EXTINT when a card is attached via [GcExi.setSram].
  final void Function() _onCompleteInterrupt;

  bool _interruptEnabled = false;
  int _status = _statusReady;

  // Active chip-select transaction state.
  int _writePos = 0;
  int _readPos = 0;
  int _cmd = 0;
  final _addrBytes = Uint8List(4);
  int _address = 0;
  bool _pendingCompleteIrq = false;

  GcMemCard(this._onCompleteInterrupt);

  bool get attached => _sram != null;

  /// The commands received, by opcode, for the debugger.
  final commands = <int, int>{};

  /// Attaches [sram] as backing storage, initializing a blank 0xFF card if
  /// [sram] does not already hold a valid image of [cardSize] bytes.
  void attach(Sram? sram) {
    _sram = sram;
    deselect();
    _interruptEnabled = false;
    _status = _statusReady;
    if (sram != null && (sram.id != sramId || sram.data.length != cardSize)) {
      final blank = Uint8List(cardSize)..fillRange(0, cardSize, 0xff);
      sram.init(sramId, blank);
    }
  }

  /// Called when EXI chip select is deasserted (CS transitions off dev0).
  void deselect() {
    final fire = _pendingCompleteIrq;
    _pendingCompleteIrq = false;
    _writePos = 0;
    _readPos = 0;
    _cmd = 0;
    if (fire && _interruptEnabled) {
      _onCompleteInterrupt();
    }
  }

  void reset() {
    _interruptEnabled = false;
    _status = _statusReady;
    _pendingCompleteIrq = false;
    _writePos = 0;
    _readPos = 0;
    _cmd = 0;
  }

  /// Saves only the transient EXI command state; card flash data lives in
  /// the host-owned [Sram] and is not duplicated in the snapshot.
  void save(StateWriter s) {
    s.section('gc-memcard');
    s.boolean(_interruptEnabled);
    s.boolean(_pendingCompleteIrq);
    s.ints([_status, _writePos, _readPos, _cmd, _address]);
    s.bytes(_addrBytes);
  }

  /// Restores the transient EXI command state without modifying the attached
  /// [Sram] binding.
  void load(StateReader s) {
    s.section('gc-memcard');
    _interruptEnabled = s.boolean();
    _pendingCompleteIrq = s.boolean();
    final f = s.fields(5, 'gc-memcard');
    _status = f[0];
    _writePos = f[1];
    _readPos = f[2];
    _cmd = f[3];
    _address = f[4];
    s.bytesInto(_addrBytes);
  }

  @pragma('vm:prefer-inline')
  int _decodeAddress4() =>
      (((_addrBytes[0].mask7) << 17) |
          (_addrBytes[1] << 9) |
          ((_addrBytes[2].mask2) << 7) |
          (_addrBytes[3].mask7)) %
      cardSize;

  int _decodeSectorAddress2() =>
      ((((_addrBytes[0].mask7) << 17) | (_addrBytes[1] << 9)) &
          ~(sectorSize - 1)) %
      cardSize;

  void writeByte(int value) {
    final sram = _sram;
    if (sram == null) return;
    final b = value.mask8;
    final pos = _writePos++;

    if (pos == 0) {
      commands[b] = (commands[b] ?? 0) + 1;
      _cmd = b;
      _readPos = 0;
      if (_cmd == 0x89) {
        // Clear status error bits; keep the ready and unlocked bits.
        _status = _statusReady | _status & _statusUnlocked;
      } else if (_cmd == 0x52) {
        _status |= _statusUnlocked;
      } else if (_cmd == 0xf4) {
        // Erase entire card immediately (0xFF).
        for (var i = 0; i < cardSize; i++) {
          sram.write8(i, 0xff);
        }
        _pendingCompleteIrq = true;
      }
      return;
    }

    switch (_cmd) {
      case 0x00: // Get ID: 0x00, 0x00 then 4-byte read
      case 0x83: // Get Status: 0x83, 0x00 then 1-byte read
        return;
      case 0x81: // Interrupt enable: 0x81, <enable>
        if (pos == 1) {
          _interruptEnabled = b.bit0;
        }
        return;
      case 0x52: // Read array: 0x52, 4 address bytes, dummy bytes, then read
        if (pos <= 4) {
          _addrBytes[pos - 1] = b;
          if (pos == 4) {
            _address = _decodeAddress4();
            _readPos = 0;
          }
        }
        // Dummy bytes (pos > 4) are ignored until read phase begins.
        return;
      case 0xf1: // Erase sector (8 KiB): 0xF1, 2 address bytes
        if (pos <= 2) {
          _addrBytes[pos - 1] = b;
          if (pos == 2) {
            final base = _decodeSectorAddress2();
            for (var i = 0; i < sectorSize; i++) {
              sram.write8(base + i, 0xff);
            }
            _pendingCompleteIrq = true;
          }
        }
        return;
      case 0xf2: // Page program (up to 128 bytes): 0xF2, 4 address bytes, data
        if (pos <= 4) {
          _addrBytes[pos - 1] = b;
          if (pos == 4) {
            _address = _decodeAddress4();
          }
        } else {
          final pageBase = _address & ~(pageSize - 1);
          final pageOffset = (_address + (pos - 5)) & (pageSize - 1);
          sram.write8(pageBase + pageOffset, b);
          _pendingCompleteIrq = true;
        }
        return;
    }
  }

  int readByte() {
    final sram = _sram;
    if (sram == null) return 0;
    final pos = _readPos++;

    switch (_cmd) {
      case 0x00: // 4-byte big-endian card ID (0x00000004)
        if (pos < 4) {
          return (cardId >> (24 - pos * 8)).mask8;
        }
        return 0;
      case 0x83: // 1-byte card status
        return _status;
      case 0x52: // Sequential read starting at decoded address
        return sram.read8((_address + pos) % cardSize);
      default:
        return 0;
    }
  }
}
