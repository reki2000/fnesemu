import 'dart:typed_data';

import 'state.dart';
import 'types.dart';
import 'util/int.dart';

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

/// How the interlaced pictures of a core are shown. The caller that owns the
/// preference sets it; it cannot be read back, and a core holds a
/// [FieldProducer] and never this.
abstract interface class FieldOutputConfig {
  set mode(Deinterlace value);
}

/// The two handles of one output: the core makes the fields through
/// [producer], and exposes [config] to whoever owns the preference.
typedef FieldOutputHandles = ({
  FieldProducer producer,
  FieldOutputConfig config
});

/// Makes an output of the fields of a core. The component is not nameable
/// from the handles, so that a core cannot reach the mode.
FieldOutputHandles createFieldOutput(
    {int fill = FieldOutput.black, Uint32List Function(int)? allocate}) {
  final output = FieldOutput(fill: fill, allocate: allocate);
  return (producer: output, config: output);
}

/// Where a scanline writer puts the rows of a picture: the pixel of the row
/// [k] and the column [x] is `buffer[offset + k * stride + x]`.
final class ScanTarget {
  const ScanTarget(this.buffer, this.offset, this.stride);
  final Uint32List buffer;
  final int offset, stride;
}

/// What a core that produces the fields of a picture can do with its output.
/// It names the picture and the field that the core makes and writes where it
/// is told; how the picture is shown is not its concern.
///
/// A field is made as: [beginField], the writes into the plane that it gives
/// (all of it, as the plane holds the pixels of an earlier field), and then
/// one of [commitField] (the scanout finished it), [publishRawField] (it
/// answers a read or is stale) or [discardField] (it was abandoned). The plane
/// is contiguous, of exactly the rows asked for, and isolated from every
/// picture until then: a producer that can be interrupted, aborted or paused
/// harms nothing, whatever the mode, and one that fills the plane from the
/// GPU can read into it. The rows are numbered from the first of the plane
/// whatever the parity. The producer keeps the progress of the field, such as
/// the rows that it wrote and the pending field of its state; the output sees
/// the end only. A change of the mode that comes while a field is made is
/// taken with it. [picture] is what to show, [image] the raw rows for
/// states and debug views.
abstract interface class FieldProducer {
  Uint32List beginField(
      int width, int rows, int displayWidth, int displayHeight);
  void commitField(int parity);
  void publishRawField(int parity);
  void discardField();

  /// Gives the raw picture of a producer that writes the rows of its output
  /// one by one, a scanline writer, its geometry: [width] x [height] pixels
  /// shown at [displayWidth] x [displayHeight], in one list that is returned.
  /// The list keeps the pixels that it holds when it has the length of the
  /// new picture (a picture of other rows is then read as a new one), and is
  /// new, of the fill value, otherwise or when [clear]. The list is as long as
  /// [length] when it is given, and then may be longer than the picture: the
  /// rows are [width] apart, and the pixels after the last one are kept as
  /// they are, wherever the planes own the pixels. It is also the list
  /// to load a state into. Calling it ends the scan under way, keeping the
  /// rows that were written, and drops the history of the filter.
  Uint32List configureRaw(
      int width, int height, int displayWidth, int displayHeight,
      {bool clear = false, int? length});

  /// Starts the scan of a picture of the geometry of [configureRaw]; an
  /// [interlaced] one is the rows of [parity], [height] / 2 of them, and the
  /// others all the rows. The rows from [firstRow] come, those before it are
  /// as they were. The rows are written where the target says, whatever the
  /// mode, and each one is reported done with [scanRows], in order.
  ScanTarget beginScan(
      {required bool interlaced, required int parity, int firstRow = 0});

  /// the rows from the first that are written
  void scanRows(int rows);

  /// The row [row] of the scan under way is a progressive row: a line that
  /// both fields show, written in the row of the field that is made. It
  /// becomes identical in both fields of the picture and the filter leaves it
  /// as it is, and where a progressive row meets a row of the field the
  /// filter does not mix them. The rows of a field that are not told so are
  /// rows of the field. Called after the row is written, in order, in a scan
  /// that is [beginScan]ed interlaced.
  void progressiveRow(int row);

  /// From the row [row] of the scan under way the rows are made by [key]: a
  /// property of the producer that changes what a row shows without changing
  /// the line that it is of (the sampling of the sprites). The history of the
  /// filter is kept while the fields repeat the same keys from the same rows;
  /// another pattern starts it again.
  void samplingFrom(int row, int key);

  /// Gives the raw picture another shape and keeps the rows that stay, in the
  /// shape of [configureRaw] with the new [width] and [height]. The scan under
  /// way ends as [abandonScan] does, and the history of the filter goes. A
  /// picture is of lines, or of the two rows of each line ([wasInterlaced],
  /// [interlaced]: a line is twice as many rows, one of each parity):
  /// - a row of a new picture is the row of the old one of the same index,
  ///   and black where the old one has none;
  /// - a picture that becomes interlaced keeps the first [promotedRows] lines
  ///   in both rows of each (the lines that both fields show), and nothing of
  ///   the rows after them, which belong to fields that are not made yet;
  /// - an interlaced picture that becomes progressive takes the first row of
  ///   each line;
  /// - a pixel of a wider or narrower row is the pixel of the old one at the
  ///   same position (a narrower one has the pixels at its multiples).
  /// When [onlyParity] is given and the picture stays interlaced, the rows of
  /// the other parity are black except the progressive rows of the scan that
  /// ended: a picture of a new height is the rows of one field, as a new
  /// picture always was. Only this change of shape reads the raw rows: a
  /// producer reads nothing.
  void reshapeRaw(int width, int height, int displayWidth, int displayHeight,
      {required bool wasInterlaced,
      required bool interlaced,
      int promotedRows = 0,
      int? onlyParity});

  /// the last row is written: the scan is a completed field
  void endScan();

  /// the scan stops short; the rows that were written stay, and the field is
  /// not part of the history of the filter
  void abandonScan();

  /// Gives the surface of a progressive picture of [width] x [height] pixels
  /// shown at [displayWidth] x [displayHeight]: one list of exactly that
  /// length, which is the same list while the shape stays, so that a producer
  /// may keep what it does not change. The producer writes it and then calls
  /// [commitPicture]; nothing reads it before that.
  Uint32List beginPicture(
      int width, int height, int displayWidth, int displayHeight);

  /// The surface of [beginPicture] is the picture now.
  void commitPicture();

  /// An existing completed picture is the picture now, by reference: the
  /// output keeps no copy, and the producer does not change it while it is.
  void publishPicture(ImageBuffer image);

  /// makes a completed field of the rows that a buffer holds
  void writeField(ImageBuffer field, int parity);
  void reset();

  /// Forgets the fields, their history and the field under way, and keeps the
  /// progressive picture that is shown (a change of the video mode makes the
  /// fields before it useless, not the picture on the screen).
  void dropFields();
  bool get hasImage;

  /// Seeds the fields from a full-height picture, such as a progressive one
  /// that shows on, as the raw rows of both parities with no history. It is
  /// ignored when the picture is not a weave (of an odd height).
  void loadWoven(ImageBuffer woven);

  /// Gives the rows of the field under way (the plane of [beginField]) from
  /// [row] on the pixels of the field that completed last, when the plane has
  /// its shape; false otherwise and nothing changes. A producer whose scan
  /// ended before it wrote them keeps the rest of the picture with this. It
  /// writes only the plane that the output handed out.
  bool carryOverRows(int row);

  /// the picture is made of fields (one has been committed since the last
  /// reset or a progressive picture), not of a progressive picture
  bool get hasFields;
  ImageBuffer? get picture;

  void saveState(StateWriter w);
  void loadState(StateReader s);
}

/// The fields of an interlaced picture, kept as one plane of rows per parity.
///
/// A producer converts a field straight into the plane that [beginField]
/// gives, and [commitField] takes it as the latest field of its parity, so
/// that no field is copied or allocated on the way. A field that is not
/// committed, because it was abandoned or never completed, changes nothing.
///
/// Both pictures are made when they are read, and only then:
/// - [image] is the raw weave, the rows of the latest field of each parity in
///   a full-height buffer. It is what the state holds. A read refreshes only
///   the parities that changed since the last one.
/// - [picture] is the raw weave in [Deinterlace.weave] mode, and otherwise the
///   weave with the rows of the other field replaced by the bob or the
///   adaptive filter. It is made from the latest planes once per completed
///   field that a read asks for, and never changes [image].
///
/// The filter needs the field before the latest of each parity. Only the
/// adaptive mode keeps it, as a plane that the commit rotates, and none of it
/// is saved.
class FieldOutput implements FieldProducer, FieldOutputConfig {
  FieldOutput({this.fill = black, Uint32List Function(int)? allocate})
      : _allocate = allocate ?? Uint32List.new;

  /// the value of the pixels of a new picture
  final int fill;

  // makes the surface of a progressive picture, so that the host that the
  // picture goes to can own its memory
  final Uint32List Function(int) _allocate;

  // the progressive picture, and the surface that [beginPicture] gives
  ImageBuffer? _still, _made;
  Uint32List _surface = _none;
  int _surfaceWidth = 0, _surfaceHeight = 0;
  int _surfaceDisplayWidth = 0, _surfaceDisplayHeight = 0;

  Deinterlace _mode = Deinterlace.weave, _requested = Deinterlace.weave;
  // whether a field is between [beginField] and its end
  bool _open = false;

  /// the mode that was set; the cores hold no handle that can ask
  Deinterlace get mode => _requested;

  /// Changing the mode drops the filtered picture and its history; the raw
  /// picture stays. Setting the same mode does nothing. The change is taken
  /// at once, or when the field under way ends, before the field is taken: it
  /// is made as if the change had come before it.
  @override
  set mode(Deinterlace value) {
    _requested = value;
    if (!_open) _takeMode();
  }

  void _takeMode() {
    if (_requested == _mode) return;
    _mode = _requested;
    _clearFilter();
  }

  void _endField() {
    _open = false;
    _takeMode();
  }

  // the planes, of [_rows] rows of [_width] pixels
  final _even = _Parity(), _odd = _Parity();
  Uint32List _stage = _none;
  int _stageWidth = 0, _stageRows = 0, _stageDisplayWidth = 0;
  int _stageDisplayHeight = 0;
  bool _hasPlanes = false;
  int _width = 0, _rows = 0, _displayWidth = 0, _displayHeight = 0;

  // The raw weave and which parities of it are out of date. A scanline writer
  // draws into it straight: [_direct] says that it holds the raw picture, and
  // that the planes are not kept.
  ImageBuffer? _weave;
  bool _direct = false;
  // the length of the list that [configureRaw] made, 0 when there is none
  int _allocSize = 0;
  bool _weaveEvenOld = true, _weaveOddOld = true;

  // the filtered picture, made for the completed field [_composed]
  ImageBuffer? _display;
  bool _shown = false;
  int _serial = 0, _composed = -1, _lastParity = -1;

  // the parity of the last completed field; the filter does not clear it
  int _latestParity = -1;
  int _version = 0;

  // the scratch of the filter
  Uint32List _zeroWords = Uint32List(0);
  Uint8List _zeroRows = Uint8List(0);
  Uint32List _columnWords = Uint32List(0);

  @override
  bool get hasFields => _hasPlanes;

  /// whether a field has been committed or loaded since the last reset
  @override
  bool get hasImage => _hasPlanes || _direct || _still != null;

  /// The raw weave, or null before a field. The buffer is the same object
  /// until the shape of the fields changes.
  ImageBuffer? get _raw {
    if (_direct) return _weave;
    if (!_hasPlanes) return null;
    var weave = _weave;
    final width = _width, rows = _rows;
    if (weave == null) {
      // both parities are copied below, so every pixel gets its value
      weave = _weave = ImageBuffer(width, rows * 2,
          Uint32List(_allocSize > width * rows * 2 ? _allocSize : width * rows * 2),
          displayWidth_: _displayWidth, displayHeight: _displayHeight);
      _weaveEvenOld = _weaveOddOld = true;
    }
    final pixels = weave.buffer;
    if (_weaveEvenOld) {
      _interleave(pixels, _even.raw, 0, width, rows);
      _weaveEvenOld = false;
    }
    if (_weaveOddOld) {
      _interleave(pixels, _odd.raw, 1, width, rows);
      _weaveOddOld = false;
    }
    return weave;
  }

  static const black = 0xff000000;

  static void _interleave(
      Uint32List to, Uint32List plane, int parity, int width, int rows) {
    for (var k = 0; k < rows; k++) {
      final target = (k * 2 + parity) * width;
      to.setRange(target, target + width, plane, k * width);
    }
  }

  /// The raw weave, and the filtered picture when [mode] asks for it and a
  /// field has completed since the filter was cleared. The filter runs here,
  /// once for each completed field.
  @override
  ImageBuffer? get picture {
    if (_still != null) return _still;
    if (_direct) return _weave;
    if (_mode == Deinterlace.weave || !_shown || !_hasPlanes) return _raw;
    if (_composed != _serial) _compose();
    return _display;
  }

  @override
  void reset() {
    _open = false;
    _scanOpen = false;
    _takeMode();
    _dropPlanes();
    _stage = _none;
    _stageWidth = _stageRows = 0;
  }

  @override
  void dropFields() {
    final still = _still;
    _open = false;
    _scanOpen = false;
    _takeMode();
    _dropPlanes();
    _stage = _none;
    _stageWidth = _stageRows = 0;
    _still = still;
  }

  // Drops the pictures and the history, and keeps what belongs to the field
  // under way and to the mode: the staging plane, the open field and the
  // mode with its pending change. Seeding the planes from a state or a
  // picture starts here.
  void _dropPlanes() {
    _still = null;
    _doneProgressAny = false;
    _doneProgress = _noRows;
    _latestParity = -1;
    _hasPlanes = false;
    _direct = false;
    _weave = null;
    _allocSize = 0;
    _display = null;
    _even.drop();
    _odd.drop();
    _clearFilter();
  }

  void _clearFilter() {
    _shown = false;
    _composed = -1;
    _lastParity = -1;
    _even.hasLatest = _odd.hasLatest = false;
    _even.prevValid = _odd.prevValid = false;
  }

  @override
  Uint32List beginPicture(
      int width, int height, int displayWidth, int displayHeight) {
    assert(width > 0 && height > 0);
    if (_surfaceWidth != width || _surfaceHeight != height) {
      _surface = _allocate(width * height);
      _surfaceWidth = width;
      _surfaceHeight = height;
    }
    _surfaceDisplayWidth = displayWidth;
    _surfaceDisplayHeight = displayHeight;
    return _surface;
  }

  @override
  void commitPicture() {
    // the same object while nothing about it changed, and its display size
    // follows the surface at once
    var shown = _made;
    if (shown == null ||
        !identical(shown.buffer, _surface) ||
        shown.width != _surfaceWidth ||
        shown.height != _surfaceHeight ||
        shown.displayWidth != _surfaceDisplayWidth ||
        shown.displayHeight != _surfaceDisplayHeight) {
      shown = _made = ImageBuffer(_surfaceWidth, _surfaceHeight, _surface,
          displayWidth_: _surfaceDisplayWidth,
          displayHeight: _surfaceDisplayHeight);
    }
    if (!identical(_still, shown)) {
      _leaveFields();
      _still = shown;
    }
  }

  @override
  void publishPicture(ImageBuffer image) {
    _leaveFields();
    _still = image;
  }

  // a progressive picture takes the place of the fields: what they held, the
  // open field and the scan go, the mode that was asked for is taken
  void _leaveFields() {
    _open = false;
    _scanOpen = false;
    _takeMode();
    if (_hasPlanes || _direct || _stageRows != 0) {
      _dropPlanes();
      _stage = _none;
      _stageWidth = _stageRows = 0;
    }
  }

  /// The plane to convert the next field into: [rows] rows of [width] pixels.
  /// The producer fills all of it and then calls [commitField]; the same
  /// plane comes back until then, and nothing else reads or changes it.
  /// [displayWidth] and [displayHeight] are the size of the picture on the
  /// screen, which the weave keeps whatever its height.
  @override
  Uint32List beginField(
      int width, int rows, int displayWidth, int displayHeight) {
    assert(width > 0 && rows > 0);
    _open = true;
    if (_stage.length != width * rows ||
        _stageWidth != width ||
        _stageRows != rows) {
      _stage = Uint32List(width * rows);
      _stageWidth = width;
      _stageRows = rows;
    }
    _stageDisplayWidth = displayWidth;
    _stageDisplayHeight = displayHeight;
    return _stage;
  }

  /// Takes the plane of [beginField] as the latest field of [parity], one
  /// that the scanout has finished: it also becomes part of the history of the
  /// filter.
  @override
  void commitField(int parity) {
    // a change that came during the field is taken before the field is, so
    // that the field is the same as when the change came between fields
    _takeMode();
    _doneProgressAny = false;
    _doneProgress = _noRows;
    _commit(parity, true);
    _endField();
  }

  /// Takes the plane of [beginField] as the latest raw field of [parity], for
  /// a field made only to answer a read, or a stale one: the history of the
  /// filter and the picture that it made stay as they are.
  @override
  void publishRawField(int parity) {
    _takeMode();
    _commit(parity, false);
    _endField();
  }

  /// Drops the field of [beginField]; nothing changes but the plane that the
  /// next field reuses.
  @override
  void discardField() => _endField();

  void _commit(int parity, bool completed) {
    assert(parity == 0 || parity == 1);
    _still = null;
    final width = _stageWidth, rows = _stageRows;
    assert(_stage.length == width * rows && width > 0);
    final mine = parity == 0 ? _even : _odd;
    final other = parity == 0 ? _odd : _even;
    if (!_hasPlanes ||
        width != _width ||
        rows != _rows ||
        _stageDisplayWidth != _displayWidth ||
        _stageDisplayHeight != _displayHeight) {
      // a new shape: the other parity is black until its field comes
      _width = width;
      _rows = rows;
      _displayWidth = _stageDisplayWidth;
      _displayHeight = _stageDisplayHeight;
      _hasPlanes = true;
      _weave = null;
      _allocSize = 0;
      _display = null;
      _clearFilter();
      mine.cur = mine.raw = _stage;
      mine.prev = _none;
      other.cur = other.raw =
          Uint32List(width * rows)..fillRange(0, width * rows, fill);
      other.prev = _none;
      _stage = _none;
      _stageWidth = _stageRows = 0;
      _weaveEvenOld = _weaveOddOld = true;
      mine.version = ++_version;
      other.version = ++_version;
      if (completed) _complete(mine, parity);
      return;
    }
    if (!completed) {
      // the picture of the field before is made before its rows change
      if (_mode != Deinterlace.weave && _shown && _composed != _serial) {
        _compose();
      }
      // only the raw rows change; the filter keeps the completed field
      final old = mine.raw;
      mine.raw = _stage;
      _stage = identical(old, mine.cur) ? _none : old;
      if (parity == 0) {
        _weaveEvenOld = true;
      } else {
        _weaveOddOld = true;
      }
      return;
    }
    if (parity == _lastParity) {
      // a field of the same parity twice in a row is a gap in the delivery
      _even.hasLatest = _odd.hasLatest = false;
      _even.prevValid = _odd.prevValid = false;
    }
    final oldCur = mine.cur;
    mine.cur = mine.raw = _stage;
    if (_mode == Deinterlace.adaptive) {
      _stage = mine.prev;
      mine.prev = oldCur;
    } else {
      _stage = oldCur;
    }
    _complete(mine, parity);
    mine.version = ++_version;
    if (parity == 0) {
      _weaveEvenOld = true;
    } else {
      _weaveOddOld = true;
    }
  }

  // ---- the scan of a picture by a scanline writer ----

  // the scan under way: where it writes and what it has done
  bool _scanOpen = false, _scanStaged = false, _scanInterlaced = false;
  bool _scanResumed = false;
  int _scanParity = 0, _scanRowsDone = 0;

  // The progressive rows of the scan under way, and of the field that
  // completed last: a 1 for a row. A new pattern in a completed field drops
  // the history of the filter, as the rows of the other parity were made for
  // another one.
  Uint8List _progress = _noRows, _doneProgress = _noRows;
  bool _progressAny = false, _doneProgressAny = false;
  // the keys of the rows of the scan under way and of the field that
  // completed last, as a number
  int _sampling = 0, _doneSampling = 0;
  int _scanLines = 0;
  static final _noRows = Uint8List(0);

  @override
  Uint32List configureRaw(
      int width, int height, int displayWidth, int displayHeight,
      {bool clear = false, int? length}) {
    assert(width > 0 && height > 0);
    assert(length == null || length >= width * height);
    // a picture of the same length keeps its pixels, as the rows of the new
    // shape, whoever holds them now
    abandonScan();
    final size = length ?? width * height;
    // the pixels are read, from the planes when they own them, only when
    // they are kept
    final kept = !clear &&
        (_hasPlanes || _direct) &&
        (_direct
                ? _weave!.buffer.length
                : (_allocSize > 0 ? _allocSize : _width * _rows * 2)) ==
            size;
    final pixels =
        kept ? _raw!.buffer : (Uint32List(size)..fillRange(0, size, fill));
    _dropPlanes();
    _allocSize = size;
    _stage = _none;
    _stageWidth = _stageRows = 0;
    _weave = ImageBuffer(width, height, pixels,
        displayWidth_: displayWidth, displayHeight: displayHeight);
    _direct = true;
    return pixels;
  }

  @override
  ScanTarget beginScan(
      {required bool interlaced, required int parity, int firstRow = 0}) {
    assert(_direct || _hasPlanes);
    assert(parity == 0 || parity == 1);
    // the planes own the pixels in a filtered mode: the weave is not built
    final width = _direct ? _weave!.width : _width;
    final height = _direct ? _weave!.height : _rows * 2;
    final displayWidth = _direct ? _weave!.displayWidth : _displayWidth;
    final displayHeight = _direct
        ? _weave!.displayHeight ?? height
        : _displayHeight;
    _open = true;
    _scanOpen = true;
    _scanInterlaced = interlaced;
    _scanParity = parity;
    _scanRowsDone = firstRow;
    _scanResumed = firstRow > 0;
    _scanStaged = interlaced && _mode != Deinterlace.weave;
    _scanLines = interlaced ? height ~/ 2 : height;
    _sampling = 0;
    if (interlaced) {
      final lines = height ~/ 2;
      if (_progress.length != lines) {
        _progress = Uint8List(lines);
        _progressAny = false;
      } else if (_progressAny) {
        // the marks of the field that the array was kept for
        _progress.fillRange(0, lines, 0);
        _progressAny = false;
      }
    }
    if (!_scanStaged) {
      _makeDirect();
      final pixels = _weave!.buffer;
      return interlaced
          ? ScanTarget(pixels, parity * width, 2 * width)
          : ScanTarget(pixels, 0, width);
    }
    final rows = height ~/ 2;
    _makePlanes(_direct ? _weave : null);
    final stage = beginField(width, rows, displayWidth, displayHeight);
    if (firstRow > 0) {
      // the rows before the first one are as they are
      final mine = parity == 0 ? _even : _odd;
      stage.setRange(0, firstRow * width, mine.raw);
    }
    return ScanTarget(stage, 0, width);
  }

  @override
  void scanRows(int rows) => _scanRowsDone = rows;

  @override
  void progressiveRow(int row) {
    assert(_scanOpen && _scanInterlaced && row < _progress.length);
    _progress[row] = 1;
    _progressAny = true;
    if (!_scanStaged) {
      // the rows are in the weave: the row of the other field is the same
      final raw = _weave!, width = raw.width, pixels = raw.buffer;
      final from = (row * 2 + _scanParity) * width;
      final to = (row * 2 + 1 - _scanParity) * width;
      pixels.setRange(to, to + width, pixels, from);
    }
  }

  @override
  void samplingFrom(int row, int key) {
    _sampling = (_sampling * 1000003 + row * 16 + key + 1) & 0xfffffffffffff;
  }

  bool _sameProgress() {
    if (_sampling != _doneSampling) return false;
    if (!_progressAny && !_doneProgressAny) return true;
    if (_progressAny != _doneProgressAny ||
        _progress.length != _doneProgress.length) {
      return false;
    }
    for (var k = 0; k < _progress.length; k++) {
      if (_progress[k] != _doneProgress[k]) return false;
    }
    return true;
  }

  // the rows of the field of [parity] that are progressive are the rows of
  // the other field too; a raw field leaves the history as it is
  void _dupProgress(int parity, {required bool completed}) {
    if (!_progressAny || !_hasPlanes) return;
    final mine = parity == 0 ? _even : _odd;
    final other = parity == 0 ? _odd : _even;
    final width = _width;
    if (!completed && identical(other.raw, other.cur)) {
      other.raw = Uint32List.fromList(other.cur);
    }
    final lines = _progress.length < _rows ? _progress.length : _rows;
    for (var k = 0; k < lines; k++) {
      if (_progress[k] == 0) continue;
      final from = k * width;
      other.raw.setRange(from, from + width, mine.raw, from);
      if (completed && !identical(other.cur, other.raw)) {
        other.cur.setRange(from, from + width, mine.raw, from);
      }
    }
    other.version = ++_version;
    if (parity == 0) {
      _weaveOddOld = true;
    } else {
      _weaveEvenOld = true;
    }
  }

  @override
  void endScan() {
    if (!_scanOpen) return;
    if (_scanInterlaced && _scanRowsDone < _scanLines) {
      // the field ended before its last line: only the rows that were
      // written are known, so it is no field of the filter
      abandonScan();
      return;
    }
    _scanOpen = false;
    _takeMode();
    final filtered = _mode != Deinterlace.weave;
    if (!_scanInterlaced) {
      _open = false;
      return;
    }
    final parity = _scanParity;
    final completed = !_scanResumed;
    if (completed && !_sameProgress()) {
      // the rows of the other field were made for another pattern
      _even.hasLatest = _odd.hasLatest = false;
      _even.prevValid = _odd.prevValid = false;
    }
    if (_scanStaged) {
      if (filtered) {
        _commit(parity, completed);
        _dupProgress(parity, completed: completed);
      } else {
        // the mode went back to the weave: the rows go to it
        _makeDirectWith(parity);
      }
    } else if (filtered) {
      // the rows are in the weave: they become the planes, and the field
      _makePlanes(_weave!);
      if (completed) _complete(parity == 0 ? _even : _odd, parity);
    }
    if (completed) {
      // the array that goes back to the scans keeps the marks that it has,
      // and so does its flag
      final done = _doneProgress, doneAny = _doneProgressAny;
      _doneProgress = _progress;
      _doneProgressAny = _progressAny;
      _doneSampling = _sampling;
      _progress = done;
      _progressAny = doneAny;
    }
    _endField();
  }

  @override
  void abandonScan() {
    if (!_scanOpen) return;
    _scanOpen = false;
    // the field is not part of the history, and what was shown is no longer
    // the latest picture
    _clearFilter();
    _display = null;
    if (_scanStaged) {
      // the rows that were written are the rows of the raw picture
      final mine = _scanParity == 0 ? _even : _odd;
      final width = _stageWidth, done = _scanRowsDone;
      if (done > 0) {
        if (identical(mine.raw, mine.cur)) mine.raw = Uint32List.fromList(mine.cur);
        mine.raw.setRange(0, done * width, _stage);
        if (_scanParity == 0) {
          _weaveEvenOld = true;
        } else {
          _weaveOddOld = true;
        }
        _dupProgress(_scanParity, completed: false);
      }
    }
    _endField();
  }

  @override
  void reshapeRaw(int width, int height, int displayWidth, int displayHeight,
      {required bool wasInterlaced,
      required bool interlaced,
      int promotedRows = 0,
      int? onlyParity}) {
    assert(width > 0 && height > 0);
    // the rows that were written stay, and the progressive ones are in both
    abandonScan();
    final old = _still ?? _raw;
    final oldWidth = old?.width ?? width, oldHeight = old?.height ?? 0;
    final from = old?.buffer ?? _none;
    final to = configureRaw(width, height, displayWidth, displayHeight,
        clear: true);
    for (var r = 0; r < height; r++) {
      int source;
      if (wasInterlaced == interlaced) {
        source = r;
        if (interlaced && onlyParity != null && (r.mask1) != onlyParity) {
          final line = r >> 1;
          final marked = _progressAny &&
              line < _progress.length &&
              _progress[line] != 0;
          if (!marked) source = -1;
        }
      } else if (interlaced) {
        source = (r >> 1) < promotedRows ? r >> 1 : -1;
      } else {
        source = r * 2;
      }
      if (source < 0 || source >= oldHeight) continue;
      final target = r * width, start = source * oldWidth;
      if (width == oldWidth) {
        to.setRange(target, target + width, from, start);
      } else if (width > oldWidth) {
        final scale = width ~/ oldWidth;
        for (var x = 0; x < width; x++) {
          to[target + x] = from[start + x ~/ scale];
        }
      } else {
        final scale = oldWidth ~/ width;
        for (var x = 0; x < width; x++) {
          to[target + x] = from[start + x * scale];
        }
      }
    }
  }

  // The weave takes the raw picture, which the planes hold now, and is the
  // one that the writer fills; the planes go.
  void _makeDirect() {
    if (_direct) return;
    final raw = _raw!;
    _releasePlanes();
    _weave = raw;
    _direct = true;
  }

  // the planes take the rows of the weave, both parities, with no history
  void _makePlanes(ImageBuffer? source) {
    if (!_direct && _hasPlanes) return;
    final raw = source!;
    final width = raw.width, rows = raw.height ~/ 2;
    for (var parity = 0; parity < 2; parity++) {
      final plane = Uint32List(width * rows);
      for (var k = 0; k < rows; k++) {
        final from = (k * 2 + parity) * width;
        plane.setRange(k * width, (k + 1) * width, raw.buffer, from);
      }
      final side = parity == 0 ? _even : _odd;
      side.drop();
      side.cur = side.raw = plane;
    }
    _clearFilter();
    _display = null;
    _width = width;
    _rows = rows;
    _displayWidth = raw.displayWidth;
    _displayHeight = raw.displayHeight ?? raw.height;
    _hasPlanes = true;
    _direct = false;
    _weave = raw;
    _weaveEvenOld = _weaveOddOld = false;
    _even.version = ++_version;
    _odd.version = ++_version;
  }

  // the weave takes the staging plane as the rows of [parity]
  void _makeDirectWith(int parity) {
    final raw = _raw!;
    final width = raw.width;
    for (var k = 0; k < _stageRows; k++) {
      final target = (k * 2 + parity) * width;
      raw.buffer.setRange(target, target + width, _stage, k * width);
      if (_progressAny && k < _progress.length && _progress[k] != 0) {
        final other = (k * 2 + 1 - parity) * width;
        raw.buffer.setRange(other, other + width, _stage, k * width);
      }
    }
    _releasePlanes();
    _weave = raw;
    _direct = true;
  }

  // the planes and their history go, the weave and the staging plane stay
  void _releasePlanes() {
    _hasPlanes = false;
    _display = null;
    _even.drop();
    _odd.drop();
    _clearFilter();
  }

  // a completed field is in [mine]; the field before it, when the filter has
  // it, is the plane that [commitField] rotated
  void _complete(_Parity mine, int parity) {
    mine.prevValid = mine.hasLatest && _mode == Deinterlace.adaptive;
    mine.hasLatest = true;
    _serial++;
    _lastParity = _latestParity = parity;
    _shown = true;
  }

  /// Commits a packed [field] of the rows of [parity]: a convenience over
  /// [beginField] for a producer that has the rows in a buffer already.
  @override
  void writeField(ImageBuffer field, int parity, {bool completed = true}) {
    final stage = beginField(field.width, field.height, field.displayWidth,
        field.displayHeight ?? field.height);
    stage.setRange(0, stage.length, field.buffer);
    if (completed) {
      commitField(parity);
    } else {
      publishRawField(parity);
    }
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
    return w ^ ((w ^ bob) & -(moved.mask1));
  }

  /// [_pick] for two pixels, whose bits are bit 0 and bit 8 of [moved]
  static int _pickPair(int w, int p, int q, int moved) {
    final bob = (p | q) - (((p ^ q) & _evenBytes) >>> 1);
    final lanes = (moved.mask1) | ((moved & 0x100) << 24);
    return w ^ ((w ^ bob) & (lanes * 0xffffffff));
  }

  static int _luma(int c) =>
      ((c >> 16).mask8) + ((c >> 7) & 0x1fe) + (c.mask8) >> 2;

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

  // Makes [_display] from the latest planes: the rows of the field that
  // completed last, and between them the bob of their neighbours, or the row
  // of the other field where the adaptive filter finds the picture still.
  void _compose() {
    final width = _width, rows = _rows, size = width * rows;
    final parity = _lastParity;
    final mine = parity == 0 ? _even : _odd;
    final theirs = parity == 0 ? _odd : _even;
    var shown = _display;
    if (shown == null ||
        shown.width != width ||
        shown.height != rows * 2 ||
        shown.displayWidth != _displayWidth ||
        shown.displayHeight != _displayHeight) {
      shown = _display = ImageBuffer(width, rows * 2, Uint32List(size * 2),
          displayWidth_: _displayWidth, displayHeight: _displayHeight);
    }
    final out = shown.buffer, fresh = mine.cur, weave = theirs.raw;
    final padded = (width + 3) & ~3, groups = padded >> 2;
    // two pixels at a time when the rows are an even number of pixels wide
    final pairs = width.isEven;
    final adaptive = _mode == Deinterlace.adaptive && mine.prevValid;
    final useOther = adaptive && theirs.prevValid;
    if (adaptive) {
      mine.makeBits(width, rows, groups);
      mine.computeBits(width, rows, pairs);
      if (useOther) {
        theirs.makeBits(width, rows, groups);
        theirs.computeBits(width, rows, pairs);
      }
      if (_zeroWords.length != rows * groups) {
        _zeroWords = Uint32List(rows * groups);
      }
      if (_zeroRows.length != rows) _zeroRows = Uint8List(rows);
      if (_columnWords.length != groups + 2) {
        _columnWords = Uint32List(groups + 2);
      }
    }
    final fresh64 = pairs ? fresh.buffer.asInt64List() : _none64;
    final weave64 = pairs ? weave.buffer.asInt64List() : _none64;
    final out64 = pairs ? out.buffer.asInt64List() : _none64;
    final bits = mine.bits, moved = mine.rowMoved;
    final otherWords = useOther ? theirs.bits : _zeroWords;
    final otherRows = useOther ? theirs.rowMoved : _zeroRows;
    final column = _columnWords;
    final parityRow = parity * width;
    for (var k = 0; k < rows; k++) {
      final own = k * width;
      final freshRow = (k * 2 + parity) * width;
      out.setRange(freshRow, freshRow + width, fresh, own);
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
        out.setRange(missing, missing + width, weave, own);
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
      final jm = missing >> 1, ja = a >> 1, jb = b >> 1, jw = own >> 1;
      for (var g = 0, x = 0; g < groups; g++, x += 4) {
        final c = column[g + 1];
        final d = c |
            ((c << 8).mask32) |
            (c >> 8) |
            (column[g] >> 24) |
            ((column[g + 2].mask8) << 24);
        final at = missing + x;
        if (pairs) {
          final j = jm + (x >> 1), q = ja + (x >> 1), r = jb + (x >> 1);
          final h = jw + (x >> 1);
          if (d == 0) {
            out64[j] = weave64[h];
            if (x + 4 <= width) out64[j + 1] = weave64[h + 1];
          } else {
            out64[j] = _pickPair(weave64[h], fresh64[q], fresh64[r], d);
            if (x + 4 <= width) {
              out64[j + 1] = _pickPair(
                  weave64[h + 1], fresh64[q + 1], fresh64[r + 1], d >> 16);
            }
          }
        } else if (x + 4 > width) {
          for (var i = 0, s = d; x + i < width; i++, s >>= 8) {
            out[at + i] =
                _pick(weave[own + x + i], fresh[a + x + i], fresh[b + x + i], s);
          }
        } else if (d == 0) {
          out[at] = weave[own + x];
          out[at + 1] = weave[own + x + 1];
          out[at + 2] = weave[own + x + 2];
          out[at + 3] = weave[own + x + 3];
        } else {
          var s = d;
          for (var i = 0; i < 4; i++, s >>= 8) {
            out[at + i] =
                _pick(weave[own + x + i], fresh[a + x + i], fresh[b + x + i], s);
          }
        }
      }
    }
    assert(parityRow >= 0);
    if (_doneProgressAny && _doneProgress.length == rows) {
      // a progressive row shows in both rows, and the row between a
      // progressive row and one of the field is the row of the field
      for (var k = 0; k < rows; k++) {
        var own = _doneProgress[k] != 0;
        if (!own) {
          final next = parity == 0 ? k + 1 : k - 1;
          own = next >= 0 && next < rows && _doneProgress[next] != 0;
        }
        if (!own) continue;
        final from = (k * 2 + parity) * width;
        final to = (k * 2 + 1 - parity) * width;
        out.setRange(to, to + width, out, from);
      }
    }
    _composed = _serial;
  }

  @override
  void loadWoven(ImageBuffer woven) {
    final width = woven.width, rows = woven.height ~/ 2;
    if (woven.height.isOdd || width <= 0 || rows <= 0) return;
    _dropPlanes();
    for (var parity = 0; parity < 2; parity++) {
      final plane = Uint32List(width * rows);
      for (var k = 0; k < rows; k++) {
        final from = (k * 2 + parity) * width;
        plane.setRange(k * width, (k + 1) * width, woven.buffer, from);
      }
      (parity == 0 ? _even : _odd).cur =
          (parity == 0 ? _even : _odd).raw = plane;
    }
    _width = width;
    _rows = rows;
    _displayWidth = woven.displayWidth;
    _displayHeight = woven.displayHeight ?? woven.height;
    _hasPlanes = true;
    _weaveEvenOld = _weaveOddOld = true;
    _even.version = ++_version;
    _odd.version = ++_version;
  }

  @override
  bool carryOverRows(int row) {
    if (!_open || _latestParity < 0) return false;
    final plane = (_latestParity == 0 ? _even : _odd).cur;
    if (plane.length != _stage.length) return false;
    final from = row * _stageWidth;
    _stage.setRange(from, _stage.length, plane, from);
    return true;
  }

  /// Saves the picture that [picture] gives, in the layout of the planes: the
  /// four dimensions and the bytes of the pixels, or an empty list when there
  /// are no fields (a progressive picture is not kept here). It reads no
  /// more than a read of the picture does.
  @override
  void saveState(StateWriter w) {
    final shown = _hasPlanes ? picture : null;
    if (shown == null) {
      w.ints(const []);
      return;
    }
    w.ints([shown.width, shown.height, shown.displayWidth,
        shown.displayHeight ?? shown.height]);
    w.bytes(shown.bytes);
  }

  @override
  void loadState(StateReader s) {
    final size = s.ints();
    if (size.isEmpty) {
      _dropPlanes();
      return;
    }
    if (size.length != 4 ||
        size.any((n) => n <= 0 || n > 4096) ||
        size[1].isOdd) {
      throw const StateMismatch('field output dimensions');
    }
    final width = size[0], rows = size[1] ~/ 2, rowBytes = width * 4;
    final bytes = s.bytes();
    if (bytes.length != rowBytes * rows * 2) {
      throw StateMismatch(
          'array of ${bytes.length} bytes, expected ${rowBytes * rows * 2}');
    }
    _dropPlanes();
    for (var parity = 0; parity < 2; parity++) {
      final plane = Uint32List(width * rows);
      final into = plane.buffer.asUint8List();
      for (var k = 0; k < rows; k++) {
        final from = (k * 2 + parity) * rowBytes;
        into.setRange(k * rowBytes, (k + 1) * rowBytes, bytes, from);
      }
      (parity == 0 ? _even : _odd).cur =
          (parity == 0 ? _even : _odd).raw = plane;
    }
    _width = width;
    _rows = rows;
    _displayWidth = size[2];
    _displayHeight = size[3];
    _hasPlanes = true;
    _weaveEvenOld = _weaveOddOld = true;
    _even.version = ++_version;
    _odd.version = ++_version;
  }
}

final _none = Uint32List(0);
final _none64 = Int64List(0);

/// The planes of one parity: the latest field, and the one before it in the
/// adaptive mode, with the change of each pixel against it, as one byte per
/// pixel, rows padded to a multiple of 4 bytes, four bytes in a word. The
/// lists are only ever made here, so that the compiler knows their classes.
class _Parity {
  /// the latest field that completed, and the one before it; [raw] is the
  /// latest field of any kind, the same list unless a field that did not
  /// complete was written since
  Uint32List cur = _none, prev = _none, raw = _none;
  Uint32List bits = _none;
  Uint8List rowMoved = Uint8List(0);

  /// the latest field is a completed one of the history of the filter
  bool hasLatest = false;

  /// the field before the latest one is in [prev]
  bool prevValid = false;

  /// the count of the changes of [cur], and of [cur] when [bits] was made
  int version = 0, bitsVersion = -1;

  void drop() {
    cur = prev = raw = bits = _none;
    rowMoved = Uint8List(0);
    hasLatest = prevValid = false;
    bitsVersion = -1;
    bitsWidth = bitsRows = 0;
  }

  // the shape that [bits] was made for
  int bitsWidth = 0, bitsRows = 0;

  /// Makes the masks for the shape: they are cleared when the width or the
  /// rows change, so that no bit of another shape stays in a padding byte.
  void makeBits(int width, int rows, int groups) {
    if (bitsWidth != width || bitsRows != rows) {
      bits = Uint32List(rows * groups);
      rowMoved = Uint8List(rows);
      bitsWidth = width;
      bitsRows = rows;
      bitsVersion = -1;
    }
  }

  /// 1 where the luma of a pixel of [cur] differs from [prev] by more than
  /// the threshold, once for each field
  void computeBits(int width, int rows, bool pairs) {
    if (bitsVersion == version) return;
    bitsVersion = version;
    final padded = (width + 3) & ~3, groups = padded >> 2;
    final now = cur, before = prev;
    if (pairs) {
      final now64 = now.buffer.asInt64List(), before64 = before.buffer.asInt64List();
      for (var k = 0; k < rows; k++) {
        var any = 0;
        var j = (k * width) >> 1, o = k * groups;
        for (var g = width >> 2; g > 0; g--, j += 2, o++) {
          final r0 = FieldOutput._change(
              FieldOutput._luma2(now64[j]), FieldOutput._luma2(before64[j]));
          final r1 = FieldOutput._change(FieldOutput._luma2(now64[j + 1]),
              FieldOutput._luma2(before64[j + 1]));
          bits[o] = FieldOutput._bytes(r0) | (FieldOutput._bytes(r1) << 16);
          any |= r0 | r1;
        }
        if (width.bit1) {
          final r0 = FieldOutput._change(
              FieldOutput._luma2(now64[j]), FieldOutput._luma2(before64[j]));
          bits[o] = FieldOutput._bytes(r0);
          any |= r0;
        }
        rowMoved[k] = any == 0 ? 0 : 1;
      }
    } else {
      final bytes = bits.buffer.asUint8List();
      for (var k = 0; k < rows; k++) {
        var any = 0;
        final row = k * width, bitRow = k * padded;
        for (var x = 0; x < width; x++) {
          final d = FieldOutput._luma(now[row + x]) -
              FieldOutput._luma(before[row + x]);
          final bit = ((FieldOutput._threshold - (d < 0 ? -d : d)) >> 63).mask1;
          bytes[bitRow + x] = bit;
          any |= bit;
        }
        rowMoved[k] = any;
      }
    }
  }
}
