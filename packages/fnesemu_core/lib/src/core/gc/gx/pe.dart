import 'dart:typed_data';

import '../../../util/int.dart';
import '../../../util/state.dart';
import '../bus.dart';
import '../io/pi.dart';

/// The pixel engine registers at 0x0c001000 (YAGCD 5.2): the Z, alpha and
/// destination alpha configuration (stored only), the interrupt status
/// and the token.
///
/// The interrupt status register (0x0a) has the token enable in bit 0, the
/// finish enable in bit 1, and the token and finish status in bits 2 and 3;
/// writing a one to a status bit acknowledges it. The status bits drive
/// GcIrq.peToken and GcIrq.peFinish through their enables.
class GcPe extends GcHalfDevice {
  final GcPi pi;
  final _regs = Uint16List(0x80);

  /// The token of the last PE_TOKEN or PE_TOKEN_INT command.
  int token = 0;

  int _enable = 0;
  bool _tokenStatus = false, _finishStatus = false;

  GcPe(this.pi);

  void reset() {
    _regs.fillRange(0, _regs.length, 0);
    token = _enable = 0;
    _tokenStatus = _finishStatus = false;
    _update();
  }

  void save(StateWriter s) {
    s.ints(_regs);
    s.ints([token, _enable, _tokenStatus ? 1 : 0, _finishStatus ? 1 : 0]);
  }

  void load(StateReader s) {
    s.intsInto(_regs);
    final f = s.fields(4, 'gc-pe');
    token = f[0];
    _enable = f[1];
    _tokenStatus = f[2] != 0;
    _finishStatus = f[3] != 0;
    _update();
  }

  bool get tokenStatus => _tokenStatus;
  bool get finishStatus => _finishStatus;

  /// The draw done command (BP 0x45).
  void finish() {
    _finishStatus = true;
    _update();
  }

  /// The PE_TOKEN_INT command (BP 0x48).
  void tokenInterrupt(int value) {
    token = value.mask16;
    _tokenStatus = true;
    _update();
  }

  void _update() {
    pi.set(GcIrq.peToken, _tokenStatus && _enable.bit0);
    pi.set(GcIrq.peFinish, _finishStatus && _enable.bit1);
  }

  @override
  int readHalf(int offset) {
    switch (offset & 0xfe) {
      case 0x0a:
        return _enable | (_tokenStatus ? 4 : 0) | (_finishStatus ? 8 : 0);
      case 0x0e:
        return token;
      default:
        return _regs[(offset >> 1).mask7];
    }
  }

  @override
  void writeHalf(int offset, int value) {
    switch (offset & 0xfe) {
      case 0x0a:
        _enable = value.mask2;
        if (value.bit2) _tokenStatus = false;
        if (value.bit3) _finishStatus = false;
        _update();
      case 0x0e:
        token = value.mask16;
      default:
        _regs[(offset >> 1).mask7] = value;
    }
  }
}
