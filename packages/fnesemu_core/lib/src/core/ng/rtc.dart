import '../../util/int.dart';
import '../../util/state.dart';

/// uPD4990A real-time clock for arcade mode.
///
/// Implements the 3-bit command register, 48-bit serial shift register,
/// time/date readback (in BCD), and the periodic time pulse bit read via
/// `REG_STATUS_A` bit 6.
class Upd4990a {
  static const _bcdSecond = 0;
  static const _bcdMinute = 1;
  static const _bcdHour = 2;
  static const _bcdDay = 3;
  static const _bcdWeekdayMonth = 4;
  static const _bcdYear = 5;

  // Fixed baseline date (1995-01-01 00:00:00, Sun) in BCD so execution is
  // deterministic across runs and save states.
  final _time = <int>[0x00, 0x00, 0x00, 0x01, 0x10, 0x95];

  int _shift = 0; // 48-bit shift register (LSB shifted out first)
  int _cmdShift = 0; // 4-bit serial command shift register
  int _dataIn = 0;
  int _clock = 0;
  int _stb = 0;
  int _command = 0;
  int _outputBit = 0;
  int _timePulse = 0;
  int _clocks = 0;

  // Default 1 Hz time pulse (0.5 s half-period at the 12 MHz M68K clock),
  // matching the arcade BIOS calendar check window (57..64 frames per second).
  static const _pulseHalfPeriod = 6000000;

  /// Current serial data bit (read on `REG_STATUS_A` bit 7).
  int get dataOut => _outputBit;

  /// Current periodic pulse bit (read on `REG_STATUS_A` bit 6).
  int get timePulse => _timePulse;

  void reset() {
    _shift = 0;
    _cmdShift = 0;
    _dataIn = 0;
    _clock = 0;
    _stb = 0;
    _command = 0;
    _outputBit = _time[_bcdSecond].mask1;
    _timePulse = 0;
    _clocks = 0;
  }

  /// Advances the internal time-pulse oscillator by [m68Clocks].
  void advance(int m68Clocks) {
    _clocks += m68Clocks;
    while (_clocks >= _pulseHalfPeriod) {
      _clocks -= _pulseHalfPeriod;
      _timePulse ^= 1;
    }
  }

  /// Handles writes to `REG_RTCCTRL` (`$380051`).
  ///
  /// Bit 0 = DATA_IN, Bit 1 = CLK, Bit 2 = STB.
  void writeControl(int value) {
    final newData = value.mask1;
    final newClk = (value >> 1).mask1;
    final newStb = (value >> 2).mask1;

    // Rising edge of STB latches the 4-bit command register.
    if (_stb == 0 && newStb != 0) {
      _command = _cmdShift.mask4;
      _executeCommand(_command);
    }

    // Rising edge of CLK shifts serial data in/out depending on command mode.
    if (_clock == 0 && newClk != 0) {
      _cmdShift = ((_cmdShift >> 1) | (newData << 3)).mask4;
      switch (_command) {
        case 0x01: // Shift register
          _shift = ((_shift >> 1) & 0x7fffffffffff) | (newData << 47);
          _outputBit = _shift.mask1;
        case 0x03: // Time read (shifts out BCD time LSB-first)
          _shift = (_shift >> 1) & 0x7fffffffffff;
          _outputBit = _shift.mask1;
        default:
          _shift = ((_shift >> 1) & 0x7fffffffffff) | (newData << 47);
          _outputBit = _shift.mask1;
      }
    }

    _dataIn = newData;
    _clock = newClk;
    _stb = newStb;
  }

  void _executeCommand(int cmd) {
    switch (cmd) {
      case 0x03: // Read time into shift register
        _shift = _time[_bcdSecond] |
            (_time[_bcdMinute] << 8) |
            (_time[_bcdHour] << 16) |
            (_time[_bcdDay] << 24) |
            (_time[_bcdWeekdayMonth] << 32) |
            (_time[_bcdYear] << 40);
        _outputBit = _shift.mask1;
      case 0x02: // Set time from shift register
        for (var i = 0; i < 6; i++) {
          _time[i] = (_shift >> (i * 8)).mask8;
        }
      case 0x00: // Register hold
      default:
        break;
    }
  }

  void saveState(StateWriter w) {
    w.section('upd4990a');
    w.bytes(_time);
    w.int64(_shift);
    w.int32(_cmdShift);
    w.int32(_dataIn);
    w.int32(_clock);
    w.int32(_stb);
    w.int32(_command);
    w.int32(_outputBit);
    w.int32(_timePulse);
    w.int64(_clocks);
  }

  void loadState(StateReader s) {
    s.section('upd4990a');
    final saved = s.bytes();
    for (var i = 0; i < _time.length && i < saved.length; i++) {
      _time[i] = saved[i];
    }
    _shift = s.int64();
    _cmdShift = s.int32();
    _dataIn = s.int32();
    _clock = s.int32();
    _stb = s.int32();
    _command = s.int32();
    _outputBit = s.int32();
    _timePulse = s.int32();
    _clocks = s.int64();
  }
}
