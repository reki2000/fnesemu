import 'dart:typed_data';

import '../../../field_output.dart' show FieldProducer, createFieldOutput;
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

  // the screen image is the progressive picture of this output
  final FieldProducer _video;
  Uint32List _pixels = Uint32List(0);

  /// The source words of each line of [_pixels] that [_scanWords]
  /// converted, valid where [_scanned] is set, so that a line whose words
  /// are the same is not converted again.
  Uint32List _sources = Uint32List(0);
  Uint8List _scanned = Uint8List(0);

  /// The RAM as host-order words, for lines that lie in it.
  final Uint32List _words;

  /// The clamp of a color channel to 0..255, by the channel plus
  /// [_clampBias].
  final _clamp8 = Uint8List(768);
  static const _clampBias = 256;

  GcVi(this.bus, this.pi, {FieldProducer? video})
      : _video = video ?? createFieldOutput().producer,
        _words = bus.ram.buffer
            .asUint32List(bus.ram.offsetInBytes, bus.ram.length >> 2) {
    for (var i = 0; i < _clamp8.length; i++) {
      final v = i - _clampBias;
      _clamp8[i] = v < 0 ? 0 : v > 255 ? 255 : v;
    }
  }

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
    // the same pixels while the shape stays, so that the lines that did not
    // change are not converted again; a new surface starts the cache again
    final surface = _video.beginPicture(
        width, height, width, interlaced ? height : height * 2);
    if (!identical(surface, _pixels)) {
      _pixels = surface;
      _sources = Uint32List(width * height >> 1);
      _scanned = Uint8List(height);
    }
    final top = _fieldAddress(0x1c), bottom = _fieldAddress(0x24);
    final span = (interlaced ? (height + 1) >> 1 : height) * stride;
    beforeScan?.call(top, top + span);
    beforeScan?.call(bottom, bottom + span);
    for (var y = 0; y < height; y++) {
      final field = interlaced && y.isOdd ? bottom : top;
      final source = field + (interlaced ? y >> 1 : y) * stride;
      _scanLine(source, y, width);
    }
    _video.commitPicture();
    return _video.picture!;
  }

  /// Converts one line of YCbCr 4:2:2 pairs (Y1 Cb Y2 Cr) to RGBA.
  void _scanLine(int address, int y, int width) {
    final out = y * width;
    if (address & 3 == 0 &&
        address >= 0 &&
        address + width * 2 <= bus.ram.length &&
        Endian.host == Endian.little) {
      final word = address >> 2, n = width >> 1, at = y * n;
      final words = _words, sources = _sources;
      if (_scanned[y] != 0) {
        var i = 0;
        while (i < n && words[word + i] == sources[at + i]) {
          i++;
        }
        if (i == n) return;
      }
      _scanWords(word, out, width);
      sources.setRange(at, at + n, words, word);
      _scanned[y] = 1;
      return;
    }
    _scanned[y] = 0;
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

  /// [_scanLine] of an aligned line in RAM, read as words: a channel
  /// (Y << 8 + c) >> 8 is Y + (c >> 8), clamped through a table.
  void _scanWords(int word, int out, int width) {
    final words = _words, pixels = _pixels, clamp = _clamp8;
    for (var x = 0; x < width; x += 2, word++) {
      final w = words[word];
      final cb = (w >> 8 & 0xff) - 128, cr = (w >> 24) - 128;
      final r = (351 * cr >> 8) + _clampBias,
          g = (-179 * cr - 86 * cb >> 8) + _clampBias,
          b = (443 * cb >> 8) + _clampBias;
      final y1 = w & 0xff, y2 = w >> 16 & 0xff;
      pixels[out + x] = 0xff000000 |
          clamp[y1 + b] << 16 |
          clamp[y1 + g] << 8 |
          clamp[y1 + r];
      pixels[out + x + 1] = 0xff000000 |
          clamp[y2 + b] << 16 |
          clamp[y2 + g] << 8 |
          clamp[y2 + r];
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
