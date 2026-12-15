import 'dart:typed_data';

import 'state.dart';
import 'types.dart';

/// How the missing rows of an interlaced picture are shown.
enum Deinterlace {
  /// the rows of the other field as they were (the raw picture)
  weave,

  /// the average of the rows above and below
  bob,

  /// the rows of the other field where the picture is still, the average of
  /// the rows above and below where it moves
  adaptive,
}

/// Writes alternating rows without changing the physical display size.
///
/// [image] is the raw weave: the rows of the last field of each parity. It is
/// what the state holds. With a [mode] other than [Deinterlace.weave], each
/// completed field also makes [picture], the weave with the rows of the other
/// field replaced by the bob or the adaptive filter. The filter keeps a copy
/// of the last field of each parity, never the rows that it made, and none of
/// it is saved.
class FieldOutput {
  ImageBuffer? image;

  Deinterlace _mode = Deinterlace.weave;

  Deinterlace get mode => _mode;

  /// Changing the mode drops the filtered picture and its history; the raw
  /// picture stays. Setting the same mode does nothing.
  set mode(Deinterlace value) {
    if (value == _mode) return;
    _mode = value;
    _clearFilter();
  }

  /// The raw picture, and the filtered one when [mode] asks for it and a field
  /// has completed since the filter was cleared.
  ImageBuffer? get picture {
    final raw = image, shown = _display;
    if (_mode == Deinterlace.weave ||
        !_shown ||
        raw == null ||
        shown == null ||
        shown.width != raw.width ||
        shown.height != raw.height) {
      return raw;
    }
    return shown;
  }

  ImageBuffer? _display;
  bool _shown = false;
  // the luma of the last field of each parity, and the change of each of its
  // pixels against the field of its parity before (valid when _diffValid)
  final _latest = <Uint8List?>[null, null];
  // one byte per pixel, rows padded to a multiple of 4 bytes, with the words
  // of the same bytes
  final _diff = <Uint8List?>[null, null];
  final _diffWords = <Uint32List?>[null, null];
  final _rowMoved = <Uint8List?>[null, null];
  final _has = [false, false];
  final _diffValid = [false, false];
  int _lastParity = -1;
  Uint32List _zeroWords = Uint32List(0);
  Uint8List _zeroRows = Uint8List(0);
  // the pixels of a row that moved, with a word of zeros on each side
  Uint32List _columnWords = Uint32List(0);

  void reset() {
    image = null;
    _clearFilter();
  }

  void _clearFilter() {
    _shown = false;
    _has[0] = _has[1] = _diffValid[0] = _diffValid[1] = false;
    _lastParity = -1;
  }

  /// Puts [field] into the rows of [parity] of the raw picture and returns
  /// it. A [completed] field is one that the scanout has finished; it also
  /// updates the filtered picture. A field made only to answer a read, or a
  /// stale one, passes false and leaves the filter as it is.
  ImageBuffer writeField(ImageBuffer field, int parity,
      {bool completed = true}) {
    assert(parity == 0 || parity == 1);
    var current = image;
    final width = field.width, height = field.height * 2;
    final displayHeight = field.displayHeight ?? field.height;
    if (current == null ||
        current.width != width ||
        current.height != height ||
        current.displayWidth != field.displayWidth ||
        current.displayHeight != displayHeight) {
      current = image = ImageBuffer(width, height,
          Uint32List(width * height)..fillRange(0, width * height, 0xff000000),
          displayWidth_: field.displayWidth, displayHeight: displayHeight);
    }
    final pixels = current.buffer;
    for (var y = 0; y < field.height; y++) {
      final target = (y * 2 + parity) * width;
      pixels.setRange(target, target + width, field.buffer, y * width);
    }
    if (completed && _mode != Deinterlace.weave) {
      _present(current, field, parity);
    }
    return current;
  }

  // A pixel moves when its luma changes by more than this against the field
  // of its parity before. A still picture changes by none; the margin is for
  // the noise of dithering.
  static const _threshold = 4;

  /// the pixel of the weave, or the bob of the two around it when the low bit
  /// of [moved] is set
  static int _pick(int w, int p, int q, int moved) {
    final bob = (p | q) - (((p ^ q) & 0xfefefefe) >> 1);
    return w ^ ((w ^ bob) & -(moved & 1));
  }

  static int _luma(int c) =>
      ((c >> 16) & 255) + ((c >> 7) & 0x1fe) + (c & 255) >> 2;

  void _present(ImageBuffer raw, ImageBuffer field, int parity) {
    final width = raw.width, rows = field.height, size = width * rows;
    final stride = (width + 3) & ~3;
    var shown = _display;
    if (shown == null ||
        shown.width != raw.width ||
        shown.height != raw.height ||
        shown.displayWidth != raw.displayWidth ||
        shown.displayHeight != raw.displayHeight) {
      shown = _display = ImageBuffer(raw.width, raw.height,
          Uint32List(raw.width * raw.height),
          displayWidth_: raw.displayWidth, displayHeight: raw.displayHeight);
      _has[0] = _has[1] = _diffValid[0] = _diffValid[1] = false;
      _lastParity = -1;
    }
    final adaptiveMode = _mode == Deinterlace.adaptive;
    if (adaptiveMode && _latest[parity]?.length != size) {
      _latest[parity] = Uint8List(size);
      final words = Uint32List(rows * stride ~/ 4);
      _diffWords[parity] = words;
      _diff[parity] = words.buffer.asUint8List();
      _rowMoved[parity] = Uint8List(rows);
      _has[parity] = false;
      _diffValid[parity] = false;
      if (_zeroWords.length != words.length) {
        _zeroWords = Uint32List(words.length);
        _zeroRows = Uint8List(rows);
      }
      if (_columnWords.length != stride ~/ 4 + 2) {
        _columnWords = Uint32List(stride ~/ 4 + 2);
      }
    }
    // a field of the same parity twice in a row is a gap in the delivery
    if (parity == _lastParity) {
      _has[0] = _has[1] = _diffValid[0] = _diffValid[1] = false;
    }
    final out = shown.buffer, fresh = field.buffer, weave = raw.buffer;
    final other = 1 - parity;
    final adaptive = adaptiveMode && _has[parity];
    final latest = _latest[parity], diff = _diff[parity];
    final moved = _rowMoved[parity];
    if (adaptive) {
      // 1 where the luma of a pixel of this field changed by more than the
      // threshold, as the rows of the field are written
      final before = latest!, bits = diff!, rowBits = moved!;
      for (var k = 0; k < rows; k++) {
        var any = 0;
        final row = k * width, bitRow = k * stride;
        for (var x = 0; x < width; x++) {
          final l = _luma(fresh[row + x]);
          final d = l - before[row + x];
          before[row + x] = l;
          final bit = ((_threshold - (d < 0 ? -d : d)) >> 63) & 1;
          bits[bitRow + x] = bit;
          any |= bit;
        }
        rowBits[k] = any;
      }
    }
    // the change of the rows of the other field, from when they arrived
    final useOther = adaptive && _diffValid[other];
    final otherWords = useOther ? _diffWords[other]! : _zeroWords;
    final otherRows = useOther ? _rowMoved[other]! : _zeroRows;
    final groups = stride >> 2;
    final column = _columnWords;
    final diffWords = _diffWords[parity];
    for (var k = 0; k < rows; k++) {
      final freshRow = (k * 2 + parity) * width;
      out.setRange(freshRow, freshRow + width, fresh, k * width);
      // the row of the other field between two rows of this one
      final missing = (k * 2 + 1 - parity) * width;
      var above = parity == 0 ? k : k - 1, below = parity == 0 ? k + 1 : k;
      if (above < 0) above = below;
      if (below >= rows) below = above;
      final a = above * width, b = below * width;
      if (!adaptive) {
        for (var x = 0; x < width; x++) {
          final p = fresh[a + x], q = fresh[b + x];
          out[missing + x] = (p | q) - (((p ^ q) & 0xfefefefe) >> 1);
        }
        continue;
      }
      final rowBits = moved!;
      if ((rowBits[above] | rowBits[below] | otherRows[k]) == 0) {
        out.setRange(missing, missing + width, weave, missing);
        continue;
      }
      // A pixel moves when a pixel of the rows around it or of the row
      // between them moved, or the pixel on either side did. Four pixels of
      // the masks are one word.
      final ga = above * groups, gb = below * groups, go = k * groups;
      for (var g = 0; g < groups; g++) {
        column[g + 1] =
            diffWords![ga + g] | diffWords[gb + g] | otherWords[go + g];
      }
      column[0] = column[groups + 1] = 0;
      for (var g = 0, x = 0; g < groups; g++, x += 4) {
        final c = column[g + 1];
        final d = c |
            ((c << 8) & 0xffffffff) |
            (c >> 8) |
            (column[g] >> 24) |
            ((column[g + 2] & 0xff) << 24);
        final at = missing + x;
        if (x + 4 > width) {
          for (var i = 0, s = d; x + i < width; i++, s >>= 8) {
            out[at + i] =
                _pick(weave[at + i], fresh[a + x + i], fresh[b + x + i], s);
          }
        } else if (d == 0) {
          out[at] = weave[at];
          out[at + 1] = weave[at + 1];
          out[at + 2] = weave[at + 2];
          out[at + 3] = weave[at + 3];
        } else {
          var s = d;
          for (var i = 0; i < 4; i++, s >>= 8) {
            out[at + i] =
                _pick(weave[at + i], fresh[a + x + i], fresh[b + x + i], s);
          }
        }
      }
    }
    if (adaptiveMode) {
      if (!adaptive) {
        // the first field of this parity: only its luma
        final l = latest!;
        for (var x = 0; x < size; x++) {
          l[x] = _luma(fresh[x]);
        }
      }
      _has[parity] = true;
      _diffValid[parity] = adaptive;
    }
    _lastParity = parity;
    _shown = true;
  }

  void saveState(StateWriter w) {
    final current = image;
    if (current == null) {
      w.ints(const []);
      return;
    }
    w.ints([current.width, current.height, current.displayWidth,
      current.displayHeight ?? current.height]);
    w.bytes(current.bytes);
  }

  void loadState(StateReader s) {
    final size = s.ints();
    if (size.isEmpty) {
      reset();
      return;
    }
    if (size.length != 4 || size.any((n) => n <= 0 || n > 4096)) {
      throw const StateMismatch('field output dimensions');
    }
    final pixels = Uint32List(size[0] * size[1]);
    s.bytesInto(pixels.buffer.asUint8List());
    image = ImageBuffer(size[0], size[1], pixels,
        displayWidth_: size[2], displayHeight: size[3]);
    _clearFilter();
  }
}
