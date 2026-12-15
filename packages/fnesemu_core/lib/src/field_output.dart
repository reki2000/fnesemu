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
  // The state of the filter for the fields of one parity.
  final _even = _Parity(), _odd = _Parity();
  final _has = [false, false];
  // whether the change of the last field of the parity is known
  final _diffValid = [false, false];
  int _lastParity = -1;
  Uint32List _zeroWords = Uint32List(0);
  Uint8List _zeroRows = Uint8List(0);
  // the pixels of a row that moved, with a word of zeros on each side
  Uint32List _columnWords = Uint32List(0);
  final _none = Int64List(0);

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

  // The masks of the two-pixel form of the luma and of the change test: a
  // 32-bit lane per pixel. A lane holds z = change + 256, and moved is
  // z >= 256 + _threshold + 1 or z <= 256 - _threshold - 1, which bit 15 of
  // z + _above and of _below - z tell.
  static const _lanes00ff = 0x00ff00ff00ff00ff;
  static const _lanes01ff = 0x000001ff000001ff;
  static const _lanes01fe = 0x000001fe000001fe;
  static const _lanes00ffLow = 0x000000ff000000ff;
  static const _lanes0100 = 0x0000010000000100;
  static const _above = 0x00007efb00007efb; // 0x8000 - 261
  static const _below = 0x000080fb000080fb; // 0x8000 + 251
  static const _laneBits = 0x0000000100000001;
  static const _evenBytes = ~0x0101010101010101;

  /// the pixel of the weave, or the bob of the two around it when the low bit
  /// of [moved] is set
  static int _pick(int w, int p, int q, int moved) {
    final bob = (p | q) - (((p ^ q) & 0xfefefefe) >> 1);
    return w ^ ((w ^ bob) & -(moved & 1));
  }

  /// [_pick] for two pixels, whose bits are bit 0 and bit 8 of [moved]
  static int _pickPair(int w, int p, int q, int moved) {
    final bob = (p | q) - (((p ^ q) & _evenBytes) >>> 1);
    final lanes = (moved & 1) | ((moved & 0x100) << 24);
    return w ^ ((w ^ bob) & (lanes * 0xffffffff));
  }

  static int _luma(int c) =>
      ((c >> 16) & 255) + ((c >> 7) & 0x1fe) + (c & 255) >> 2;

  void _present(ImageBuffer raw, ImageBuffer field, int parity) {
    final width = raw.width, rows = field.height, size = width * rows;
    final stride = (width + 3) & ~3, groups = stride >> 2;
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
    // two pixels at a time when the rows are an even number of pixels wide
    final pairs = width.isEven;
    final mine = parity == 0 ? _even : _odd;
    final theirs = parity == 0 ? _odd : _even;
    if (adaptiveMode &&
        (mine.rowMoved.length != rows ||
            mine.bits.length != rows * groups ||
            (pairs
                ? mine.luma64.length != size >> 1
                : mine.luma.length != size))) {
      mine.allocate(rows, groups, size, pairs);
      _has[parity] = false;
      _diffValid[parity] = false;
    }
    // the shared scratch follows the shape of each field on its own: two
    // shapes can have the same number of words in different rows
    if (adaptiveMode) {
      if (_zeroWords.length != rows * groups) {
        _zeroWords = Uint32List(rows * groups);
      }
      if (_zeroRows.length != rows) _zeroRows = Uint8List(rows);
      if (_columnWords.length != groups + 2) {
        _columnWords = Uint32List(groups + 2);
      }
    }
    // a field of the same parity twice in a row is a gap in the delivery
    if (parity == _lastParity) {
      _has[0] = _has[1] = _diffValid[0] = _diffValid[1] = false;
    }
    final out = shown.buffer, weave = raw.buffer;
    var fresh = field.buffer;
    // the rows of a pair are read as 64-bit words
    if (pairs && fresh.offsetInBytes & 7 != 0) {
      fresh = Uint32List.fromList(fresh);
    }
    final other = 1 - parity;
    final adaptive = adaptiveMode && _has[parity];
    final fresh64 = pairs
        ? fresh.buffer.asInt64List(fresh.offsetInBytes, size >> 1)
        : _none;
    final weave64 =
        pairs ? weave.buffer.asInt64List(weave.offsetInBytes, size) : _none;
    final out64 =
        pairs ? out.buffer.asInt64List(out.offsetInBytes, size) : _none;
    final moved = mine.rowMoved, bits = mine.bits;
    if (adaptive) {
      // 1 where the luma of a pixel of this field changed by more than the
      // threshold, a byte per pixel and four bytes in a word
      if (pairs) {
        final history = mine.luma64;
        for (var k = 0; k < rows; k++) {
          var any = 0;
          var j = (k * width) >> 1, o = k * groups;
          for (var g = width >> 2; g > 0; g--, j += 2, o++) {
            final l0 = _luma2(fresh64[j]), l1 = _luma2(fresh64[j + 1]);
            final r0 = _change(l0, history[j]);
            final r1 = _change(l1, history[j + 1]);
            history[j] = l0;
            history[j + 1] = l1;
            bits[o] = _bytes(r0) | (_bytes(r1) << 16);
            any |= r0 | r1;
          }
          if (width & 2 != 0) {
            final l0 = _luma2(fresh64[j]);
            final r0 = _change(l0, history[j]);
            history[j] = l0;
            bits[o] = _bytes(r0);
            any |= r0;
          }
          moved[k] = any == 0 ? 0 : 1;
        }
      } else {
        final before = mine.luma, bytes = bits.buffer.asUint8List();
        for (var k = 0; k < rows; k++) {
          var any = 0;
          final row = k * width, bitRow = k * stride;
          for (var x = 0; x < width; x++) {
            final l = _luma(fresh[row + x]);
            final d = l - before[row + x];
            before[row + x] = l;
            final bit = ((_threshold - (d < 0 ? -d : d)) >> 63) & 1;
            bytes[bitRow + x] = bit;
            any |= bit;
          }
          moved[k] = any;
        }
      }
    }
    // the change of the rows of the other field, from when they arrived
    final useOther = adaptive && _diffValid[other];
    final otherWords = useOther ? theirs.bits : _zeroWords;
    final otherRows = useOther ? theirs.rowMoved : _zeroRows;
    final column = _columnWords;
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
        if (pairs) {
          final ja = a >> 1, jb = b >> 1, jm = missing >> 1;
          for (var j = 0; j < width >> 1; j++) {
            final p = fresh64[ja + j], q = fresh64[jb + j];
            out64[jm + j] = (p | q) - (((p ^ q) & _evenBytes) >>> 1);
          }
        } else {
          for (var x = 0; x < width; x++) {
            final p = fresh[a + x], q = fresh[b + x];
            out[missing + x] = (p | q) - (((p ^ q) & 0xfefefefe) >> 1);
          }
        }
        continue;
      }
      if ((moved[above] | moved[below] | otherRows[k]) == 0) {
        out.setRange(missing, missing + width, weave, missing);
        continue;
      }
      // A pixel moves when a pixel of the rows around it or of the row
      // between them moved, or the pixel on either side did. Four pixels of
      // the masks are one word.
      final ga = above * groups, gb = below * groups, go = k * groups;
      for (var g = 0; g < groups; g++) {
        column[g + 1] = bits[ga + g] | bits[gb + g] | otherWords[go + g];
      }
      column[0] = column[groups + 1] = 0;
      final jm = missing >> 1, ja = a >> 1, jb = b >> 1;
      for (var g = 0, x = 0; g < groups; g++, x += 4) {
        final c = column[g + 1];
        final d = c |
            ((c << 8) & 0xffffffff) |
            (c >> 8) |
            (column[g] >> 24) |
            ((column[g + 2] & 0xff) << 24);
        final at = missing + x;
        if (pairs) {
          final j = jm + (x >> 1), q = ja + (x >> 1), r = jb + (x >> 1);
          if (d == 0) {
            out64[j] = weave64[j];
            if (x + 4 <= width) out64[j + 1] = weave64[j + 1];
          } else {
            out64[j] = _pickPair(weave64[j], fresh64[q], fresh64[r], d);
            if (x + 4 <= width) {
              out64[j + 1] = _pickPair(
                  weave64[j + 1], fresh64[q + 1], fresh64[r + 1], d >> 16);
            }
          }
        } else if (x + 4 > width) {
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
        if (pairs) {
          final history = mine.luma64;
          for (var j = 0; j < size >> 1; j++) {
            history[j] = _luma2(fresh64[j]);
          }
        } else {
          final l = mine.luma;
          for (var x = 0; x < size; x++) {
            l[x] = _luma(fresh[x]);
          }
        }
      }
      _has[parity] = true;
      _diffValid[parity] = adaptive;
    }
    _lastParity = parity;
    _shown = true;
  }

  /// the luma of two pixels, in a 32-bit lane each
  static int _luma2(int v) {
    var t = v & _lanes00ff;
    t = (t + (t >> 16)) & _lanes01ff;
    return ((t + ((v >> 7) & _lanes01fe)) >> 2) & _lanes00ffLow;
  }

  /// bit 0 of each lane of two pixels is set where the luma [l] differs from
  /// [old] by more than the threshold
  static int _change(int l, int old) {
    final z = l + _lanes0100 - old;
    return (((z + _above) | (_below - z)) >> 15) & _laneBits;
  }

  /// the bits of the two lanes of [r] as the bytes of 16 bits
  static int _bytes(int r) => (r | (r >> 24)) & 0x0101;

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

/// The last field of one parity as the filter keeps it: its luma, a 32-bit
/// lane per pixel (two lanes in a 64-bit word for rows of an even width), and
/// the change of each pixel against the field before as one byte per pixel,
/// rows padded to a multiple of 4 bytes, four bytes in a word. The lists are
/// only ever made here, so that the compiler knows their classes.
class _Parity {
  Uint32List luma = Uint32List(0);
  Int64List luma64 = Int64List(0);
  Uint32List bits = Uint32List(0);
  Uint8List rowMoved = Uint8List(0);

  void allocate(int rows, int groups, int size, bool pairs) {
    luma = pairs ? Uint32List(0) : Uint32List(size);
    luma64 = pairs ? Int64List(size >> 1) : Int64List(0);
    bits = Uint32List(rows * groups);
    rowMoved = Uint8List(rows);
  }
}
