// The compute GX renders the triangles of the front end on the GPU. The EFB
// (colors and depths) stays in a GPU buffer, next to an image of the guest
// RAM and the TLUT bank that the texture fetches and the copies use.
//
// Dart sets up each triangle: the edge functions in exact integers on the
// subpixel grid, the bounding box clamped to the scissor as GcRaster does,
// and planes of the depth and of the attributes times 1/w. The triangles of
// a batch are binned into 16x16 tiles in submission order, and one thread
// per pixel walks the list of its tile. Clears and copies are dispatches in
// order after the batch before them.
//
// The RAM image on the GPU is kept equal to the bytes the GPU needs: a draw
// state uploads the texture ranges and the TLUT bytes its stages sample
// when they differ from what the GPU holds (a shadow copy of the GPU image
// tells), after submitting the recorded draws that may read the old bytes.
// A copy uploads its destination range, runs, and reads the range back into
// the guest RAM before the core goes on, so that the VI, the CPU and DMA see
// it (the conservative synchronization; on the Web the bytes arrive when the
// prefetch completes). A peek reads one EFB word back; a poke writes one.
import 'dart:async';
import 'dart:typed_data';

import '../../../compute_sink.dart';
import '../../../util/int.dart';
import 'efb.dart';
import 'fog.dart';
import 'gx_compute_shader.dart';
import 'sink.dart';
import 'texture.dart';

const _w = GcEfb.width, _h = GcEfb.height, _pixels = _w * _h;
const _ramBytes = 0x1800000, _tlutBytes = 0x80000;
const _tilesX = (_w + 15) >> 4, _tilesY = (_h + 15) >> 4;
const _primWords = 1 << 21, _dataWords = 1 << 21;
const _maxNodes = 1 << 20, _maxDispatches = 1024;

// the parameter block of a dispatch: 16 words, 256 bytes apart (the
// alignment of dynamic uniform offsets)
const _paramWords = 64, _paramBytes = 64;

// the largest record of a triangle: 25 words, the LODs of 16 stages in 8,
// 6 per color plane and 3 per texture coordinate plane
const _maxPrim = 33 + 6 * 8 + 3 * 24;

// state record words; the layout is in the shader
const _sStages = 0, _sAlphaFunc = 1, _sZMode = 2, _sCMode0 = 3;
const _sCMode1 = 4, _sControl = 5, _sColors = 6, _sTexCoords = 7;
const _sZEnv0 = 8, _sZEnv1 = 9, _sSwap = 10, _sRegs = 26, _sKonst = 42;
const _sTex = 58, _sFog = _sTex + 8 * GxTex.fields;
const _sIndirect = _sFog + GxFog.fields;
const _sStage = _sIndirect + GxIndirect.fields;
const _maxState = _sStage + 16 * GxStage.fields;

const _efbBinding = 0, _memBinding = 1, _primBinding = 2, _dataBinding = 3;
const _bindings = [
  ComputeBinding(ComputeBindingKind.storage, _pixels * 8),
  ComputeBinding(ComputeBindingKind.storage, _ramBytes + _tlutBytes),
  ComputeBinding(ComputeBindingKind.readOnlyStorage, _primWords * 4),
  ComputeBinding(ComputeBindingKind.readOnlyStorage, _dataWords * 4),
  ComputeBinding(ComputeBindingKind.params, _paramBytes),
];
const _raster = 0, _copyXfb = 1, _copyTex = 2, _clear = 3;

/// The fog amounts of [GxFog.table] as a WGSL constant.
String _fogTable() =>
    'const FOG_TABLE = array<u32, ${GxFog.table.length}>('
    '${GxFog.table.map((v) => '${v}u').join(', ')});\n';

/// A [GxRasterSink] that renders on a [ComputeSink]; [GcRaster] is its
/// reference.
class GxComputeSink implements GxRasterSink {
  /// Compiles the program on [sink]; throws if it cannot.
  GxComputeSink(this.ram, this.tlutMemory, ComputeSink sink)
      : _waits = sink.waits,
        _ram32 = _words(ram),
        _program = sink.program(gxComputeShader + _fogTable(),
            const ['raster', 'copy_xfb', 'copy_tex', 'clear'], _bindings,
            paramStride: _paramWords * 4, maxDispatches: _maxDispatches) {
    if (ram.length != _ramBytes || tlutMemory.length != _tlutBytes) {
      _program.dispose();
      throw ArgumentError('memory sizes');
    }
  }

  static Uint32List _words(Uint8List bytes) {
    if (bytes.offsetInBytes & 3 != 0) throw ArgumentError('unaligned RAM');
    return Uint32List.view(
        bytes.buffer, bytes.offsetInBytes, bytes.lengthInBytes >> 2);
  }

  final Uint8List ram, tlutMemory;
  final Uint32List _ram32;
  final bool _waits;
  final ComputeProgram _program;

  /// counts for tools
  int triangleCount = 0, submits = 0, copies = 0, uploadedBytes = 0;

  /// The RAM image and the TLUT bank as the GPU holds them.
  final _shadow = Uint32List((_ramBytes + _tlutBytes) >> 2);
  late final _tlut32 = Uint32List.view(
      tlutMemory.buffer, tlutMemory.offsetInBytes, _tlutBytes >> 2);
  int _tlutGeneration = -1;

  /// Takes the EFB of [efb] (the CPU renderer) as the start.
  void attach(GcEfb efb) {
    _resetRecording();
    _program
      ..write(_efbBinding, 0, efb.color)
      ..write(_efbBinding, _pixels * 4, efb.depth);
  }

  /// Copies the EFB back into [efb]; only on a sink that waits.
  void detach(GcEfb efb) {
    if (!_waits) return;
    _finishXfb();
    _submit();
    _program
      ..read(_efbBinding, 0, efb.color)
      ..read(_efbBinding, _pixels * 4, efb.depth);
  }

  void dispose() => _program.dispose();

  @override
  void reset() {
    _finishXfb();
    _dropCopies();
    _resetRecording();
    final depth = Uint32List(_pixels)..fillRange(0, _pixels, 0xffffff);
    _program
      ..write(_efbBinding, 0, Uint32List(_pixels))
      ..write(_efbBinding, _pixels * 4, depth);
    _bound = null;
  }

  /// Reads the EFB colors and depths into [color] and [depth]. On a sink
  /// that does not wait, [prefetchEfb] must have been called and its
  /// future completed.
  @override
  void readEfb(Uint32List color, Uint32List depth) {
    if (_waits) {
      _submit();
      _program
        ..read(_efbBinding, 0, color)
        ..read(_efbBinding, _pixels * 4, depth);
      return;
    }
    if (!_efbFetched || _program.fetching != null) {
      throw StateError('the EFB is not prefetched');
    }
    _efbFetched = false;
    final words = Uint32List(_pixels * 2);
    _program.read(_efbBinding, 0, words);
    color.setRange(0, _pixels, words);
    depth.setRange(0, _pixels, words, _pixels);
  }

  bool _efbFetched = false;

  /// Whether [readEfb] can read the EFB now: on a sink that waits, or
  /// after [prefetchEfb] has completed.
  bool get efbOnHost =>
      _waits || _efbFetched && _program.fetching == null;

  /// On a sink that does not wait, starts to copy the EFB to the host for
  /// [readEfb] and returns the future that completes when it is there;
  /// null on a sink that waits.
  Future<void>? prefetchEfb() {
    if (_waits) return null;
    _submit();
    _program.prefetch(_efbBinding, 0, _pixels * 8);
    _efbFetched = true;
    return _program.fetching;
  }

  @override
  void writeEfb(Uint32List color, Uint32List depth) {
    // a loaded state: the RAM no longer takes the copies on their way
    _dropCopies();
    _submit();
    _program
      ..write(_efbBinding, 0, color)
      ..write(_efbBinding, _pixels * 4, depth);
  }

  // ---- recording ----

  final _prims = Uint32List(_primWords);
  late final _primF = Float32List.view(_prims.buffer);
  final _data = Uint32List(_dataWords);
  final _dispatches = Uint32List(_maxDispatches * 4);
  final _params = Uint32List(_maxDispatches * _paramWords);
  int _primLength = 0, _dataLength = 0, _dispatchCount = 0;

  GxDrawState? _bound;
  final _lod = Int32List(16);
  int _stateAt = -1;

  final _head = Int32List(_tilesX * _tilesY)
    ..fillRange(0, _tilesX * _tilesY, -1);
  final _tail = Int32List(_tilesX * _tilesY);
  final _tileCount = Uint32List(_tilesX * _tilesY);
  final _touched = Uint32List(_tilesX * _tilesY);
  int _touchedCount = 0, _batchWords = 0;
  final _nodePrim = Uint32List(_maxNodes), _nodeNext = Int32List(_maxNodes);
  int _nodeCount = 0;

  void _resetRecording() {
    _primLength = _dataLength = _dispatchCount = 0;
    _stateAt = -1;
    _clearBatch();
  }

  void _clearBatch() {
    for (var i = 0; i < _touchedCount; i++) {
      final t = _touched[i];
      _head[t] = -1;
      _tileCount[t] = 0;
    }
    _touchedCount = _nodeCount = _batchWords = 0;
  }

  bool get _pending => _touchedCount != 0 || _dispatchCount != 0;

  /// Submits the recorded work when the next triangle might not fit.
  void _reserve() {
    if (_primLength + _maxPrim > _primWords ||
        _nodeCount + _tilesX * _tilesY > _maxNodes ||
        _dataLength + _batchWords + _maxState + _tilesX * _tilesY * 5 >
            _dataWords ||
        _dispatchCount >= _maxDispatches - 2) {
      _submit();
    }
  }

  void _emitBatch() {
    final n = _touchedCount;
    if (n == 0) return;
    final table = _dataLength;
    var list = table + n * 4;
    for (var i = 0; i < n; i++) {
      final t = _touched[i];
      _data
        ..[table + i * 4] = t % _tilesX
        ..[table + i * 4 + 1] = t ~/ _tilesX
        ..[table + i * 4 + 2] = list
        ..[table + i * 4 + 3] = _tileCount[t];
      for (var node = _head[t]; node >= 0; node = _nodeNext[node]) {
        _data[list++] = _nodePrim[node];
      }
    }
    _dataLength = list;
    final k = _dispatchCount++;
    // four workgroups of 8x8 threads per tile (at most 4800)
    _dispatches
      ..[k * 4] = _raster
      ..[k * 4 + 1] = n * 4
      ..[k * 4 + 2] = 1
      ..[k * 4 + 3] = 1;
    _params
      ..fillRange(k * _paramWords, (k + 1) * _paramWords, 0)
      ..[k * _paramWords] = n
      ..[k * _paramWords + 1] = table;
    _clearBatch();
  }

  /// Sends the recorded work without waiting for it.
  void _submit() {
    _emitBatch();
    if (_dispatchCount != 0) {
      _program
        ..write(_primBinding, 0, _prims, 0, _primLength)
        ..write(_dataBinding, 0, _data, 0, _dataLength)
        ..run(_dispatches, _dispatchCount, _params, wait: false);
      submits++;
    }
    _resetRecording();
  }

  /// Adds a dispatch of [entry] over [threads] threads of groups of 64.
  int _linear(int entry, int threads) {
    final groups = (threads + 63) >> 6;
    final x = groups < 65535 ? groups : 65535;
    final k = _dispatchCount++;
    _dispatches
      ..[k * 4] = entry
      ..[k * 4 + 1] = x
      ..[k * 4 + 2] = (groups + x - 1) ~/ x
      ..[k * 4 + 3] = 1;
    _params.fillRange(k * _paramWords, (k + 1) * _paramWords, 0);
    return k * _paramWords;
  }

  // ---- state and memory ----

  void _bind(GxDrawState s) {
    _checkMemory(s);
    _bound = s;
    _stateAt = -1;
  }

  /// The data offset of the record of the bound state in this submission.
  int _state() {
    if (_stateAt >= 0) return _stateAt;
    final s = _bound!, d = _data, at = _dataLength;
    d
      ..[at + _sStages] = s.stageCount
      ..[at + _sAlphaFunc] = s.alphaFunc
      ..[at + _sZMode] = s.zMode
      ..[at + _sCMode0] = s.colorMode
      ..[at + _sCMode1] = s.alphaMode
      ..[at + _sControl] = s.control
      ..[at + _sColors] = s.colors
      ..[at + _sTexCoords] = s.texCoords
      ..[at + _sZEnv0] = s.zEnv0
      ..[at + _sZEnv1] = s.zEnv1;
    for (var i = 0; i < 16; i++) {
      d[at + _sSwap + i] = s.swap[i];
      d[at + _sRegs + i] = s.registers[i];
      d[at + _sKonst + i] = s.konst[i];
    }
    for (var i = 0; i < 8 * GxTex.fields; i++) {
      d[at + _sTex + i] = s.textures[i];
    }
    for (var i = 0; i < GxFog.fields; i++) {
      d[at + _sFog + i] = s.fog[i];
    }
    for (var i = 0; i < GxIndirect.fields; i++) {
      d[at + _sIndirect + i] = s.indirect[i];
    }
    final stageWords = s.stageCount * GxStage.fields;
    for (var i = 0; i < stageWords; i++) {
      d[at + _sStage + i] = s.stages[i];
    }
    _dataLength = at + _sStage + stageWords;
    return _stateAt = at;
  }

  /// Uploads the texture and TLUT bytes the stages of [s] sample, where
  /// they differ from the GPU image.
  void _checkMemory(GxDrawState s) {
    var palette = false;
    // the maps of the stages, then those of the indirect stages
    final maps = <int>[];
    for (var st = 0; st < s.stageCount; st++) {
      final o = st * GxStage.fields;
      if (s.stages[o + GxStage.texEnable] != 0) {
        maps.add(s.stages[o + GxStage.texMap]);
      }
    }
    final indirect = maps.length;
    for (var j = 0; j < s.indirect[GxIndirect.stages] && j < 4; j++) {
      maps.add((s.indirect[GxIndirect.reference] >> j * 6).mask3);
    }
    for (var m = 0; m < maps.length; m++) {
      final t = maps[m] * GxTex.fields;
      final format = s.textures[t + GxTex.format];
      if (format >= 8 && format <= 10) palette = true;
      // the levels of a mipmap when the minification filter uses them
      var w = s.textures[t + GxTex.width], h = s.textures[t + GxTex.height];
      final mip = (s.textures[t + GxTex.filter] >> 1).mask2;
      final levels = m < indirect && (mip == 1 || mip == 2)
          ? GxSampler.lastLevel(w, h) + 1
          : 1;
      var bytes = 0;
      for (var l = 0; l < levels; l++) {
        bytes += GxSampler.levelBytes(format, w, h);
        w = w > 1 ? w >> 1 : 1;
        h = h > 1 ? h >> 1 : 1;
      }
      final at = s.textures[t + GxTex.address];
      if (bytes == 0 || at >= _ramBytes) continue;
      _sync(
          at >> 2,
          ((at + bytes > _ramBytes ? _ramBytes : at + bytes) + 3) >> 2,
          _ram32,
          0);
    }
    if (palette && s.tlutGeneration != _tlutGeneration) {
      _tlutGeneration = s.tlutGeneration;
      _sync(0, _tlutBytes >> 2, _tlut32, _ramBytes >> 2);
    }
  }

  /// Uploads the words [from, to) of [source], at [base] words of the GPU
  /// image, from the first to the last that differs from the shadow.
  void _sync(int from, int to, Uint32List source, int base) {
    final shadow = _shadow;
    var first = from;
    while (first < to && source[first] == shadow[base + first]) {
      first++;
    }
    if (first == to) return;
    var last = to - 1;
    while (source[last] == shadow[base + last]) {
      last--;
    }
    // the recorded draws read the bytes as they were
    if (_pending) _submit();
    _program.write(_memBinding, (base + first) * 4, source, first, last + 1);
    shadow.setRange(base + first, base + last + 1, source, first);
    uploadedBytes += (last + 1 - first) * 4;
  }

  // ---- triangles ----

  @override
  void triangles(GxDrawState state, Float64List vertices, int count) {
    _poll();
    if (!identical(state, _bound)) _bind(state);
    for (var t = 0; t < count; t++) {
      _reserve();
      _triangle(vertices, t * 3 * GxVertex.stride);
    }
  }

  @pragma('vm:prefer-inline')
  static bool _topLeft(double dx, double dy) => dy < 0 || (dy == 0 && dx > 0);

  void _triangle(Float64List v, int o0) {
    const s = GxVertex.stride;
    final st = _bound!;
    final o1 = o0 + s, o2 = o1 + s;
    final x0 = v[o0], y0 = v[o0 + 1], x1 = v[o1], y1 = v[o1 + 1];
    final x2 = v[o2], y2 = v[o2 + 1];
    final area = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0);
    if (!(area > 0 || area < 0)) return;
    final sign = area > 0 ? 1.0 : -1.0;
    final invArea = 1 / (area * sign);
    final a0 = -(y2 - y1) * sign, b0 = (x2 - x1) * sign;
    final a1 = -(y0 - y2) * sign, b1 = (x0 - x2) * sign;
    final a2 = -(y1 - y0) * sign, b2 = (x1 - x0) * sign;
    final flags = (_topLeft(b0, -a0) ? 1 : 0) |
        (_topLeft(b1, -a1) ? 2 : 0) |
        (_topLeft(b2, -a2) ? 4 : 0);

    // the bounding box of GcRaster
    final sl = st.scissorLeft < 0 ? 0 : st.scissorLeft;
    final stp = st.scissorTop < 0 ? 0 : st.scissorTop;
    final sr = st.scissorRight >= _w ? _w - 1 : st.scissorRight;
    final sb = st.scissorBottom >= _h ? _h - 1 : st.scissorBottom;
    var minX = x0 < x1 ? x0 : x1, maxX = x0 > x1 ? x0 : x1;
    var minY = y0 < y1 ? y0 : y1, maxY = y0 > y1 ? y0 : y1;
    if (x2 < minX) minX = x2;
    if (x2 > maxX) maxX = x2;
    if (y2 < minY) minY = y2;
    if (y2 > maxY) maxY = y2;
    var left = minX < sl ? sl : minX.floor();
    var top = minY < stp ? stp : minY.floor();
    var right = maxX > sr + 1 ? sr : maxX.ceil();
    var bottom = maxY > sb + 1 ? sb : maxY.ceil();
    if (left < sl) left = sl;
    if (top < stp) top = stp;
    if (right > sr) right = sr;
    if (bottom > sb) bottom = sb;
    if (left > right || top > bottom) return;

    final p = _primLength, prims = _prims, f = _primF;
    prims
      ..[p] = _state()
      ..[p + 1] = flags
      ..[p + 2] = left | top << 16
      ..[p + 3] = right | bottom << 16;

    // the edge functions in 1/256 pixel^2 at the center of (left, top)
    final cx = left * 16 + 8, cy = top * 16 + 8;
    final ix0 = (x0 * 16).round(), iy0 = (y0 * 16).round();
    final ix1 = (x1 * 16).round(), iy1 = (y1 * 16).round();
    final ix2 = (x2 * 16).round(), iy2 = (y2 * 16).round();
    final isign = area > 0 ? 1 : -1;
    _edge(p + 4, -(iy2 - iy1) * isign, (ix2 - ix1) * isign, cx - ix1, cy - iy1);
    _edge(p + 8, -(iy0 - iy2) * isign, (ix0 - ix2) * isign, cx - ix2, cy - iy2);
    _edge(
        p + 12, -(iy1 - iy0) * isign, (ix1 - ix0) * isign, cx - ix0, cy - iy0);

    // the barycentric weights at the center of (left, top) and their steps
    final rx = left + 0.5, ry = top + 0.5;
    final l0 = (a0 * (rx - x1) + b0 * (ry - y1)) * invArea;
    final l1 = (a1 * (rx - x2) + b1 * (ry - y2)) * invArea;
    final l2 = (a2 * (rx - x0) + b2 * (ry - y0)) * invArea;
    final dx0 = a0 * invArea, dx1 = a1 * invArea, dx2 = a2 * invArea;
    final dy0 = b0 * invArea, dy1 = b1 * invArea, dy2 = b2 * invArea;

    // the depth at the origin and its steps in 32.32 fixed point
    final z0 = v[o0 + 2], z1 = v[o1 + 2], z2 = v[o2 + 2];
    _fixed(p + 16, l0 * z0 + l1 * z1 + l2 * z2);
    _fixed(p + 18, dx0 * z0 + dx1 * z1 + dx2 * z2);
    _fixed(p + 20, dy0 * z0 + dy1 * z1 + dy2 * z2);

    final w0 = v[o0 + 3], w1 = v[o1 + 3], w2 = v[o2 + 3];
    void plane(int at, double q0, double q1, double q2) {
      f
        ..[at] = l0 * q0 + l1 * q1 + l2 * q2
        ..[at + 1] = dx0 * q0 + dx1 * q1 + dx2 * q2
        ..[at + 2] = dy0 * q0 + dy1 * q1 + dy2 * q2;
    }

    plane(p + 22, w0, w1, w2);
    // the LODs of the stages, two to a word
    if (st.usesTexture) {
      final lod = _lod;
      GxLod.triangle(st, v, o0, lod);
      for (var k = 0; k < 8; k++) {
        prims[p + 25 + k] = lod[2 * k] | lod[2 * k + 1] << 16;
      }
    }
    var at = p + 33;
    // the colors in fixed point, so that they round as GcRaster does
    for (var k = 0; k < st.colors * 4; k++, at += 6) {
      final c = GxVertex.color0 + k;
      final q0 = v[o0 + c] * w0, q1 = v[o1 + c] * w1, q2 = v[o2 + c] * w2;
      _fixed(at, l0 * q0 + l1 * q1 + l2 * q2);
      _fixed(at + 2, dx0 * q0 + dx1 * q1 + dx2 * q2);
      _fixed(at + 4, dy0 * q0 + dy1 * q1 + dy2 * q2);
    }
    for (var k = 0; k < st.texCoords * 3; k++, at += 3) {
      final c = GxVertex.tex + k;
      plane(at, v[o0 + c] * w0, v[o1 + c] * w1, v[o2 + c] * w2);
    }
    _primLength = at;
    triangleCount++;

    // bin by the bounding box
    final tx0 = left >> 4, tx1 = right >> 4, ty0 = top >> 4, ty1 = bottom >> 4;
    for (var ty = ty0; ty <= ty1; ty++) {
      for (var tx = tx0; tx <= tx1; tx++) {
        final t = ty * _tilesX + tx;
        final node = _nodeCount++;
        _nodePrim[node] = p;
        _nodeNext[node] = -1;
        if (_head[t] < 0) {
          _head[t] = node;
          _touched[_touchedCount++] = t;
          _batchWords += 4;
        } else {
          _nodeNext[_tail[t]] = node;
        }
        _tail[t] = node;
        _tileCount[t]++;
        _batchWords++;
      }
    }
  }

  /// Writes [value] (clamped to +-2^30) as a 32.32 fixed point number:
  /// the integer part, then the fraction.
  void _fixed(int at, double value) {
    var v = value;
    if (!(v > -1073741824.0)) v = -1073741824.0;
    if (v > 1073741824.0) v = 1073741824.0;
    final whole = v.floorToDouble();
    var hi = whole.toInt(), lo = ((v - whole) * 4294967296.0).floor();
    if (lo > 0xffffffff) {
      lo = 0;
      hi++;
    }
    _prims
      ..[at] = hi.mask32
      ..[at + 1] = lo;
  }

  /// Writes an edge function with the steps [a] and [b] per subpixel and
  /// the subpixel offsets [dx], [dy] of the origin from its first vertex.
  void _edge(int at, int a, int b, int dx, int dy) {
    final e = a * dx + b * dy;
    _prims
      ..[at] = a.mask32
      ..[at + 1] = b.mask32
      ..[at + 2] = e.mask32;
    _primF[at + 3] = e.toDouble();
  }

  // ---- clears, copies, peeks and pokes ----

  @override
  void clear(int x, int y, int width, int height, int color, int z) {
    _poll();
    final w = x + width > _w ? _w - x : width;
    final h = y + height > _h ? _h - y : height;
    if (w <= 0 || h <= 0) return;
    _reserve();
    _emitBatch();
    final k = _dispatchCount++;
    _dispatches
      ..[k * 4] = _clear
      ..[k * 4 + 1] = (w + 7) >> 3
      ..[k * 4 + 2] = (h + 7) >> 3
      ..[k * 4 + 3] = 1;
    final o = k * _paramWords;
    _params
      ..fillRange(o, o + _paramWords, 0)
      ..[o] = x
      ..[o + 1] = y
      ..[o + 2] = w
      ..[o + 3] = h
      ..[o + 4] = color
      ..[o + 5] = z;
  }

  @override
  void copy(GxCopy c) {
    _poll();
    int start, end;
    // whether the copy writes every byte of [start, end)
    bool whole;
    _reserve();
    _emitBatch();
    if (c.toXfb) {
      final scale = c.yScale == 0 ? 256 : c.yScale;
      final lines = c.height * 256 ~/ scale;
      final pairs = (c.width + 1) >> 1;
      if (lines <= 0 || pairs <= 0) return;
      start = c.address;
      end = c.address + (lines - 1) * c.stride + pairs * 4;
      whole = c.stride == pairs * 4;
      if (start >= _ramBytes) return;
      final o = _linear(_copyXfb, lines * pairs);
      _params
        ..[o] = c.x
        ..[o + 1] = c.y
        ..[o + 2] = c.width
        ..[o + 3] = lines
        ..[o + 4] = c.address
        ..[o + 5] = c.stride
        ..[o + 6] = scale
        ..[o + 7] = lines * pairs;
    } else {
      final w = c.half ? c.width >> 1 : c.width;
      final h = c.half ? c.height >> 1 : c.height;
      if (w <= 0 || h <= 0) return;
      int layout, tw, th;
      switch (c.format) {
        case 0:
          layout = 0;
          tw = th = 8;
        case 1:
        case 2:
        case 7:
        case 8:
        case 9:
        case 10:
          layout = 1;
          tw = 8;
          th = 4;
        case 6:
          layout = 3;
          tw = th = 4;
        default:
          layout = 2;
          tw = th = 4;
      }
      final tileBytes = layout == 3 ? 64 : 32;
      final perRow = (w + tw - 1) ~/ tw, rows = (h + th - 1) ~/ th;
      start = c.address;
      end = c.address + (rows - 1) * c.stride + perRow * tileBytes;
      whole = c.stride == perRow * tileBytes;
      if (start >= _ramBytes) return;
      final threads = rows * perRow * (tileBytes >> 2);
      final o = _linear(_copyTex, threads);
      _params
        ..[o] = c.x
        ..[o + 1] = c.y
        ..[o + 2] = w
        ..[o + 3] = h
        ..[o + 4] = c.address
        ..[o + 5] = c.stride
        ..[o + 6] = threads
        ..[o + 8] = c.format
        ..[o + 9] = c.intensity ? 1 : 0
        ..[o + 10] = c.half ? 1 : 0
        ..[o + 11] = layout
        ..[o + 12] = tw
        ..[o + 13] = th
        ..[o + 14] = tileBytes
        ..[o + 15] = perRow;
    }
    if (end > _ramBytes) end = _ramBytes;
    whole = whole && start & 3 == 0 && end & 3 == 0;
    copies++;
    final first = start >> 2, last = (end + 3) >> 2;
    // The copy keeps the bytes it does not write: the GPU takes the range
    // as the CPU has it, after the draws before it.
    final k = --_dispatchCount;
    final dispatch = Uint32List.fromList(_dispatches.sublist(k * 4, k * 4 + 4));
    final params = Uint32List.fromList(
        _params.sublist(k * _paramWords, (k + 1) * _paramWords));
    _submit();
    _finishXfb();
    if (!whole && !_overlapsUnread(first, last)) {
      // only the words the CPU changed since the GPU image has them
      _sync(first, last, _ram32, 0);
    }
    _program.run(dispatch, 1, params, wait: false);
    submits++;
    if (_waits && deferXfb && c.toXfb) {
      // the bytes come to the host while the CPU runs on ([syncRam])
      _program.prefetch(_memBinding, first * 4, (last - first) * 4);
      _xfbFrom = first;
      _xfbTo = last;
      return;
    }
    _readBack(first, last);
  }

  /// Whether an XFB copy leaves its bytes on the GPU until [syncRam] (or
  /// the next copy) asks for them, on a sink that waits. The guest RAM
  /// then holds the old bytes of the XFB until the VI scans it, so the
  /// core enables it only when the VI calls [syncRam]. Assumption: the CPU
  /// neither reads nor writes an XFB between a copy and its scan.
  bool deferXfb = false;

  // the words of a deferred XFB copy
  int _xfbFrom = 0, _xfbTo = 0;

  /// Reads the deferred XFB copy into the guest RAM.
  void _finishXfb() {
    if (_xfbTo == _xfbFrom) return;
    final from = _xfbFrom, to = _xfbTo;
    _xfbFrom = _xfbTo = 0;
    _program.read(
        _memBinding, from * 4, Uint32List.sublistView(_ram32, from, to));
    _shadow.setRange(from, to, _ram32, from);
  }

  @override
  void syncRam(int from, int to) {
    if (_xfbTo != _xfbFrom && from < _xfbTo * 4 && _xfbFrom * 4 < to) {
      _finishXfb();
    }
    // on a sink that does not wait, the copies that have come, also when
    // no draw follows them
    _poll();
  }

  // the words of the copies that the host has not received yet (Web)
  int _unreadFrom = 0, _unreadTo = 0, _fetchFrom = 0, _fetchTo = 0;

  /// Forgets the copies whose bytes have not come to the host (Web), whose
  /// destinations the RAM now holds otherwise: the GPU image of them is
  /// marked as different, so that a draw that reads them uploads them.
  void _dropCopies() {
    for (final (from, to) in [
      (_unreadFrom, _unreadTo),
      (_fetchFrom, _fetchTo),
    ]) {
      for (var i = from; i < to; i++) {
        _shadow[i] = ~_ram32[i];
      }
    }
    _unreadFrom = _unreadTo = _fetchFrom = _fetchTo = 0;
  }

  bool _overlapsUnread(int from, int to) =>
      from < _unreadTo && _unreadFrom < to ||
      from < _fetchTo && _fetchFrom < to;

  void _readBack(int from, int to) {
    if (_waits) {
      _program.read(
          _memBinding, from * 4, Uint32List.sublistView(_ram32, from, to));
      _shadow.setRange(from, to, _ram32, from);
      return;
    }
    if (_unreadTo == _unreadFrom) {
      _unreadFrom = from;
      _unreadTo = to;
    } else {
      if (from < _unreadFrom) _unreadFrom = from;
      if (to > _unreadTo) _unreadTo = to;
    }
    _poll();
  }

  /// Takes a completed prefetch of copied bytes and starts the next one
  /// (on a sink that does not wait).
  void _poll() {
    if (_waits) return;
    if (_fetchTo != _fetchFrom) {
      if (_program.fetching != null) return;
      final target = Uint32List(_fetchTo - _fetchFrom);
      _program.read(_memBinding, _fetchFrom * 4, target);
      _ram32.setAll(_fetchFrom, target);
      _shadow.setAll(_fetchFrom, target);
      _fetchFrom = _fetchTo = 0;
    }
    if (_unreadTo != _unreadFrom) {
      _fetchFrom = _unreadFrom;
      _fetchTo = _unreadTo;
      _unreadFrom = _unreadTo = 0;
      _program.prefetch(
          _memBinding, _fetchFrom * 4, (_fetchTo - _fetchFrom) * 4);
    }
  }

  /// Whether copied bytes are still on their way to the host, on a sink
  /// that does not wait (Web).
  bool get waitsForCompute =>
      !_waits && (_fetchTo != _fetchFrom || _unreadTo != _unreadFrom);

  /// On a sink that does not wait, the future that completes when the
  /// copied bytes are on the host.
  Future<void>? get computeWait {
    if (_waits) return null;
    _poll();
    return _program.fetching;
  }

  final _word = Uint32List(1);

  @override
  int peek(int x, int y, bool depth) {
    if (x < 0 || y < 0 || x >= _w || y >= _h) return 0;
    // Assumption: an asynchronous sink cannot answer at once; it reads 0.
    if (!_waits) return 0;
    _submit();
    _program.read(_efbBinding, ((depth ? _pixels : 0) + y * _w + x) * 4, _word);
    return _word[0];
  }

  @override
  void poke(int x, int y, bool depth, int value) {
    if (x < 0 || y < 0 || x >= _w || y >= _h) return;
    _submit();
    final word = Uint32List(1)..[0] = depth ? value.mask24 : value;
    _program.write(_efbBinding, ((depth ? _pixels : 0) + y * _w + x) * 4, word);
  }
}
