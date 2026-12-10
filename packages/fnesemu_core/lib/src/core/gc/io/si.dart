import 'dart:typed_data';

import '../../../pad_button.dart';
import '../../../pad_source.dart';
import '../../../util/state.dart';
import '../bus.dart';
import 'pi.dart';

/// Serial Interface (SI) at 0x0c006400.
///
/// Port 0 exposes a standard controller driven by [PadSource]; ports 1..3
/// report no response (NOREP). Commands execute synchronously in the 128-byte
/// I/O buffer (offsets 0x80..0xff) when SICOMCSR[TSTART] is written, and
/// [vblank] updates enabled channels' INBUF registers.
class GcSi extends GcWordDevice {
  // SICOMCSR bits
  static const _tcInt = 1 << 31;
  static const _tcIntMsk = 1 << 30;
  static const _comErr = 1 << 29;
  static const _rdstInt = 1 << 28;
  static const _rdstIntMsk = 1 << 27;
  static const _tStart = 1 << 0;

  // Per-channel SISR status bits within each 8-bit channel field
  static const _srRdst = 1 << 5;
  static const _srWrst = 1 << 4;
  static const _srNorep = 1 << 3;
  static const _srErrMask = 0x0f; // NOREP | COLL | OVRUN | UNRUN

  /// Default button descriptors for a standard controller.
  static const defaultButtons = [
    PadButton('A'),
    PadButton('B'),
    PadButton('X'),
    PadButton('Y'),
    PadButton('Start'),
    PadButton('Z'),
    PadButton('L'),
    PadButton('R'),
    PadButton.up,
    PadButton.down,
    PadButton.left,
    PadButton.right,
  ];

  final GcPi _pi;
  final PadSource _pad;

  PadButton? _btnA, _btnB, _btnX, _btnY, _btnStart, _btnZ, _btnL, _btnR;
  PadButton? _btnUp, _btnDown, _btnLeft, _btnRight;

  final _outBuf = Uint32List(4);
  final _inBufH = Uint32List(4);
  final _inBufL = Uint32List(4);
  final _ioBuf = Uint8List(128);
  late final ByteData _ioView = _ioBuf.buffer.asByteData();

  int _poll = 0;
  int _comCsr = 0;
  int _sr = 0;
  int _exiLk = 0;

  GcSi(this._pi, this._pad, [List<PadButton> buttons = defaultButtons]) {
    for (final b in buttons) {
      switch (b.name.toLowerCase()) {
        case 'a':
          _btnA = b;
        case 'b':
          _btnB = b;
        case 'x':
          _btnX = b;
        case 'y':
          _btnY = b;
        case 'start':
          _btnStart = b;
        case 'z':
          _btnZ = b;
        case 'l':
          _btnL = b;
        case 'r':
          _btnR = b;
        case 'up':
          _btnUp = b;
        case 'down':
          _btnDown = b;
        case 'left':
          _btnLeft = b;
        case 'right':
          _btnRight = b;
      }
    }
  }

  void reset() {
    _outBuf.fillRange(0, 4, 0);
    _inBufH.fillRange(0, 4, 0);
    _inBufL.fillRange(0, 4, 0);
    _ioBuf.fillRange(0, _ioBuf.length, 0);
    _poll = 0;
    _comCsr = 0;
    _sr = 0;
    _exiLk = 0;
    _pi.set(GcIrq.si, false);
  }

  void save(StateWriter s) {
    s.section('gc-si');
    s.ints(_outBuf);
    s.ints(_inBufH);
    s.ints(_inBufL);
    s.bytes(_ioBuf);
    s.ints([_poll, _comCsr, _sr, _exiLk]);
  }

  void load(StateReader s) {
    s.section('gc-si');
    s.intsInto(_outBuf);
    s.intsInto(_inBufH);
    s.intsInto(_inBufL);
    s.bytesInto(_ioBuf);
    final f = s.fields(4, 'gc-si');
    _poll = f[0];
    _comCsr = f[1];
    _sr = f[2];
    _exiLk = f[3];
    _updateIrq();
  }

  /// Polls enabled controller channels once per frame at vblank.
  void vblank() {
    for (var ch = 0; ch < 4; ch++) {
      if ((_poll & (1 << (7 - ch))) == 0) continue;
      final shift = 24 - ch * 8;
      if (ch == 0) {
        _samplePort0();
        _inBufH[0] = (_sampleBytes[0] << 24) |
            (_sampleBytes[1] << 16) |
            (_sampleBytes[2] << 8) |
            _sampleBytes[3];
        _inBufL[0] = (_sampleBytes[4] << 24) |
            (_sampleBytes[5] << 16) |
            (_sampleBytes[6] << 8) |
            _sampleBytes[7];
        _sr = (_sr & ~(_srNorep << shift)) | (_srRdst << shift);
      } else {
        _inBufH[ch] = 0x80000000; // ERRSTAT
        _inBufL[ch] = 0;
        _sr |= _srNorep << shift;
      }
    }
    _updateIrq();
  }

  /// Polls enabled channels when [line] is 0 (one poll per frame).
  void pollLine(int line) {
    if (line == 0) vblank();
  }

  final _sampleBytes = Uint8List(8);

  bool _pressed(PadButton? button) =>
      button != null && _pad.isPressed(0, button);

  int _stickByte(double axisValue, {bool invert = false}) {
    final scaled = invert ? -axisValue : axisValue;
    final v = 0x80 + (scaled * 100.0).round();
    return v < 0 ? 0 : (v > 255 ? 255 : v);
  }

  void _samplePort0() {
    final a = _pressed(_btnA);
    final b = _pressed(_btnB);
    final x = _pressed(_btnX);
    final y = _pressed(_btnY);
    final start = _pressed(_btnStart);
    final z = _pressed(_btnZ);
    final l = _pressed(_btnL);
    final r = _pressed(_btnR);
    final up = _pressed(_btnUp);
    final down = _pressed(_btnDown);
    final left = _pressed(_btnLeft);
    final right = _pressed(_btnRight);

    _sampleBytes[0] = (start ? 0x10 : 0) |
        (y ? 0x08 : 0) |
        (x ? 0x04 : 0) |
        (b ? 0x02 : 0) |
        (a ? 0x01 : 0);
    _sampleBytes[1] = 0x80 |
        (l ? 0x40 : 0) |
        (r ? 0x20 : 0) |
        (z ? 0x10 : 0) |
        (up ? 0x08 : 0) |
        (down ? 0x04 : 0) |
        (right ? 0x02 : 0) |
        (left ? 0x01 : 0);
    _sampleBytes[2] = _stickByte(_pad.axis(0, PadAxis.leftX));
    _sampleBytes[3] = _stickByte(_pad.axis(0, PadAxis.leftY), invert: true);
    _sampleBytes[4] = _stickByte(_pad.axis(0, PadAxis.rightX));
    _sampleBytes[5] = _stickByte(_pad.axis(0, PadAxis.rightY), invert: true);
    _sampleBytes[6] = l ? 0xff : 0x00;
    _sampleBytes[7] = r ? 0xff : 0x00;
  }

  bool get _anyRdst => (_sr & 0x20202020) != 0;

  void _updateIrq() {
    if (_anyRdst) {
      _comCsr |= _rdstInt;
    } else {
      _comCsr &= ~_rdstInt;
    }
    final tc = (_comCsr & _tcInt) != 0 && (_comCsr & _tcIntMsk) != 0;
    final rdst = (_comCsr & _rdstInt) != 0 && (_comCsr & _rdstIntMsk) != 0;
    _pi.set(GcIrq.si, tc || rdst);
  }

  void _runTransfer() {
    final ch = (_comCsr >> 1) & 3;
    final shift = 24 - ch * 8;
    if (ch != 0) {
      _comCsr |= _comErr;
      _sr |= _srNorep << shift;
    } else {
      _comCsr &= ~_comErr;
      _sr &= ~(_srNorep << shift);
      final cmd = _ioBuf[0];
      switch (cmd) {
        case 0x00: // Get ID and status
        case 0xff: // Reset and get ID
          _ioBuf[0] = 0x09;
          _ioBuf[1] = 0x00;
          _ioBuf[2] = 0x03;
        case 0x40: // Poll / set poll mode
          _samplePort0();
          for (var i = 0; i < 8; i++) {
            _ioBuf[i] = _sampleBytes[i];
          }
        case 0x41: // Get origins
        case 0x42: // Calibrate
          _samplePort0();
          _ioBuf[0] = _sampleBytes[0];
          _ioBuf[1] = _sampleBytes[1];
          _ioBuf[2] = 0x80;
          _ioBuf[3] = 0x80;
          _ioBuf[4] = 0x80;
          _ioBuf[5] = 0x80;
          _ioBuf[6] = 0x00;
          _ioBuf[7] = 0x00;
          _ioBuf[8] = 0x00;
          _ioBuf[9] = 0x00;
        default:
          // Unknown command: leave buffer zeroed for response bytes.
          _ioBuf[0] = 0;
          _ioBuf[1] = 0;
          _ioBuf[2] = 0;
      }
    }
    _comCsr = (_comCsr & ~_tStart) | _tcInt;
    _updateIrq();
  }

  @override
  int readWord(int offset) {
    if (offset >= 0x80 && offset < 0x100) {
      return _ioView.getUint32(offset - 0x80);
    }
    if (offset < 0x30) {
      final ch = offset ~/ 0x0c;
      final reg = offset % 0x0c;
      switch (reg) {
        case 0:
          return _outBuf[ch];
        case 4:
          // Reading INBUFH clears RDST for this channel.
          final shift = 24 - ch * 8;
          if ((_sr & (_srRdst << shift)) != 0) {
            _sr &= ~(_srRdst << shift);
            _updateIrq();
          }
          return _inBufH[ch];
        case 8:
          return _inBufL[ch];
      }
    }
    switch (offset) {
      case 0x30:
        return _poll;
      case 0x34:
        return _comCsr;
      case 0x38:
        return _sr;
      case 0x3c:
        return _exiLk;
      default:
        return 0;
    }
  }

  @override
  void writeWord(int offset, int value) {
    value &= 0xffffffff;
    if (offset >= 0x80 && offset < 0x100) {
      _ioView.setUint32(offset - 0x80, value);
      return;
    }
    if (offset < 0x30) {
      final ch = offset ~/ 0x0c;
      final reg = offset % 0x0c;
      if (reg == 0) {
        _outBuf[ch] = value;
        _sr |= _srWrst << (24 - ch * 8);
      }
      return;
    }
    switch (offset) {
      case 0x30:
        _poll = value;
      case 0x34:
        // TCINT is write-1-to-clear; COMERR and RDSTINT are read-only.
        if ((value & _tcInt) != 0) {
          _comCsr &= ~_tcInt;
        }
        const writable = _tcIntMsk | _rdstIntMsk | 0x007f7f06;
        _comCsr = (_comCsr & ~writable) | (value & writable);
        if ((value & _tStart) != 0) {
          _runTransfer();
        } else {
          _updateIrq();
        }
      case 0x38:
        // Writing 1 to bit 31 copies shadow OUTBUFs (clears WRST bits).
        if ((value & 0x80000000) != 0) {
          _sr &= ~0x10101010;
        }
        // Writing 1 to per-channel error bits clears them.
        const errBits = (_srErrMask << 24) |
            (_srErrMask << 16) |
            (_srErrMask << 8) |
            _srErrMask;
        _sr &= ~(value & errBits);
      case 0x3c:
        _exiLk = value;
    }
  }
}
