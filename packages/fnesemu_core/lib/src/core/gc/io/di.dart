import 'dart:typed_data';

import '../../../util/state.dart';
import '../bus.dart';
import '../disc.dart';
import 'pi.dart';

/// The DVD interface at 0x0c006000 with the drive behind it: the command
/// buffers, the DMA into main memory and the transfer, error and break
/// interrupts, as YAGCD chapter 5 lists them.
///
/// A command completes after a delay of [_latency] plus [_clocksPerByte]
/// per byte, faster than the drive of the console (about 3 MB/s), so that
/// loading does not stall. The inquiry reply (drive revision, device code
/// and release date) is a plausible value; the document gives the layout,
/// not the values of a retail drive.
class GcDi extends GcWordDevice {
  static const _latency = 20000, _clocksPerByte = 16;

  final GcBus bus;
  final GcPi pi;

  /// The disc in the drive, or null with the cover open or no disc.
  GcDisc? disc;

  int _status = 0, _cover = 0, _mar = 0, _length = 0, _control = 0;
  int _immediate = 0, _error = 0;
  final _command = Uint32List(3);

  /// Cycles until the running command completes; negative when idle.
  int _remaining = -1;

  /// Commands that are not implemented, by opcode.
  final unknownCommands = <int, int>{};

  GcDi(this.bus, this.pi);

  void reset() {
    _status = _mar = _length = _control = _immediate = _error = 0;
    _cover = disc == null ? 1 : 0;
    _command.fillRange(0, 3, 0);
    _remaining = -1;
    _update();
  }

  void save(StateWriter s) {
    s.section('gc-di');
    s.ints([
      _status,
      _cover,
      _mar,
      _length,
      _control,
      _immediate,
      _error,
      _remaining,
    ]);
    s.ints(_command);
  }

  void load(StateReader s) {
    s.section('gc-di');
    final f = s.fields(8, 'gc-di');
    _status = f[0];
    _cover = f[1];
    _mar = f[2];
    _length = f[3];
    _control = f[4];
    _immediate = f[5];
    _error = f[6];
    _remaining = f[7];
    s.intsInto(_command);
    _update();
  }

  @override
  int readWord(int offset) => switch (offset) {
        0x00 => _status,
        0x04 => _cover,
        0x08 || 0x0c || 0x10 => _command[(offset - 8) >> 2],
        0x14 => _mar,
        0x18 => _length,
        0x1c => _control,
        0x20 => _immediate,
        0x24 => 0, // DICFG
        _ => 0,
      };

  @override
  void writeWord(int offset, int value) {
    switch (offset) {
      case 0x00:
        // bits 6, 4 and 2 clear when written with one; the masks are kept
        _status = _status & ~(value & 0x54) & 0x54 | value & 0x2a;
        if (value & 1 != 0) _status |= 1; // break request
        _update();
      case 0x04:
        _cover = _cover & ~(value & 4) & 5 | value & 2;
        _update();
      case 0x08 || 0x0c || 0x10:
        _command[(offset - 8) >> 2] = value;
      case 0x14:
        _mar = value & 0x03ffffe0;
      case 0x18:
        _length = value & 0x03ffffe0;
      case 0x1c:
        _control = value & 7;
        if (value & 1 != 0) _start();
      case 0x20:
        _immediate = value;
    }
  }

  void _update() {
    final s = _status;
    pi.set(
        GcIrq.di,
        s & 0x40 != 0 && s & 0x20 != 0 ||
            s & 0x10 != 0 && s & 0x08 != 0 ||
            s & 0x04 != 0 && s & 0x02 != 0 ||
            _cover & 6 == 6);
  }

  void _start() {
    final op = _command[0] >> 24;
    var bytes = 0;
    switch (op) {
      case 0xa8 || 0x12:
        bytes = _length;
    }
    _remaining = _latency + bytes * _clocksPerByte;
  }

  /// Advances the running command by [clocks] CPU cycles.
  void tick(int clocks) {
    if (_remaining < 0) return;
    _remaining -= clocks;
    if (_remaining <= 0 && _finish()) _remaining = -1;
  }

  /// Executes the command at its completion; false when it waits for the
  /// drive to read a sector.
  bool _finish() {
    final op = _command[0] >> 24, disc = this.disc;
    var error = false;
    switch (op) {
      case 0xa8: // read sectors, or the disc ID with subcommand 0x40
        if (disc == null) {
          error = true;
          _error = 0x023a00; // medium not present
          break;
        }
        final sub = _command[0] & 0xff;
        final position = sub == 0x40 ? 0 : _command[1] << 2;
        final length = sub == 0x40 ? 0x20 : _length;
        if (_mar + length > bus.ram.length) {
          error = true;
          _error = 0x052100;
          break;
        }
        if (!disc.readInto(position, length, bus.ram, _mar)) {
          _remaining = 1000;
          return false;
        }
        _mar += length;
        _length = 0;
      case 0x12: // inquiry: revision, device code, release date
        if (_mar + 0x20 <= bus.ram.length) {
          bus.ram.fillRange(_mar, _mar + 0x20, 0);
          bus.write32(_mar, 0x00020000);
          bus.write32(_mar + 4, 0x20020402);
          _mar += 0x20;
        }
        _length = 0;
      case 0xab || 0xe1 || 0xe3 || 0xe4:
      // seek, audio stream, stop motor, audio enable: nothing to move
      case 0xe2: // audio stream status
        _immediate = 0;
      case 0xe0: // request error
        _immediate = _error;
        _error = 0;
      default:
        unknownCommands[op] = (unknownCommands[op] ?? 0) + 1;
        _error = 0x052000; // invalid command
        error = true;
    }
    _control &= ~1;
    _status |= error ? 0x04 : 0x10;
    _update();
    return true;
  }
}
