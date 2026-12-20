import 'dart:typed_data';

import '../../../util/int.dart';
import '../../../util/state.dart';
import '../bus.dart';
import '../io/pi.dart';
import 'gx.dart';
import '../../../util/bytedata.dart';

/// The command processor registers at 0x0c000000 (YAGCD 5.1). The 32-bit
/// FIFO pointers are pairs of halfwords, the low half at the lower
/// address.
///
/// The commands are executed as the write-gather pipe delivers them, so
/// the GP is always idle and its FIFO always drained: the read pointer
/// follows the write pointer and the distance stays zero.
class GcCp extends GcHalfDevice {
  static const base = 0x20, end = 0x24, highMark = 0x28, lowMark = 0x2c;
  static const distance = 0x30, writePointer = 0x34, readPointer = 0x38;
  static const breakpoint = 0x3c;

  final _regs = Uint16List(0x40);

  void reset() => _regs.fillRange(0, _regs.length, 0);

  void save(StateWriter s) => s.ints(_regs);

  void load(StateReader s) => s.intsInto(_regs);

  int pointer(int offset) =>
      _regs[(offset >> 1) + 1] << 16 | _regs[offset >> 1];

  void setPointer(int offset, int value) {
    _regs[offset >> 1] = value.mask16;
    _regs[(offset >> 1) + 1] = (value >> 16).mask16;
  }

  @override
  int readHalf(int offset) {
    switch (offset & 0x7e) {
      case 0x00:
        // GP idle for commands and for reading
        return 0x0c;
      case 0x04:
        return 0;
      default:
        return _regs[(offset >> 1).mask6];
    }
  }

  @override
  void writeHalf(int offset, int value) {
    final i = (offset >> 1).mask6;
    _regs[i] = value;
    if (i == (writePointer >> 1) || i == (writePointer >> 1) + 1) {
      // the FIFO is drained at once
      setPointer(readPointer, pointer(writePointer));
      setPointer(distance, 0);
    }
  }

  /// Advances the write pointer past a 32-byte burst of the write-gather
  /// pipe, wrapping at the end of the FIFO.
  void burst() {
    final b = pointer(base), e = pointer(end);
    var w = pointer(writePointer) + 32;
    if (e > b && w > e) w = b;
    setPointer(writePointer, w);
    setPointer(readPointer, w);
    setPointer(distance, 0);
  }
}

/// The command stream: the write-gather pipe at 0x0c008000 and the parser
/// of the GX commands (YAGCD 5.11.5), which it runs as soon as a command
/// is complete.
class GcFifo {
  final GcGx gx;
  final GcBus bus;
  final GcPi pi;
  final GcCp cp;

  Uint8List _buf = Uint8List(0x10000);
  ByteData _data = ByteData(0);
  int _head = 0, _tail = 0;

  /// The bytes of the current 32-byte burst.
  final _burst = Uint8List(32);
  int _gathered = 0;

  /// A write of WPAR resets the pipe: the bytes of a burst that is not
  /// complete are dropped. This is an assumption from the software, which
  /// waits for WPAR[BNE] and writes WPAR before it points the PI at a new
  /// FIFO and takes the size of what it wrote from the write pointer.
  void resetGather() => _gathered = 0;

  int _depth = 0;

  GcFifo(this.gx, this.bus, this.pi, this.cp) {
    _data = _buf.buffer.asByteData();
  }

  void reset() {
    _head = _tail = _gathered = 0;
  }

  /// Saves the bytes of the commands that are not complete yet and the
  /// burst the pipe is gathering.
  void save(StateWriter s) {
    s.bytes(Uint8List.sublistView(_buf, _head, _tail));
    s.bytes(_burst);
    s.int32(_gathered);
  }

  void load(StateReader s) {
    final pending = s.bytes();
    var size = _buf.length;
    while (pending.length + 4 > size ~/ 2) {
      size *= 2;
    }
    if (size != _buf.length) {
      _buf = Uint8List(size);
      _data = _buf.buffer.asByteData();
    }
    _head = 0;
    _buf.setRange(0, pending.length, pending);
    _tail = pending.length;
    s.bytesInto(_burst);
    _gathered = s.int32();
  }

  /// A CPU write of [size] bytes (1, 2 or 4) to the write-gather pipe.
  void write(int size, int value) {
    if (_tail + 4 > _buf.length) _grow();
    final buf = _buf;
    switch (size) {
      case 1:
        buf[_tail++] = value;
        _gather(value);
      case 2:
        buf[_tail++] = value >> 8;
        buf[_tail++] = value;
        _gather(value >> 8);
        _gather(value);
      default:
        buf[_tail++] = value >> 24;
        buf[_tail++] = value >> 16;
        buf[_tail++] = value >> 8;
        buf[_tail++] = value;
        _gather(value >> 24);
        _gather(value >> 16);
        _gather(value >> 8);
        _gather(value);
    }
    _head = run(_buf, _data, _head, _tail);
    if (_head == _tail) _head = _tail = 0;
  }

  void _grow() {
    final pending = _tail - _head;
    var size = _buf.length;
    while (pending + 4 > size ~/ 2) {
      size *= 2;
    }
    if (size == _buf.length) {
      _buf.setRange(0, pending, _buf, _head);
    } else {
      final next = Uint8List(size)..setRange(0, pending, _buf, _head);
      _buf = next;
      _data = next.buffer.asByteData();
    }
    _head = 0;
    _tail = pending;
  }

  /// Collects the bytes of the 32-byte bursts that the pipe writes to the
  /// FIFO in main memory at the PI write pointer. The pointer wraps from
  /// past the end pointer to the base (assumption: the end pointer is the
  /// last word of the FIFO, which the PI stores 32-byte aligned). Without
  /// a FIFO set up in the PI (end <= base) nothing is written.
  @pragma('vm:prefer-inline')
  void _gather(int byte) {
    _burst[_gathered++] = byte;
    if (_gathered < 32) return;
    _gathered = 0;
    if (pi.fifoEnd <= pi.fifoBase) return;
    var w = pi.fifoWrite;
    final ram = bus.ram;
    if (w >= 0 && w + 32 <= ram.length) {
      ram.setRange(w, w + 32, _burst);
    }
    w += 32;
    if (w > pi.fifoEnd) w = pi.fifoBase;
    pi.fifoWrite = w;
    cp.burst();
  }

  /// Runs the complete commands of [bytes] from [pos] up to [end]. Returns
  /// the position of the first command that is not complete.
  int run(Uint8List bytes, ByteData data, int pos, int end) {
    while (pos < end) {
      final op = bytes[pos];
      if (op >= 0x80) {
        if (op >= 0xc0) {
          _unknown(op);
          pos++;
          continue;
        }
        if (pos + 3 > end) return pos;
        final count = data.getUint16BE(pos + 1);
        final size = gx.loader.vertexSize(op.mask3) * count;
        if (pos + 3 + size > end) return pos;
        gx.draw((op >> 3).mask3, op.mask3, count, data, pos + 3);
        pos += 3 + size;
        continue;
      }
      switch (op) {
        case 0x00:
          pos++;
        case 0x08:
          if (pos + 6 > end) return pos;
          gx.loadCp(bytes[pos + 1], data.getUint32BE(pos + 2));
          pos += 6;
        case 0x10:
          if (pos + 5 > end) return pos;
          final n = data.getUint16BE(pos + 1) + 1;
          if (pos + 5 + n * 4 > end) return pos;
          final address = data.getUint16BE(pos + 3);
          for (var i = 0; i < n; i++) {
            gx.xf.write(address + i, data.getUint32BE(pos + 5 + i * 4));
          }
          gx.xfWritten();
          pos += 5 + n * 4;
        case 0x20:
        case 0x28:
        case 0x30:
        case 0x38:
          if (pos + 5 > end) return pos;
          gx.loadXfIndexed((op - 0x20) >> 3, data.getUint32BE(pos + 1));
          pos += 5;
        case 0x40:
          if (pos + 9 > end) return pos;
          _callList(data.getUint32BE(pos + 1), data.getUint32BE(pos + 5));
          pos += 9;
        case 0x48:
          // invalidate the vertex cache: no cache to invalidate
          pos++;
        case 0x61:
          if (pos + 5 > end) return pos;
          gx.loadBp(data.getUint32BE(pos + 1));
          pos += 5;
        default:
          _unknown(op);
          pos++;
      }
    }
    return pos;
  }

  void _unknown(int op) {
    final key = 'cmd 0x${op.hex}';
    gx.unimplemented[key] = (gx.unimplemented[key] ?? 0) + 1;
  }

  /// Runs a display list of [size] bytes at [address] in main memory. A
  /// command cut by the end of the list is dropped.
  void _callList(int address, int size) {
    address &= 0x3ffffe0;
    final ram = bus.ram;
    var end = address + size;
    if (end > ram.length) end = ram.length;
    if (address >= end) return;
    if (_depth >= 8) {
      gx.unimplemented['nested display list'] =
          (gx.unimplemented['nested display list'] ?? 0) + 1;
      return;
    }
    _depth++;
    final stop = run(ram, gx.ramData, address, end);
    _depth--;
    if (stop < end) {
      gx.unimplemented['display list cut'] =
          (gx.unimplemented['display list cut'] ?? 0) + 1;
    }
  }
}
