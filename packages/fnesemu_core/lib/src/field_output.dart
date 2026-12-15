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
  // the last field of each parity and whether it is there
  final _history = <Uint32List?>[null, null];
  final _hasHistory = [false, false];
  int _lastParity = -1;
  Uint8List _motion = Uint8List(0);
  Uint8List _still = Uint8List(0);

  void reset() {
    image = null;
    _clearFilter();
  }

  void _clearFilter() {
    _shown = false;
    _hasHistory[0] = _hasHistory[1] = false;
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

  // the weight of the bob for a luma difference: 0 up to 6, 256 from 18
  static final _blend = Uint16List.fromList([
    for (var d = 0; d < 256; d++)
      d <= 6 ? 0 : (d >= 18 ? 256 : (d - 6) * 256 ~/ 12)
  ]);

  void _present(ImageBuffer raw, ImageBuffer field, int parity) {
    final width = raw.width, rows = field.height;
    var shown = _display;
    if (shown == null ||
        shown.width != raw.width ||
        shown.height != raw.height ||
        shown.displayWidth != raw.displayWidth ||
        shown.displayHeight != raw.displayHeight) {
      shown = _display = ImageBuffer(raw.width, raw.height,
          Uint32List(raw.width * raw.height),
          displayWidth_: raw.displayWidth, displayHeight: raw.displayHeight);
      _hasHistory[0] = _hasHistory[1] = false;
      _lastParity = -1;
    }
    var history = _history[parity];
    if (history == null || history.length != width * rows) {
      history = _history[parity] = Uint32List(width * rows);
      _hasHistory[parity] = false;
    }
    // a field of the same parity twice in a row is a gap in the delivery
    if (parity == _lastParity) _hasHistory[0] = _hasHistory[1] = false;
    final out = shown.buffer, fresh = field.buffer, weave = raw.buffer;
    final adaptive = _mode == Deinterlace.adaptive && _hasHistory[parity];
    if (adaptive) {
      if (_motion.length < width * rows) {
        _motion = Uint8List(width * rows);
        _still = Uint8List(rows);
      }
      final motion = _motion, still = _still;
      for (var y = 0; y < rows; y++) {
        final base = y * width;
        var peak = 0;
        for (var x = base, end = base + width; x < end; x++) {
          final a = fresh[x], b = history[x];
          final d = (((a >> 16) & 255) + ((a >> 7) & 0x1fe) + (a & 255) >> 2) -
              (((b >> 16) & 255) + ((b >> 7) & 0x1fe) + (b & 255) >> 2);
          final m = d < 0 ? -d : d;
          motion[x] = m;
          if (m > peak) peak = m;
        }
        still[y] = peak <= 6 ? 1 : 0;
      }
    }
    final blend = _blend, still = _still;
    for (var k = 0; k < rows; k++) {
      final freshRow = (k * 2 + parity) * width;
      out.setRange(freshRow, freshRow + width, fresh, k * width);
      // the row of the other field between two rows of this one
      final missing = (k * 2 + 1 - parity) * width;
      var above = parity == 0 ? k : k - 1, below = parity == 0 ? k + 1 : k;
      if (above < 0) above = below;
      if (below >= rows) below = above;
      if (adaptive && still[above] == 1 && still[below] == 1) {
        out.setRange(missing, missing + width, weave, missing);
        continue;
      }
      final a = above * width, b = below * width;
      if (!adaptive) {
        for (var x = 0; x < width; x++) {
          final p = fresh[a + x], q = fresh[b + x];
          out[missing + x] = (p | q) - (((p ^ q) & 0xfefefefe) >> 1);
        }
        continue;
      }
      final motion = _motion;
      for (var x = 0; x < width; x++) {
        final ma = motion[a + x], mb = motion[b + x];
        final t = blend[ma > mb ? ma : mb];
        final w = weave[missing + x];
        if (t == 0) {
          out[missing + x] = w;
          continue;
        }
        final p = fresh[a + x], q = fresh[b + x];
        final bob = (p | q) - (((p ^ q) & 0xfefefefe) >> 1);
        if (t == 256) {
          out[missing + x] = bob;
          continue;
        }
        final u = 256 - t;
        final rb =
            (((w & 0xff00ff) * u + (bob & 0xff00ff) * t) >> 8) & 0xff00ff;
        final ag =
            (((w >> 8) & 0xff00ff) * u + ((bob >> 8) & 0xff00ff) * t) &
                0xff00ff00;
        out[missing + x] = rb | ag;
      }
    }
    if (_mode == Deinterlace.adaptive) {
      history.setRange(0, width * rows, fresh);
      _hasHistory[parity] = true;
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
