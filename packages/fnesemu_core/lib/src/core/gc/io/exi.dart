import 'dart:typed_data';

import '../../../sram.dart';
import '../../../util/int.dart';
import '../../../util/state.dart';
import '../bus.dart';
import 'memcard.dart';
import 'pi.dart';
import '../../../util/uint8list.dart';

/// External Interface (EXI) at 0x0c006800.
///
/// Implements three channels (0x14 bytes each) with immediate and DMA
/// transfers. Channel 0 device 0 hosts Slot A memory card when [setSram] is
/// attached; channel 0 device 1 exposes the RTC (0x20000000), 64-byte SRAM
/// (0x20000100), and zero-filled IPL ROM (0x00000000) for HLE boot.
/// Channel 1 device 0 (Slot B) reports disconnected (EXT=0).
class GcExi extends GcWordDevice {
  // CSR bits
  static const _romDis = 1 << 13;
  static const _ext = 1 << 12;
  static const _extInt = 1 << 11;
  static const _extIntMsk = 1 << 10;
  static const _csMask = 0x0380; // bits 7..9: dev0, dev1, dev2
  static const _clkMask = 0x0070;
  static const _tcInt = 1 << 3;
  static const _tcIntMsk = 1 << 2;
  static const _exiInt = 1 << 1;
  static const _exiIntMsk = 1 << 0;

  static const _w1cMask = _extInt | _tcInt | _exiInt;
  static const _csrWritable =
      _romDis | _extIntMsk | _csMask | _clkMask | _tcIntMsk | _exiIntMsk;

  // CR bits
  static const _tStart = 1 << 0;
  static const _dma = 1 << 1;

  static final _rtcEpoch = DateTime.utc(2000, 1, 1);

  final GcBus _bus;
  final GcPi _pi;
  final DateTime Function() _now;
  late final _memCardA = GcMemCard(_onMemCardComplete);

  /// The Slot A memory card, for the debugger.
  GcMemCard get memCardA => _memCardA;

  /// Battery-backed 64-byte SRAM exposed on channel 0 device 1 at 0x20000100.
  final sram = Uint8List(64);

  final _csr = Uint32List(3);
  final _mar = Uint32List(3);
  final _length = Uint32List(3);
  final _cr = Uint32List(3);
  final _data = Uint32List(3);

  // Channel 0 device 1 (IPL ROM / RTC / SRAM) serial command state.
  int _iplBytePos = 0;
  int _iplCmd = 0;

  GcExi(this._bus, this._pi, {DateTime Function()? now})
      : _now = now ?? DateTime.now {
    _initDefaultSram();
  }

  /// Computes the two 16-bit SRAM checksums over bytes 0x0c..0x13 per YAGCD
  /// chapter 10.5.3.
  @pragma('vm:prefer-inline')
  static (int, int) computeSramChecksums(Uint8List data) {
    var c1 = 0;
    var c2 = 0;
    for (var i = 0; i < 4; i++) {
      final hw = data.getUint16BE(0x0c + i * 2);
      c1 = (c1 + hw).mask16;
      c2 = (c2 + (hw ^ 0xffff)).mask16;
    }
    return (c1, c2);
  }

  void _initDefaultSram() {
    sram.fillRange(0, sram.length, 0);
    // Standard flags: stereo audio (bit 2), English language (byte 0x12 = 0).
    sram[0x13] = 0x04;
    final (c1, c2) = computeSramChecksums(sram);
    sram[0] = (c1 >> 8).mask8;
    sram[1] = c1.mask8;
    sram[2] = (c2 >> 8).mask8;
    sram[3] = c2.mask8;
  }

  /// Attaches [sram] as the Slot A memory card (ch0 dev0), or detaches it
  /// when null. Updates ch0 EXT (CSR bit 12) and raises EXTINT (bit 11) on
  /// state transitions.
  void setSram(Sram? sram) {
    final wasAttached = _memCardA.attached;
    _memCardA.attach(sram);
    if (_memCardA.attached != wasAttached) {
      _csr[0] |= _extInt;
      _updateIrq();
    }
  }

  void _onMemCardComplete() {
    _csr[0] |= _exiInt;
    _updateIrq();
  }

  void reset() {
    _csr.fillRange(0, 3, 0);
    _mar.fillRange(0, 3, 0);
    _length.fillRange(0, 3, 0);
    _cr.fillRange(0, 3, 0);
    _data.fillRange(0, 3, 0);
    _iplBytePos = 0;
    _iplCmd = 0;
    _memCardA.reset();
    _initDefaultSram();
    _pi.set(GcIrq.exi, false);
  }

  void save(StateWriter s) {
    s.section('gc-exi');
    s.bytes(sram);
    s.ints(_csr);
    s.ints(_mar);
    s.ints(_length);
    s.ints(_cr);
    s.ints(_data);
    s.ints([_iplBytePos, _iplCmd]);
    _memCardA.save(s);
  }

  void load(StateReader s) {
    s.section('gc-exi');
    s.bytesInto(sram);
    s.intsInto(_csr);
    s.intsInto(_mar);
    s.intsInto(_length);
    s.intsInto(_cr);
    s.intsInto(_data);
    final f = s.fields(2, 'gc-exi');
    _iplBytePos = f[0];
    _iplCmd = f[1];
    _memCardA.load(s);
    _updateIrq();
  }

  void _updateIrq() {
    var active = false;
    for (var ch = 0; ch < 3; ch++) {
      final csr = _csr[ch];
      if (((csr & _tcInt) != 0 && (csr & _tcIntMsk) != 0) ||
          ((csr & _exiInt) != 0 && (csr & _exiIntMsk) != 0) ||
          ((csr & _extInt) != 0 && (csr & _extIntMsk) != 0)) {
        active = true;
        break;
      }
    }
    _pi.set(GcIrq.exi, active);
  }

  int _rtcSeconds() {
    final diff = _now().toUtc().difference(_rtcEpoch).inSeconds;
    return diff.mask32;
  }

  int _iplReadByte() {
    final pos = _iplBytePos++;
    if (pos < 4) return 0;
    final dataPos = pos - 4;
    final addr = _iplCmd & 0x7fffffff;
    if (addr == 0x20000000) {
      // RTC: 4-byte big-endian seconds since 2000-01-01 00:00:00 UTC.
      if (dataPos < 4) {
        return (_rtcSeconds() >> (24 - dataPos * 8)).mask8;
      }
      return 0;
    }
    if (addr >= 0x20000100 && addr < 0x20001100) {
      final base = ((addr - 0x20000100) >> 6).mask6;
      return sram[(base + dataPos).mask6];
    }
    // IPL ROM (0x00000000) and unmapped regions return 0 for HLE boot.
    return 0;
  }

  void _iplWriteByte(int byte) {
    final pos = _iplBytePos++;
    if (pos < 4) {
      _iplCmd = (_iplCmd & ~(0xff << (24 - pos * 8))) |
          ((byte.mask8) << (24 - pos * 8));
      return;
    }
    if (!_iplCmd.bit31) return; // read command ignores writes
    final dataPos = pos - 4;
    final addr = _iplCmd & 0x7fffffff;
    if (addr >= 0x20000100 && addr < 0x20001100) {
      final base = ((addr - 0x20000100) >> 6).mask6;
      sram[(base + dataPos).mask6] = byte.mask8;
    }
  }

  void _runTransfer(int ch) {
    final cr = _cr[ch];
    final rw = (cr >> 2).mask2;
    final isDma = (cr & _dma) != 0;
    final cs = _csr[ch] & _csMask;
    final isIpl = ch == 0 && cs == 0x0100;
    final isCardA = ch == 0 && cs == 0x0080 && _memCardA.attached;

    if (isDma) {
      final addr = _mar[ch] & 0x03ffffe0;
      final len = _length[ch] & 0x03ffffe0;
      final ram = _bus.ram;
      if (rw == 0) {
        // Read from EXI device into main RAM.
        for (var i = 0; i < len; i++) {
          final v = isIpl
              ? _iplReadByte()
              : (isCardA ? _memCardA.readByte() : 0);
          final dst = addr + i;
          if (dst < GcBus.ramSize) ram[dst] = v;
        }
      } else if (rw == 1) {
        // Write from main RAM to EXI device.
        for (var i = 0; i < len; i++) {
          final src = addr + i;
          final v = src < GcBus.ramSize ? ram[src] : 0;
          if (isIpl) {
            _iplWriteByte(v);
          } else if (isCardA) {
            _memCardA.writeByte(v);
          }
        }
      }
      _mar[ch] = (addr + len) & 0x03ffffe0;
      _length[ch] = 0;
    } else {
      final len = ((cr >> 4).mask2) + 1;
      if (rw == 0) {
        // Immediate read into MSB-aligned bytes of DATA.
        var word = 0;
        for (var i = 0; i < len; i++) {
          final v = isIpl
              ? _iplReadByte()
              : (isCardA ? _memCardA.readByte() : 0);
          word |= (v.mask8) << (24 - i * 8);
        }
        _data[ch] = word;
      } else if (rw == 1) {
        // Immediate write from MSB-aligned bytes of DATA.
        final word = _data[ch];
        for (var i = 0; i < len; i++) {
          final v = (word >> (24 - i * 8)).mask8;
          if (isIpl) {
            _iplWriteByte(v);
          } else if (isCardA) {
            _memCardA.writeByte(v);
          }
        }
      } else if (rw == 2) {
        // Simultaneous read/write.
        final outWord = _data[ch];
        var inWord = 0;
        for (var i = 0; i < len; i++) {
          final outByte = (outWord >> (24 - i * 8)).mask8;
          final inByte = isIpl
              ? _iplReadByte()
              : (isCardA ? _memCardA.readByte() : 0);
          if (isIpl) {
            _iplBytePos--;
            _iplWriteByte(outByte);
          } else if (isCardA) {
            _memCardA.writeByte(outByte);
          }
          inWord |= (inByte.mask8) << (24 - i * 8);
        }
        _data[ch] = inWord;
      }
    }

    _cr[ch] = cr & ~_tStart;
    _csr[ch] |= _tcInt;
    _updateIrq();
  }

  @override
  int readWord(int offset) {
    if (offset < 0 || offset >= 3 * 0x14) return 0;
    final ch = offset ~/ 0x14;
    final reg = offset % 0x14;
    switch (reg) {
      case 0x00:
        return ch == 0 && _memCardA.attached ? (_csr[0] | _ext) : _csr[ch];
      case 0x04:
        return _mar[ch];
      case 0x08:
        return _length[ch];
      case 0x0c:
        return _cr[ch];
      case 0x10:
        return _data[ch];
      default:
        return 0;
    }
  }

  @override
  void writeWord(int offset, int value) {
    if (offset < 0 || offset >= 3 * 0x14) return;
    value &= 0xffffffff;
    final ch = offset ~/ 0x14;
    final reg = offset % 0x14;
    switch (reg) {
      case 0x00:
        final prevCs = _csr[ch] & _csMask;
        // Clear w1c interrupt flags.
        var next = _csr[ch] & ~(value & _w1cMask);
        // Update writable control/mask bits (EXT bit 12 stays 0).
        next = (next & ~_csrWritable) | (value & _csrWritable);
        if (ch != 0) next &= ~_romDis;
        _csr[ch] = next;
        if (ch == 0 && (next & _csMask) != prevCs) {
          _iplBytePos = 0;
          _iplCmd = 0;
          if (prevCs == 0x0080) {
            _memCardA.deselect();
          }
        }
        _updateIrq();
      case 0x04:
        _mar[ch] = value & 0x03ffffe0;
      case 0x08:
        _length[ch] = value & 0x03ffffe0;
      case 0x0c:
        _cr[ch] = value.mask6;
        if ((value & _tStart) != 0) {
          _runTransfer(ch);
        }
      case 0x10:
        _data[ch] = value;
    }
  }
}
