import 'dart:typed_data';

import '../../../types.dart';
import '../../../util/state.dart';
import '../bus.dart';
import 'pi.dart';

/// The video interface at 0x0c002000. It counts the lines of the video
/// frame, raises the display interrupts and scans the external framebuffer
/// (XFB) out of main memory into the screen image.
///
/// Registers follow YAGCD chapter 5. The document leaves the framebuffer
/// stride and width unclear: the picture configuration register (0x48) is
/// taken as the stride of a field line in 32-byte units (bits 0-7) and the
/// width in 16-pixel units (bits 8-14). Its reset value 0x2850 then reads a
/// 640 pixel line and steps two frame lines (2560 bytes) per field line,
/// as an interlaced field of a progressive framebuffer needs. The frame of an interlaced mode takes its even lines
/// from the top field (TFBL) and its odd lines from the bottom field (BFBL).
class GcVi extends GcHalfDevice {
  /// Lines of an NTSC frame; a field is 262.5 of them.
  static const frameLines = 525;

  final GcBus bus;
  final GcPi pi;

  final _regs = Uint16List(0x40);

  /// The current line of the frame, 1..[frameLines].
  int line = 1;

  ImageBuffer _image = ImageBuffer.empty();
  Uint32List _pixels = Uint32List(0);

  GcVi(this.bus, this.pi);

  void reset() {
    _regs.fillRange(0, _regs.length, 0);
    // NTSC 640x480 interlaced. DCR is left disabled: software that finds
    // the VI enabled takes the timing as set up and waits for the retrace
    // interrupts of DI0 and DI1, whose values the boot ROM leaves are not
    // known; with the VI disabled the software programs all of them.
    _regs[0x00 >> 1] = 0x0f06; // VTR: 240 active lines, 6 equalization
    _regs[0x02 >> 1] = 0x0000; // DCR: disabled, interlaced, NTSC
    _regs[0x48 >> 1] = 0x2850; // picture configuration
    _regs[0x4a >> 1] = 0x0100; // horizontal scaling off
    line = 1;
    _update();
  }

  void save(StateWriter s) {
    s.section('gc-vi');
    s.ints(_regs);
    s.int32(line);
  }

  void load(StateReader s) {
    s.section('gc-vi');
    s.intsInto(_regs);
    line = s.int32();
    _update();
  }

  int _word(int offset) => _regs[offset >> 1] << 16 | _regs[(offset >> 1) + 1];

  @override
  int readHalf(int offset) => switch (offset & 0x7e) {
        0x2c => line & 0x7ff, // DPV
        0x2e => 1, // DPH: the line is not divided into pixels
        _ => _regs[(offset & 0x7e) >> 1],
      };

  @override
  void writeHalf(int offset, int value) {
    final i = (offset & 0x7e) >> 1;
    if (i >= 0x18 && i < 0x20 && i.isEven) {
      // the high half of DI0..DI3: the status bit (15) only clears
      value = value & 0x7fff | value & _regs[i] & 0x8000;
    }
    _regs[i] = value;
    if (i >= 0x18 && i < 0x20) _update();
  }

  /// Advances to the next line and raises the display interrupts whose
  /// line it is. Returns true at the end of a field.
  bool nextLine() {
    line = line == frameLines ? 1 : line + 1;
    for (var n = 0; n < 4; n++) {
      final i = 0x18 + n * 2, hi = _regs[i];
      if (hi & 0x1000 != 0 && hi & 0x3ff == line) _regs[i] = hi | 0x8000;
    }
    _update();
    return line == 1 || line == 264;
  }

  void _update() {
    var active = false;
    for (var n = 0; n < 4; n++) {
      final hi = _regs[0x18 + n * 2];
      if (hi & 0x9000 == 0x9000) active = true;
    }
    pi.set(GcIrq.vi, active);
  }

  int _fieldAddress(int offset) {
    final v = _word(offset);
    return v & 0x10000000 != 0 ? (v & 0xffffff) << 5 : v & 0xffffff;
  }

  /// Called with each framebuffer range before [image] scans it, so that
  /// a renderer can deliver a copy that it has not written to RAM yet.
  void Function(int from, int to)? beforeScan;

  /// The screen image: the frame scanned from the external framebuffer.
  ImageBuffer image() {
    final config = _regs[0x48 >> 1];
    var width = (config >> 8 & 0x7f) * 16;
    if (width == 0 || width > 720) width = 640;
    var stride = (config & 0xff) * 32;
    if (stride == 0) stride = width * 2;
    var fieldLines = _regs[0] >> 4 & 0x3ff;
    if (fieldLines == 0 || fieldLines > 300) fieldLines = 240;
    final interlaced = _regs[0x02 >> 1] & 4 == 0;
    final height = interlaced ? fieldLines * 2 : fieldLines;
    if (_image.width != width || _image.height != height) {
      _pixels = Uint32List(width * height);
      _image = ImageBuffer(width, height, _pixels,
          displayHeight: interlaced ? null : height * 2);
    }
    final top = _fieldAddress(0x1c), bottom = _fieldAddress(0x24);
    final span = (interlaced ? (height + 1) >> 1 : height) * stride;
    beforeScan?.call(top, top + span);
    beforeScan?.call(bottom, bottom + span);
    for (var y = 0; y < height; y++) {
      final field = interlaced && y.isOdd ? bottom : top;
      final source = field + (interlaced ? y >> 1 : y) * stride;
      _scanLine(source, y * width, width);
    }
    return _image;
  }

  /// Converts one line of YCbCr 4:2:2 pairs (Y1 Cb Y2 Cr) to RGBA.
  void _scanLine(int address, int out, int width) {
    final ram = bus.ram;
    for (var x = 0; x < width; x += 2, address += 4) {
      if (address < 0 || address + 4 > ram.length) {
        _pixels[out + x] = _pixels[out + x + 1] = 0xff000000;
        continue;
      }
      final y1 = ram[address], cb = ram[address + 1] - 128,
          y2 = ram[address + 2], cr = ram[address + 3] - 128;
      // fixed point of R = Y + 1.371 Cr, G = Y - 0.698 Cr - 0.336 Cb,
      // B = Y + 1.732 Cb (YAGCD chapter 17)
      final r = 351 * cr, g = -179 * cr - 86 * cb, b = 443 * cb;
      _pixels[out + x] = _rgb(y1, r, g, b);
      _pixels[out + x + 1] = _rgb(y2, r, g, b);
    }
  }

  @pragma('vm:prefer-inline')
  static int _rgb(int y, int r, int g, int b) {
    final y8 = y << 8;
    return 0xff000000 |
        _clamp(y8 + b) << 16 |
        _clamp(y8 + g) << 8 |
        _clamp(y8 + r);
  }

  @pragma('vm:prefer-inline')
  static int _clamp(int v) => v < 0 ? 0 : v > 0xffff ? 0xff : v >> 8;
}
