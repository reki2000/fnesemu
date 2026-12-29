// The compute GS records primitives, transfers and CLUT loads as ordered
// shader steps while local memory stays on the GPU. Draws with the same frame
// and depth buffers form a batch, with one thread owning each pixel. A buffer
// change or a texture read or write hazard closes the batch. CLUT loads
// create versions used by draws and run before the open batch unless they
// read its written pages. Transfers precede the batch and CLUT group unless
// they touch their pages. Draws reading their own target use a snapshot taken
// before the batch.
import 'dart:typed_data';

import '../../../compute_sink.dart';
import '../../../util/int.dart';
import 'gs.dart';
import 'gs_compute_shader.dart';
import 'gs_memory.dart';
import 'gs_raster.dart';

const primWords = 28;
const stateWords = 80;
const _maxPrims = 262144;
const _maxSteps = 65536;
const _dataWords = 16 * 1024 * 1024;
const _versions = 2048;

// step kinds: the indices of the entry points in [_entryPoints]
const _setup = 0, _raster = 1, _pre = 2, _copy = 3, _bin = 4, _display = 5;
// the raster of a batch with [GsCompute._batchPlain] and no 16-bit colors
const _rasterPlain = 6;
const _entryPoints = [
  'setup', 'raster', 'pre', 'copy', 'bin', 'display', 'raster_plain', //
];

// the kinds of the operations of a [_pre] step, which does the operations
// that do not depend on each other in one dispatch
const _opUpload = 0, _opClut = 1, _opSnapshot = 2, _opDecode = 3;
const _opNames = ['upload', 'clut', 'snapshot', 'decode'];
const _opWords = 10, _maxOps = 8192;

// the binding that [_display] writes the pixels to: the snapshot, which no
// step reads after the step that took it
const _snapBinding = 1;

// the words of the bit sets of the primitives that meet each tile of a batch,
// with their summary words
const _binWords = 4 * 1024 * 1024;

// the room for decoded textures, the unit of their places in it, and the most
// textures that one batch has decoded
const _decodedWords = 8 * 1024 * 1024, _decodedUnit = 64;
const _maxDecodes = 1024;

// A decoded texel costs much less than a pixel that reads its texels from the
// local memory, so a texture is decoded when it is drawn on at least this part
// of its size.
const _decodeGain = 32;

// the bindings of the program
const _vramBinding = 0, _primBinding = 2, _dataBinding = 4, _clutBinding = 5;
const _bindings = [
  ComputeBinding(ComputeBindingKind.storage, GsMemory.size), // vram
  ComputeBinding(ComputeBindingKind.storage, GsMemory.size), // snapshot
  ComputeBinding(ComputeBindingKind.readOnlyStorage, _maxPrims * primWords * 4),
  ComputeBinding(ComputeBindingKind.storage, _maxPrims * 12 * 4), // setups
  ComputeBinding(ComputeBindingKind.readOnlyStorage, _dataWords * 4),
  ComputeBinding(ComputeBindingKind.storage, _versions * 512 * 4), // CLUTs
  ComputeBinding(ComputeBindingKind.params, 64),
  ComputeBinding(ComputeBindingKind.storage, _binWords * 4), // bins
  ComputeBinding(ComputeBindingKind.storage, _decodedWords * 4), // textures
];

/// 512 pages of 8 KiB as a bit set
class _Pages {
  final bits = Uint32List(16);
  bool any = false;

  void clear() {
    if (!any) return;
    for (var i = 0; i < 16; i++) {
      bits[i] = 0;
    }
    any = false;
  }

  void add(int page) {
    page &= 511;
    bits[page >> 5] |= 1 << (page.mask5);
    any = true;
  }

  void addAll(_Pages o) {
    if (!o.any) return;
    for (var i = 0; i < 16; i++) {
      bits[i] |= o.bits[i];
    }
    any = true;
  }

  bool has(int page) => bits[page >> 5] & (1 << (page.mask5)) != 0;

  /// the first and the last page of the set in [o], or null when they
  /// share none
  (int, int)? span([_Pages? o]) {
    if (!any || (o != null && !o.any)) return null;
    var first = -1, last = -1;
    for (var i = 0; i < 16; i++) {
      final w = o == null ? bits[i] : bits[i] & o.bits[i];
      if (w == 0) continue;
      if (first < 0) first = i * 32 + (w & -w).bitLength - 1;
      last = i * 32 + w.bitLength - 1;
    }
    return first < 0 ? null : (first, last);
  }

  /// adds or removes the pages from [first] to [last]
  void setRange(int first, int last, bool value) {
    for (var p = first; p <= last; p++) {
      if (value) {
        bits[p >> 5] |= 1 << (p.mask5);
      } else {
        bits[p >> 5] &= ~(1 << (p.mask5));
      }
    }
    any = false;
    for (var i = 0; i < 16; i++) {
      if (bits[i] != 0) any = true;
    }
  }

  bool meets(_Pages o) {
    if (!any || !o.any) return false;
    for (var i = 0; i < 16; i++) {
      if (bits[i] & o.bits[i] != 0) return true;
    }
    return false;
  }

  Iterable<int> get pages sync* {
    for (var p = 0; p < 512; p++) {
      if (bits[p >> 5] & (1 << (p.mask5)) != 0) yield p;
    }
  }
}

/// A set of the 256-byte blocks of the local memory, which tells apart the
/// writes of two transfers into one page.
class _Blocks {
  final bits = Uint32List(512);
  bool any = false;

  void clear() {
    if (!any) return;
    for (var i = 0; i < 512; i++) {
      bits[i] = 0;
    }
    any = false;
  }

  void add(int block) {
    block &= 16383;
    bits[block >> 5] |= 1 << (block.mask5);
    any = true;
  }

  void addAll(_Blocks o) {
    if (!o.any) return;
    for (var i = 0; i < 512; i++) {
      bits[i] |= o.bits[i];
    }
    any = true;
  }

  void fill() {
    for (var i = 0; i < 512; i++) {
      bits[i] = 0xffffffff;
    }
    any = true;
  }

  bool meets(_Blocks o) {
    if (!any || !o.any) return false;
    for (var i = 0; i < 512; i++) {
      if (bits[i] & o.bits[i] != 0) return true;
    }
    return false;
  }
}

/// A texture that primitives took, and its place among the decoded textures.
class _Texture {
  /// the buffer and the size, and a hash of what else its colors come from
  int key = -1, colors = 0;

  /// the write to the memory after which [pages] were last seen unwritten
  int since = 0;

  /// the pixels drawn since the last look, those with the present texels, and
  /// those with the texels before, which often come back for each frame
  int area = 0, credit = 0, expected = 0;

  /// the place in the ring of decoded textures, or -1
  int at = -1;

  /// The pages of the texture. A decoding that waits holds the set, so
  /// another texture gets a new one.
  _Pages pages = _Pages();
}

/// A hash of 64 bits.
int _hash(int v) {
  final a = (v ^ v >>> 31) * 0x9e3779b97f4a7c15;
  return a ^ a >>> 29;
}

/// Runs the GS on a [ComputeSink]. While attached, it takes the work of
/// the Gs, and copies the local memory and the CLUT back into the Gs at each
/// vblank and before a local to host transfer, so that the Gs makes its
/// pictures, transfers and states from them as without it. It copies only
/// the pages that the GPU has written since the last copy: of the displayed
/// frame buffer at a vblank, of the source of a transfer, and all of them
/// for a state. A copy is one range from the first to the last such page.
class GsCompute implements GsResidentSink {
  /// Compiles the program on [sink]; throws if it cannot.
  GsCompute(this.gs, ComputeSink sink)
      : _program = sink.program(gsComputeShader, _entryPoints, _bindings,
            paramStride: 256, maxDispatches: _maxSteps),
        _waits = sink.waits;

  final Gs gs;
  final ComputeProgram _program;

  /// Whether a read waits for the GPU. When not, the core stops before each
  /// [sync] and awaits [requestSync].
  final bool _waits;

  /// Whether the memory and the CLUT are fetched after all work so far.
  bool _fetched = false;

  /// the pages that the recorded work writes and the Gs has not copied back
  final _dirty = _Pages();

  /// the pages of the range that [requestSync] or [vblank] fetches
  int _fetchFirst = 0, _fetchLast = -1;

  /// counts of the work that is not done as on the hardware, for tools
  final unsupported = <String, int>{};
  final stepCounts = <String, int>{};

  /// the operations that the [_pre] steps did, by kind
  final opCounts = <String, int>{};
  int draws = 0, submits = 0;

  /// the milliseconds spent in runs, including the waits
  double gpuMs = 0;

  final _prims = Uint32List(_maxPrims * primWords);
  final _data = Uint32List(_dataWords);
  late final _dataFloats = Float32List.view(_data.buffer);
  final _steps = Uint32List(_maxSteps * 4);
  final _params = Uint32List(_maxSteps * 64);
  int _primCount = 0, _dataLength = 0, _stepCount = 0;

  // The bins of the batches of a group come from one bin step, which sits
  // before the first raster of the group. A group ends when the bins are full.
  final _binTable = Uint32List(_maxSteps * 8);
  int _binSlot = -1, _binUsed = 0, _groupBatches = 0, _groupPrims = 0;

  /// the steps after which a run is submitted without waiting, so that the
  /// GPU works while the core issues the rest; 0 submits once at each sync
  int chunkSteps = 64;

  void _count(Map<String, int> m, String key) => m[key] = (m[key] ?? 0) + 1;

  /// Copies the local memory and the CLUT of the Gs to the GPU and takes the
  /// work of the Gs.
  void attach() {
    _dropPrefetch();
    _dirty.clear();
    _program.write(_vramBinding, 0, gs.mem.words);
    _version = _lastVersion = 0;
    _fetched = false;
    _program.write(_clutBinding, 0, gs.raster.residentClut);
    _resetOrdering();
    _begin();
    gs.residentSink = this;
  }

  /// Copies the memory back into the Gs and leaves the work to it.
  void detach() {
    if (_waits) sync();
    if (identical(gs.residentSink, this)) gs.residentSink = null;
    _program.dispose();
  }

  /// Runs all work, waits for it, and copies the local memory and the
  /// current CLUT into the Gs. On a sink that does not wait, it reads what
  /// [requestSync] fetched; when that has not come, the Gs keeps its memory
  /// as it was.
  void sync() {
    if (_waits || _program.fetching == null) {
      gs.showPicture();
    }
    _dropPrefetch();
    finish();
    if (!_waits) {
      if (requestSync() != null) {
        _count(unsupported, 'sync before the GPU results came');
        return;
      }
      _fetched = false;
    }
    if (_waits) _setFetch(_dirty.span());
    _readRange();
    final clut = Uint32List(512);
    _program.read(_clutBinding, _version * 2048, clut);
    gs.raster.residentClut = clut;
  }

  /// Sets the pages to copy, and counts them as copied: the copy is taken
  /// after all work recorded so far, and later work marks its pages again.
  void _setFetch((int, int)? span) {
    final (first, last) = span ?? (0, -1);
    _fetchFirst = first;
    _fetchLast = last;
    if (last >= first) _dirty.setRange(first, last, false);
  }

  void _prefetchRange() {
    if (_fetchLast < _fetchFirst) return;
    _program.prefetch(_vramBinding, _fetchFirst * 8192,
        (_fetchLast - _fetchFirst + 1) * 8192);
  }

  /// Copies the pages of [_setFetch] into the Gs.
  void _readRange() {
    if (_fetchLast < _fetchFirst) return;
    _program.read(
        _vramBinding,
        _fetchFirst * 8192,
        Uint32List.sublistView(
            gs.mem.words, _fetchFirst * 2048, (_fetchLast + 1) * 2048));
    _fetchLast = -1;
  }

  /// On a sink that does not wait, submits all work and starts to fetch the
  /// local memory and the CLUT for the next [sync]. Returns the future that
  /// completes when they are on the host; null when [sync] can read them.
  Future<void>? requestSync() {
    if (_waits) return null;
    _dropPrefetch();
    // a submit of work after the last fetch clears [_fetched]
    finish();
    if (!_fetched) {
      _setFetch(_dirty.span());
      _prefetchRange();
      _program.prefetch(_clutBinding, _version * 2048, 2048);
      _fetched = true;
    }
    return _program.fetching;
  }

  /// Whether [vblank] starts to copy the local memory and the Gs shows its
  /// picture at the next vblank, overlapping GPU work with the next frame.
  bool get defersPicture => true;

  /// On a sink that does not wait, returns the future of the pending vblank
  /// display copy if it has not settled yet; null when the next vblank can
  /// read it immediately.
  Future<void>? vblankWait() => _waits
      ? null
      : (_prefetched || _scanLength > 0 ? _program.fetching : null);

  /// Whether a vblank has the GPU convert the displayed frame buffer into
  /// pixels, which are copied instead of its pages.
  bool gpuDisplay = true;

  /// What the picture of the next vblank reads, set by the Gs before
  /// [vblank]; null when it shows nothing.
  GsScan? scan;

  /// the pixels that the last vblank has the GPU make and the host not yet
  /// taken
  int _scanLength = 0;

  /// The pixels that the GPU made for the last vblank, or null when it made
  /// none, or on a sink that does not wait, has not delivered them.
  ///
  /// When [into] has the length of the pixels, they are read into it
  /// instead of a new list.
  Uint32List? takeDisplay([Uint32List? into]) {
    final n = _scanLength;
    if (n == 0) return null;
    _scanLength = 0;
    if (!_waits && _program.fetching != null) return null;
    final pixels = into != null && into.length == n ? into : Uint32List(n);
    _program.read(_snapBinding, 0, pixels);
    return pixels;
  }

  /// whether the GPU converts [s] to pixels: the formats of the CRT output
  /// that fit the snapshot
  bool _scannable(GsScan s) =>
      (s.psm == GsPsm.ct32 ||
          s.psm == GsPsm.ct24 ||
          s.psm == GsPsm.ct16 ||
          s.psm == GsPsm.ct16s) &&
      s.width * s.height <= GsMemory.size ~/ 4;

  /// whether the copy of the local memory that [vblank] started is still
  /// on the GPU
  bool _prefetched = false;

  /// Copies the local memory at the last vblank into the Gs, once the GPU
  /// has drawn it.
  void takeMemory() {
    if (!_prefetched) return;
    if (!_waits && _program.fetching != null) {
      _dropPrefetch();
      return;
    }
    _prefetched = false;
    _readRange();
  }

  /// Settles the copy of [vblank] without taking it: a later read of the
  /// same range would get the copy instead of the memory then. Its pages
  /// count as not copied again.
  void _dropPrefetch() {
    if (_scanLength > 0) {
      if (_waits) _program.read(_snapBinding, 0, Uint32List(_scanLength));
      _scanLength = 0;
    }
    if (!_prefetched) return;
    _prefetched = false;
    if (_fetchLast < _fetchFirst) return;
    if (_waits) {
      _program.read(_vramBinding, _fetchFirst * 8192,
          Uint32List((_fetchLast - _fetchFirst + 1) * 2048));
    }
    _dirty.setRange(_fetchFirst, _fetchLast, true);
    _fetchLast = -1;
  }

  void _resetOrdering() {
    _clutSerial++;
    _groupCount = 0;
    _restSerial = ++_restSerials;
    _lowTable = null;
    _pendingRuns = 0;
    _groupRuns.fillRange(0, _runWords, 0);
    _groupReads.clear();
    _pendingReads.clear();
    _clearPre();
    _batchCount = 0;
    _clearBatchSets();
    _batchUsesZ = false;
    _uploading = false;
    _lastRegs.fillRange(0, _lastRegs.length, -1);
    _lastGeneration = -1;
    _fastEpoch = -1;
    _batchEpoch++;
    _forgetTextures();
  }

  @override
  void primitive(int type, int attrs, List<GsVertex> vertices) =>
      _primitive(type, attrs, vertices);

  void _begin() {
    _stateAt = -1;
    _slotAt.fillRange(0, _stateSlots, -1);
    _primCount = 0;
    _dataLength = 0;
    // step 0 is the setup of all primitives of the run
    _stepCount = 1;
    _binSlot = -1;
    _binUsed = 0;
    _groupBatches = 0;
    _groupPrims = 0;
    _clearPre();
  }

  // ---- the operations before a batch ----

  final _preTable = Uint32List(_maxOps * _opWords);
  final _preWrites = _Pages(), _preReads = _Pages();
  final _preBlocks = _Blocks();
  int _preCount = 0, _preGroups = 0;
  bool _preClut = false;

  void _clearPre() {
    _preCount = 0;
    _preGroups = 0;
    _preClut = false;
    _preWrites.clear();
    _preReads.clear();
    _preBlocks.clear();
  }

  /// Adds an operation of [kind] on [groups] workgroups to the step that
  /// runs before the next step of another kind. The operations of a step run
  /// at once, so one that writes pages another reads or writes, or that
  /// reads pages another writes, ends the step first. A CLUT group and the
  /// decoding of a texture can read the entries that an earlier group wrote,
  /// so they do too.
  void _addPre(int kind, int groups, List<int> params,
      {_Pages? writes, _Blocks? blocks, _Pages? reads}) {
    if (groups == 0) return;
    // Writes of two uploads to one page are in order only when they share
    // a block, as the blocks are what the pages hold apart.
    if (_preCount > 0 &&
        (_preCount == _maxOps ||
            (kind == _opClut || kind == _opDecode) && _preClut ||
            writes != null &&
                (blocks != null
                        ? blocks.meets(_preBlocks)
                        : writes.meets(_preWrites)) ||
            writes != null && writes.meets(_preReads) ||
            reads != null && reads.meets(_preWrites))) {
      // the flush takes a step, and one stays free for a submit
      if (_stepCount + 2 > _maxSteps) {
        _submit();
      } else {
        _flushPre();
      }
    }
    final at = _preCount++ * _opWords;
    _preTable[at] = _preGroups;
    _preTable[at + 1] = kind;
    _preTable.setRange(at + 2, at + 2 + params.length, params);
    _preGroups += groups;
    if (kind == _opClut) _preClut = true;
    if (writes != null) _preWrites.addAll(writes);
    if (blocks != null) _preBlocks.addAll(blocks);
    if (reads != null) _preReads.addAll(reads);
    _count(opCounts, _opNames[kind]);
  }

  /// Ends the step of the operations. There is always a step left for it
  /// ([_step] keeps one).
  void _flushPre() {
    final count = _preCount;
    if (count == 0) return;
    final groups = _preGroups;
    final n = count * _opWords;
    _clearPre();
    final at = _allocData(n);
    _data.setRange(at, at + n, _preTable);
    final x = groups < 65535 ? groups : 65535;
    _rawStep(_pre, x, (groups + x - 1) ~/ x, [at, count, groups]);
  }

  /// Fills the step that bins the batches of the group and ends the group.
  void _closeBinGroup() {
    final slot = _binSlot;
    if (slot < 0) return;
    final batches = _groupBatches, prims = _groupPrims;
    final n = batches * 8;
    _groupBatches = 0;
    final at = _allocData(n);
    _data.setRange(at, at + n, _binTable);
    final groups = (prims + 255) >> 8;
    final x = groups < 65535 ? groups : 65535;
    _steps[slot * 4 + 1] = x;
    _steps[slot * 4 + 2] = (groups + x - 1) ~/ x;
    _params
      ..[slot * 64] = at
      ..[slot * 64 + 1] = batches
      ..[slot * 64 + 2] = prims;
    _binSlot = -1;
    _binUsed = 0;
    _groupBatches = 0;
    _groupPrims = 0;
  }

  int _allocData(int words) {
    final at = _dataLength;
    _dataLength += words;
    // the open group of bins still needs room for its table
    // and the operations of the step, with the next one
    if (_dataLength + _groupBatches * 8 + (_preCount + 1) * _opWords >
        _dataWords) {
      throw StateError('data overflow');
    }
    return at;
  }

  /// Adds a step after the pending operations. A step is kept free for the
  /// operations that are still pending at a submit.
  void _step(int kind, int x, int y, List<int> params) {
    if (_stepCount + (_preCount > 0 ? 3 : 2) > _maxSteps) _submit();
    _flushPre();
    _rawStep(kind, x, y, params);
  }

  void _rawStep(int kind, int x, int y, List<int> params) {
    final k = _stepCount++;
    _steps
      ..[k * 4] = kind
      ..[k * 4 + 1] = x
      ..[k * 4 + 2] = y
      ..[k * 4 + 3] = 1;
    _params.setAll(k * 64, params);
    _count(stepCounts, _entryPoints[kind]);
  }

  /// a step over [n] threads of 256
  void _linearStep(int kind, int n, List<int> params) {
    final groups = (n + 255) >> 8;
    if (groups == 0) return;
    final x = groups < 65535 ? groups : 65535;
    _step(kind, x, (groups + x - 1) ~/ x, params);
  }

  void _submit({bool wait = true}) {
    if (_stepCount <= 1 && _primCount == 0 && _preCount == 0) return;
    _flushPre();
    _closeBinGroup();
    _steps
      ..[0] = _setup
      ..[1] = (_primCount + 63) >> 6
      ..[2] = 1
      ..[3] = 1;
    _params
      ..[0] = 0
      ..[1] = _primCount;
    final clock = Stopwatch()..start();
    _fetched = false;
    _program
      ..write(_primBinding, 0, _prims, 0, _primCount * primWords)
      ..write(_dataBinding, 0, _data, 0, _dataLength)
      ..run(_steps, _stepCount, _params, wait: wait);
    gpuMs += clock.elapsedMicroseconds / 1000;
    submits++;
    _begin();
  }

  /// Runs all work and waits for it.
  void finish() {
    _flushUpload();
    _close(materialize: true);
    _submit();
  }

  // ---- page footprints ----

  void _markRect(
      _Pages set, int psm, int bp, int bw, int x0, int y0, int x1, int y1,
      {bool stamp = false}) {
    final layout = gs.mem.layout(psm);
    final pages = layout.pagesInRow(bw);
    final xb = layout.xBits, yb = layout.yBits;
    final base = bp >> 5, spill = bp & 31 != 0;
    for (var py = y0 >> yb; py <= y1 >> yb; py++) {
      for (var px = x0 >> xb; px <= x1 >> xb; px++) {
        final page = base + py * pages + px;
        set.add(page);
        if (spill) set.add(page + 1);
        if (stamp) {
          _pageWrite[page.mask9] = _memoryWrites;
          if (spill) _pageWrite[(page + 1).mask9] = _memoryWrites;
        }
      }
    }
  }

  /// Adds the blocks that the rectangle of [w] x [h] pixels at [x], [y]
  /// takes. A block holds a fixed rectangle of pixels of the format, so each
  /// rectangle that meets the area gives the block at its corner.
  void _markBlocks(
      _Blocks set, int psm, int bp, int bw, int x, int y, int w, int h) {
    final x1 = x + w - 1, y1 = y + h - 1;
    if (x1 > 2047 || y1 > 2047) {
      set.fill();
      return;
    }
    final layout = gs.mem.layout(psm);
    final pages = layout.pagesInRow(bw);
    final xb = layout.xBits, yb = layout.yBits, shift = layout.unitShift;
    final cx = shift == 0 ? 3 : 4, cy = shift < 2 ? 3 : 4;
    final cw = shift == 3 ? 5 : cx;
    final table = layout.table;
    final xm = (1 << xb) - 1, ym = (1 << yb) - 1;
    for (var j = y >> cy; j <= y1 >> cy; j++) {
      final py = (j << cy) >> yb, iy = (j << cy) & ym;
      for (var i = x >> cw; i <= x1 >> cw; i++) {
        final px = (i << cw) >> xb, ix = (i << cw) & xm;
        final word = table[iy << xb | ix] >> shift;
        set.add(bp + (py * pages + px) * 32 + (word >> 6));
      }
    }
  }

  /// Whether every page that the rectangle takes is in [set], which
  /// [_markRect] would add.
  bool _rectCovered(
      _Pages set, int psm, int bp, int bw, int x0, int y0, int x1, int y1) {
    final layout = gs.mem.layout(psm);
    final pages = layout.pagesInRow(bw);
    final xb = layout.xBits, yb = layout.yBits;
    final base = bp >> 5, spill = bp & 31 != 0;
    for (var py = y0 >> yb; py <= y1 >> yb; py++) {
      for (var px = x0 >> xb; px <= x1 >> xb; px++) {
        final page = (base + py * pages + px).mask9;
        if (!set.has(page) || spill && !set.has((page + 1).mask9)) {
          return false;
        }
      }
    }
    return true;
  }

  // ---- CLUT versions ----

  // The CLUT buffer is 32 runs of 16 entries, and a load replaces whole
  // runs. A version holds the words of each run (GsClutTable.runs), or 0 for
  // the runs that no load of the group replaced.
  static const _runWords = 64;
  final _groupRuns = Uint32List(_runWords);

  /// the runs loaded since the last version, as a bit set
  int _pendingRuns = 0;

  /// the version that the next primitive takes, and the one made last
  int _version = 0, _lastVersion = 0;
  int _groupFirst = 0, _groupCount = 0, _groupBase = 0;
  final _versionRuns = Uint32List(_versions * _runWords);
  final _groupReads = _Pages(), _pendingReads = _Pages();

  /// Counts the writes to the local memory and the loads of CLUT entries. A
  /// block load that repeats the last one, with neither between, changes
  /// nothing: the entries hold the same units of the same memory.
  int _memoryWrites = 0, _clutSerial = 0;
  final _pageWrite = Int32List(512);

  /// Counts a write. The stamps are 32 bits, so before they wrap the counts
  /// start again and the skip of a block load is not taken.
  void _nextWrite() {
    if (_memoryWrites == 0x7fffffff) {
      _pageWrite.fillRange(0, 512, 0);
      _memoryWrites = 0;
      _clutSerial++;
      _forgetTextures();
    }
    _memoryWrites++;
  }

  // A load of 256 entries from entry 0 whose table the open group has a
  // version of takes that version. All versions of a group read the local
  // memory at once, so the same runs on the same base give the same entries.

  /// A number for the entries from 256 on and the base of the group, new
  /// when either changes. No two sinks share one, as the tables outlive them.
  int _restSerial = ++_restSerials;
  static int _restSerials = 0;

  /// the table that gave the entries below 256, when nothing changed them
  /// since
  GsClutTable? _lowTable;

  void _setRuns(int start, GsClutTable table) {
    final runs = table.runs, words = _groupRuns;
    for (var k = 0; k < runs.length; k++) {
      words[(start >> 3) + k & _runWords - 1] = runs[k];
    }
    // what the runs hold: their source, and the last write to it
    var last = 0;
    for (var k = 0; k < table.pageCount; k++) {
      final written = _pageWrite[table.pages[k]];
      if (written > last) last = written;
    }
    final id = _hash(table.key) ^ _hash(last | _runSalt << 32);
    if (table.count == 256 && start == 0) {
      _lowId = id;
      _lowSplit = false;
      return;
    }
    if (start < 256) _splitLowId();
    for (var k = 0; k < table.count >> 4; k++) {
      _runIds[((start >> 4) + k).mask5] = _hash(id ^ k);
    }
  }

  /// Gives the runs below entry 256 their own numbers.
  void _splitLowId() {
    if (_lowSplit) return;
    _lowSplit = true;
    for (var k = 0; k < 16; k++) {
      _runIds[k] = _hash(_lowId ^ k);
    }
  }

  /// Takes the version of [table] in the open group. The loads since the
  /// last version are all below entry 256, where the table replaces them.
  void _reuseVersion(GsClutTable table) {
    _version = table.version;
    _setRuns(0, table);
    _pendingRuns = 0;
    _pendingReads.clear();
    _lowTable = table;
  }

  GsClutTable? _skipTable;
  int _skipKey = -1, _skipStart = 0, _skipCount = 0;
  int _skipWrites = 0, _skipSerial = 0;

  /// Whether no page of the table was written after the write [since].
  bool _pagesUnwritten(GsClutTable table, int since) {
    final pages = table.pages, written = _pageWrite;
    for (var k = 0; k < table.pageCount; k++) {
      if (written[pages[k]] > since) return false;
    }
    return true;
  }

  @override
  void loadClutBlock(int start, int count, GsClutTable table) {
    _flushUpload();
    if (identical(table, _skipTable) &&
        table.key == _skipKey &&
        start == _skipStart &&
        count == _skipCount &&
        _clutSerial == _skipSerial &&
        _pagesUnwritten(table, _skipWrites)) {
      return;
    }
    final pages = table.pages, pageCount = table.pageCount;
    for (var k = 0; k < pageCount; k++) {
      if (_batchWrites.has(pages[k])) {
        // the load reads what the open batch writes, so the batch goes first
        _close(materialize: false);
        break;
      }
    }
    final low = start == 0 && count == 256;
    if (low && table.versionRest == _restSerial) {
      _reuseVersion(table);
      _noteSkip(table, start, count);
      return;
    }
    if (low) {
      _lowTable = table;
      _pendingRuns |= 0xffff;
    } else {
      _restSerial = ++_restSerials;
      _lowTable = null;
      for (var e = 0; e < count; e += 16) {
        _pendingRuns |= 1 << (start + e >> 4).mask5;
      }
    }
    _setRuns(start, table);
    for (var k = 0; k < pageCount; k++) {
      _pendingReads.add(pages[k]);
    }
    _noteSkip(table, start, count);
  }

  /// Notes the block load for the skip of one that repeats it.
  void _noteSkip(GsClutTable table, int start, int count) {
    _skipTable = table;
    _skipKey = table.key;
    _skipStart = start;
    _skipCount = count;
    _skipWrites = _memoryWrites;
    _skipSerial = ++_clutSerial;
  }

  void _materialize() {
    if (_pendingRuns == 0) return;
    // the versions of a group must not reach its base
    var version = (_lastVersion + 1) & (_versions - 1);
    if (_groupCount > 0 && version == _groupBase) _close(materialize: false);
    if (_groupCount == 0) {
      _groupBase = _version;
      // the base can be older than the last version
      if (version == _version) version = (version + 1) & (_versions - 1);
      _groupFirst = version;
    }
    final at = _groupCount * _runWords;
    _versionRuns.setRange(at, at + _runWords, _groupRuns);
    _groupCount++;
    _version = _lastVersion = version;
    if (_lowTable case final low?) {
      low
        ..version = version
        ..versionRest = _restSerial;
    }
    _pendingRuns = 0;
    _groupReads.addAll(_pendingReads);
    _pendingReads.clear();
  }

  void _emitGroup() {
    if (_groupCount == 0) return;
    final words = _groupCount * _runWords;
    final at = _allocData(words);
    _data.setRange(at, at + words, _versionRuns);
    _addPre(_opClut, _groupCount,
        [_groupFirst, _groupCount, at, _groupBase], reads: _groupReads);
    _groupCount = 0;
    // the entries of the group are now those of its last version taken, and
    // the loads after the batch stay for the next group
    _restSerial = ++_restSerials;
    if (_pendingRuns & 0xffff != 0xffff) _lowTable = null;
    for (var run = 0; run < 32; run++) {
      if (_pendingRuns & 1 << run == 0) {
        _groupRuns[run * 2] = _groupRuns[run * 2 + 1] = 0;
      }
    }
    _groupReads.clear();
  }

  // ---- raster batch ----

  final _batchWrites = _Pages(), _batchReads = _Pages(), _batchSnap = _Pages();

  /// The pages that the primitives of the batch read from the live memory.
  /// A primitive that reads a snapshot does not mind a later write of its
  /// pages, so only these meet the writes that follow.
  final _batchLive = _Pages();

  /// Changes whenever the page sets of the batch are cleared. A primitive
  /// that has the same [_key] as the last one of the same epoch, and that
  /// did not read its own target, adds the same pages and meets the same
  /// ones, so it joins the batch without the page sets.
  int _batchEpoch = 0, _fastEpoch = -1;
  var _key = Int64List(14), _lastKey = Int64List(14);
  int _lastKeyLength = 0;
  int _batchFirst = 0, _batchCount = 0;

  /// whether the open batch has no lines and all its textures are decoded
  bool _batchPlain = true;
  int _batchFrame = -1, _batchZ = -1;
  bool _batchUsesZ = false;
  int _bx0 = 0, _by0 = 0, _bx1 = 0, _by1 = 0;

  void _emitBatch() {
    if (_batchCount == 0) return;
    _batchEpoch++;
    if (_batchSnap.any) {
      final pages = _batchSnap.pages.toList();
      final at = _allocData(pages.length);
      _data.setAll(at, pages);
      _addPre(_opSnapshot, pages.length, [at, pages.length],
          reads: _batchSnap);
    }
    final frame = _batchFrame, zbuf = _batchZ;
    final fbp = (frame.mask9) * 32, fbw = (frame >> 16).mask6;
    final fpsm = (frame >> 24).mask6;
    final zbp = (zbuf.mask9) * 32, zpsm = 0x30 | ((zbuf >> 24).mask4);
    final x0 = _bx0 & ~7, y0 = _by0 & ~7;
    final tilesX = ((_bx1 - x0) >> 3) + 1, tilesY = ((_by1 - y0) >> 3) + 1;
    // The bins list the primitives of each tile; a batch too large for them
    // makes each tile test all primitives.
    final words = (_batchCount + 31) >> 5;
    final size = tilesX * tilesY * (((words + 31) >> 5) + words);
    final binned = size <= _binWords;
    var binsAt = 0;
    if (binned) {
      // the bin step and the raster of the batch stay in one submit
      // and the table of the group fits in the data with some room left
      if (_stepCount + 6 > _maxSteps ||
          _dataLength + (_groupBatches + 1) * 8 + _preCount * _opWords >
              _dataWords - 4096) {
        _submit();
      }
      if (_binUsed + size > _binWords) _closeBinGroup();
      if (_binSlot < 0) {
        // the operations before the batch come first, so the slot is known
        _flushPre();
        _binSlot = _stepCount;
        _rawStep(_bin, 0, 1, [0]);
      }
      final e = _groupBatches++ * 8;
      _binTable
        ..[e] = _groupPrims
        ..[e + 1] = _batchFirst
        ..[e + 2] = _batchCount
        ..[e + 3] = x0
        ..[e + 4] = y0
        ..[e + 5] = tilesX | tilesY << 16
        ..[e + 6] = words
        ..[e + 7] = _binUsed;
      binsAt = _binUsed;
      _binUsed += size;
      _groupPrims += _batchCount;
    }
    final format = GsPsm.colorFormat(fpsm);
    final plain =
        _batchPlain && format != GsPsm.ct16 && format != GsPsm.ct16s;
    _step(plain ? _rasterPlain : _raster, tilesX, tilesY, [
      _batchFirst, _batchCount, x0, y0, //
      fbp, gs.mem.layout(fpsm).pagesInRow(fbw), fpsm, _batchUsesZ ? 1 : 0,
      zbp, gs.mem.layout(zpsm).pagesInRow(fbw), zpsm, 0,
      binned ? 1 : 0, words, binsAt,
    ]);
    _batchCount = 0;
    _clearBatchSets();
    _batchUsesZ = false;
  }

  void _clearBatchSets() {
    _batchWrites.clear();
    _batchReads.clear();
    _batchLive.clear();
    _batchSnap.clear();
    _clearColumns();
  }

  /// Emits the open group and batch. [materialize] first turns the loads
  /// since the last version into one, for an access that must follow them.
  void _close({required bool materialize}) {
    if (materialize) _materialize();
    _emitGroup();
    _emitDecodes();
    _emitBatch();
  }

  // ---- states ----

  final _lastRegs = Int64List(20)..fillRange(0, 20, -1);
  int _stateAt = -1;

  /// the generation, context and attributes of the state at [_stateAt]
  int _lastGeneration = -1, _lastContext = -1;

  // The states recorded in this run, by a hash of the registers that they come
  // from: where each is in the data, or -1.
  static const _stateRegs = 19, _stateSlots = 64;
  final _slotRegs = Int64List(_stateSlots * _stateRegs);
  final _slotAt = Int32List(_stateSlots)..fillRange(0, _stateSlots, -1);

  static int _stateSlot(Int64List regs) {
    var h = 0;
    for (var k = 0; k < _stateRegs; k++) {
      final v = regs[k];
      h = (h ^ v ^ v >>> 32) * 0x9e3779b1 & 0xffffffff;
    }
    return h >>> 26;
  }

  int _state(int attrs) {
    final gs = this.gs, last = _lastRegs;
    final ci = (attrs >> 9).mask1;
    if (_stateAt >= 0 &&
        _stateAt + stateWords <= _dataLength &&
        gs.stateGeneration == _lastGeneration &&
        ci == _lastContext &&
        attrs & 0x3f8 == last[18]) {
      return _stateAt;
    }
    final c = gs.contexts[ci];
    _lastGeneration = gs.stateGeneration;
    _lastContext = ci;
    if (_stateAt >= 0 &&
        _stateAt + stateWords <= _dataLength &&
        last[0] == c.frame &&
        last[1] == c.zbuf &&
        last[2] == c.test &&
        last[3] == c.alpha &&
        last[4] == c.fba &&
        last[5] == c.xyoffset &&
        last[6] == c.scissor &&
        last[7] == c.tex0 &&
        last[8] == c.tex1 &&
        last[9] == c.clamp &&
        last[10] == c.miptbp1 &&
        last[11] == c.miptbp2 &&
        last[12] == gs.texa &&
        last[13] == gs.fogcol &&
        last[14] == gs.pabe &&
        last[15] == gs.colclamp &&
        last[16] == gs.dthe &&
        last[17] == gs.dimx &&
        last[18] == attrs & 0x3f8) {
      return _stateAt;
    }
    last
      ..[0] = c.frame
      ..[1] = c.zbuf
      ..[2] = c.test
      ..[3] = c.alpha
      ..[4] = c.fba
      ..[5] = c.xyoffset
      ..[6] = c.scissor
      ..[7] = c.tex0
      ..[8] = c.tex1
      ..[9] = c.clamp
      ..[10] = c.miptbp1
      ..[11] = c.miptbp2
      ..[12] = gs.texa
      ..[13] = gs.fogcol
      ..[14] = gs.pabe
      ..[15] = gs.colclamp
      ..[16] = gs.dthe
      ..[17] = gs.dimx
      ..[18] = attrs & 0x3f8;
    final slot = _stateSlot(last);
    if (_slotAt[slot] >= 0) {
      var same = true;
      final base = slot * _stateRegs;
      for (var k = 0; k < _stateRegs; k++) {
        if (_slotRegs[base + k] != last[k]) {
          same = false;
          break;
        }
      }
      if (same) return _stateAt = _slotAt[slot];
    }
    final at = _allocData(stateWords);
    _slotAt[slot] = at;
    _slotRegs.setRange(slot * _stateRegs, (slot + 1) * _stateRegs, last);
    final s = _data;
    s.fillRange(at, at + stateWords, 0);
    final mem = gs.mem;
    final frame = c.frame, zbuf = c.zbuf;
    final fbw = (frame >> 16).mask6, fpsm = (frame >> 24).mask6;
    final zpsm = 0x30 | ((zbuf >> 24).mask4);
    s[at + 0] = (frame.mask9) * 32;
    s[at + 1] = mem.layout(fpsm).pagesInRow(fbw);
    s[at + 2] = fpsm;
    s[at + 3] = GsPsm.colorFormat(fpsm);
    s[at + 4] = (frame >> 32).mask32;
    s[at + 5] = c.fba.mask1;
    s[at + 6] = (zbuf.mask9) * 32;
    s[at + 7] = mem.layout(zpsm).pagesInRow(fbw);
    s[at + 8] = zpsm;
    // a draw with ZTE=0 writes no depth, as in the software raster
    s[at + 9] = (zbuf >> 32).mask1 | ((c.test >> 16).mask1 ^ 1);
    s[at + 10] = switch (zpsm) {
      GsPsm.z24 => 0xffffff,
      GsPsm.z16 || GsPsm.z16s => 0xffff,
      _ => 0xffffffff,
    };
    s[at + 11] = c.xyoffset.mask16;
    s[at + 12] = (c.xyoffset >> 32).mask16;
    final sc = c.scissor;
    s[at + 13] = sc.mask11;
    s[at + 14] = (sc >> 16).mask11;
    s[at + 15] = (sc >> 32).mask11;
    s[at + 16] = (sc >> 48).mask11;
    s[at + 17] = c.test.mask32;
    s[at + 18] = c.alpha.mask8;
    s[at + 19] = (c.alpha >> 32).mask8;
    s[at + 20] = gs.pabe.mask1;
    s[at + 21] = gs.colclamp.mask1;
    s[at + 22] = gs.dthe;
    s[at + 23] = gs.dimx.mask32;
    s[at + 24] = (gs.dimx >> 32).mask32;
    s[at + 25] = gs.fogcol.mask24;
    if (attrs.bit4) _textureState(s, at, c);
    _stateAt = at;
    return at;
  }

  void _textureState(Uint32List s, int at, GsContext c) {
    final mem = gs.mem;
    final t0 = c.tex0, t1 = c.tex1;
    final tbp = t0.mask14, tbw = (t0 >> 14).mask6, tpsm = (t0 >> 20).mask6;
    final tw = ((t0 >> 26).mask4) < 10 ? (t0 >> 26).mask4 : 10;
    final th = ((t0 >> 30).mask4) < 10 ? (t0 >> 30).mask4 : 10;
    final cpsm = GsRaster.clutFormat(t0);
    s[at + 27] = tpsm;
    s[at + 28] = GsPsm.colorFormat(tpsm);
    s[at + 29] = (t0 >> 34).mask1;
    s[at + 30] = (t0 >> 35).mask2;
    s[at + 31] = cpsm;
    s[at + 32] = GsRaster.clutStart(t0, cpsm);
    final cl = c.clamp;
    s[at + 33] = cl.mask2;
    s[at + 34] = (cl >> 2).mask2;
    s[at + 35] = (cl >> 4).mask10;
    s[at + 36] = (cl >> 14).mask10;
    s[at + 37] = (cl >> 24).mask10;
    s[at + 38] = (cl >> 34).mask10;
    final linear = t1.bit5;
    s[at + 39] = linear ? 1 : 0;
    s[at + 40] = gs.texa.mask8;
    s[at + 41] = (gs.texa >> 32).mask8;
    s[at + 42] = (gs.texa >> 15).mask1;
    final mxl = ((t1 >> 2).mask3) < 6 ? (t1 >> 2).mask3 : 6;
    final mmin = (t1 >> 6).mask3;
    final minLinear = mmin == 1 || mmin >= 4;
    final mipmap = minLinear != linear || mxl > 0 && mmin >= 2;
    s[at + 43] = t1.mask1;
    s[at + 44] = mipmap ? 1 : 0;
    s[at + 45] = mxl;
    s[at + 46] = mmin;
    s[at + 47] = (t1 >> 19).mask2;
    _dataFloats[at + 48] = (t1 >> 32).rel12 / 16;
    final layout = mem.layout(tpsm);
    s[at + 49] = tbp;
    s[at + 56] = layout.pagesInRow(tbw);
    s[at + 63] = tw;
    s[at + 70] = th;
    if (!mipmap || mxl == 0) return;
    // the base, the pages in a row and the size of each level
    final auto = t1.bit9;
    var bp = tbp, w = tbw, lw = tw, lh = th;
    for (var n = 1; n <= mxl; n++) {
      if (auto && n <= 3) {
        final words = ((1 << lw) * (1 << lh) * GsPsm.bits(tpsm)) >> 5;
        bp = (bp + (words >> 6)).mask14;
        w = w >> 1 > 1 ? w >> 1 : 1;
      } else {
        final f = (n <= 3 ? c.miptbp1 : c.miptbp2) >> (((n - 1) % 3) * 20);
        bp = f.mask14;
        w = (f >> 14).mask6;
      }
      if (lw > 0) lw--;
      if (lh > 0) lh--;
      s[at + 49 + n] = bp;
      s[at + 56 + n] = layout.pagesInRow(w);
      s[at + 63 + n] = lw;
      s[at + 70 + n] = lh;
    }
  }

  // ---- primitives ----

  final _tex = _Pages(), _target = _Pages();

  void _primitive(int type, int attrs, List<GsVertex> v) {
    _flushUpload();
    draws++;
    final kind = switch (type) {
      Gs.primPoint => 3,
      Gs.primTriangle => 1,
      Gs.primSprite => 2,
      _ => 4,
    };
    _materialize();
    final c = gs.contexts[(attrs >> 9).mask1];
    final ofx = c.xyoffset.mask16, ofy = (c.xyoffset >> 32).mask16;
    final sc = c.scissor;
    final sx0 = sc.mask11, sx1 = (sc >> 16).mask11;
    final sy0 = (sc >> 32).mask11, sy1 = (sc >> 48).mask11;
    int x0, y0, x1, y1;
    if (kind == 4) {
      final ax = v[0].x - ofx, bx = v[1].x - ofx;
      final ay = v[0].y - ofy, by = v[1].y - ofy;
      if (ax == bx && ay == by) return;
      x0 = (ax < bx ? ax : bx) >> 4;
      x1 = (ax < bx ? bx : ax) >> 4;
      y0 = (ay < by ? ay : by) >> 4;
      y1 = (ay < by ? by : ay) >> 4;
    } else if (kind == 3) {
      x0 = x1 = (v[0].x - ofx) >> 4;
      y0 = y1 = (v[0].y - ofy) >> 4;
      if (x0 < sx0 || x0 > sx1 || y0 < sy0 || y0 > sy1) return;
    } else if (kind == 2) {
      final ax = v[0].x - ofx, bx = v[1].x - ofx;
      final ay = v[0].y - ofy, by = v[1].y - ofy;
      final left = ax < bx ? ax : bx, right = ax < bx ? bx : ax;
      final top = ay < by ? ay : by, bottom = ay < by ? by : ay;
      if (left == right || top == bottom) return;
      x0 = (left + 15) >> 4;
      y0 = (top + 15) >> 4;
      x1 = (right - 1) >> 4;
      y1 = (bottom - 1) >> 4;
    } else {
      var minx = v[0].x, maxx = minx, miny = v[0].y, maxy = miny;
      for (var k = 1; k < 3; k++) {
        if (v[k].x < minx) minx = v[k].x;
        if (v[k].x > maxx) maxx = v[k].x;
        if (v[k].y < miny) miny = v[k].y;
        if (v[k].y > maxy) maxy = v[k].y;
      }
      if (maxx - minx >= 32768 || maxy - miny >= 32768) {
        _count(unsupported, 'large triangle');
        return;
      }
      final area = (v[1].x - v[0].x) * (v[2].y - v[0].y) -
          (v[1].y - v[0].y) * (v[2].x - v[0].x);
      if (area == 0) return;
      x0 = (minx - ofx) >> 4;
      y0 = (miny - ofy) >> 4;
      x1 = (maxx - ofx + 15) >> 4;
      y1 = (maxy - ofy + 15) >> 4;
    }
    if (x0 < sx0) x0 = sx0;
    if (y0 < sy0) y0 = sy0;
    if (x1 > sx1) x1 = sx1;
    if (y1 > sy1) y1 = sy1;
    if (x0 > x1 || y0 > y1) return;

    // Fast path: same open batch, unchanged GS context and texture mode,
    // whole-texture (or untextured) already covered in _batchReads, and
    // color/depth page rectangles inside the last verified ones.
    if (_covFastEpoch == _batchEpoch &&
        gs.stateGeneration == _covFastGen &&
        (attrs & 0x310) == _covFastAttrs &&
        x0 >> _covCxb >= _covCpx0 &&
        y0 >> _covCyb >= _covCpy0 &&
        x1 >> _covCxb <= _covCpx1 &&
        y1 >> _covCyb <= _covCpy1 &&
        (!_covFastUsesZ ||
            x0 >> _covZxb >= _covZpx0 &&
                y0 >> _covZyb >= _covZpy0 &&
                x1 >> _covZxb <= _covZpx1 &&
                y1 >> _covZyb <= _covZpy1)) {
      if (x0 < _bx0) _bx0 = x0;
      if (y0 < _by0) _by0 = y0;
      if (x1 > _bx1) _bx1 = x1;
      if (y1 > _by1) _by1 = y1;
      _batchCount++;
      _colValid = false;
      _record(kind, attrs, v, false, (x1 - x0 + 1) * (y1 - y0 + 1));
      return;
    }

    _curKind = kind;
    _curOfx = ofx;
    _curOfy = ofy;
    _curX0 = x0;
    _curY0 = y0;
    _curX1 = x1;
    _curY1 = y1;
    final frame = c.frame & 0x3f3f01ff, zbuf = c.zbuf & 0x0f0001ff;
    final test = c.test;
    final zread = test.bit16 && (test >> 17).mask2 >= 2;
    final zwrite = !(c.zbuf >> 32).bit0 && test.bit16;
    final usesZ = zread || zwrite;
    final fbw = (frame >> 16).mask6, fpsm = (frame >> 24).mask6;

    // the inputs of the page sets
    final key = _key;
    key[0] = frame;
    key[1] = usesZ ? zbuf : -1;
    key[2] = x0 | y0 << 16 | x1 << 32 | y1 << 48;
    var keyLength = 3;
    if (attrs.bit4) {
      key[3] = c.tex0 & 0x3ffffffff;
      key[4] = c.tex1;
      key[5] = c.clamp;
      key[6] = c.miptbp1;
      key[7] = c.miptbp2;
      key[8] = attrs & 0x100;
      // the texel ranges that the footprint takes of the vertices
      _textureRanges(c, attrs, v);
      _footprintKey(key);
      keyLength = 14;
    }
    var fast = _batchCount > 0 &&
        _fastEpoch == _batchEpoch &&
        keyLength == _lastKeyLength;
    if (fast) {
      final last = _lastKey;
      for (var k = 0; k < keyLength; k++) {
        if (key[k] != last[k]) {
          fast = false;
          break;
        }
      }
    }
    if (fast) {
      _batchCount++;
      _colValid = false;
      _record(kind, attrs, v, false, (x1 - x0 + 1) * (y1 - y0 + 1));
      return;
    }
    // A primitive whose pages the batch holds already adds nothing to the
    // page sets. Without a snapshot, the batch reads and writes no page
    // together, so such a primitive meets none of them either.
    if (_batchCount > 0 &&
        !_batchSnap.any &&
        !_colRelaxed &&
        frame == _batchFrame &&
        !(usesZ && _batchUsesZ && zbuf != _batchZ) &&
        _rectCovered(
            _batchWrites, fpsm, (frame.mask9) * 32, fbw, x0, y0, x1, y1) &&
        (!usesZ ||
            _rectCovered(_batchWrites, 0x30 | ((zbuf >> 24).mask4),
                (zbuf.mask9) * 32, fbw, x0, y0, x1, y1)) &&
        (!attrs.bit4 ||
            _texCovered(key) ||
            _textureFootprint(c, check: true) && _noteTexCovered(key))) {
      if (x0 < _bx0) _bx0 = x0;
      if (y0 < _by0) _by0 = y0;
      if (x1 > _bx1) _bx1 = x1;
      if (y1 > _by1) _by1 = y1;
      if (usesZ) {
        _batchUsesZ = true;
        _batchZ = zbuf;
      }
      _batchCount++;
      _colValid = false;
      _fastEpoch = _batchEpoch;
      if (!attrs.bit4 || _wholeUsed) {
        _noteFastCov(attrs, fpsm, usesZ, zbuf, x0, y0, x1, y1);
      }
      _lastKeyLength = keyLength;
      final swap = _lastKey;
      _lastKey = key;
      _key = swap;
      _record(kind, attrs, v, false, (x1 - x0 + 1) * (y1 - y0 + 1));
      return;
    }
    _target.clear();
    _nextWrite();
    _markRect(_target, fpsm, (frame.mask9) * 32, fbw, x0, y0, x1, y1,
        stamp: true);
    if (usesZ) {
      _markRect(_target, 0x30 | ((zbuf >> 24).mask4), (zbuf.mask9) * 32, fbw,
          x0, y0, x1, y1,
          stamp: true);
    }
    _tex.clear();
    if (attrs.bit4) {
      _textureFootprint(c);
      if (_wholeUsed && _tex.meets(_target)) {
        // the whole texture meets the target where the texels read may not
        _textureRanges(c, attrs, v, exact: true);
        _footprintKey(key);
        _tex.clear();
        _textureFootprint(c);
      }
    }

    var relaxed = false;
    if (_batchCount > 0 &&
        (frame != _batchFrame ||
            usesZ && _batchUsesZ && zbuf != _batchZ ||
            (relaxed = _tex.meets(_batchWrites)) && !_columnsFree(c, attrs) ||
            _target.meets(_batchLive))) {
      _close(materialize: false);
      // nothing of this run is open here, so the GPU can start on it
      if (chunkSteps > 0 && _stepCount >= chunkSteps && !_uploading) {
        _submit(wait: false);
      }
    }
    // The batch now reads pages that it wrote, so the shortcuts that rest on
    // a batch without such pages are off until it is closed.
    if (relaxed && _batchCount > 0) _colRelaxed = true;
    final snap = _tex.meets(_target);
    if (snap) _batchSnap.addAll(_tex);
    if (_batchCount == 0) {
      _batchFirst = _primCount;
      _batchPlain = true;
      _batchFrame = frame;
      _batchZ = zbuf;
      _bx0 = x0;
      _by0 = y0;
      _bx1 = x1;
      _by1 = y1;
      _colValid = true;
    } else {
      if (x0 < _bx0) _bx0 = x0;
      if (y0 < _by0) _by0 = y0;
      if (x1 > _bx1) _bx1 = x1;
      if (y1 > _by1) _by1 = y1;
    }
    if (usesZ) {
      _batchUsesZ = true;
      _batchZ = zbuf;
    }
    _batchWrites.addAll(_target);
    _dirty.addAll(_target);
    _batchReads.addAll(_tex);
    if (!snap) _batchLive.addAll(_tex);
    if (_colValid) {
      _noteColumns(fpsm, frame, fbw, x0, y0, x1, y1, usesZ, zbuf);
    }
    if (attrs.bit4) _noteTexCovered(key);
    _batchCount++;
    if (snap || _colRelaxed) {
      _fastEpoch = -1;
      _covFastEpoch = -1;
    } else {
      _fastEpoch = _batchEpoch;
      if (!attrs.bit4 || _wholeUsed) {
        _noteFastCov(attrs, fpsm, usesZ, zbuf, x0, y0, x1, y1);
      } else {
        _covFastEpoch = -1;
      }
      _lastKeyLength = keyLength;
      final swap = _lastKey;
      _lastKey = key;
      _key = swap;
    }
    _record(kind, attrs, v, snap, (x1 - x0 + 1) * (y1 - y0 + 1));
  }

  // ---- decoded textures ----

  // A texel takes the address in the pages, a read of the memory and often one
  // of the CLUT. A texture that enough pixels take is decoded to one word per
  // texel first, by an operation before the batch. The words hold until a write
  // to its pages.
  static const _textureSlots = 512;
  final _textures =
      List<_Texture>.generate(_textureSlots, (_) => _Texture());

  /// the operations that decode textures for the open batch, and the pages
  /// that they read
  final _decodes = Uint32List(_maxDecodes * 8), _decodeOp = Uint32List(8);
  final _decodePages = <_Pages>[];

  /// the end of the ring of decoded textures, and the first place in it that
  /// the open batch reads, or -1
  int _ring = 0, _batchRing = -1;

  /// what each run of the CLUT holds, as a hash of its source and of the last
  /// write to it, and a number that tells the stamps of the writes apart
  final _runIds = Int64List(32);
  int _runSalt = 0;

  /// the number of all runs below entry 256 while one load gave them, in place
  /// of those in [_runIds]
  int _lowId = 0;
  bool _lowSplit = true;

  /// the texture of the last primitive with its place, and what it was looked
  /// up for
  _Texture? _lastTexture;
  int _lastPlace = 0, _placeEpoch = -1, _placeGeneration = -1;
  int _placeVersion = -1, _placeContext = -1;

  void _forgetTextures() {
    for (final t in _textures) {
      t.key = -1;
    }
    _placeEpoch = -1;
    _runSalt++;
    _lowSplit = true;
    for (var i = 0; i < 32; i++) {
      _runIds[i] = _hash(i | _runSalt << 32);
    }
  }

  /// The place of the decoded texture for a primitive on [pixels], in units
  /// from 1, or 0 when the shader has to read the memory.
  @pragma('vm:prefer-inline')
  int _texturePlace(int attrs, int kind, int pixels) {
    if (_placeEpoch != _batchEpoch ||
        _placeGeneration != gs.stateGeneration ||
        _placeVersion != _version ||
        _placeContext != attrs & 0x200) {
      _placeEpoch = _batchEpoch;
      _placeGeneration = gs.stateGeneration;
      _placeVersion = _version;
      _placeContext = attrs & 0x200;
      _lastTexture = null;
      _lastPlace = _findTexture(gs.contexts[(attrs >> 9) & 1]);
    }
    if (_lastTexture case final t?) t.area += kind == 1 ? pixels >> 1 : pixels;
    return _lastPlace;
  }

  int _findTexture(GsContext c) {
    final t0 = c.tex0, t1 = c.tex1, cl = c.clamp;
    final mmin = (t1 >> 6).mask3;
    if ((mmin == 1 || mmin >= 4) != t1.bit5 ||
        (t1 >> 2).mask3 > 0 && mmin >= 2) {
      return 0; // mipmaps
    }
    final tw = (t0 >> 26).mask4 < 10 ? (t0 >> 26).mask4 : 10;
    final th = (t0 >> 30).mask4 < 10 ? (t0 >> 30).mask4 : 10;
    // The shader finds a texel by its place in the size of the texture, which
    // the region modes can leave.
    if (cl.bit1 || cl.bit3) {
      final (u0, u1) = _range(
          -1, 1 << 20, cl.mask2, tw, (cl >> 4).mask10, (cl >> 14).mask10);
      final (w0, w1) = _range(-1, 1 << 20, (cl >> 2).mask2, th,
          (cl >> 24).mask10, (cl >> 34).mask10);
      if ((u0 | u1) >> tw != 0 || (w0 | w1) >> th != 0) return 0;
    }
    final psm = (t0 >> 20).mask6, bp = t0.mask14, bw = (t0 >> 14).mask6;
    final bits = GsPsm.pixelBits(psm);
    final indexed = GsPsm.isIndexed(psm);
    final cpsm = indexed ? GsRaster.clutFormat(t0) : GsPsm.colorFormat(psm);
    final offset = indexed ? GsRaster.clutStart(t0, cpsm) : 0;
    final texa = gs.texa;
    final alpha = cpsm == GsPsm.ct32
        ? 0
        : texa.mask8 | (texa >> 32).mask8 << 8 | (texa >> 15).mask1 << 16;
    var colors = alpha | cpsm << 26;
    if (indexed) {
      if (bits == 8 && offset == 0 && !_lowSplit) {
        colors = _hash(colors ^ _lowId);
      } else {
        _splitLowId();
        for (var k = 0; k < (bits == 4 ? 1 : 16); k++) {
          colors = _hash(colors ^ _runIds[((offset >> 4) + k).mask5]);
        }
      }
    }
    final key = t0 & 0x3ffffffff;
    final slot = (key ^ key >> 14 ^ key >> 26 ^ (offset >> 4) * 5).mask9;
    final t = _textures[slot];
    if (t.key != key) {
      t
        ..key = key
        ..colors = ~colors
        ..area = 0
        ..credit = 0
        ..pages = _Pages();
      _markRect(t.pages, psm, bp, bw, 0, 0, (1 << tw) - 1, (1 << th) - 1);
    }
    // the open batch must not write what the decoder reads before it
    if (t.pages.meets(_batchWrites) || t.pages.meets(_target)) return 0;
    if (t.colors != colors || !_unwritten(t)) {
      t
        ..colors = colors
        ..expected = t.credit + t.area
        ..credit = 0
        ..area = 0
        ..at = -1;
    }
    t
      ..since = _memoryWrites
      ..credit += t.area
      ..area = 0;
    _lastTexture = t;
    if (t.at + _decodedWords < _ring) t.at = -1;
    if (t.at < 0) {
      // a texture that was not drawn yet counts as one that is worth it
      final size = 1 << tw + th;
      final drawn = t.credit > t.expected ? t.credit : t.expected;
      final n = _decodePages.length;
      if (drawn != 0 && drawn * _decodeGain < size || n == _maxDecodes) {
        return 0;
      }
      final words = (size + _decodedUnit - 1) & -_decodedUnit;
      var at = _ring;
      final place = at % _decodedWords;
      if (place + words > _decodedWords) at += _decodedWords - place;
      // the batch reads all of its textures at once
      if (_batchRing >= 0 && at + words > _batchRing + _decodedWords) return 0;
      _ring = at + words;
      t.at = at;
      _decodes
        ..[n * 8] = psm | cpsm << 8
        ..[n * 8 + 1] = bp
        ..[n * 8 + 2] = gs.mem.layout(psm).pagesInRow(bw)
        ..[n * 8 + 3] = tw | th << 8
        ..[n * 8 + 4] = _version
        ..[n * 8 + 5] = offset
        ..[n * 8 + 6] = alpha
        ..[n * 8 + 7] = at % _decodedWords;
      _decodePages.add(t.pages);
    }
    if (_batchRing < 0 || t.at < _batchRing) _batchRing = t.at;
    return t.at % _decodedWords ~/ _decodedUnit + 1;
  }

  /// Whether no page of the texture was written since the last look.
  bool _unwritten(_Texture t) {
    if (t.since == _memoryWrites) return true;
    final written = _pageWrite, bits = t.pages.bits, since = t.since;
    for (var i = 0; i < 16; i++) {
      var w = bits[i];
      while (w != 0) {
        if (written[i * 32 + (w & -w).bitLength - 1] > since) return false;
        w &= w - 1;
      }
    }
    return true;
  }

  /// Queues the decoding of the textures that the open batch takes.
  void _emitDecodes() {
    _batchRing = -1;
    if (_decodePages.isEmpty) return;
    for (var i = 0; i < _decodePages.length; i++) {
      final op = _decodeOp, size = _decodes[i * 8 + 3];
      op.setRange(0, 8, _decodes, i * 8);
      _addPre(_opDecode, (1 << size.mask8 + (size >> 8)) + 255 >> 8,
          op, reads: _decodePages[i]);
    }
    _decodePages.clear();
  }

  /// Adds the primitive to the open batch. Its rectangle has [pixels].
  void _record(
      int kind, int attrs, List<GsVertex> v, bool snap, int pixels) {
    var place = 0;
    if (attrs.bit4) {
      if (!snap) place = _texturePlace(attrs, kind, pixels);
      if (place == 0) _batchPlain = false;
    }
    if (kind == 4) _batchPlain = false;
    if (_primCount >= _maxPrims) throw StateError('too many primitives');
    final o = _primCount++ * primWords;
    final p = _prims;
    p[o] = kind | attrs << 8 | (snap ? 1 << 24 : 0);
    p[o + 1] = _state(attrs);
    p[o + 2] = _version | place << 11;
    for (var k = 0; k < v.length; k++) {
      final q = o + 3 + k * 8, w = v[k];
      p[q] = (w.x.mask16) | (w.y.mask16) << 16;
      p[q + 1] = w.z.mask32;
      p[q + 2] = (w.r.mask8) |
          (w.g.mask8) << 8 |
          (w.b.mask8) << 16 |
          (w.a.mask8) << 24;
      p[q + 3] = w.f.mask8;
      p[q + 4] = (w.u.mask16) | (w.v.mask16) << 16;
      p[q + 5] = w.sBits;
      p[q + 6] = w.tBits;
      p[q + 7] = w.qBits;
    }
  }

  /// the texel ranges of level 0 that the primitive reads, from
  /// [_textureRanges]
  int _fu0 = 0, _fu1 = 0, _fw0 = 0, _fw1 = 0;

  /// whether [_textureRanges] took the whole texture
  bool _wholeUsed = false;

  /// The texel rectangles of level 0 that the primitive reads when they are
  /// [_fn] (up to [_maxRects]) instead of the one of [_fu0] to [_fw1], which
  /// then holds their bounds. Each is x0, y0, x1, y1.
  static const _maxRects = 4;
  final _fr = Int32List(_maxRects * 4);
  int _fn = 0;

  /// the kind and the pixel rectangle of the primitive in [_primitive]
  int _curKind = 0, _curOfx = 0, _curOfy = 0;
  int _curX0 = 0, _curY0 = 0, _curX1 = 0, _curY1 = 0;

  /// Sets the words of [key] from index 9 that tell the footprint apart.
  void _footprintKey(List<int> key) {
    key[9] = _fu0 | _fu1 << 16 | _fw0 << 32 | _fw1 << 48;
    for (var k = 0; k < _maxRects; k++) {
      key[10 + k] = k < _fn
          ? _fr[k * 4] |
              _fr[k * 4 + 1] << 16 |
              _fr[k * 4 + 2] << 32 |
              _fr[k * 4 + 3] << 48
          : 0;
    }
  }

  // The pages of the whole texture of the texture states seen lately, with
  // the texel ranges that take all of it. A state is the words that the
  // footprint depends on; a texture of more than [_wholeLimit] pages is not
  // taken whole.
  static const _wholeEntries = 32, _wholeLimit = 64;
  final _wholeKeys = Int64List(_wholeEntries * 5);
  final _wholeRect = Int32List(_wholeEntries * 4);
  final _wholeValid = List<bool>.filled(_wholeEntries, false);
  final _wholeSmall = List<bool>.filled(_wholeEntries, false);
  final _wholePages = List<_Pages>.generate(_wholeEntries, (_) => _Pages());

  int _wholeEntry(GsContext c, int t0, int t1, int cl, int tw, int th, int wms,
      int wmt, int minu, int maxu, int minv, int maxv) {
    final k0 = t0 & 0x3ffffffff, k1 = t1 & 0x3fc, k2 = cl & 0xfffffffffff;
    final k3 = c.miptbp1, k4 = c.miptbp2;
    var h = k0 ^ k1 * 7 ^ k2 * 31 ^ k3 * 17 ^ k4 * 13;
    h ^= h >>> 15 ^ h >>> 31;
    final e = h & (_wholeEntries - 1), at = e * 5;
    final keys = _wholeKeys;
    if (_wholeValid[e] &&
        keys[at] == k0 &&
        keys[at + 1] == k1 &&
        keys[at + 2] == k2 &&
        keys[at + 3] == k3 &&
        keys[at + 4] == k4) {
      return e;
    }
    keys[at] = k0;
    keys[at + 1] = k1;
    keys[at + 2] = k2;
    keys[at + 3] = k3;
    keys[at + 4] = k4;
    _wholeValid[e] = true;
    final (u0, u1) = _range(-1, 1 << 20, wms, tw, minu, maxu);
    final (w0, w1) = _range(-1, 1 << 20, wmt, th, minv, maxv);
    _wholeRect[e * 4] = u0;
    _wholeRect[e * 4 + 1] = u1;
    _wholeRect[e * 4 + 2] = w0;
    _wholeRect[e * 4 + 3] = w1;
    if (u0 > u1 || w0 > w1) {
      // Inverted region clamp bounds: keep exact per-primitive ranges.
      _wholeSmall[e] = false;
      return e;
    }
    final saved0 = _fu0, saved1 = _fu1, saved2 = _fw0, saved3 = _fw1;
    _fu0 = u0;
    _fu1 = u1;
    _fw0 = w0;
    _fw1 = w1;
    _tex.clear();
    _textureFootprint(c);
    final pages = _wholePages[e];
    pages.clear();
    pages.addAll(_tex);
    _tex.clear();
    var count = 0;
    for (var i = 0; i < 16; i++) {
      var w = pages.bits[i];
      while (w != 0) {
        w &= w - 1;
        count++;
      }
    }
    _wholeSmall[e] = count <= _wholeLimit;
    _fu0 = saved0;
    _fu1 = saved1;
    _fw0 = saved2;
    _fw1 = saved3;
    return e;
  }

  // the last verified color/depth page rectangles and whole-texture state of
  // the open batch; valid only when no snapshot is open and the texture (if
  // any) was taken whole
  int _covFastEpoch = -1, _covFastGen = -1, _covFastAttrs = -1;
  bool _covFastUsesZ = false;
  int _covCxb = 0, _covCyb = 0, _covCpx0 = 0, _covCpy0 = 0, _covCpx1 = -1, _covCpy1 = -1;
  int _covZxb = 0, _covZyb = 0, _covZpx0 = 0, _covZpy0 = 0, _covZpx1 = -1, _covZpy1 = -1;

  void _noteFastCov(int attrs, int fpsm, bool usesZ, int zbuf, int x0, int y0,
      int x1, int y1) {
    final cLayout = gs.mem.layout(fpsm);
    _covFastEpoch = _batchEpoch;
    _covFastGen = gs.stateGeneration;
    _covFastAttrs = attrs & 0x310;
    _covCxb = cLayout.xBits;
    _covCyb = cLayout.yBits;
    _covCpx0 = x0 >> _covCxb;
    _covCpy0 = y0 >> _covCyb;
    _covCpx1 = x1 >> _covCxb;
    _covCpy1 = y1 >> _covCyb;
    _covFastUsesZ = usesZ;
    if (usesZ) {
      final zLayout = gs.mem.layout(0x30 | ((zbuf >> 24).mask4));
      _covZxb = zLayout.xBits;
      _covZyb = zLayout.yBits;
      _covZpx0 = x0 >> _covZxb;
      _covZpy0 = y0 >> _covZyb;
      _covZpx1 = x1 >> _covZxb;
      _covZpy1 = y1 >> _covZyb;
    }
  }

  // the texture words of the last footprint that [_batchReads] holds, and
  // the batch it was found in
  int _covEpoch = -1;
  final _covKey = Int64List(11);

  bool _texCovered(List<int> key) {
    if (_covEpoch != _batchEpoch) return false;
    for (var k = 0; k < 11; k++) {
      if (_covKey[k] != key[3 + k]) return false;
    }
    return true;
  }

  bool _noteTexCovered(List<int> key) {
    _covEpoch = _batchEpoch;
    for (var k = 0; k < 11; k++) {
      _covKey[k] = key[3 + k];
    }
    return true;
  }

  /// Sets the texel ranges of level 0 that a textured primitive reads, from
  /// its texel coordinates. A texture with mipmaps, or ST coordinates that
  /// are not all positive in Q, takes the whole texture. Without a
  /// mipmap, the texel of a pixel lies between those of the vertices (the
  /// ratio S / Q of a linear S and a positive linear Q does too), and two
  /// texels more cover the taps of the bilinear filter and the rounding of
  /// the GPU.
  void _textureRanges(GsContext c, int attrs, List<GsVertex> v,
      {bool exact = false}) {
    _fn = 0;
    final t0 = c.tex0, t1 = c.tex1;
    final tw = ((t0 >> 26).mask4) < 10 ? (t0 >> 26).mask4 : 10;
    final th = ((t0 >> 30).mask4) < 10 ? (t0 >> 30).mask4 : 10;
    final cl = c.clamp;
    final wms = cl.mask2, wmt = (cl >> 2).mask2;
    final minu = (cl >> 4).mask10, maxu = (cl >> 14).mask10;
    final minv = (cl >> 24).mask10, maxv = (cl >> 34).mask10;
    final mxl = ((t1 >> 2).mask3) < 6 ? (t1 >> 2).mask3 : 6;
    final mmin = (t1 >> 6).mask3;
    final mipmap =
        (mmin == 1 || mmin >= 4) != (t1.bit5) || mxl > 0 && mmin >= 2;
    if (!exact) {
      // A small texture that the open batch has not written is taken whole:
      // its pages are the same for every primitive, skipping per-vertex
      // texel ranges. If it overlaps the current draw target, the caller
      // retries with exact ranges.
      final e = _wholeEntry(c, t0, t1, cl, tw, th, wms, wmt, minu, maxu, minv,
          maxv);
      if (_wholeSmall[e] && !_wholePages[e].meets(_batchWrites)) {
        _fu0 = _wholeRect[e * 4];
        _fu1 = _wholeRect[e * 4 + 1];
        _fw0 = _wholeRect[e * 4 + 2];
        _fw1 = _wholeRect[e * 4 + 3];
        _wholeUsed = true;
        return;
      }
    }
    _wholeUsed = false;
    if (!mipmap &&
        _curKind == 2 &&
        attrs.bit8 &&
        _spriteRanges(v, t1.bit5, wms, wmt, tw, th, minu, maxu, minv,
            maxv)) {
      return;
    }
    var ulo = -1, uhi = 1 << 20, vlo = -1, vhi = 1 << 20;
    if (!mipmap) {
      if (attrs.bit8) {
        ulo = uhi = v[0].u;
        vlo = vhi = v[0].v;
        for (var k = 1; k < v.length; k++) {
          final w = v[k];
          if (w.u < ulo) ulo = w.u;
          if (w.u > uhi) uhi = w.u;
          if (w.v < vlo) vlo = w.v;
          if (w.v > vhi) vhi = w.v;
        }
        ulo = (ulo >> 4) - 1;
        uhi = (uhi >> 4) + 1;
        vlo = (vlo >> 4) - 1;
        vhi = (vhi >> 4) + 1;
      } else {
        // a line or a sprite may take the Q of another vertex than its S
        final pairs = v.length > 1;
        final su = (1 << tw).toDouble(), sv = (1 << th).toDouble();
        var umin = double.infinity, umax = -double.infinity;
        var tmin = double.infinity, tmax = -double.infinity;
        var ok = true;
        for (var k = 0; k < v.length && ok; k++) {
          for (var j = pairs ? 0 : k; j < (pairs ? v.length : k + 1); j++) {
            final q = v[j].q;
            final ru = v[k].s / q * su, rt = v[k].t / q * sv;
            // a NaN, which the renderers take as 0, would pass a clamp as
            // its upper bound: such a primitive takes the whole range
            if (!(q > 0 && ru.isFinite && rt.isFinite)) {
              ok = false;
              break;
            }
            // the renderers saturate the coordinates before they wrap them
            final u = ru.clamp(-32768.0, 32768.0);
            final t = rt.clamp(-32768.0, 32768.0);
            if (u < umin) umin = u;
            if (u > umax) umax = u;
            if (t < tmin) tmin = t;
            if (t > tmax) tmax = t;
          }
        }
        if (ok) {
          ulo = umin.floor() - 2;
          uhi = umax.floor() + 2;
          vlo = tmin.floor() - 2;
          vhi = tmax.floor() + 2;
        }
      }
    }
    final (u0, u1) = _range(ulo, uhi, wms, tw, minu, maxu);
    final (w0, w1) = _range(vlo, vhi, wmt, th, minv, maxv);
    _fu0 = u0;
    _fu1 = u1;
    _fw0 = w0;
    _fw1 = w1;
  }

  /// Adds the pages that the texture of the primitive takes to [_tex], or
  /// with [check] only tells whether [_batchReads] holds all of them.
  bool _textureFootprint(GsContext c, {bool check = false}) {
    final t0 = c.tex0, t1 = c.tex1;
    final tbp = t0.mask14, tbw = (t0 >> 14).mask6, tpsm = (t0 >> 20).mask6;
    final tw = ((t0 >> 26).mask4) < 10 ? (t0 >> 26).mask4 : 10;
    final th = ((t0 >> 30).mask4) < 10 ? (t0 >> 30).mask4 : 10;
    final mxl = ((t1 >> 2).mask3) < 6 ? (t1 >> 2).mask3 : 6;
    final mmin = (t1 >> 6).mask3;
    final mipmap =
        (mmin == 1 || mmin >= 4) != (t1.bit5) || mxl > 0 && mmin >= 2;
    // the texel ranges of level 0 from [_textureRanges]
    if (_fn == 0) {
      if (check) {
        if (!_rectCovered(
            _batchReads, tpsm, tbp, tbw, _fu0, _fw0, _fu1, _fw1)) {
          return false;
        }
      } else {
        _markRect(_tex, tpsm, tbp, tbw, _fu0, _fw0, _fu1, _fw1);
      }
    } else {
      for (var k = 0; k < _fn; k++) {
        final r = k * 4;
        if (check) {
          if (!_rectCovered(_batchReads, tpsm, tbp, tbw, _fr[r], _fr[r + 1],
              _fr[r + 2], _fr[r + 3])) {
            return false;
          }
        } else {
          _markRect(_tex, tpsm, tbp, tbw, _fr[r], _fr[r + 1], _fr[r + 2],
              _fr[r + 3]);
        }
      }
    }
    if (!mipmap || mxl == 0) return true;
    final auto = t1.bit9;
    var bp = tbp, w = tbw, lw = tw, lh = th;
    for (var n = 1; n <= mxl; n++) {
      final pw = lw, ph = lh;
      lw = lw > 0 ? lw - 1 : 0;
      lh = lh > 0 ? lh - 1 : 0;
      if (auto && n <= 3) {
        bp = (bp + ((((1 << pw) * (1 << ph) * GsPsm.bits(tpsm)) >> 5) >> 6)).mask14;
        w = w >> 1 > 1 ? w >> 1 : 1;
      } else {
        final f = (n <= 3 ? c.miptbp1 : c.miptbp2) >> (((n - 1) % 3) * 20);
        bp = f.mask14;
        w = (f >> 14).mask6;
      }
      if (check) {
        if (!_rectCovered(
            _batchReads, tpsm, bp, w, 0, 0, (1 << lw) - 1, (1 << lh) - 1)) {
          return false;
        }
      } else {
        _markRect(_tex, tpsm, bp, w, 0, 0, (1 << lw) - 1, (1 << lh) - 1);
      }
    }
    return true;
  }


  // The runs of texels, merged, that the taps of the pixels of a sprite
  // read on one axis, and the work arrays of [_axisRuns].
  final _runsU = Int32List(8), _runsV = Int32List(8);
  final _taps = Int32List(2 * 66 + 8), _wrapped = Int32List(2 * 140 + 8);

  /// Sets the texel rectangles of a sprite with texel coordinates (UV), from
  /// the taps of its pixels. A pixel at u (in texels) reads the texels
  /// floor(u - 0.5) and the next one with the linear filter, and floor(u)
  /// without it. [_axisRuns] widens a tap where the rounding of the GPU may
  /// move it. Returns false when the sprite is large or the coordinates are
  /// out of the range that this takes, and the caller takes the bounds of the
  /// vertices.
  bool _spriteRanges(List<GsVertex> v, bool linear, int wms, int wmt, int tw,
      int th, int minu, int maxu, int minv, int maxv) {
    final a = v[0], b = v[1];
    final ax = a.x - _curOfx, bx = b.x - _curOfx;
    final ay = a.y - _curOfy, by = b.y - _curOfy;
    final left = ax < bx ? ax : bx, right = ax < bx ? bx : ax;
    final top = ay < by ? ay : by, bottom = ay < by ? by : ay;
    final nx = _curX1 - _curX0 + 1, ny = _curY1 - _curY0 + 1;
    if (nx > 64 || ny > 64 || right <= left || bottom <= top) return false;
    final nu = _axisRuns(_runsU, a.u.mask16, b.u.mask16, left,
        right - left, _curX0, nx, linear, wms, tw, minu, maxu);
    if (nu == 0) return false;
    final nv = _axisRuns(_runsV, a.v.mask16, b.v.mask16, top,
        bottom - top, _curY0, ny, linear, wmt, th, minv, maxv);
    if (nv == 0) return false;
    var u0 = _runsU[0], u1 = _runsU[2 * nu - 1];
    var v0 = _runsV[0], v1 = _runsV[2 * nv - 1];
    for (var k = 1; k < nu; k++) {
      if (_runsU[2 * k] < u0) u0 = _runsU[2 * k];
    }
    for (var k = 1; k < nv; k++) {
      if (_runsV[2 * k] < v0) v0 = _runsV[2 * k];
    }
    for (var k = 0; k < nu; k++) {
      if (_runsU[2 * k + 1] > u1) u1 = _runsU[2 * k + 1];
    }
    for (var k = 0; k < nv; k++) {
      if (_runsV[2 * k + 1] > v1) v1 = _runsV[2 * k + 1];
    }
    _fu0 = u0;
    _fu1 = u1;
    _fw0 = v0;
    _fw1 = v1;
    if (nu * nv > _maxRects) {
      _fn = 0;
      return true;
    }
    var n = 0;
    for (var j = 0; j < nv; j++) {
      for (var i = 0; i < nu; i++) {
        _fr[n++] = _runsU[2 * i];
        _fr[n++] = _runsV[2 * j];
        _fr[n++] = _runsU[2 * i + 1];
        _fr[n++] = _runsV[2 * j + 1];
      }
    }
    _fn = nu * nv;
    if (_fn == 1) _fn = 0;
    return true;
  }

  int _wrapCount = 0;
  bool _wrapOver = false;

  void _addRun(int x, int y) {
    final n = _wrapCount;
    if (n < 140) {
      _wrapped[2 * n] = x;
      _wrapped[2 * n + 1] = y;
      _wrapCount = n + 1;
    } else {
      _wrapOver = true;
    }
  }

  /// Sets [out] to the runs (first, last) of texels, up to four, that the
  /// [n] pixels from [p0] of one axis of a sprite read, and returns their
  /// number, or 0 when it takes none of the cases it knows. The texel
  /// coordinate of a pixel is (a + (b - a) * k / size) / 16 for the offset
  /// k = p * 16 - [start] in 1/16 pixels in a sprite of [size] of them,
  /// the exact arithmetic that the shader approximates in 32-bit floats.
  int _axisRuns(Int32List out, int a, int b, int start, int size, int p0,
      int n, bool linear, int mode, int bits, int mn, int mx) {
    final den = 16 * size;
    final t = _taps;
    var count = 0;
    for (var i = 0; i < n; i++) {
      final k = (p0 + i) * 16 - start;
      final nu = a * size + (b - a) * k;
      if (k < 0 || nu < 0 || nu >= 1 << 24) return 0;
      int lo, hi;
      if (linear) {
        final r = 2 * nu - den, d2 = 2 * den;
        var rem = r % d2;
        final m = (r - rem) ~/ d2;
        lo = m;
        hi = m + 1;
        if (rem != 0) {
          if (rem * 1024 < d2) lo = m - 1;
          if ((d2 - rem) * 1024 < d2) hi = m + 2;
        }
      } else {
        final m = nu ~/ den, rem = nu - m * den;
        lo = hi = m;
        if (rem != 0) {
          if (rem * 1024 < den) lo = m - 1;
          if ((den - rem) * 1024 < den) hi = m + 1;
        }
      }
      // the taps of the pixels move in one direction, so a merge with the
      // last interval is enough
      if (count > 0 &&
          lo <= t[2 * count - 1] + 1 &&
          hi >= t[2 * count - 2] - 1) {
        if (lo < t[2 * count - 2]) t[2 * count - 2] = lo;
        if (hi > t[2 * count - 1]) t[2 * count - 1] = hi;
      } else {
        t[2 * count] = lo;
        t[2 * count + 1] = hi;
        count++;
      }
    }
    final size2 = 1 << bits;
    final w = _wrapped;
    _wrapCount = 0;
    _wrapOver = false;
    for (var i = 0; i < count; i++) {
      final lo = t[2 * i], hi = t[2 * i + 1];
      switch (mode) {
        case 0:
          if (hi - lo + 1 >= size2) {
            _addRun(0, size2 - 1);
          } else {
            final x = lo & (size2 - 1), y = hi & (size2 - 1);
            if (x <= y) {
              _addRun(x, y);
            } else {
              _addRun(x, size2 - 1);
              _addRun(0, y);
            }
          }
        case 1:
          _addRun(lo < 0 ? 0 : (lo >= size2 ? size2 - 1 : lo),
              hi < 0 ? 0 : (hi >= size2 ? size2 - 1 : hi));
        case 2:
          // as the shader: the coordinate against the minimum first, so
          // inverted bounds give the minimum below it and the maximum above
          final x = lo < mn ? mn : (lo > mx ? mx : lo);
          final y = hi < mn ? mn : (hi > mx ? mx : hi);
          if (x <= y) {
            _addRun(x, y);
          } else {
            _addRun(y, y);
            _addRun(x, x);
          }
        default:
          if (hi - lo > 120) return 0;
          for (var c = lo; c <= hi; c++) {
            final x = (c & mn) | mx;
            _addRun(x, x);
          }
      }
    }
    final wn = _wrapCount;
    if (_wrapOver) return 0;
    // sort by first texel and merge
    for (var i = 1; i < wn; i++) {
      final x = w[2 * i], y = w[2 * i + 1];
      var j = i - 1;
      while (j >= 0 && w[2 * j] > x) {
        w[2 * j + 2] = w[2 * j];
        w[2 * j + 3] = w[2 * j + 1];
        j--;
      }
      w[2 * j + 2] = x;
      w[2 * j + 3] = y;
    }
    var m = 0;
    for (var i = 0; i < wn; i++) {
      final x = w[2 * i], y = w[2 * i + 1];
      if (m > 0 && x <= w[2 * m - 1] + 1) {
        if (y > w[2 * m - 1]) w[2 * m - 1] = y;
      } else {
        w[2 * m] = x;
        w[2 * m + 1] = y;
        m++;
      }
    }
    if (m > 4) {
      w[1] = w[2 * m - 1] > w[1] ? w[2 * m - 1] : w[1];
      m = 1;
    }
    for (var i = 0; i < 2 * m; i++) {
      out[i] = w[i];
    }
    return m;
  }

  // ---- columns ----
  //
  // The page sets tell a primitive that reads a texture apart from the
  // writes of the batch only by 8 KiB pages. A column of 64 bytes is the
  // unit that a format keeps in one place of a block, so the sets of the
  // columns of the pages say better whether a texture reads what the batch
  // wrote. The writes are noted for each primitive that goes through the
  // page sets, and for the ones that are small enough.

  /// 128 columns of each page slot, as 4 words
  final _colWrites = Uint32List(512 * 4), _colRead = Uint32List(512 * 4);

  /// the page slots that hold columns, and the pages that the columns of
  /// primitives too large for them take
  final _colPages = _Pages(), _colReadPages = _Pages(), _colCoarse = _Pages();

  /// whether every primitive of the batch has gone through [_noteColumns]
  bool _colValid = true;

  /// whether a primitive of the batch reads pages that it wrote, on other
  /// columns
  bool _colRelaxed = false;

  void _clearColumns() {
    _colValid = true;
    _colRelaxed = false;
    _colCoarse.clear();
    _clearColumnSet(_colWrites, _colPages);
  }

  void _clearColumnSet(Uint32List words, _Pages pages) {
    if (!pages.any) return;
    for (var i = 0; i < 16; i++) {
      var w = pages.bits[i];
      while (w != 0) {
        final low = w & -w;
        final slot = (i * 32 + low.bitLength - 1) * 4;
        words[slot] = 0;
        words[slot + 1] = 0;
        words[slot + 2] = 0;
        words[slot + 3] = 0;
        w ^= low;
      }
    }
    pages.clear();
  }

  /// Adds the columns that the rectangle of pixels takes to [words], and
  /// the page slots to [pages]. Returns false when it takes too many or its
  /// buffer is not at the start of a page.
  bool _markCols(Uint32List words, _Pages pages, int psm, int bp, int bw,
      int x0, int y0, int x1, int y1) {
    if (bp & 31 != 0 || x0 < 0 || y0 < 0 || x1 > 2047 || y1 > 2047) {
      return false;
    }
    final layout = gs.mem.layout(psm);
    final shift = layout.unitShift;
    // a column holds 16 words: 8 x 2 pixels of 32 bits, 16 x 2 of 16 bits,
    // 16 x 4 of 8 bits and 32 x 4 of 4 bits
    final cw = shift == 0 ? 3 : (shift == 3 ? 5 : 4);
    final ch = shift < 2 ? 1 : 2;
    final i0 = x0 >> cw, i1 = x1 >> cw, j0 = y0 >> ch, j1 = y1 >> ch;
    if ((i1 - i0 + 1) * (j1 - j0 + 1) > 256) return false;
    final perRow = layout.pagesInRow(bw);
    final xb = layout.xBits, yb = layout.yBits, table = layout.table;
    final xm = (1 << xb) - 1, ym = (1 << yb) - 1, base = bp >> 5;
    for (var j = j0; j <= j1; j++) {
      final y = j << ch;
      final py = y >> yb, row = (y & ym) << xb;
      for (var i = i0; i <= i1; i++) {
        final x = i << cw;
        final column = (table[row | (x & xm)] >> shift) >> 4;
        final page = (base + py * perRow + (x >> xb)).mask9;
        words[page * 4 + (column >> 5)] |= 1 << (column.mask5);
        pages.add(page);
      }
    }
    return true;
  }

  /// Notes the columns that the primitive writes.
  void _noteColumns(int fpsm, int frame, int fbw, int x0, int y0, int x1,
      int y1, bool usesZ, int zbuf) {
    var ok = _markCols(_colWrites, _colPages, fpsm, (frame.mask9) * 32, fbw,
        x0, y0, x1, y1);
    if (ok && usesZ) {
      ok = _markCols(_colWrites, _colPages, 0x30 | ((zbuf >> 24).mask4),
          (zbuf.mask9) * 32, fbw, x0, y0, x1, y1);
    }
    if (!ok) _colCoarse.addAll(_target);
  }

  /// Whether the texture of the primitive, whose pages meet the writes of the
  /// batch, reads none of the columns that the batch wrote.
  bool _columnsFree(GsContext c, int attrs) {
    if (!_colValid || !attrs.bit4) return false;
    final t0 = c.tex0, t1 = c.tex1;
    final mxl = ((t1 >> 2).mask3) < 6 ? (t1 >> 2).mask3 : 6;
    final mmin = (t1 >> 6).mask3;
    final linear = t1.bit5;
    if ((mmin == 1 || mmin >= 4) != linear || mxl > 0 && mmin >= 2) {
      return false;
    }
    final tbp = t0.mask14, tbw = (t0 >> 14).mask6, tpsm = (t0 >> 20).mask6;
    var ok = true;
    if (_fn == 0) {
      ok = _markCols(_colRead, _colReadPages, tpsm, tbp, tbw, _fu0, _fw0,
          _fu1, _fw1);
    } else {
      for (var k = 0; k < _fn && ok; k++) {
        final r = k * 4;
        ok = _markCols(_colRead, _colReadPages, tpsm, tbp, tbw, _fr[r],
            _fr[r + 1], _fr[r + 2], _fr[r + 3]);
      }
    }
    var free = ok;
    if (ok) {
      for (var i = 0; i < 16 && free; i++) {
        var w = _colReadPages.bits[i] & _batchWrites.bits[i];
        while (w != 0 && free) {
          final low = w & -w;
          final page = i * 32 + low.bitLength - 1;
          w ^= low;
          if (_colCoarse.has(page)) {
            free = false;
            break;
          }
          final slot = page * 4;
          for (var k = 0; k < 4; k++) {
            if (_colRead[slot + k] & _colWrites[slot + k] != 0) free = false;
          }
        }
      }
    }
    _clearColumnSet(_colRead, _colReadPages);
    return free;
  }

  /// the texels a range [lo, hi] reads with wrap [mode]
  static (int, int) _range(
      int lo, int hi, int mode, int bits, int min, int max) {
    final size = 1 << bits;
    switch (mode) {
      case 0:
        return lo < 0 || hi >= size ? (0, size - 1) : (lo, hi);
      case 1:
        return (
          lo < 0 ? 0 : (lo >= size ? size - 1 : lo),
          hi < 0 ? 0 : (hi >= size ? size - 1 : hi)
        );
      case 2:
        // with the bounds inverted the results are the two bounds
        final a = lo < min ? min : (lo > max ? max : lo);
        final b = hi < min ? min : (hi > max ? max : hi);
        return a <= b ? (a, b) : (b, a);
      default:
        if (lo >= 0 && hi - lo < 256) {
          var a = 1 << 20, b = -1;
          for (var c = lo; c <= hi; c++) {
            final w = (c & min) | max;
            if (w < a) a = w;
            if (w > b) b = w;
          }
          return (a, b);
        }
        return (max, min | max);
    }
  }

  // ---- transfers ----

  int _uploadPsm = 0, _uploadBp = 0, _uploadBw = 0, _uploadX = 0;
  int _uploadY = 0, _uploadW = 0, _uploadH = 0, _uploadBits = 0;
  int _uploadAt = 0, _uploadWords = 0, _uploadReceived = 0;

  /// the words of the open transfer that [_flushUpload] has queued
  int _uploadFlushed = 0;
  bool _uploading = false;

  @override
  void beginUpload(
      int psm, int base, int bufferWidth, int x, int y, int width, int height) {
    if (_uploading) _endUpload();
    _uploadPsm = psm;
    _uploadBp = base;
    _uploadBw = bufferWidth;
    _uploadX = x;
    _uploadY = y;
    _uploadW = width;
    _uploadH = height;
    _uploadBits = GsPsm.pixelBits(psm);
    _uploadWords = (width * height * _uploadBits + 31) >> 5;
    _uploadReceived = 0;
    _uploadFlushed = 0;
    _uploading = _uploadWords > 0;
    if (_uploading) _uploadAt = _allocData(_uploadWords);
  }

  @override
  bool uploadWord(int word) {
    if (!_uploading) {
      _count(unsupported, 'upload word without a transfer');
      return true;
    }
    _data[_uploadAt + _uploadReceived++] = word;
    if (_uploadReceived < _uploadWords) return false;
    _endUpload();
    return true;
  }

  @override
  bool uploadWords(Uint32List src, int start, int words) {
    if (!_uploading) {
      _count(unsupported, 'upload word without a transfer');
      return true;
    }
    final left = _uploadWords - _uploadReceived;
    final n = words < left ? words : left;
    _data.setRange(_uploadAt + _uploadReceived,
        _uploadAt + _uploadReceived + n, src, start);
    _uploadReceived += n;
    if (_uploadReceived < _uploadWords) return false;
    _endUpload();
    return true;
  }

  final _uploadBlocks = _Blocks();

  /// Queues the words that the open transfer has taken, for what observes
  /// the local memory next. The raster writes a pixel as soon as its data
  /// has come, so a transfer that stops short, as a packet that ends a word
  /// before the rectangle is full, shows its pixels to the next draw. The
  /// transfer stays open: the words that follow queue the rectangle again.
  void _flushUpload() {
    if (!_uploading || _uploadReceived == _uploadFlushed) return;
    _queueUpload();
    _uploadFlushed = _uploadReceived;
  }

  void _endUpload() {
    _uploading = false;
    if (_uploadFlushed == _uploadReceived) return;
    _queueUpload();
  }

  void _queueUpload() {
    final pixels = (_uploadReceived * 32) ~/ _uploadBits;
    final total = _uploadW * _uploadH;
    final n = pixels < total ? pixels : total;
    if (n == 0) return;
    final rows = (n + _uploadW - 1) ~/ _uploadW;
    final writes = _Pages();
    _markWrapped(writes, _uploadPsm, _uploadBp, _uploadBw, _uploadX, _uploadY,
        _uploadW, rows);
    _beforeWrite(writes, null);
    final blocks = _uploadBlocks..clear();
    _markBlocks(blocks, _uploadPsm, _uploadBp, _uploadBw, _uploadX, _uploadY,
        _uploadW, rows);
    _addPre(_opUpload, (n + 255) >> 8, [
      _uploadPsm, _uploadBp, _uploadBw, _uploadX | _uploadY << 16, //
      _uploadW, n, _uploadAt, _uploadBits,
    ], writes: writes, blocks: blocks);
    if (n < total) _count(unsupported, 'partial upload');
  }

  void _markWrapped(
      _Pages set, int psm, int bp, int bw, int x, int y, int w, int h) {
    final x1 = x + w - 1, y1 = y + h - 1;
    _markRect(set, psm, bp, bw, x1 > 2047 ? 0 : x, y1 > 2047 ? 0 : y,
        x1 > 2047 ? 2047 : x1, y1 > 2047 ? 2047 : y1);
  }

  /// Orders a write to [writes] (and a read of [reads]) after the open work
  /// that touches those pages.
  void _beforeWrite(_Pages writes, _Pages? reads) {
    _dirty.addAll(writes);
    _nextWrite();
    for (var i = 0; i < 16; i++) {
      for (var w = writes.bits[i]; w != 0; w &= w - 1) {
        _pageWrite[i * 32 + (w & -w).bitLength - 1] = _memoryWrites;
      }
    }
    if (writes.meets(_batchReads) ||
        writes.meets(_batchWrites) ||
        writes.meets(_groupReads) ||
        writes.meets(_pendingReads) ||
        (reads != null && reads.meets(_batchWrites))) {
      _close(materialize: true);
    }
  }

  @override
  void copyLocal(int bitbltbuf, int trxpos, int trxreg) {
    _flushUpload();
    final sbp = bitbltbuf.mask14, sbw = (bitbltbuf >> 16).mask6;
    final spsm = (bitbltbuf >> 24).mask6;
    final dbp = (bitbltbuf >> 32).mask14, dbw = (bitbltbuf >> 48).mask6;
    final dpsm = (bitbltbuf >> 56).mask6;
    final sx = trxpos.mask11, sy = (trxpos >> 16).mask11;
    final dx = (trxpos >> 32).mask11, dy = (trxpos >> 48).mask11;
    final w = trxreg.mask12, h = (trxreg >> 32).mask12;
    if (w == 0 || h == 0) return;
    final reads = _Pages(), writes = _Pages();
    _markWrapped(reads, spsm, sbp, sbw, sx, sy, w, h);
    _markWrapped(writes, dpsm, dbp, dbw, dx, dy, w, h);
    _beforeWrite(writes, reads);
    final pages = reads.pages.toList();
    final at = _allocData(pages.length);
    _data.setAll(at, pages);
    _addPre(_opSnapshot, pages.length, [at, pages.length], reads: reads);
    _linearStep(_copy, w * h, [
      spsm, sbp, sbw, sx | sy << 16, //
      dpsm, dbp, dbw, dx | dy << 16,
      w, h,
    ]);
  }

  @override
  void beginDownload(
      int psm, int base, int bufferWidth, int x, int y, int width, int height) {
    _flushUpload();
    if (!_waits) {
      // the core stops for the results before it reads the transfer
      requestSync();
      gs.syncRequested = true;
      return;
    }
    // only the source of the transfer
    gs.showPicture();
    _dropPrefetch();
    finish();
    final reads = _Pages();
    _markWrapped(reads, psm, base, bufferWidth, x, y, width, height);
    _setFetch(_dirty.span(reads));
    _readRange();
    _count(unsupported, 'download (synchronous)');
  }

  /// Submits the work so far without waiting, and has the GPU copy the
  /// local memory after it, which [takeMemory] takes later. The core goes on
  /// while the GPU draws, and the Gs shows the picture of this vblank from
  /// the copy at the next one ([Gs.showPicture]).
  @override
  void vblank(int field) {
    _flushUpload();
    _close(materialize: true);
    final scan = this.scan;
    this.scan = null;
    final scanned = gpuDisplay && scan != null && _scannable(scan);
    if (scanned) {
      final flags = (scan.interlaced && !scan.consecutive ? 1 : 0) |
          (scan.interlaced ? 2 : 0);
      final pages = gs.mem.layout(scan.psm).pagesInRow(scan.bw);
      _linearStep(_display, scan.width * scan.height, [
        scan.psm, scan.bp, pages, scan.x | scan.y << 16, //
        scan.width, scan.height, flags, field,
        scan.magv + 1,
      ]);
    }
    _submit(wait: false);
    _dropPrefetch();
    if (scanned) {
      // the frame buffer pages stay dirty for the next copy of the memory
      _fetchLast = -1;
      _scanLength = scan.width * scan.height;
      _program.prefetch(_snapBinding, 0, _scanLength * 4);
      return;
    }
    final area = gs.displayArea;
    final shown = _Pages();
    if (area != null) {
      _markWrapped(shown, area.psm, area.bp, area.bw, area.x, area.y, area.w,
          area.h);
    }
    _setFetch(_dirty.span(shown));
    _prefetchRange();
    _prefetched = true;
  }
}
