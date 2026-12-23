import 'dart:math' as math;
import 'dart:typed_data';

import '../../benchmark_metrics.dart';
import '../../state.dart';
import '../../util/int.dart';
import '../../util/uint32list.dart';
import '../../util/wasm.dart';
import 'dc_compute.dart';
import 'fault.dart';
import 'gpu_fog.dart';
import 'gpu_math.dart';
import 'gpu_modifier.dart';
import 'gpu_palette.dart';
import 'gpu_texture.dart';
import 'vram_pages.dart';
import '../../util/bytedata.dart';

part 'gpu_render_record.dart';

/// Functional CORE display-list reader; raster precision and physical timing are pending.
/// Data structures and register fields follow System Architecture §§3.7.7–3.7.9, 8.4.2.
class DcGpuRender {
  DcGpuRender(this.memory, this.palette, {required this.onNormal})
      : _vramWords = ByteData.sublistView(memory),
        _vramHalves = Uint16List.view(
            memory.buffer, memory.offsetInBytes, memory.length ~/ 2),
        _vramU32 = Uint32List.view(
            memory.buffer, memory.offsetInBytes, memory.length >> 2),
        _vramF32 = Float32List.view(
            memory.buffer, memory.offsetInBytes, memory.length >> 2) {
    created?.call(this);
  }

  /// Called with each new renderer, so that a tool can attach [compute] to
  /// the renderers that tests make.
  static void Function(DcGpuRender render)? created;
  final Uint8List memory;
  final ByteData _vramWords;
  final Uint16List _vramHalves;
  final Uint32List _vramU32;
  final Float32List _vramF32;
  late final _pages = DcVramPages.of(memory);
  final DcGpuPalette palette;
  final fog = DcGpuFog();
  final void Function(int) onNormal;
  int Function()? displayReadControl;

  /// The compute program that shades the tiles, while one is attached.
  DcCompute? compute;

  /// Whether the tiles of a render on [compute] wait for their writes to
  /// VRAM until something can observe them. Tests that read VRAM directly
  /// turn it off.
  bool deferTiles = true;
  // The program of the render in progress, and its next region entry, or
  // -1 before the lists are recorded.
  DcCompute? _computing;
  int _computeIndex = 0;
  // The frame that the lists are recorded into, while they are.
  DcComputeFrame? _recording;
  // Whether the tiles of the render in progress on a program are deferred.
  bool _deferring = false;
  // The tiles of a render on a program that wait for their writes to VRAM,
  // as region entry | x << 16 | y << 24, and their program. They are written
  // before anything can observe them: a read or a write of their bytes, the
  // scanout of their lines, the next render or a saved state. So the GPU
  // shades a render while the CPU runs on, and the bytes that the CPU, the
  // DMA and the display see do not change.
  final _deferred = <int>[];
  DcCompute? _deferredCompute;
  // The registers that [_writeTile] reads, as they were at the render of the
  // deferred tiles, and whether the tiles are being written.
  final _deferredRegisters = Uint32List(7);
  bool _flushing = false;

  int _stripLines = 0, _stripProduced = -1, _stripConsumed = -1;
  int _stripScaleRow = -1;
  bool _scaleSourceEnded = false, _stripDrainPending = false;
  bool _stripWaiting = false, _stripWatching = false;
  bool _stripQueued = false;
  bool get stripWatching => _stripWatching;

  bool stripReady(int row) =>
      !_stripWatching || row ~/ _stripLines <= _stripProduced;

  void consumeStripRow(int row, {required bool last}) {
    if (!_stripWatching) return;
    if ((row + 1) % _stripLines == 0 || last) {
      _stripConsumed = row ~/ _stripLines;
      _stripWaiting = _stripQueued;
    }
    if (last) {
      _stripWatching = false;
      if (_stripQueued) {
        _stripQueued = _stripWaiting = false;
        _remaining = 0;
        write(0x14, 1);
      }
    }
  }

  void stripHazard() {
    _remaining = 0;
    _stripWatching = _stripWaiting = false;
    _stripQueued = false;
    _stripScaleRow = -1;
    _scaleSourceEnded = _stripDrainPending = false;
    _scalerTiles.clear();
  }

  final _registers = <int, int>{};
  // [_registers] below 0x800 by word, for reads during rendering.
  final _registerWords = Uint32List(0x200);
  final _colors = Uint32List(1024);
  final _secondary = Uint32List(1024);
  final _secondaryValid = Uint8List(1024);
  final _depth = Float64List(1024);
  // Constant sources for clearing the tile buffers with a block copy.
  static final _zeroBytes = Uint8List(1024), _zeroWords = Uint32List(1024);
  static final _noFragments = Int32List(1024)..fillRange(0, 1024, -1);
  final _scalerTiles = <int, Uint32List>{};
  Uint8List _shadowMask = Uint8List(1024);
  bool _shadowObject = false;
  int _materialArea = -1;
  late final modifier =
      DcGpuModifier(readWord: _word, culled: _culled, memory: memory);
  int _region = 0, _x = -1, _y = -1, _remaining = 0;
  int _sortMode = 0, _primitiveOrder = 0;
  // Opaque passes: 0 shades every passing fragment, 1 only resolves depth and
  // records in [_firstShaded] the last fragment that replaces the color, and
  // 2 shades only that fragment and the ones after it.
  int _visibility = 0;
  final _firstShaded = Int32List(1024);
  // The prepass pays off only when it hides textured fragments; every 16th
  // tile of a render samples that, and the others follow the sample.
  int _tileCount = 0, _hiddenFragments = 0, _shownFragments = 0;
  final _savedDepth = Float64List(1024);
  // The vertices of the strip in [_drawMaterial] and the three of a triangle.
  final _stripPool = List<_Vertex>.generate(8, (_) => _Vertex(0, 0, 0, 0));
  final _stripCorners = List<_Vertex>.filled(3, _Vertex(0, 0, 0, 0));
  final _quadCorners = List<_Vertex>.filled(4, _Vertex(0, 0, 0, 0));
  final _mipNumerators = Float64List(4);
  // The tile buffers kept over the depth pass of an opaque modifier.
  final _keptColors = Uint32List(1024), _keptSecondary = Uint32List(1024);
  final _keptDepth = Float64List(1024);
  final _keptValid = Uint8List(1024);
  // The sorted fragment range and layer of each pixel in [_sortModified].
  final _layerStart = Int32List(1024), _layerEnd = Int32List(1024);
  final _layerDepth = Float64List(1024);
  final _layerActive = Uint8List(1024);
  final _candidates = List<_Fragment?>.filled(1024, null);

  /// Whether a [_candidates] entry may be set; when false all are null.
  bool _candidatesSet = false;
  // No longer used; kept so that the state format stays the same.
  final _lastDepth = Float64List(1024);
  final _lastOrder = Int32List(1024);
  // Translucent fragments collected in one pass, linked per pixel.
  final _fragmentHead = Int32List(1024);
  var _fragmentCount = 0;
  var _fragmentNext = Int32List(1024), _fragmentOrder = Int32List(1024);
  var _fragmentColor = Uint32List(1024);
  // The upper byte retains the TSP blend and buffer selectors. Bit 0 marks
  // a depth write. Bits 1–2 select both modifier areas (0) or one area for
  // its material or intensity shadow (1 or 2).
  var _fragmentControl = Uint32List(1024);
  var _fragmentDepth = Float64List(1024);
  var _fragmentSorted = Int32List(1024);
  // While modifier fragments are collected, the area that the intensity
  // shadow of the current object assumes, or -1.
  int _shadowArea = -1;
  bool get busy => _remaining != 0;
  int? get clocksToEvent =>
      busy && !_stripWaiting && !_startQueued ? _remaining : null;
  static const offsets = [
    0x14,
    0x20,
    0x2c,
    0x30,
    0x48,
    0x4c,
    0x60,
    0x64,
    0x68,
    0x6c,
    0x74,
    0x78,
    0x7c,
    0x80,
    0x84,
    0x88,
    0x8c,
    0x98,
    0xe4,
    0xf4,
    0x118,
    0x11c
  ];

  /// Whether each longword offset below 0x200 is one of [offsets].
  static final _handled = () {
    final table = Uint8List(0x80);
    for (final offset in offsets) {
      table[offset >> 2] = 1;
    }
    return table;
  }();

  static bool handles(int offset) =>
      (offset >= 0 && offset < 0x200 && offset & 3 == 0
          ? _handled[offset >> 2] != 0
          : offsets.contains(offset)) ||
      DcGpuFog.handles(offset);

  void saveState(StateWriter writer) {
    writer.section('dc.gpu.render');
    writer.ints([
      memory.length,
      _region,
      _x,
      _y,
      _remaining,
      _sortMode,
      _primitiveOrder,
      _materialArea,
      if (_scalerTiles.isNotEmpty || _stripLines != 0) _scalerTiles.length,
      if (_stripLines != 0) ...[
        _stripLines,
        _stripProduced,
        _stripConsumed,
        (_stripWaiting ? 1 : 0) |
            (_stripWatching ? 2 : 0) |
            (_stripQueued ? 4 : 0),
        if (_stripScaleRow >= 0) ...[
          _stripScaleRow,
          (_scaleSourceEnded ? 1 : 0) | (_stripDrainPending ? 2 : 0)
        ]
      ]
    ]);
    for (final tile in _scalerTiles.entries) {
      writer.ints([tile.key, ...tile.value]);
    }
    writer.boolean(_shadowObject);
    writer.int32(_registers.length);
    for (final entry in _registers.entries) {
      writer.ints([entry.key, entry.value]);
    }
    writer.ints(_colors);
    writer.ints(_secondary);
    writer.bytes(_secondaryValid);
    writer.floats(_depth);
    writer.bytes(_shadowMask);
    writer.floats(_lastDepth);
    writer.ints(_lastOrder);
    for (final fragment in _candidates) {
      writer.boolean(fragment != null);
      if (fragment == null) continue;
      writer.float64(fragment.depth);
      writer.ints([fragment.color, fragment.tsp, fragment.order]);
      writer.boolean(fragment.writeDepth);
    }
    fog.saveState(writer);
  }

  void loadState(StateReader reader) {
    reader.section('dc.gpu.render');
    final v = reader.ints();
    if ((v.length != 8 &&
            v.length != 9 &&
            v.length != 13 &&
            v.length != 14 &&
            v.length != 15) ||
        v[0] != memory.length ||
        v[1] < 0 ||
        v[1] > 0xffffffff ||
        v[1] & 3 != 0 ||
        v[2] < -1 ||
        v[2] > 63 ||
        v[3] < -1 ||
        v[3] > 63 ||
        v[4] < 0 ||
        v[4] > 2 ||
        v[5] < 0 ||
        v[5] > 2 ||
        v[6] < 0 ||
        v[7] < -1 ||
        v[7] > 1) {
      throw const StateMismatch('GPU render scheduling state');
    }
    final scalerTiles = <int, Uint32List>{};
    final tileCount = v.length >= 9 ? v[8] : 0;
    if (v.length >= 13 &&
        (v[9] < 32 ||
            v[9] > 1024 ||
            v[9] % 32 != 0 ||
            v[10] < -1 ||
            v[10] > 63 ||
            v[11] < -1 ||
            v[11] > v[10] ||
            v[12] < 0 ||
            v[12] > 7 ||
            (v[12].bit2 &&
                (v[12] & 3 != 3 ||
                    v[4] == 0 ||
                    tileCount != 0 ||
                    v.length >= 14)) ||
            (v[12].bit0 && (v[4] == 0 || !v[12].bit1)) ||
            (v.length == 14 &&
                (v[13] < 0 ||
                    v[13] > 63 ||
                    tileCount == 0 ||
                    v[4] == 0 ||
                    !v[12].bit1)))) {
      throw const StateMismatch('GPU strip scheduling state');
    }
    if (v.length == 15 &&
        (v[13] < 0 ||
            v[13] > 63 ||
            (v[14] != 0 && v[14] != 2 && v[14] != 3) ||
            v[4] == 0 ||
            !v[12].bit1 ||
            (v[14] != 0 && tileCount == 0))) {
      throw const StateMismatch('GPU streaming scaler state');
    }
    if (tileCount < 0 || tileCount > 4096 || (v[4] == 0 && tileCount != 0)) {
      throw const StateMismatch('GPU scaler tile count');
    }
    for (var i = 0; i < tileCount; i++) {
      final tile = reader.ints();
      if (tile.length != 1025 ||
          tile[0] < 0 ||
          tile[0] >= 4096 ||
          scalerTiles.containsKey(tile[0]) ||
          tile.skip(1).any((color) => color < 0 || color > 0xffffffff)) {
        throw const StateMismatch('GPU scaler tile');
      }
      scalerTiles[tile[0]] = Uint32List.fromList(tile.sublist(1));
    }
    final shadowObject = reader.boolean();
    final count = reader.int32(), registers = <int, int>{};
    if (count < 0 || count >= offsets.length) {
      throw const StateMismatch('GPU render register layout');
    }
    for (var i = 0; i < count; i++) {
      final entry = reader.ints();
      if (entry.length != 2 ||
          !offsets.contains(entry[0]) ||
          entry[0] == 0x14 ||
          registers.containsKey(entry[0]) ||
          entry[1] < 0 ||
          entry[1] & ~_registerMask(entry[0]) != 0) {
        throw const StateMismatch('GPU render register state');
      }
      registers[entry[0]] = entry[1];
    }
    final scale = registers[0xf4] ?? 0;
    if (tileCount != 0 &&
        (scale & 0xffff == 0 ||
            scale & 0xffff == 1024 ||
            (scale.bit17 && scale & 0xffff != 2048))) {
      throw const StateMismatch('GPU pending vertical scale configuration');
    }
    final colors = reader.ints(), secondary = reader.ints();
    final valid = reader.bytes(), depth = reader.floats();
    final shadow = reader.bytes(),
        lastDepth = reader.floats(),
        lastOrder = reader.ints();
    if ([
          colors.length,
          secondary.length,
          valid.length,
          depth.length,
          shadow.length,
          lastDepth.length,
          lastOrder.length
        ].any((length) => length != 1024) ||
        colors.any((x) => x < 0 || x > 0xffffffff) ||
        secondary.any((x) => x < 0 || x > 0xffffffff) ||
        valid.any((x) => x > 1) ||
        shadow.any((x) => x > 1) ||
        depth.any((x) => !x.isFinite) ||
        lastDepth.any((x) => !x.isFinite && x != double.negativeInfinity) ||
        lastOrder.any((x) => x < -0x80000000 || x > 0x7fffffff)) {
      throw const StateMismatch('GPU retained tile state');
    }
    final candidates = <_Fragment?>[];
    for (var i = 0; i < 1024; i++) {
      if (!reader.boolean()) {
        candidates.add(null);
        continue;
      }
      final z = reader.float64(), fields = reader.ints();
      final write = reader.boolean();
      if (!z.isFinite ||
          fields.length != 3 ||
          fields[0] < 0 ||
          fields[0] > 0xffffffff ||
          fields[1] < 0 ||
          fields[1] > 0xffffffff ||
          fields[2] < 0) {
        throw const StateMismatch('GPU sorted fragment state');
      }
      candidates.add(_Fragment(z, fields[0], fields[1], write, fields[2]));
    }
    final restoredFog = DcGpuFog()..loadState(reader);
    final fogWriter = StateWriter('dc.gpu.fog.transfer', 1, 0);
    restoredFog.saveState(fogWriter);
    final fogReader =
        StateReader(fogWriter.take(), 'dc.gpu.fog.transfer', 1, 0);
    fog.loadState(fogReader);
    fogReader.end();
    _region = v[1];
    _x = v[2];
    _y = v[3];
    _remaining = v[4];
    _stripLines = v.length >= 13 ? v[9] : 0;
    _stripProduced = v.length >= 13 ? v[10] : -1;
    _stripConsumed = v.length >= 13 ? v[11] : -1;
    _stripWaiting = v.length >= 13 && v[12].bit0;
    _stripWatching = v.length >= 13 && v[12].bit1;
    _stripQueued = v.length >= 13 && v[12].bit2;
    _startQueued = false;
    _lateWrites.clear();
    _holdingRenders = 0;
    _stripScaleRow = v.length >= 14 ? v[13] : -1;
    _scaleSourceEnded = v.length == 14 || (v.length == 15 && v[14].bit0);
    _stripDrainPending = v.length == 14 || (v.length == 15 && v[14].bit1);
    _sortMode = v[5];
    _primitiveOrder = v[6];
    _materialArea = v[7];
    _shadowObject = shadowObject;
    _registers
      ..clear()
      ..addAll(registers);
    _mirrorRegisters();
    _colors.setAll(0, colors);
    _secondary.setAll(0, secondary);
    _secondaryValid.setAll(0, valid);
    _depth.setAll(0, depth);
    _shadowMask = shadow;
    _lastDepth.setAll(0, lastDepth);
    _lastOrder.setAll(0, lastOrder);
    _candidates.setAll(0, candidates);
    _candidatesSet = candidates.any((fragment) => fragment != null);
    // A render in progress records its lists again from the current entry.
    _dropTiles();
    _computing = compute;
    _computeIndex = -1;
    _scalerTiles
      ..clear()
      ..addAll(scalerTiles);
  }

  void reset({bool registers = true}) {
    if (registers) {
      _dropTiles();
    } else {
      settleTiles();
    }
    _startQueued = false;
    _lateWrites.clear();
    _holdingRenders = 0;
    _scaleSourceEnded = _stripDrainPending = false;
    _stripLines = 0;
    _stripScaleRow = -1;
    _stripProduced = _stripConsumed = -1;
    _stripWaiting = _stripWatching = false;
    _stripQueued = false;
    _scalerTiles.clear();
    if (registers) fog.reset();
    _shadowMask.setRange(0, 1024, _zeroBytes);
    _shadowObject = false;
    _materialArea = -1;
    _secondaryValid.setRange(0, 1024, _zeroBytes);
    if (registers) {
      _registers
        ..clear()
        ..addAll(
            {0x7c: 0x7df77, 0x80: 7, 0x98: 0x402000, 0xf4: 0x400, 0x11c: 0xff});
      _mirrorRegisters();
    }
    _remaining = _sortMode = _primitiveOrder = 0;
    _x = _y = -1;
    _computing = null;
    _deferring = false;
  }

  int read(int offset) {
    if (DcGpuFog.handles(offset)) return fog.read(offset);
    if (offset == 0x14) throw const DcUnsupported('STARTRENDER is write-only');
    if (offset < 0x800 && offset & 3 == 0) return _registerWords.getUint32LE(offset);
    return _registers[offset] ?? 0;
  }

  double _cullThreshold = 0.0;

  void _mirrorRegisters() {
    _registerWords.fillRange(0, _registerWords.length, 0);
    for (final MapEntry(:key, :value) in _registers.entries) {
      if (key < 0x800 && key & 3 == 0) _registerWords.setUint32LE(key, value);
    }
    _cullThreshold = _value(_registerWords.getUint32LE(0x78));
  }

  /// STARTRENDER
  void _start() {
    if (busy) {
      throw const DcUnsupported('CORE restart requires a pipeline reset');
    }
    // The next render may read the output of the last as a texture. When the
    // results have not come, it starts after the core has stopped for them.
    if (computeWait != null) {
      _startQueued = _waitRequested = true;
      _holdingRenders = _holdAfterLate;
      _remaining = 2;
      return;
    }
    settleTiles();
    final scale = read(0xf4), factor = scale.mask16;
    if (factor == 0) {
      throw const DcUnsupported('CORE zero vertical scale factor');
    }
    if (scale.bit17 && factor != 2048) {
      throw const DcUnsupported('CORE type-B interlace requires 1/2 scaling');
    }
    if (read(0x84) != 0) {
      throw const DcUnsupported('CORE perpendicular rejection is pending');
    }
    final display = displayReadControl?.call() ?? 0;
    final stripLines =
        display.bit22 ? ((display >> 17).mask5) * 32 : 0;
    if (display.bit22 && stripLines == 0) {
      throw const DcUnsupported('CORE zero strip-buffer size');
    }
    if (stripLines != 0 && read(0x68) & 2047 != 0) {
      throw const DcUnsupported('CORE X-clipped strip output is pending');
    }
    if (read(0x48).mask3 > 6) {
      throw const DcUnsupported('CORE prohibited framebuffer pack mode');
    }
    if (_stripWatching) {
      // Preserve both displayed buffers until the previous frame's last line is captured.
      _stripQueued = _stripWaiting = true;
      _remaining = 2;
      return;
    }
    _region = read(0x2c);
    _tileCount = _hiddenFragments = _shownFragments = 0;
    _stripLines = stripLines;
    _stripProduced = _stripConsumed = -1;
    _stripScaleRow = stripLines != 0 && factor != 1024 ? 0 : -1;
    _scaleSourceEnded = _stripDrainPending = false;
    _stripWaiting = false;
    _stripWatching = stripLines != 0;
    _scalerTiles.clear();
    _x = _y = -1;
    _remaining =
        2; // Functional tile deadline only; not a hardware render latency.
    // The lists are recorded when the first tile is due, so that writes
    // before it take effect as without a program.
    _computing = compute;
    _computeIndex = -1;
  }

  void write(int offset, int value) {
    if (_startQueued || _lateWrites.isNotEmpty) {
      return _lateWrites.add((offset, value));
    }
    if (offset == 0x14) return _start();
    if (busy || (_stripWatching && const [0x4c, 0x60, 0x64].contains(offset))) {
      throw const DcUnsupported('CORE registers changed during rendering');
    }
    if (DcGpuFog.handles(offset)) return fog.write(offset, value);
    final masked = _registers[offset] = value & _registerMask(offset);
    if (offset < 0x800 && offset & 3 == 0) _registerWords.setUint32LE(offset, masked);
    if (offset == 0x78) _cullThreshold = _value(masked);
  }

  static int _registerMask(int offset) => switch (offset) {
        0x20 => 0xf00000,
        0x2c => 0xfffffc,
        0x30 => 0x10101,
        0x48 => 0xffffff,
        0x4c => 0x1ff,
        0x60 || 0x64 => 0x1fffffc,
        0x68 => 0x07ff07ff,
        0x6c => 0x03ff03ff,
        0x74 => 0x1ff,
        0x78 || 0x84 => 0x7fffffff,
        0x80 => 7,
        0x88 => 0xfffffff0,
        0x8c => 0x1fffffff,
        0xe4 => 0x31f1f,
        0xf4 => 0x7ffff,
        0x118 => 0xffff,
        0x11c => 0xff,
        _ => 0xffffffff,
      };

  static final _fBits = Uint32List(1);
  static final _fVal = Float32List.view(_fBits.buffer);

  @pragma('vm:prefer-inline')
  int _word(int address) {
    if (address < 0 || address + 4 > memory.length || address & 3 != 0) {
      throw const DcUnsupported('CORE display-list read outside retail VRAM');
    }
    return _vramU32.getUint32LE(address);
  }

  @pragma('vm:prefer-inline')
  double _value(int bits) {
    _fBits[0] = bits;
    final v = _fVal[0];
    if (!v.isFinite) {
      throw const DcUnsupported('CORE nonfinite parameter');
    }
    return v;
  }

  @pragma('vm:prefer-inline')
  double _number(int address) {
    if (address < 0 || address + 4 > memory.length || address & 3 != 0) {
      throw const DcUnsupported('CORE display-list read outside retail VRAM');
    }
    final v = _vramF32[address >> 2];
    if (!v.isFinite) {
      throw const DcUnsupported('CORE nonfinite parameter');
    }
    return v;
  }

  /// Starts the render that waited for the results of the one before it.
  void _startNow() {
    _startQueued = false;
    _remaining = 0;
    _start();
  }

  /// Starts a queued render for a saved state, which holds no queue. The
  /// late register writes come before it, as they must not be lost.
  void startQueued() {
    if (!_startQueued) return;
    settleTiles();
    _startQueued = false;
    _remaining = 0;
    final writes = [..._lateWrites];
    _lateWrites.clear();
    for (final (offset, value) in writes) {
      if (offset != 0x14) write(offset, value);
    }
    _start();
  }

  void tickMasterClocks(int clocks) {
    if (_startQueued) {
      if (computeWait != null) return;
      _startNow();
    }
    if (!busy || _stripWaiting) return;
    _remaining -= clocks;
    while (_remaining <= 0) {
      try {
        if (_stripDrainPending) {
          if (!_flushVerticalScale(finalSource: _scaleSourceEnded)) {
            _remaining = 2;
            return;
          }
          _stripDrainPending = false;
          if (_scaleSourceEnded) {
            _scaleSourceEnded = false;
            _remaining = 0;
            onNormal(7);
            return;
          }
        }
        final last = _tile();
        if (_stripWaiting) {
          _remaining = 2;
          return;
        }
        if (last) {
          if (_scalerTiles.isNotEmpty) {
            if (_stripLines != 0) {
              _scaleSourceEnded = _stripDrainPending = true;
            }
            if (!_flushVerticalScale()) {
              _remaining = 2;
              return;
            }
          }
          _scaleSourceEnded = _stripDrainPending = false;
          _stripScaleRow = -1;
          _remaining = 0;
          if (_lateWrites.isNotEmpty) _writeLate();
          onNormal(7); // Video/ISP/TSP completion after committed output.
          return;
        }
        _remaining += 2;
      } on DcUnsupported {
        _remaining = 2;
        rethrow;
      }
    }
  }

  /// A modifier list pointer whose first entry is the end of the list holds
  /// no volume. It is returned with the empty-list bit set, so the tile skips
  /// the modifier passes, which would not change a pixel.
  int _nonEmptyModifier(int pointer) {
    if (pointer.bit31) return pointer;
    final first = _word(pointer & 0xfffffc);
    return first >> 29 == 7 && first.bit28
        ? pointer | 0x80000000
        : pointer;
  }

  bool _tile() {
    _primitiveOrder = 0;
    final control = _word(_region);
    final x = (control >> 2).mask6, y = (control >> 8).mask6;
    if (_stripLines != 0) {
      final strip = y * 32 ~/ _stripLines;
      if (read(0xf4) & 0xffff == 1024 && strip > _stripConsumed + 2) {
        _stripWaiting = true;
        return false;
      }
      final xStep = read(0xf4).bit16 ? 2 : 1;
      final lastX = (((read(0x68) >> 16) + 1) * xStep - 1) ~/ 32;
      final ordered = _x < 0
          ? x == 0 && y == 0
          : y == _y
              ? x == _x + 1
              : y == _y + 1 && x == 0 && _x == lastX;
      if (!ordered || x > lastX) {
        throw const DcUnsupported(
            'CORE strip regions must cover consecutive horizontal rows');
      }
    }
    final type2 = read(0x7c).bit21;
    final drawsBackground = !control.bit30;
    if (!drawsBackground && (x != _x || y != _y)) {
      throw const DcUnsupported('CORE retained tile is not the preceding tile');
    }
    var computing = _computing;
    // A program detached before the lists were recorded leaves the render
    // to the CPU.
    if (computing != null &&
        _computeIndex < 0 &&
        !identical(computing, compute)) {
      computing = _computing = null;
    }
    if (_x < 0) {
      RenderMetrics.active?.count(computing == null ? 'softwareRenders' : 'computeRenders');
    }
    var writes = !control.bit28;
    if (computing != null) {
      if (_computeIndex < 0) {
        final metrics = RenderMetrics.active;
        if (metrics == null) {
          _recordRender(computing);
        } else {
          final program = computing;
          metrics.measure('recordRender', () => _recordRender(program));
        }
        _deferRender(computing);
        computing.submit(packControl: _packControl);
      }
      final index = _computeIndex++;
      if (_deferring) {
        computing.check(index);
        if (writes) _deferTile(index | x << 16 | y << 24);
        writes = false;
      } else {
        computing.entry(index, _colors);
      }
    } else {
      _shadeTile(control, x, y, type2);
    }
    if (writes) _writeTile(x * 32, y * 32);
    _x = x;
    _y = y;
    _region += type2 ? 24 : 20;
    if (_stripLines != 0 &&
        read(0xf4) & 0xffff != 1024 &&
        !control.bit31 &&
        ((_word(_region) >> 8).mask6) > y) {
      _stripDrainPending = true;
      if (_flushVerticalScale(finalSource: false)) _stripDrainPending = false;
    }
    if (_stripLines != 0 &&
        read(0xf4) & 0xffff == 1024 &&
        (control.bit31 ||
            ((_word(_region) >> 8).mask6) * 32 ~/ _stripLines >
                y * 32 ~/ _stripLines)) {
      _stripProduced = y * 32 ~/ _stripLines;
    }
    return control.bit31;
  }

  /// Shades the tile of the region entry with [control] into the tile
  /// buffers.
  void _shadeTile(int control, int x, int y, bool type2) {
    final backgroundShadow =
        !control.bit30 && read(0x8c).bit27;
    _shadowMask.setRange(0, 1024, _zeroBytes);
    final drawsBackground = !control.bit30;
    final opaque = _word(_region + 4);
    final opaqueModifier = _nonEmptyModifier(_word(_region + 8));
    final translucent = _word(_region + 12),
        translucentModifier = _nonEmptyModifier(_word(_region + 16));
    final punch = type2 ? _word(_region + 20) : 0x80000000;
    if (!opaqueModifier.bit31) {
      if (drawsBackground) _background(x * 32, y * 32);
      // Resolve visible surface depths first, then shade the same tile with its area mask.
      // This replay is a functional implementation, not the hardware ISP/TSP scheduling.
      final colors = _keptColors..setAll(0, _colors),
          depths = _keptDepth..setAll(0, _depth);
      final secondary = _keptSecondary..setAll(0, _secondary);
      final valid = _keptValid..setAll(0, _secondaryValid);
      Uint8List mask;
      Uint8List? backgroundMask;
      try {
        _opaqueLists(opaque, punch, x * 32, y * 32, depthOnly: true);
        mask = modifier.evaluate(opaqueModifier & 0xfffffc, read(0x20), x * 32,
            y * 32, _depth, read(0x80).bit0 ? 0.5 : 0.0);
        if (backgroundShadow) {
          // Background color can remain visible through a blended foreground surface.
          backgroundMask = modifier.evaluate(
              opaqueModifier & 0xfffffc,
              read(0x20),
              x * 32,
              y * 32,
              depths,
              read(0x80).bit0 ? 0.5 : 0.0);
        }
      } finally {
        _colors.setAll(0, colors);
        _depth.setAll(0, depths);
        _secondary.setAll(0, secondary);
        _secondaryValid.setAll(0, valid);
      }
      if (backgroundMask != null) {
        _shadowMask = backgroundMask;
        _background(x * 32, y * 32);
      }
      _shadowMask = mask;
      _opaqueLists(opaque, punch, x * 32, y * 32);
    } else {
      _opaqueLists(opaque, punch, x * 32, y * 32, background: drawsBackground);
    }
    _shadowMask.setRange(0, 1024, _zeroBytes);
    if (!translucent.bit31) {
      final presort = type2 ? control.bit29 : read(0x98).bit0;
      if (presort) {
        if (!translucentModifier.bit31) {
          throw const DcUnsupported(
              'CORE translucent modifiers require auto-sort');
        }
        _objects(translucent & 0xfffffc, x * 32, y * 32);
      } else {
        _sortedObjects(translucent & 0xfffffc, x * 32, y * 32,
            punch: false,
            modifierList: !translucentModifier.bit31
                ? translucentModifier & 0xfffffc
                : null);
      }
    }
  }

  /// [depthOnly] resolves the opaque list depths without shading it.
  /// [background] draws the background first, shading only the pixels that
  /// the opaque list leaves visible.
  void _opaqueLists(int opaque, int punch, int x, int y,
      {bool depthOnly = false, bool background = false}) {
    final prepass = depthOnly ||
        _tileCount++ & 15 == 0 ||
        _hiddenFragments * 8 > _shownFragments;
    if (!opaque.bit31 && prepass) {
      final order = _primitiveOrder;
      try {
        _visibility = 1;
        if (!depthOnly) {
          // Hidden fragments are shaded for nothing; find the visible ones first.
          _firstShaded.fillRange(0, 1024, -1);
          if (background) {
            _depth.fillRange(0, 1024, _value(read(0x88)));
          } else {
            _savedDepth.setAll(0, _depth);
          }
          _objects(opaque & 0xfffffc, x, y);
          _primitiveOrder = order;
          _visibility = 2;
          if (background) {
            _background(x, y);
          } else {
            _depth.setAll(0, _savedDepth);
          }
        }
        _objects(opaque & 0xfffffc, x, y);
      } finally {
        _visibility = 0;
      }
    } else {
      if (background) _background(x, y);
      if (!opaque.bit31) _objects(opaque & 0xfffffc, x, y);
    }
    if (!punch.bit31) {
      _sortedObjects(punch & 0xfffffc, x, y, punch: true);
    }
  }

  void _sortedObjects(int address, int x, int y,
      {required bool punch, int? modifierList}) {
    if (!punch) {
      // Collected fragments never use the candidate buffer.
      try {
        if (modifierList == null) {
          _sortTranslucent(address, x, y);
        } else {
          _sortModified(address, modifierList, x, y);
        }
      } finally {
        _sortMode = 0;
      }
      return;
    }
    _sortMode = 2;
    try {
      if (_candidatesSet) _candidates.fillRange(0, 1024, null);
      _candidatesSet = false;
      _primitiveOrder = 0;
      _objects(address, x, y);
      if (!_candidatesSet) return;
      // The nearest accepted fragment is already the final opaque result.
      for (var i = 0; i < 1024; i++) {
        final fragment = _candidates[i];
        if (fragment == null) continue;
        // System Architecture §3.4.3: accepted punch-through pixels are opaque.
        _storeColor(
            i,
            _sourceColor(i, fragment.color, fragment.tsp) | 0xff000000,
            fragment.tsp);
        if (fragment.writeDepth) _depth[i] = fragment.depth;
      }
    } finally {
      _sortMode = 0;
      if (_candidatesSet) _candidates.fillRange(0, 1024, null);
      _candidatesSet = false;
    }
  }

  /// Auto-sort without modifiers: rasterize once, then composite each pixel's
  /// fragments in ascending (depth, input order). This gives the same order as
  /// peeling one layer per pass, since depth writes only grow along that order.
  void _sortTranslucent(int address, int x, int y) {
    _sortMode = 3;
    _fragmentHead.setRange(0, 1024, _noFragments);
    _fragmentCount = 0;
    _primitiveOrder = 0;
    _objects(address, x, y);
    if (_fragmentCount == 0) return;
    if (_fragmentSorted.length < _fragmentCount) {
      _fragmentSorted = Int32List(_fragmentNext.length);
    }
    final sorted = _fragmentSorted, depth = _fragmentDepth;
    final order = _fragmentOrder;
    for (var i = 0; i < 1024; i++) {
      final first = _fragmentHead[i];
      if (first < 0) continue;
      if (_fragmentNext[first] < 0) {
        final control = _fragmentControl[first];
        _composite(i, _fragmentColor[first], control);
        if (control.bit0) _depth[i] = depth[first];
        continue;
      }
      var count = 0;
      for (var f = first; f >= 0; f = _fragmentNext[f]) {
        final z = depth[f], o = order[f];
        var j = count++;
        while (j > 0) {
          final g = sorted[j - 1], zg = depth[g];
          if (zg < z || (zg == z && order[g] < o)) break;
          sorted[j] = g;
          j--;
        }
        sorted[j] = f;
      }
      for (var k = 0; k < count; k++) {
        final f = sorted[k];
        final control = _fragmentControl[f];
        _composite(i, _fragmentColor[f], control);
        if (control.bit0) _depth[i] = depth[f];
      }
    }
  }

  /// Auto-sort with modifiers: rasterize once, keeping both modifier areas of
  /// the fragments that depend on them, then composite one layer of each
  /// pixel at a time in ascending (depth, input order). The volumes are
  /// tested against the depths of each layer, as peeling one layer per pass
  /// does.
  void _sortModified(int address, int modifierList, int x, int y) {
    _sortMode = 4;
    _fragmentHead.setRange(0, 1024, _noFragments);
    _fragmentCount = 0;
    _primitiveOrder = 0;
    _objects(address, x, y);
    _shadowMask.setRange(0, 1024, _zeroBytes);
    if (_fragmentCount == 0) return;
    if (_fragmentSorted.length < _fragmentCount) {
      _fragmentSorted = Int32List(_fragmentNext.length);
    }
    final sorted = _fragmentSorted, depth = _fragmentDepth;
    final order = _fragmentOrder;
    // The sorted fragments of pixel i run from start[i] to end[i].
    final start = _layerStart, end = _layerEnd;
    var next = 0;
    for (var i = 0; i < 1024; i++) {
      final first = start[i] = next;
      for (var f = _fragmentHead[i]; f >= 0; f = _fragmentNext[f]) {
        final z = depth[f], o = order[f];
        var j = next++;
        while (j > first) {
          final g = sorted[j - 1], zg = depth[g];
          if (zg < z || (zg == z && order[g] < o)) break;
          sorted[j] = g;
          j--;
        }
        sorted[j] = f;
      }
      end[i] = next;
    }
    final surfaces = _layerDepth, active = _layerActive;
    final sampleOffset = read(0x80).bit0 ? 0.5 : 0.0;
    for (;;) {
      var any = false;
      for (var i = 0; i < 1024; i++) {
        if (start[i] < end[i]) {
          surfaces[i] = depth[sorted[start[i]]];
          active[i] = 1;
          any = true;
        } else {
          surfaces[i] = 0;
          active[i] = 0;
        }
      }
      if (!any) break;
      final mask = modifier.evaluate(
          modifierList, read(0x20), x, y, surfaces, sampleOffset,
          active: active);
      for (var i = 0; i < 1024; i++) {
        var k = start[i];
        if (k == end[i]) continue;
        // One layer holds the fragments of one primitive at one depth.
        final first = sorted[k], z = depth[first], o = order[first];
        var chosen = -1;
        for (; k < end[i]; k++) {
          final f = sorted[k];
          if (depth[f] != z || order[f] != o) break;
          final area = (_fragmentControl[f] >> 1).mask2;
          if (chosen < 0 && (area == 0 || area == mask[i] + 1)) chosen = f;
        }
        start[i] = k;
        if (chosen < 0) continue;
        final control = _fragmentControl[chosen];
        _composite(i, _fragmentColor[chosen], control);
        if (control.bit0) _depth[i] = z;
      }
    }
  }

  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void _addFragment(
      int index, double z, int color, int tsp, bool writeDepth, int order,
      [int area = -1]) {
    final f = _fragmentCount++;
    if (f == _fragmentNext.length) _growFragments();
    _fragmentNext[f] = _fragmentHead[index];
    _fragmentHead[index] = f;
    _fragmentOrder[f] = order;
    _fragmentColor[f] = color;
    _fragmentControl[f] =
        (tsp & 0xff000000) | ((area + 1) << 1) | (writeDepth ? 1 : 0);
    _fragmentDepth[f] = z;
  }

  void _growFragments() {
    final size = _fragmentNext.length * 2;
    _fragmentNext = Int32List(size)..setAll(0, _fragmentNext);
    _fragmentOrder = Int32List(size)..setAll(0, _fragmentOrder);
    _fragmentColor = Uint32List(size)..setAll(0, _fragmentColor);
    _fragmentControl = Uint32List(size)..setAll(0, _fragmentControl);
    _fragmentDepth = Float64List(size)..setAll(0, _fragmentDepth);
  }

  final _textureCaches = <int, DcTextureCache>{};
  int _textureCacheTexels = 0;

  /// Builds a texture view with decoded texels shared across tiles and frames.
  /// The cache is revalidated against VRAM page stamps and the palette version.
  /// The views [_cachedTexture] returned by TCW and TSP, while neither
  /// VRAM, the palette nor the texture control register has changed.
  final _textureViews = <int, DcGpuTexture>{};
  int _viewsClock = -1, _viewsPalette = -1, _viewsControl = -1;

  DcGpuTexture _cachedTexture(int tcw, int tsp) {
    final control = read(0xe4);
    final recording = _recording;
    if (recording != null) {
      return recording.view(memory, palette, tcw, tsp, control);
    }
    if (_viewsClock != _pages.clock ||
        _viewsPalette != palette.version ||
        _viewsControl != control) {
      _textureViews.clear();
      _viewsClock = _pages.clock;
      _viewsPalette = palette.version;
      _viewsControl = control;
    }
    final key = (tcw.mask32) | ((tsp.mask32) << 32);
    return _textureViews[key] ??= _newTextureView(tcw, tsp, control);
  }

  DcGpuTexture _newTextureView(int tcw, int tsp, int control) {
    final texture = DcGpuTexture(memory,
        tcw: tcw, tsp: tsp, control: control, palette: palette);
    // Bump texels depend on per-pixel parameters and are not cached.
    if (texture.format == 4) return texture;
    final width = texture.width, height = texture.height;
    final levels = texture.mipMapped ? texture.maxLevel + 1 : 1;
    final offsets = Uint32List(levels);
    var size = 0;
    for (var level = 0; level < levels; level++) {
      offsets[level] = size;
      final w = width >> level, h = height >> level;
      size += (w < 1 ? 1 : w) * (h < 1 ? 1 : h);
    }
    if (size > 1 << 20) return texture;
    final key =
        (tcw.mask32) | ((tsp.mask6) << 32) | ((control.mask5) << 38);
    var cache = _textureCaches[key];
    if (cache == null) {
      // At most 128 caches and 8M texels, or 64 MiB of texels and stamps.
      if (_textureCaches.length >= 128 ||
          _textureCacheTexels + size > 1 << 23) {
        _textureCaches.clear();
        _textureCacheTexels = 0;
        // The views hold caches that are no longer kept.
        _textureViews.clear();
      }
      cache = _textureCaches[key] = DcTextureCache(size, offsets);
      _textureCacheTexels += size;
    }
    // A byte span in the 64-bit texture space, mapped to both
    // storage banks. Texels past the end of VRAM are never read.
    final base = texture.base;
    final format = texture.format;
    // VQ indices cover 2x2 texels, or 4x4 and 4x2 for 4 and 8 bpp palettes.
    final bytes = texture.compressed
        ? 0x808 + (size >> (format == 5 ? 4 : (format == 6 ? 3 : 2)))
        : 8 + (format == 5 ? size >> 1 : (format == 6 ? size : size * 2));
    final end = math.min(base + bytes, memory.length);
    final low = (base >> 1) & 0x3ffffc, high = ((end - 1) >> 1) + 4;
    final written = high > low
        ? math.max(_pages.newest(low, high),
            _pages.newest(low + 0x400000, high + 0x400000))
        : _pages.clock;
    // Only indexed textures depend on the palette entries they select.
    final paletteVersion = texture.format == 5 || texture.format == 6
        ? palette.versionOf(texture.selector, texture.format == 5 ? 16 : 256)
        : 0;
    texture.cache = cache;
    if (cache.paletteVersion != paletteVersion) {
      cache.invalidate();
    } else if (written > cache.checked) {
      if (texture.partialInvalidation && high > low) {
        // Drop only texels in the 8 KiB spans of written pages.
        for (var span = base & ~8191; span < end; span += 8192) {
          final page = (span >> 1) & 0x3ff000;
          if (_pages.at(page) > cache.checked ||
              _pages.at(page + 0x400000) > cache.checked) {
            texture.invalidateSpan(span, span + 8192);
          }
        }
      } else {
        cache.invalidate();
      }
    }
    cache.checked = _pages.clock;
    cache.paletteVersion = paletteVersion;
    return texture;
  }

  void _objects(int address, int x, int y) {
    // Addresses only repeat through a link, so tracking links finds every cycle.
    Set<int>? links;
    for (;; address += 4) {
      final pointer = _word(address);
      if (pointer >> 29 == 7) {
        if (pointer.bit28) return;
        if (!(links ??= <int>{}).add(address)) {
          throw const DcUnsupported('CORE cyclic object list');
        }
        address = (pointer & 0xfffffc) - 4;
        continue;
      }
      final kind = !pointer.bit31 ? 0 : pointer >> 29;
      if (kind != 0 && kind != 4 && kind != 5) {
        throw const DcUnsupported('CORE prohibited object pointer');
      }
      var parameter = read(0x20) + ((pointer & 0x1fffff) * 4);
      final count = kind == 0 ? 1 : ((pointer >> 25).mask4) + 1;
      for (var i = 0; i < count; i++) {
        parameter = _drawObject(parameter, pointer, x, y, kind);
      }
    }
  }

  int _drawObject(int parameter, int pointer, int x, int y, int kind) {
    final isp = _word(parameter);
    _shadowObject = pointer.bit24;
    final twoVolumes = _shadowObject && !read(0x74).bit8;
    final textured = isp.bit25;
    final hasOffset = textured && isp.bit24;
    final attributes = 1 +
        (textured ? (isp.bit22 ? 1 : 2) + (hasOffset ? 1 : 0) : 0);
    if (((pointer >> 21).mask3) != attributes) {
      throw DcUnsupported('CORE object skip does not match its parameters '
          '(pointer=${pointer.hex}, ISP=${isp.hex}, '
          'parameter=${parameter.hex})');
    }
    final stride = 3 + attributes * (twoVolumes ? 2 : 1);
    final header = twoVolumes ? 5 : 3;
    if (twoVolumes) {
      final previousArea = _materialArea, order = _primitiveOrder;
      try {
        _materialArea = 0;
        _drawMaterial(parameter, pointer, x, y, kind, isp, attributes,
            stride, header, 0);
        final nextOrder = _primitiveOrder;
        _primitiveOrder = order;
        _materialArea = 1;
        _drawMaterial(parameter, pointer, x, y, kind, isp, attributes,
            stride, header, 1);
        // The two materials belong to one primitive, including auto-sort tie ordering.
        _primitiveOrder = nextOrder;
      } finally {
        _materialArea = previousArea;
      }
    } else if (_sortMode == 4 && _shadowObject) {
      // The intensity shadow of a collected fragment depends on the layer's
      // modifier area, so the object is collected for both areas.
      final order = _primitiveOrder;
      try {
        _shadowArea = 0;
        _drawMaterial(parameter, pointer, x, y, kind, isp, attributes,
            stride, header, 0);
        final nextOrder = _primitiveOrder;
        _primitiveOrder = order;
        _shadowArea = 1;
        _drawMaterial(parameter, pointer, x, y, kind, isp, attributes,
            stride, header, 0);
        _primitiveOrder = nextOrder;
      } finally {
        _shadowArea = -1;
      }
    } else {
      _drawMaterial(parameter, pointer, x, y, kind, isp, attributes,
          stride, header, 0);
    }
    return kind == 4
        ? parameter + (header + 3 * stride) * 4
        : kind == 5
            ? parameter + (header + 4 * stride) * 4
            : parameter;
  }

  void _drawMaterial(int parameter, int pointer, int x, int y, int kind,
      int isp, int attributes, int stride, int header, int slot) {
    final textured = isp.bit25;
    final hasOffset = textured && isp.bit24;
    final tsp = _word(parameter + 4 + slot * 8);
    final sourceSecondary = tsp.bit25;
    final texture = textured && !sourceSecondary
        ? _cachedTexture(_word(parameter + 8 + slot * 8), tsp)
        : null;
    if (texture?.format == 4 && (!hasOffset || isp.bit23)) {
      throw const DcUnsupported(
          'CORE bump mapping requires offset parameters and flat shading');
    }
    if (_sortMode == 2 && texture?.trilinear == true) {
      throw const DcUnsupported('CORE trilinear punch-through is prohibited');
    }
    final first = parameter + header * 4, step = stride * 4;
    final attributeOffset = slot * attributes * 4;
    final pool = _stripPool;
    if (kind == 4 || kind == 5) {
      _readVertexInto(pool[0], first, isp,
          attributeOffset: attributeOffset, ignoreShading: sourceSecondary);
      _readVertexInto(pool[1], first + step, isp,
          attributeOffset: attributeOffset, ignoreShading: sourceSecondary);
      _readVertexInto(pool[2], first + 2 * step, isp,
          attributeOffset: attributeOffset, ignoreShading: sourceSecondary);
      if (kind == 4) {
        final corners = _stripCorners;
        corners[0] = pool[0];
        corners[1] = pool[1];
        corners[2] = pool[2];
        _triangle(corners, isp, tsp, texture, x, y);
        return;
      }
      final fourth = first + 3 * step;
      // Only X/Y of D are defined; both materials derive their attributes from ABC.
      pool[3]
        ..x = _number(fourth)
        ..y = _number(fourth + 4)
        ..z = 0
        ..u = 0
        ..v = 0
        ..color = 0
        ..offsetColor = 0;
      final quad = _quadCorners;
      quad[0] = pool[0];
      quad[1] = pool[1];
      quad[2] = pool[2];
      quad[3] = pool[3];
      _quad(quad, isp, tsp, texture, x, y);
      return;
    }
    // Each vertex of the strip is read once, when a triangle first needs it.
    var loaded = 0;
    final mask = (pointer >> 25).mask6;
    final corners = _stripCorners;
    for (var triangle = 0; triangle < 6; triangle++) {
      if (mask & (1 << (5 - triangle)) == 0) continue;
      for (var i = 0; i < 3; i++) {
        final k = triangle + i;
        final bit = 1 << k;
        if (loaded & bit == 0) {
          loaded |= bit;
          _readVertexInto(pool[k], first + k * step, isp,
              attributeOffset: attributeOffset,
              ignoreShading: sourceSecondary);
        }
        corners[i] = pool[k];
      }
      if (triangle.isOdd) {
        final a = corners[0];
        corners[0] = corners[1];
        corners[1] = a;
      }
      _triangle(corners, isp, tsp, texture, x, y);
    }
  }

  void _readVertexInto(_Vertex dst, int address, int isp,
      {bool ignoreShading = false, int attributeOffset = 0}) {
    dst.x = _number(address);
    dst.y = _number(address + 4);
    dst.z = _number(address + 8);
    if (ignoreShading) {
      dst.u = 0.0;
      dst.v = 0.0;
      dst.color = 0;
      dst.offsetColor = 0;
      return;
    }
    var cursor = address + 12 + attributeOffset;
    var u = 0.0, v = 0.0;
    final textured = isp.bit25;
    if (textured) {
      if (isp.bit22) {
        final uv = _word(cursor);
        u = _value(uv & 0xffff0000);
        v = _value((uv.mask16) << 16);
        cursor += 4;
      } else {
        u = _number(cursor);
        v = _number(cursor + 4);
        cursor += 8;
      }
    }
    dst.u = u;
    dst.v = v;
    dst.color = _word(cursor);
    dst.offsetColor = textured && isp.bit24 ? _word(cursor + 4) : 0;
  }

  _Vertex _vertex(int address, int isp,
      {bool ignoreShading = false, int attributeOffset = 0}) {
    final dst = _Vertex(0, 0, 0, 0);
    _readVertexInto(dst, address, isp,
        ignoreShading: ignoreShading, attributeOffset: attributeOffset);
    return dst;
  }

  double _edge(_Vertex a, _Vertex b, double x, double y) =>
      (b.x - a.x) * (y - a.y) - (b.y - a.y) * (x - a.x);

  bool _topLeft(_Vertex a, _Vertex b) => b.y < a.y || (b.y == a.y && b.x > a.x);

  bool _culled(double area, int isp) {
    final cull = (isp >> 27).mask2;
    return area == 0 ||
        (cull != 0 && area.abs() < _cullThreshold) ||
        (cull == 2 && area < 0) ||
        (cull == 3 && area > 0);
  }

  void _quad(List<_Vertex> vertices, int isp, int tsp, DcGpuTexture? texture,
      int x, int y) {
    final a = vertices[0], b = vertices[1], c = vertices[2], d = vertices[3];
    final area = _edge(a, b, c.x, c.y);
    if (_culled(area, isp)) return;
    for (var i = 1; i < 4; i++) {
      final e = vertices[i],
          f = vertices[(i + 1).mask2],
          g = vertices[(i + 2).mask2];
      if (_edge(e, f, g.x, g.y) * area.sign < 0) {
        throw const DcUnsupported(
            'CORE concave or crossed quad needs hardware validation');
      }
    }
    final plane = [a, b, c];
    _triangle(plane, isp, tsp, texture, x, y, plane: plane);
    _triangle([a, c, d], isp, tsp, texture, x, y, plane: plane);
  }

  void _background(int x, int y) {
    final tag = read(0x8c), skip = (tag >> 24).mask3;
    final shadow = tag.bit27;
    final twoVolumes = shadow && !read(0x74).bit8;
    final parameter = read(0x20) + (((tag >> 3) & 0x1fffff) * 4);
    final isp = _word(parameter);
    final textured = isp.bit25, gouraud = isp.bit23;
    final expected = 1 +
        (textured ? (isp.bit22 ? 1 : 2) : 0) +
        (textured && isp.bit24 ? 1 : 0);
    if (skip != expected) {
      throw const DcUnsupported(
          'CORE background vertex stride does not match its format');
    }
    final depth = _value(read(0x88));
    if (!depth.isFinite) {
      throw const DcUnsupported('CORE nonfinite background depth');
    }
    final header = twoVolumes ? 5 : 3;
    final stride = 3 + skip * (twoVolumes ? 2 : 1);
    _shadowObject = shadow;
    final recording = _recording;
    if (recording == null) {
      _secondaryValid.setRange(0, 1024, _zeroBytes);
      for (var i = 0; i < 1024; i++) {
        _depth[i] = depth;
      }
      // Primary pixels not initialized by the background are provisionally transparent black.
      // The physical initial contents when only the secondary buffer is written are unknown.
      _colors.setRange(0, 1024, _zeroWords);
    }

    void material(int slot) {
      final tsp = _word(parameter + 4 + slot * 8);
      if (tsp.bit25) {
        throw const DcUnsupported(
            'CORE background secondary source is uninitialized');
      }
      if (!textured && !gouraud) {
        final vertex = (tag.mask3) + 2;
        var color =
            _word(parameter + (header + vertex * stride + 3 + slot * skip) * 4);
        var shaded = shadow && !twoVolumes ? _shadowColor(color) : color;
        if (!tsp.bit20) {
          color |= 0xff000000;
          shaded |= 0xff000000;
        }
        color = fog.apply(color, depth, 0, tsp, hasOffset: false);
        if (shadow && !twoVolumes) {
          shaded = fog.apply(shaded, depth, 0, tsp, hasOffset: false);
        }
        if (recording != null) {
          recording.flatBackground(color, shaded, tsp,
              area: twoVolumes ? slot : -1, shadow: shadow);
          return;
        }
        if (!shadow && !tsp.bit24) {
          for (var i = 0; i < 1024; i++) {
            _colors[i] = color;
          }
          return;
        }
        for (var i = 0; i < 1024; i++) {
          if (twoVolumes && _shadowMask[i] != slot) continue;
          _storeColor(
              i,
              shadow && !twoVolumes && _shadowMask[i] != 0 ? shaded : color,
              tsp);
        }
        return;
      }
      final vertices = [
        for (var i = 0; i < 3; i++)
          _vertex(parameter + (header + ((tag.mask3) + i) * stride) * 4, isp,
              attributeOffset: slot * skip * 4)
      ];
      final area =
          _edge(vertices[0], vertices[1], vertices[2].x, vertices[2].y);
      if (!area.isFinite || area == 0) {
        throw const DcUnsupported(
            'CORE background shading plane is degenerate');
      }
      final texture = textured
          ? _cachedTexture(_word(parameter + 8 + slot * 8), tsp)
          : null;
      if (texture?.format == 4 && (!isp.bit24 || gouraud)) {
        throw const DcUnsupported(
            'CORE background bump requires offset and flat shading');
      }
      final coverage = [
        _Vertex(x - 1.0, y - 1.0, depth, 0),
        _Vertex(x + 65.0, y - 1.0, depth, 0),
        _Vertex(x - 1.0, y + 65.0, depth, 0)
      ];
      _triangle(coverage, isp, tsp, texture, x, y,
          plane: vertices, backgroundDepth: depth);
    }

    final previousArea = _materialArea;
    try {
      if (twoVolumes) {
        _materialArea = 0;
        material(0);
        _materialArea = 1;
        material(1);
      } else {
        _materialArea = -1;
        material(0);
      }
    } finally {
      _materialArea = previousArea;
    }
  }

  static int _tileFloor(double value) =>
      value <= 0 ? 0 : (value >= 32 ? 32 : value.floor());

  static int _tileCeiling(double value) =>
      value < 0 ? 0 : (value >= 31 ? 32 : value.ceil() + 1);

  /// The sum of `w * z` over the three vertices, in vertex order.
  static double _dot(
          double w0, double w1, double w2, double z0, double z1, double z2) =>
      0.0 + w0 * z0 + w1 * z1 + w2 * z2;

  /// The sum of `w * z * q` over the three vertices, in vertex order.
  static double _dotOf(double w0, double w1, double w2, double z0, double z1,
          double z2, double q0, double q1, double q2) =>
      0.0 + w0 * z0 * q0 + w1 * z1 * q1 + w2 * z2 * q2;

  @pragma('vm:unsafe:no-bounds-checks')
  void _triangle(List<_Vertex> vertices, int isp, int tsp,
      DcGpuTexture? texture, int originX, int originY,
      {List<_Vertex>? plane, double? backgroundDepth}) {
    // Keep the per-pixel depth unboxed: never merge it with a nullable double.
    final background = backgroundDepth != null;
    final backgroundZ = backgroundDepth ?? 0.0;
    final order = background ? -1 : _primitiveOrder++;
    var a = vertices[0], b = vertices[1];
    final c = vertices[2];
    var area = _edge(a, b, c.x, c.y);
    if (plane == null ? _culled(area, isp) : area == 0) return;
    if (area < 0) {
      final first = a;
      a = b;
      b = first;
      area = -area;
    }
    if (!area.isFinite) {
      throw const DcUnsupported('CORE raster determinant overflow');
    }
    final sa = plane?[0] ?? a, sb = plane?[1] ?? b, sc = plane?[2] ?? c;
    final shadeArea = plane == null ? area : _edge(sa, sb, sc.x, sc.y);
    Float64List? mipNumerators;
    if (texture?.mipMapped == true) {
      final dx0 = (sb.y - sc.y) / shadeArea,
          dx1 = (sc.y - sa.y) / shadeArea,
          dx2 = (sa.y - sb.y) / shadeArea;
      final dy0 = (sc.x - sb.x) / shadeArea,
          dy1 = (sa.x - sc.x) / shadeArea,
          dy2 = (sb.x - sa.x) / shadeArea;
      final o0 = _edge(sb, sc, 0, 0) / shadeArea,
          o1 = _edge(sc, sa, 0, 0) / shadeArea,
          o2 = _edge(sa, sb, 0, 0) / shadeArea;
      final za = sa.z, zb = sb.z, zc = sc.z;
      final ua = sa.u, ub = sb.u, uc = sc.u;
      final va = sa.v, vb = sb.v, vc = sc.v;
      final reference = plane?[0] ?? vertices[0];
      final precise = isp.bit20;
      final rz = precise ? reference.z : _dot(o0, o1, o2, za, zb, zc);
      final ru = precise
          ? reference.u * reference.z
          : _dotOf(o0, o1, o2, za, zb, zc, ua, ub, uc);
      final rv = precise
          ? reference.v * reference.z
          : _dotOf(o0, o1, o2, za, zb, zc, va, vb, vc);
      final dxz = _dot(dx0, dx1, dx2, za, zb, zc),
          dyz = _dot(dy0, dy1, dy2, za, zb, zc);
      // Dcalc=0 uses constants at the screen origin; Dcalc=1 uses the original first vertex.
      mipNumerators = _mipNumerators
        ..[0] = _dotOf(dx0, dx1, dx2, za, zb, zc, ua, ub, uc) * rz - dxz * ru
        ..[1] = _dotOf(dx0, dx1, dx2, za, zb, zc, va, vb, vc) * rz - dxz * rv
        ..[2] = _dotOf(dy0, dy1, dy2, za, zb, zc, ua, ub, uc) * rz - dyz * ru
        ..[3] = _dotOf(dy0, dy1, dy2, za, zb, zc, va, vb, vc) * rz - dyz * rv;
    }
    final recording = _recording;
    if (recording != null) {
      _recordTriangle(recording, a, b, c, sa, sb, sc, shadeArea, isp, tsp,
          texture, mipNumerators, order, plane != null, backgroundDepth,
          originX, originY);
      return;
    }
    final control = read(0x80);
    final offset = control.bit0 ? 0.5 : 0.0;
    final pixelOffset = control.bit1 ? 0.5 : 0.0;
    final texOffset = control.bit2 ? 0.5 : 0.0;
    final samePosition = offset == pixelOffset;
    final shadowIntensity = read(0x74).bit8;
    final alphaReference = _sortMode == 2 ? read(0x11c) : 0;
    final gouraud = isp.bit23;
    final tl0 = _topLeft(b, c), tl1 = _topLeft(c, a), tl2 = _topLeft(a, b);
    final minX = (a.x < b.x ? a.x : b.x) < c.x ? (a.x < b.x ? a.x : b.x) : c.x;
    final maxX = (a.x > b.x ? a.x : b.x) > c.x ? (a.x > b.x ? a.x : b.x) : c.x;
    final minY = (a.y < b.y ? a.y : b.y) < c.y ? (a.y < b.y ? a.y : b.y) : c.y;
    final maxY = (a.y > b.y ? a.y : b.y) > c.y ? (a.y > b.y ? a.y : b.y) : c.y;
    // Keep conservative endpoint pixels; edge tests still decide coverage.
    final left = _tileFloor(minX - originX - offset);
    final right = _tileCeiling(maxX - originX - offset);
    final top = _tileFloor(minY - originY - offset);
    final bottom = _tileCeiling(maxY - originY - offset);
    final inverseArea = 1 / area, inverseShade = 1 / shadeArea;
    // Shading-plane weights as linear functions of the sample position.
    final ax = (sb.y - sc.y) * inverseShade,
        ay = (sc.x - sb.x) * inverseShade,
        a0 = ((sc.y - sb.y) * sb.x - (sc.x - sb.x) * sb.y) * inverseShade;
    final bx = (sc.y - sa.y) * inverseShade,
        by = (sa.x - sc.x) * inverseShade,
        b0 = ((sa.y - sc.y) * sc.x - (sa.x - sc.x) * sc.y) * inverseShade;
    final cx = (sa.y - sb.y) * inverseShade,
        cy = (sb.x - sa.x) * inverseShade,
        c0 = ((sb.y - sa.y) * sa.x - (sb.x - sa.x) * sa.y) * inverseShade;
    final za = sa.z, zb = sb.z, zc = sc.z;
    final uza = sa.u * za, uzb = sb.u * zb, uzc = sc.u * zc;
    final vza = sa.v * za, vzb = sb.v * zb, vzc = sc.v * zc;
    final sameTexture = texOffset == pixelOffset;
    // Edge-function factors, evaluated in the same order as [_edge].
    final e0x = c.x - b.x, e0y = c.y - b.y;
    final e1x = a.x - c.x, e1y = a.y - c.y;
    final e2x = b.x - a.x, e2y = b.y - a.y;
    // Untextured fragments with equal vertex colors, no shadow and
    // depth-independent fog all share one color.
    final fogMode = (tsp >> 22).mask2;
    final flat = texture == null &&
        !(_shadowObject && shadowIntensity) &&
        (fogMode == 1 || fogMode == 2) &&
        (tsp.bit25 ||
            !gouraud ||
            (sa.color == sb.color &&
                sb.color == sc.color &&
                sa.offsetColor == sb.offsetColor &&
                sb.offsetColor == sc.offsetColor));
    var flatColor = 0;
    // Opaque bilinear fragments sampled and shaded where they are rasterized.
    final quick = texture != null &&
        texture.plainBilinear &&
        plane == null &&
        !background &&
        samePosition &&
        sameTexture &&
        _sortMode == 0 &&
        !tsp.bit25 &&
        !(_shadowObject && shadowIntensity);
    final quickFog = (tsp >> 22) & 3 != 2 || tsp.bit21;
    final replace = tsp & 0xff000000 == 0x20000000;
    final sameColors =
        !gouraud || (sa.color == sb.color && sb.color == sc.color);
    final sameOffsets = !gouraud ||
        (sa.offsetColor == sb.offsetColor && sb.offsetColor == sc.offsetColor);
    final opaqueAlpha = !tsp.bit20 ? 0xff000000 : 0;
    if (flat && !tsp.bit25) {
      flatColor = sc.color;
      if (!tsp.bit20) flatColor |= 0xff000000;
      flatColor =
          fog.apply(flatColor, 0, sc.offsetColor, tsp, hasOffset: false);
    }
    if (background && flat && _visibility == 0 && _materialArea < 0) {
      // The background coverage triangle contains the whole tile.
      if (tsp.bit24) {
        _secondary.fill(0, 1024, flatColor);
        _secondaryValid.fillRange(0, 1024, 1);
      } else {
        _colors.fill(0, 1024, flatColor);
      }
      return;
    }
    // The common case of [quick] with loop-invariant tests hoisted.
    // The second visibility pass shades the fragments that are not hidden by
    // a later one, in the same rows.
    final shadePass = _visibility == 2;
    final quickRows = quick &&
        _materialArea < 0 &&
        (_visibility == 0 || shadePass);
    // Sorted translucent fragments of a cached bilinear or point-sampled
    // texture, shaded where they are rasterized.
    final sortedRows = texture != null &&
        plane == null &&
        !background &&
        samePosition &&
        sameTexture &&
        _sortMode >= 3 &&
        !tsp.bit25 &&
        !(_shadowObject && shadowIntensity) &&
        _materialArea < 0 &&
        _visibility == 0 &&
        (texture.plainBilinear || texture.mipBilinear || texture.plainPoint);
    final pointRows = sortedRows && texture.plainPoint;
    // Opaque fragments of a cached bilinear MIP-mapped texture, in both
    // passes that shade. They take the arithmetic of the general loop below.
    final mipRows = texture != null &&
        texture.mipBilinear &&
        plane == null &&
        !background &&
        samePosition &&
        sameTexture &&
        _sortMode == 0 &&
        !tsp.bit25 &&
        !(_shadowObject && shadowIntensity) &&
        _materialArea < 0 &&
        (_visibility == 0 || _visibility == 2);
    final compare = isp >> 29, writeDepth = !isp.bit26;
    final quickColor = sc.color | opaqueAlpha, quickOffset = sc.offsetColor;
    final shadeMode = (tsp >> 6).mask2, quickGray = quickColor.mask8;
    // Gouraud colors of the quick rows are interpolated per fragment.
    final varying = !(sameColors && sameOffsets);
    final gray = !varying &&
        (shadeMode == 1 || shadeMode == 3 && quickColor >>> 24 == 255) &&
            quickColor & 0xffffff == quickGray * 0x10101;
    final ignoredAlpha = tsp.bit19 ? 0xff000000 : 0;
    final grayRows = gray && replace && !quickFog;
    final offsetLanes = DcGpuTexture.toLanes(quickOffset.mask24);
    final fogOffset = isp.bit24;
    final vbx = b.x, vcx = c.x, vax = a.x;
    final depthBuffer = _depth, colorBuffer = _colors;
    if (quickRows) texture.decodeAll();
    final dz = -(za * e0y + zb * e1y + zc * e2y) * inverseArea,
        duz = -(uza * e0y + uzb * e1y + uzc * e2y) * inverseArea,
        dvz = -(vza * e0y + vzb * e1y + vzc * e2y) * inverseArea;
    // With one depth, texel positions step linearly in 16.16 fixed point.
    final uScale = quickRows ? 65536 * texture.width / za : 0.0,
        vScale = quickRows ? 65536 * texture.height / za : 0.0;
    final affine = quickRows &&
        za == zb &&
        zb == zc &&
        (duz * uScale).abs() < 1 << 40 &&
        (dvz * vScale).abs() < 1 << 40;
    final dsu = affine ? (duz * uScale).toInt() : 0,
        dsv = affine ? (dvz * vScale).toInt() : 0;
    // Opaque-pass fragments of one flat color: no texture, shadow, sorting or
    // visibility pass. The compare modes are masks of less (1), equal (2) and
    // greater (4), which is the ISP depth mode itself.
    final flatRows = flat &&
        texture == null &&
        plane == null &&
        !background &&
        _sortMode == 0 &&
        _materialArea < 0 &&
        _visibility == 0 &&
        !tsp.bit25;
    final flatReplace = replace && !tsp.bit24;
    // The first visibility pass only records depths and the replacing
    // fragments that hide earlier ones; every fragment counts as hidden.
    final visibilityRows = plane == null &&
        !background &&
        _sortMode == 0 &&
        _materialArea < 0 &&
        _visibility == 1;
    // The x step of each edge per row, divided once per triangle; the
    // rounding stays well inside the margin of the row narrowing.
    final step0 = b.y == c.y ? 0.0 : (c.x - b.x) / (c.y - b.y),
        step1 = c.y == a.y ? 0.0 : (a.x - c.x) / (a.y - c.y),
        step2 = a.y == b.y ? 0.0 : (b.x - a.x) / (b.y - a.y);
    // Without one depth no row steps in fixed point, so every row of a
    // replacing texture takes [_perspectiveRow].
    if (sortedRows) {
      _sortedRows(texture, top, bottom, left, right, originX, originY, offset,
          a, b, c, step0, step1, step2, e0x, e1x, e2x, e0y, e1y, e2y, tl0,
          tl1, tl2, za, zb, zc, uza, uzb, uzc, vza, vzb, vzc, inverseArea, dz,
          duz, dvz, gouraud, sameColors, sameOffsets, sa, sb, sc, opaqueAlpha,
          mipNumerators, pointRows, tsp, fogOffset, writeDepth, order);
      return;
    }
    if (flatRows) {
      _flatRows(top, bottom, left, right, originX, originY, offset, a, b, c,
          step0, step1, step2, e0x, e1x, e2x, e0y, e1y, e2y, tl0, tl1, tl2,
          za, zb, zc, inverseArea, compare, writeDepth, flatReplace,
          flatColor, tsp);
      return;
    }
    if (quickRows && !affine && replace && !shadePass) {
      _perspectiveRows(texture, top, bottom, left, right, originX, originY,
          offset, a, b, c, step0, step1, step2, e0x, e1x, e2x, e0y, e1y, e2y,
          tl0, tl1, tl2, za, zb, zc, uza, uzb, uzc, vza, vzb, vzc,
          inverseArea, dz, duz, dvz, compare, writeDepth, varying,
          sameColors ? null : sa, sameOffsets ? null : sa, sb, sc,
          quickColor, quickOffset, opaqueAlpha, gray ? quickGray : -1,
          ignoredAlpha, tsp, quickFog, fogOffset);
      return;
    }
    for (var y = top; y < bottom; y++) {
      // Narrow the row to the columns each edge can accept, with a one-pixel
      // margin; the exact edge tests below still decide coverage.
      final rowY = originY + y + offset, base = originX + offset;
      var rowLeft = left, rowRight = right;
      for (var edge = 0; edge < 3; edge++) {
        final p = edge == 0 ? b : (edge == 1 ? c : a);
        final q = edge == 0 ? c : (edge == 1 ? a : b);
        final slope = q.y - p.y;
        if (slope == 0) continue;
        final step = edge == 0 ? step0 : (edge == 1 ? step1 : step2);
        final limit = p.x + step * (rowY - p.y) - base;
        if (slope > 0) {
          final bound = limit + 2;
          if (bound < rowRight) {
            rowRight = bound < rowLeft ? rowLeft : bound.toInt();
          }
        } else {
          final bound = limit - 1;
          if (bound > rowLeft) {
            rowLeft = bound > rowRight ? rowRight : bound.toInt();
          }
        }
      }
      final py = rowY;
      final row0 = e0x * (py - b.y),
          row1 = e1x * (py - c.y),
          row2 = e2x * (py - a.y);
      if (quickRows) {
        // Edge and plane values step linearly along the row.
        final x0 = originX + rowLeft + offset;
        var e0 = row0 - e0y * (x0 - vbx),
            e1 = row1 - e1y * (x0 - vcx),
            e2 = row2 - e2y * (x0 - vax);
        var z = (za * e0 + zb * e1 + zc * e2) * inverseArea,
            uz = (uza * e0 + uzb * e1 + uzc * e2) * inverseArea,
            vz = (vza * e0 + vzb * e1 + vzc * e2) * inverseArea;
        final fu = uz * uScale, fv = vz * vScale;
        final fixed = affine && fu.abs() < 1 << 40 && fv.abs() < 1 << 40;
        var su = fixed ? fu.toInt() : 0, sv = fixed ? fv.toInt() : 0;
        final count = rowRight - rowLeft;
        if (grayRows &&
            !shadePass &&
            fixed &&
            count > 0 &&
            texture.fixedSpanReady(
                su, sv, su + dsu * (count - 1), sv + dsv * (count - 1))) {
          _grayRow(
              texture,
              y * 32 + rowLeft,
              count,
              e0,
              e1,
              e2,
              e0y,
              e1y,
              e2y,
              tl0,
              tl1,
              tl2,
              z,
              dz,
              compare,
              writeDepth,
              su,
              sv,
              dsu,
              dsv,
              quickGray,
              offsetLanes,
              ignoredAlpha);
          continue;
        }
        if (!fixed && replace && !shadePass) {
          final wraps = texture.wrapsFixed;
          _perspectiveRow(texture, y * 32 + rowLeft, count, e0, e1, e2, e0y,
              e1y, e2y, tl0, tl1, tl2, z, dz, uz, duz, vz, dvz, compare,
              writeDepth, varying ? inverseArea : 0.0, za, zb, zc,
              sameColors ? null : sa, sameOffsets ? null : sa, sb, sc,
              quickColor, quickOffset, opaqueAlpha, gray ? quickGray : -1,
              ignoredAlpha, tsp, quickFog, fogOffset, wraps,
              65536.0 * texture.width, 65536.0 * texture.height, offsetLanes,
              varying, false, false);
          continue;
        }
        for (var x = rowLeft;
            x < rowRight;
            x++,
            e0 -= e0y,
            e1 -= e1y,
            e2 -= e2y,
            z += dz,
            uz += duz,
            vz += dvz,
            su += dsu,
            sv += dsv) {
          if (e0 < 0 ||
              e1 < 0 ||
              e2 < 0 ||
              (e0 == 0 && !tl0) ||
              (e1 == 0 && !tl1) ||
              (e2 == 0 && !tl2)) {
            continue;
          }
          if (!z.isFinite) {
            throw const DcUnsupported('CORE nonfinite interpolated depth');
          }
          final index = y * 32 + x, previous = depthBuffer[index];
          // Compare modes are masks of less (1), equal (2) and greater (4).
          final pass = compare &
                  (z < previous
                      ? 1
                      : z == previous
                          ? 2
                          : 4) !=
              0;
          if (!pass) continue;
          if (shadePass) {
            if (order < _firstShaded[index]) {
              // Hidden by a later replacing fragment: only the bookkeeping.
              _hiddenFragments++;
              if (replace) _firstShaded[index] = order;
              if (writeDepth) depthBuffer[index] = z;
              continue;
            }
            _shownFragments++;
          }
          // A zero depth has no perspective; such fragments are dropped.
          if (z == 0) continue;
          var color = quickColor, off = quickOffset;
          if (varying) {
            final inverse = 1 / z;
            final pa = e0 * inverseArea * za * inverse,
                pb = e1 * inverseArea * zb * inverse,
                pc = e2 * inverseArea * zc * inverse;
            if (!sameColors) {
              color = _gouraud(sa.color, sb.color, sc.color, pa, pb, pc) |
                  opaqueAlpha;
            }
            if (!sameOffsets) {
              off = _gouraud(
                  sa.offsetColor, sb.offsetColor, sc.offsetColor, pa, pb, pc);
            }
          }
          final lanes = fixed ? texture.sampleLanesFixed(su, sv) : -1;
          int shaded;
          if (lanes >= 0 && gray) {
            shaded = DcGpuTexture.shadeGrayLanes(
                lanes, quickGray, offsetLanes, ignoredAlpha);
          } else {
            final texel = lanes >= 0
                ? DcGpuTexture.packLanes(lanes)
                : texture.sampleBilinear(uz * (1 / z), vz * (1 / z));
            shaded = gray
                ? DcGpuTexture.shadeGray(
                    texel, quickGray, quickOffset, ignoredAlpha)
                : DcGpuTexture.shade(color, texel, off, tsp);
          }
          if (quickFog) {
            shaded = fog.apply(shaded, z, off, tsp, hasOffset: fogOffset);
          }
          if (replace) {
            colorBuffer[index] = shaded;
          } else {
            _composite(index, shaded, tsp);
          }
          if (writeDepth) depthBuffer[index] = z;
        }
        continue;
      }
      if (sortedRows) {
        final x0 = originX + rowLeft + offset;
        var e0 = row0 - e0y * (x0 - vbx),
            e1 = row1 - e1y * (x0 - vcx),
            e2 = row2 - e2y * (x0 - vax);
        var z = (za * e0 + zb * e1 + zc * e2) * inverseArea,
            uz = (uza * e0 + uzb * e1 + uzc * e2) * inverseArea,
            vz = (vza * e0 + vzb * e1 + vzc * e2) * inverseArea;
        for (var x = rowLeft;
            x < rowRight;
            x++,
            e0 -= e0y,
            e1 -= e1y,
            e2 -= e2y,
            z += dz,
            uz += duz,
            vz += dvz) {
          if (e0 < 0 ||
              e1 < 0 ||
              e2 < 0 ||
              (e0 == 0 && !tl0) ||
              (e1 == 0 && !tl1) ||
              (e2 == 0 && !tl2)) {
            continue;
          }
          if (!z.isFinite) {
            throw const DcUnsupported('CORE nonfinite interpolated depth');
          }
          final index = y * 32 + x;
          if (!(z >= depthBuffer[index])) continue;
          if (z == 0) {
            throw DcUnsupported(gouraud
                ? 'CORE shading perspective denominator is zero'
                : 'CORE perspective UV denominator is zero');
          }
          final inverse = 1 / z;
          var color = sc.color, off = sc.offsetColor;
          if (gouraud && !(sameColors && sameOffsets)) {
            final pa = e0 * inverseArea * za * inverse,
                pb = e1 * inverseArea * zb * inverse,
                pc = e2 * inverseArea * zc * inverse;
            if (!sameColors) {
              color = _gouraud(sa.color, sb.color, sc.color, pa, pb, pc);
            }
            if (!sameOffsets) {
              off = _gouraud(
                  sa.offsetColor, sb.offsetColor, sc.offsetColor, pa, pb, pc);
            }
          }
          color |= opaqueAlpha;
          final u = uz * inverse, v = vz * inverse;
          final int texel;
          if (mipNumerators != null) {
            final square = inverse * inverse;
            texel = texture.sampleMip(
                u,
                v,
                texture.footprint(
                    mipNumerators[0] * square,
                    mipNumerators[1] * square,
                    mipNumerators[2] * square,
                    mipNumerators[3] * square));
          } else if (pointRows) {
            texel = texture.samplePoint(u, v);
          } else {
            texel = texture.sampleBilinear(u, v);
          }
          color = fog.apply(
              DcGpuTexture.shade(color, texel, off, tsp), z, off, tsp,
              hasOffset: fogOffset);
          _addFragment(index, z, color, tsp, writeDepth, order);
        }
        continue;
      }
      if (mipRows) {
        final numerators = mipNumerators!;
        for (var x = rowLeft; x < rowRight; x++) {
          final px = originX + x + offset;
          final e0 = row0 - e0y * (px - b.x),
              e1 = row1 - e1y * (px - c.x),
              e2 = row2 - e2y * (px - a.x);
          if (e0 < 0 ||
              e1 < 0 ||
              e2 < 0 ||
              (e0 == 0 && !tl0) ||
              (e1 == 0 && !tl1) ||
              (e2 == 0 && !tl2)) {
            continue;
          }
          final ia = e0 * inverseArea,
              ib = e1 * inverseArea,
              ic = e2 * inverseArea;
          final z = za * ia + zb * ib + zc * ic;
          if (!z.isFinite) {
            throw const DcUnsupported('CORE nonfinite interpolated depth');
          }
          final index = y * 32 + x, previous = depthBuffer[index];
          if (compare & (z < previous ? 1 : (z == previous ? 2 : 4)) == 0) {
            continue;
          }
          if (_visibility == 2) {
            if (order < _firstShaded[index]) {
              _hiddenFragments++;
              if (replace) _firstShaded[index] = order;
              if (writeDepth) depthBuffer[index] = z;
              continue;
            }
            _shownFragments++;
          }
          if (z == 0) {
            throw DcUnsupported(gouraud
                ? 'CORE shading perspective denominator is zero'
                : 'CORE perspective UV denominator is zero');
          }
          final inverse = 1 / z;
          var color = sc.color, off = sc.offsetColor;
          if (!(sameColors && sameOffsets)) {
            final pa = ia * za * inverse,
                pb = ib * zb * inverse,
                pc = ic * zc * inverse;
            if (!sameColors) {
              color = _gouraud(sa.color, sb.color, sc.color, pa, pb, pc);
            }
            if (!sameOffsets) {
              off = _gouraud(
                  sa.offsetColor, sb.offsetColor, sc.offsetColor, pa, pb, pc);
            }
          }
          color |= opaqueAlpha;
          final u = (uza * ia + uzb * ib + uzc * ic) * inverse;
          final v = (vza * ia + vzb * ib + vzc * ic) * inverse;
          final square = inverse * inverse;
          final texel = texture.sampleMip(
              u,
              v,
              texture.footprint(numerators[0] * square, numerators[1] * square,
                  numerators[2] * square, numerators[3] * square));
          color = fog.apply(DcGpuTexture.shade(color, texel, off, tsp), z, off,
              tsp,
              hasOffset: fogOffset);
          if (replace) {
            colorBuffer[index] = color;
          } else {
            _composite(index, color, tsp);
          }
          if (writeDepth) depthBuffer[index] = z;
        }
        continue;
      }
      if (flatRows) {
        for (var x = rowLeft; x < rowRight; x++) {
          final px = originX + x + offset;
          final e0 = row0 - e0y * (px - b.x),
              e1 = row1 - e1y * (px - c.x),
              e2 = row2 - e2y * (px - a.x);
          if (e0 < 0 ||
              e1 < 0 ||
              e2 < 0 ||
              (e0 == 0 && !tl0) ||
              (e1 == 0 && !tl1) ||
              (e2 == 0 && !tl2)) {
            continue;
          }
          final z = za * (e0 * inverseArea) +
              zb * (e1 * inverseArea) +
              zc * (e2 * inverseArea);
          if (!z.isFinite) {
            throw const DcUnsupported('CORE nonfinite interpolated depth');
          }
          final index = y * 32 + x, previous = depthBuffer[index];
          if (compare & (z < previous ? 1 : (z == previous ? 2 : 4)) == 0) {
            continue;
          }
          if (flatReplace) {
            colorBuffer[index] = flatColor;
          } else {
            _composite(index, flatColor, tsp);
          }
          if (writeDepth) depthBuffer[index] = z;
        }
        continue;
      }
      if (visibilityRows) {
        for (var x = rowLeft; x < rowRight; x++) {
          final px = originX + x + offset;
          final e0 = row0 - e0y * (px - b.x),
              e1 = row1 - e1y * (px - c.x),
              e2 = row2 - e2y * (px - a.x);
          if (e0 < 0 ||
              e1 < 0 ||
              e2 < 0 ||
              (e0 == 0 && !tl0) ||
              (e1 == 0 && !tl1) ||
              (e2 == 0 && !tl2)) {
            continue;
          }
          final z = za * (e0 * inverseArea) +
              zb * (e1 * inverseArea) +
              zc * (e2 * inverseArea);
          if (!z.isFinite) {
            throw const DcUnsupported('CORE nonfinite interpolated depth');
          }
          final index = y * 32 + x, previous = depthBuffer[index];
          if (compare & (z < previous ? 1 : (z == previous ? 2 : 4)) == 0) {
            continue;
          }
          if (replace) _firstShaded[index] = order;
          if (writeDepth) depthBuffer[index] = z;
        }
        continue;
      }
      for (var x = rowLeft; x < rowRight; x++) {
        final px = originX + x + offset;
        final e0 = row0 - e0y * (px - b.x),
            e1 = row1 - e1y * (px - c.x),
            e2 = row2 - e2y * (px - a.x);
        if (e0 < 0 ||
            e1 < 0 ||
            e2 < 0 ||
            (e0 == 0 && !tl0) ||
            (e1 == 0 && !tl1) ||
            (e2 == 0 && !tl2)) {
          continue;
        }
        final ia = plane == null ? e0 * inverseArea : ax * px + ay * py + a0;
        final ib = plane == null ? e1 * inverseArea : bx * px + by * py + b0;
        final ic = plane == null ? e2 * inverseArea : cx * px + cy * py + c0;
        final ispDepth = za * ia + zb * ib + zc * ic;
        final z = background ? backgroundZ : ispDepth;
        if (!z.isFinite) {
          throw const DcUnsupported('CORE nonfinite interpolated depth');
        }
        final index = y * 32 + x, previous = _depth[index];
        if (_materialArea >= 0 &&
            _sortMode != 4 &&
            _shadowMask[index] != _materialArea) {
          continue;
        }
        final pass = background ||
            (_sortMode != 0
                ? z >= previous
                : switch (isp >> 29) {
                    0 => false,
                    1 => z < previous,
                    2 => z == previous,
                    3 => z <= previous,
                    4 => z > previous,
                    5 => z != previous,
                    6 => z >= previous,
                    _ => true,
                  });
        if (!pass) continue;
        if (_sortMode == 2) {
          final current = _candidates[index];
          if (current != null && z < current.depth) continue;
        } else if (_visibility != 0) {
          final hidden = _visibility == 1 ||
              (background
                  // A replacing opaque fragment hides the primary background.
                  ? _firstShaded[index] >= 0 && !tsp.bit24
                  : order < _firstShaded[index]);
          if (!hidden) {
            _shownFragments++;
          } else if (background) {
            if (texture != null) _hiddenFragments++;
            continue;
          } else {
            if (_visibility == 2 && texture != null) _hiddenFragments++;
            // ONE/ZERO blending into the primary buffer hides earlier fragments.
            if (tsp & 0xff000000 == 0x20000000) _firstShaded[index] = order;
            if (!isp.bit26) _depth[index] = z;
            continue;
          }
        }
        var color = flatColor;
        if (!flat) {
          if (quick && ispDepth != 0) {
            final inverse = 1 / ispDepth;
            final pa = ia * za * inverse,
                pb = ib * zb * inverse,
                pc = ic * zc * inverse;
            final color = (sameColors
                    ? sc.color
                    : _gouraud(sa.color, sb.color, sc.color, pa, pb, pc)) |
                opaqueAlpha;
            final off = sameOffsets
                ? sc.offsetColor
                : _gouraud(
                    sa.offsetColor, sb.offsetColor, sc.offsetColor, pa, pb, pc);
            final texel = texture.sampleBilinear(
                (uza * ia + uzb * ib + uzc * ic) * inverse,
                (vza * ia + vzb * ib + vzc * ic) * inverse);
            var shaded = DcGpuTexture.shade(color, texel, off, tsp);
            if (quickFog) {
              shaded = fog.apply(shaded, ispDepth, off, tsp,
                  hasOffset: isp.bit24);
            }
            if (replace) {
              _colors[index] = shaded;
            } else {
              _composite(index, shaded, tsp);
            }
            if (!isp.bit26) _depth[index] = z;
            continue;
          }
          // HALF_OFFSET independently selects ISP coverage/depth and TSP shading.
          final sx = originX + x + pixelOffset, sy = originY + y + pixelOffset;
          final wa = samePosition ? ia : ax * sx + ay * sy + a0;
          final wb = samePosition ? ib : bx * sx + by * sy + b0;
          final wc = samePosition ? ic : cx * sx + cy * sy + c0;
          final shadeDepth =
              samePosition ? ispDepth : za * wa + zb * wb + zc * wc;
          if (!shadeDepth.isFinite) {
            throw const DcUnsupported('CORE nonfinite shading depth');
          }
          color = 0;
          if (!tsp.bit25) {
            int off;
            if (gouraud) {
              if (shadeDepth == 0) {
                throw const DcUnsupported(
                    'CORE shading perspective denominator is zero');
              }
              final inverseDepth = 1 / shadeDepth;
              final pa = wa * za * inverseDepth,
                  pb = wb * zb * inverseDepth,
                  pc = wc * zc * inverseDepth;
              color = sameColors
                  ? sc.color
                  : plane != null
                      ? _planeGouraud(sa.color, sb.color, sc.color, pa, pb, pc)
                      : _gouraud(sa.color, sb.color, sc.color, pa, pb, pc);
              off = sameOffsets
                  ? sc.offsetColor
                  : plane != null
                      ? _planeGouraud(sa.offsetColor, sb.offsetColor,
                          sc.offsetColor, pa, pb, pc)
                      : _gouraud(sa.offsetColor, sb.offsetColor, sc.offsetColor,
                          pa, pb, pc);
            } else {
              color = sc.color;
              off = sc.offsetColor;
            }
            if (_shadowObject &&
                shadowIntensity &&
                (_shadowArea < 0
                    ? _shadowMask[index] != 0
                    : _shadowArea != 0)) {
              color = _shadowColor(color);
              off = _shadowColor(off);
            }
            if (!tsp.bit20) color |= 0xff000000;
            var footprint = 1.0;
            if (texture != null) {
              final tx = originX + x + texOffset, ty = originY + y + texOffset;
              final ta = sameTexture ? wa : ax * tx + ay * ty + a0,
                  tb = sameTexture ? wb : bx * tx + by * ty + b0,
                  tc = sameTexture ? wc : cx * tx + cy * ty + c0;
              final denominator = za * ta + zb * tb + zc * tc;
              if (denominator == 0) {
                throw const DcUnsupported(
                    'CORE perspective UV denominator is zero');
              }
              final inverse = 1 / denominator;
              final u = (uza * ta + uzb * tb + uzc * tc) * inverse;
              final v = (vza * ta + vzb * tb + vzc * tc) * inverse;
              if (mipNumerators != null) {
                final square = inverse * inverse;
                footprint = texture.footprint(
                    mipNumerators[0] * square,
                    mipNumerators[1] * square,
                    mipNumerators[2] * square,
                    mipNumerators[3] * square);
              }
              List<(double, double)>? extraSamples;
              if (texture.superSample) {
                (double, double) coordinate(double dx, double dy) {
                  final qx = tx + dx, qy = ty + dy;
                  final aa = ax * qx + ay * qy + a0;
                  final bb = bx * qx + by * qy + b0;
                  final cc = cx * qx + cy * qy + c0;
                  final divisor = za * aa + zb * bb + zc * cc;
                  if (divisor == 0) {
                    throw const DcUnsupported(
                        'CORE supersample perspective denominator is zero');
                  }
                  return (
                    (uza * aa + uzb * bb + uzc * cc) / divisor,
                    (vza * aa + vzb * bb + vzc * cc) / divisor
                  );
                }

                extraSamples = [
                  coordinate(0.5, 0),
                  coordinate(0, 0.5),
                  coordinate(0.5, 0.5)
                ];
              }
              final texel = texture.plainBilinear
                  ? texture.sampleBilinear(u, v)
                  : texture.mipBilinear
                      ? texture.sampleMip(u, v, footprint)
                      : texture.sample(u, v,
                          footprint: footprint,
                          extraSamples: extraSamples,
                          bumpParameters: texture.format == 4 ? off : null);
              // K1K2K3Q replaces Offset Color; its RGB bytes are not additive color.
              color = DcGpuTexture.shade(
                  color, texel, texture.format == 4 ? 0 : off, tsp);
            }
            color = fog.apply(
                color, background ? backgroundZ : shadeDepth, off, tsp,
                hasOffset: texture != null && isp.bit24);
            if (texture?.trilinear == true) {
              color = texture!.applyPassWeight(color, footprint);
            }
          }
        }
        if (background) {
          _storeColor(index, color, tsp);
          continue;
        }
        if (_sortMode == 2 &&
            _sourceColor(index, color, tsp) >> 24 < alphaReference) {
          continue;
        }
        if (_sortMode >= 3) {
          _addFragment(index, z, color, tsp, !isp.bit26, order,
              _materialArea >= 0 ? _materialArea : _shadowArea);
        } else if (_sortMode != 0) {
          _candidates[index] =
              _Fragment(z, color, tsp, !isp.bit26, order);
          _candidatesSet = true;
        } else {
          _composite(index, color, tsp);
          if (!isp.bit26) _depth[index] = z;
        }
      }
    }
  }

  /// Perspective-weighted color channels. The weights of [cb] and [cc] are
  /// taken in 1/65536 steps and that of [ca] makes up their sum, so a
  /// channel may differ from the exact interpolation by one unit.
  @pragma('vm:prefer-inline')
  static int _gouraud(int ca, int cb, int cc, double pa, double pb, double pc) {
    // Equal vertex colors interpolate to themselves.
    if (ca == cb && cb == cc) return ca;
    return _gouraudWeights(ca, cb, cc, pb > 0 ? (pb * 65536 + 0.5).toInt() : 0,
        pc > 0 ? (pc * 65536 + 0.5).toInt() : 0);
  }

  /// [_gouraud] for a shading plane that extends past its triangle, as
  /// for a background or the second half of a quad. Outside the triangle a
  /// weight is negative; each channel follows the plane and is clamped.
  static int _planeGouraud(
      int ca, int cb, int cc, double pa, double pb, double pc) {
    if (pa >= 0 && pb >= 0 && pc >= 0) {
      return _gouraud(ca, cb, cc, pa, pb, pc);
    }
    var result = 0;
    for (var shift = 0; shift < 32; shift += 8) {
      final v = (((ca >> shift).mask8) * pa +
              ((cb >> shift).mask8) * pb +
              ((cc >> shift).mask8) * pc +
              0.5)
          .floor();
      result |= (v < 0 ? 0 : (v > 255 ? 255 : v)) << shift;
    }
    return result;
  }

  /// [_gouraud] with the weights of [cb] and [cc] in 1/65536 steps.
  @pragma('vm:prefer-inline')
  static int _gouraudWeights(int ca, int cb, int cc, int wb, int wc) {
    if (wb < 0) wb = 0;
    if (wc < 0) wc = 0;
    if (wb > 65536) wb = 65536;
    if (wc > 65536 - wb) wc = 65536 - wb;
    final wa = 65536 - wb - wc;
    // Channels 0 and 2, and 1 and 3, in 32-bit lanes.
    const lanes = 0x000000ff000000ff, half = 0x0000800000008000;
    final even = ((_evenLanes(ca) * wa +
                _evenLanes(cb) * wb +
                _evenLanes(cc) * wc +
                half) >>>
            16) &
        lanes;
    final odd = ((_oddLanes(ca) * wa +
                _oddLanes(cb) * wb +
                _oddLanes(cc) * wc +
                half) >>>
            16) &
        lanes;
    return (even.mask8) |
        ((odd.mask8) << 8) |
        ((even >>> 16) & 0xff0000) |
        ((odd >>> 8) & 0xff000000);
  }

  @pragma('vm:prefer-inline')
  static int _evenLanes(int c) => (c.mask8) | ((c & 0xff0000) << 16);

  @pragma('vm:prefer-inline')
  static int _oddLanes(int c) => ((c >> 8).mask8) | ((c & 0xff000000) << 8);

  /// Scales the RGB channels by FPU_SHAD_SCALE. The documents describe the
  /// scale of the color but not its alpha; the alpha is kept, so a shadow
  /// does not change blending or the punch-through test. This needs hardware
  /// validation.
  int _shadowColor(int color) {
    final scale = read(0x74).mask8;
    var result = color & 0xff000000;
    for (var shift = 0; shift < 24; shift += 8) {
      result |= ((((color >> shift).mask8) * scale) >> 8) << shift;
    }
    return result.mask32;
  }

  int _sourceColor(int index, int color, int tsp) {
    if (tsp.bit25) {
      if (_secondaryValid[index] == 0) {
        throw const DcUnsupported(
            'CORE secondary source pixel is uninitialized');
      }
      return _secondary[index];
    }
    return color;
  }

  /// The quick row loop of fixed point texels in range, shaded by a gray
  /// color and replacing the color buffer.
  @pragma('vm:unsafe:no-bounds-checks')
  void _grayRow(
      DcGpuTexture texture,
      int index,
      int count,
      double e0,
      double e1,
      double e2,
      double e0y,
      double e1y,
      double e2y,
      bool tl0,
      bool tl1,
      bool tl2,
      double z,
      double dz,
      int compare,
      bool writeDepth,
      int su,
      int sv,
      int dsu,
      int dsv,
      int gray,
      int offset,
      int alpha) {
    final depthBuffer = _depth, colorBuffer = _colors;
    for (final end = index + count;
        index < end;
        index++,
        e0 -= e0y,
        e1 -= e1y,
        e2 -= e2y,
        z += dz,
        su += dsu,
        sv += dsv) {
      if (e0 < 0 ||
          e1 < 0 ||
          e2 < 0 ||
          (e0 == 0 && !tl0) ||
          (e1 == 0 && !tl1) ||
          (e2 == 0 && !tl2)) {
        continue;
      }
      if (!z.isFinite) {
        throw const DcUnsupported('CORE nonfinite interpolated depth');
      }
      final previous = depthBuffer[index];
      if (compare &
                  (z < previous
                      ? 1
                      : z == previous
                          ? 2
                          : 4) ==
              0 ||
          z == 0) {
        continue;
      }
      colorBuffer[index] = DcGpuTexture.shadeGrayLanes(
          texture.sampleLanesInRange(su, sv), gray, offset, alpha);
      if (writeDepth) depthBuffer[index] = z;
    }
  }

  /// The rows of [_triangle] between [top] and [bottom] that all take
  /// [_perspectiveRow], with the loop-invariant values computed once.
  @pragma('vm:unsafe:no-bounds-checks')
  void _perspectiveRows(
      DcGpuTexture texture,
      int top,
      int bottom,
      int left,
      int right,
      int originX,
      int originY,
      double offset,
      _Vertex a,
      _Vertex b,
      _Vertex c,
      double step0,
      double step1,
      double step2,
      double e0x,
      double e1x,
      double e2x,
      double e0y,
      double e1y,
      double e2y,
      bool tl0,
      bool tl1,
      bool tl2,
      double za,
      double zb,
      double zc,
      double uza,
      double uzb,
      double uzc,
      double vza,
      double vzb,
      double vzc,
      double inverseArea,
      double dz,
      double duz,
      double dvz,
      int compare,
      bool writeDepth,
      bool varying,
      _Vertex? colors,
      _Vertex? offsets,
      _Vertex sb,
      _Vertex sc,
      int quickColor,
      int quickOffset,
      int opaqueAlpha,
      int gray,
      int ignoredAlpha,
      int tsp,
      bool quickFog,
      bool fogOffset) {
    final wraps = texture.wrapsFixed;
    final uScale = 65536.0 * texture.width, vScale = 65536.0 * texture.height;
    final offsetLanes = DcGpuTexture.toLanes(quickOffset.mask24);
    final shadeArea = varying ? inverseArea : 0.0;
    final kind = !wraps
        ? 0
        : varying && colors != null && offsets == null && gray < 0
            ? 1
            : !varying && gray >= 0 && !quickFog
                ? 2
                : 0;
    final ax = a.x, ay = a.y, bx = b.x, by = b.y, cx = c.x, cy = c.y;
    final slope0 = cy - by, slope1 = ay - cy, slope2 = by - ay;
    final base = originX + offset;
    for (var y = top; y < bottom; y++) {
      // The narrowing of the loop in [_triangle], edge by edge.
      final rowY = originY + y + offset;
      var rowLeft = left, rowRight = right;
      if (slope0 > 0) {
        rowRight = _narrowRight(
            rowLeft, rowRight, bx + step0 * (rowY - by) - base + 2);
      } else if (slope0 < 0) {
        rowLeft =
            _narrowLeft(rowLeft, rowRight, bx + step0 * (rowY - by) - base - 1);
      }
      if (slope1 > 0) {
        rowRight = _narrowRight(
            rowLeft, rowRight, cx + step1 * (rowY - cy) - base + 2);
      } else if (slope1 < 0) {
        rowLeft =
            _narrowLeft(rowLeft, rowRight, cx + step1 * (rowY - cy) - base - 1);
      }
      if (slope2 > 0) {
        rowRight = _narrowRight(
            rowLeft, rowRight, ax + step2 * (rowY - ay) - base + 2);
      } else if (slope2 < 0) {
        rowLeft =
            _narrowLeft(rowLeft, rowRight, ax + step2 * (rowY - ay) - base - 1);
      }
      var x0 = originX + rowLeft + offset;
      var e0 = e0x * (rowY - by) - e0y * (x0 - bx),
          e1 = e1x * (rowY - cy) - e1y * (x0 - cx),
          e2 = e2x * (rowY - ay) - e2y * (x0 - ax);
      // The columns that every edge accepts, so that the row needs no
      // coverage test.
      final count = rowRight - rowLeft;
      var low = _spanLow(e0, e0y, tl0, 0, count);
      low = _spanLow(e1, e1y, tl1, low, count);
      low = _spanLow(e2, e2y, tl2, low, count);
      var high = _spanHigh(e0, e0y, tl0, low, count);
      high = _spanHigh(e1, e1y, tl1, low, high);
      high = _spanHigh(e2, e2y, tl2, low, high);
      if (low >= high) continue;
      if (low > 0) {
        rowLeft += low;
        x0 = originX + rowLeft + offset;
        e0 = e0x * (rowY - by) - e0y * (x0 - bx);
        e1 = e1x * (rowY - cy) - e1y * (x0 - cx);
        e2 = e2x * (rowY - ay) - e2y * (x0 - ax);
      }
      rowRight = rowLeft + high - low;
      // The common cases take copies of the row with their tests folded.
      if (kind == 1) {
        _perspectiveRow(
            texture,
            y * 32 + rowLeft,
            rowRight - rowLeft,
            e0,
            e1,
            e2,
            e0y,
            e1y,
            e2y,
            tl0,
            tl1,
            tl2,
            (za * e0 + zb * e1 + zc * e2) * inverseArea,
            dz,
            (uza * e0 + uzb * e1 + uzc * e2) * inverseArea,
            duz,
            (vza * e0 + vzb * e1 + vzc * e2) * inverseArea,
            dvz,
            compare,
            writeDepth,
            inverseArea,
            za,
            zb,
            zc,
            colors,
            null,
            sb,
            sc,
            quickColor,
            quickOffset,
            opaqueAlpha,
            -1,
            ignoredAlpha,
            tsp,
            quickFog,
            fogOffset,
            true,
            uScale,
            vScale,
            offsetLanes,
            true,
            true,
            true);
      } else if (kind == 2) {
        _perspectiveRow(
            texture,
            y * 32 + rowLeft,
            rowRight - rowLeft,
            e0,
            e1,
            e2,
            e0y,
            e1y,
            e2y,
            tl0,
            tl1,
            tl2,
            (za * e0 + zb * e1 + zc * e2) * inverseArea,
            dz,
            (uza * e0 + uzb * e1 + uzc * e2) * inverseArea,
            duz,
            (vza * e0 + vzb * e1 + vzc * e2) * inverseArea,
            dvz,
            compare,
            writeDepth,
            0.0,
            za,
            zb,
            zc,
            null,
            null,
            sb,
            sc,
            quickColor,
            quickOffset,
            opaqueAlpha,
            gray,
            ignoredAlpha,
            tsp,
            false,
            fogOffset,
            true,
            uScale,
            vScale,
            offsetLanes,
            false,
            true,
            true);
      } else {
        _perspectiveRow(
            texture,
            y * 32 + rowLeft,
            rowRight - rowLeft,
            e0,
            e1,
            e2,
            e0y,
            e1y,
            e2y,
            tl0,
            tl1,
            tl2,
            (za * e0 + zb * e1 + zc * e2) * inverseArea,
            dz,
            (uza * e0 + uzb * e1 + uzc * e2) * inverseArea,
            duz,
            (vza * e0 + vzb * e1 + vzc * e2) * inverseArea,
            dvz,
            compare,
            writeDepth,
            shadeArea,
            za,
            zb,
            zc,
            colors,
            offsets,
            sb,
            sc,
            quickColor,
            quickOffset,
            opaqueAlpha,
            gray,
            ignoredAlpha,
            tsp,
            quickFog,
            fogOffset,
            wraps,
            uScale,
            vScale,
            offsetLanes,
            varying,
            false,
            true);
      }
    }
  }

  /// The rows of [_triangle] between [top] and [bottom] when they all take
  /// its sorted loop: translucent fragments of a cached texture, shaded
  /// where they are rasterized and collected for sorting.
  @pragma('vm:unsafe:no-bounds-checks')
  void _sortedRows(
      DcGpuTexture texture,
      int top,
      int bottom,
      int left,
      int right,
      int originX,
      int originY,
      double offset,
      _Vertex a,
      _Vertex b,
      _Vertex c,
      double step0,
      double step1,
      double step2,
      double e0x,
      double e1x,
      double e2x,
      double e0y,
      double e1y,
      double e2y,
      bool tl0,
      bool tl1,
      bool tl2,
      double za,
      double zb,
      double zc,
      double uza,
      double uzb,
      double uzc,
      double vza,
      double vzb,
      double vzc,
      double inverseArea,
      double dz,
      double duz,
      double dvz,
      bool gouraud,
      bool sameColors,
      bool sameOffsets,
      _Vertex sa,
      _Vertex sb,
      _Vertex sc,
      int opaqueAlpha,
      Float64List? mipNumerators,
      bool pointRows,
      int tsp,
      bool fogOffset,
      bool writeDepth,
      int order) {
    final depthBuffer = _depth;
    final ax = a.x, ay = a.y, bx = b.x, by = b.y, cx = c.x, cy = c.y;
    final slope0 = cy - by, slope1 = ay - cy, slope2 = by - ay;
    final base = originX + offset;
    final varying = gouraud && !(sameColors && sameOffsets);
    for (var y = top; y < bottom; y++) {
      // The narrowing of the loop in [_triangle], edge by edge.
      final rowY = originY + y + offset;
      var rowLeft = left, rowRight = right;
      if (slope0 > 0) {
        rowRight = _narrowRight(
            rowLeft, rowRight, bx + step0 * (rowY - by) - base + 2);
      } else if (slope0 < 0) {
        rowLeft =
            _narrowLeft(rowLeft, rowRight, bx + step0 * (rowY - by) - base - 1);
      }
      if (slope1 > 0) {
        rowRight = _narrowRight(
            rowLeft, rowRight, cx + step1 * (rowY - cy) - base + 2);
      } else if (slope1 < 0) {
        rowLeft =
            _narrowLeft(rowLeft, rowRight, cx + step1 * (rowY - cy) - base - 1);
      }
      if (slope2 > 0) {
        rowRight = _narrowRight(
            rowLeft, rowRight, ax + step2 * (rowY - ay) - base + 2);
      } else if (slope2 < 0) {
        rowLeft =
            _narrowLeft(rowLeft, rowRight, ax + step2 * (rowY - ay) - base - 1);
      }
      var x0 = originX + rowLeft + offset;
      var e0 = e0x * (rowY - by) - e0y * (x0 - bx),
          e1 = e1x * (rowY - cy) - e1y * (x0 - cx),
          e2 = e2x * (rowY - ay) - e2y * (x0 - ax);
      // The columns that every edge accepts, so that the row needs no
      // coverage test.
      final count = rowRight - rowLeft;
      var low = _spanLow(e0, e0y, tl0, 0, count);
      low = _spanLow(e1, e1y, tl1, low, count);
      low = _spanLow(e2, e2y, tl2, low, count);
      var high = _spanHigh(e0, e0y, tl0, low, count);
      high = _spanHigh(e1, e1y, tl1, low, high);
      high = _spanHigh(e2, e2y, tl2, low, high);
      if (low >= high) continue;
      if (low > 0) {
        rowLeft += low;
        x0 = originX + rowLeft + offset;
        e0 = e0x * (rowY - by) - e0y * (x0 - bx);
        e1 = e1x * (rowY - cy) - e1y * (x0 - cx);
        e2 = e2x * (rowY - ay) - e2y * (x0 - ax);
      }
      rowRight = rowLeft + high - low;
      var z = (za * e0 + zb * e1 + zc * e2) * inverseArea,
          uz = (uza * e0 + uzb * e1 + uzc * e2) * inverseArea,
          vz = (vza * e0 + vzb * e1 + vzc * e2) * inverseArea;
      for (var x = rowLeft;
          x < rowRight;
          x++,
          e0 -= e0y,
          e1 -= e1y,
          e2 -= e2y,
          z += dz,
          uz += duz,
          vz += dvz) {
        if (!z.isFinite) {
          throw const DcUnsupported('CORE nonfinite interpolated depth');
        }
        final index = y * 32 + x;
        if (!(z >= depthBuffer[index])) continue;
        if (z == 0) {
          throw DcUnsupported(gouraud
              ? 'CORE shading perspective denominator is zero'
              : 'CORE perspective UV denominator is zero');
        }
        final inverse = 1 / z;
        var color = sc.color, off = sc.offsetColor;
        if (varying) {
          final pa = e0 * inverseArea * za * inverse,
              pb = e1 * inverseArea * zb * inverse,
              pc = e2 * inverseArea * zc * inverse;
          if (!sameColors) {
            color = _gouraud(sa.color, sb.color, sc.color, pa, pb, pc);
          }
          if (!sameOffsets) {
            off = _gouraud(
                sa.offsetColor, sb.offsetColor, sc.offsetColor, pa, pb, pc);
          }
        }
        color |= opaqueAlpha;
        final u = uz * inverse, v = vz * inverse;
        final int texel;
        if (mipNumerators != null) {
          final square = inverse * inverse;
          texel = texture.sampleMip(
              u,
              v,
              texture.footprint(
                  mipNumerators[0] * square,
                  mipNumerators[1] * square,
                  mipNumerators[2] * square,
                  mipNumerators[3] * square));
        } else if (pointRows) {
          texel = texture.samplePoint(u, v);
        } else {
          texel = texture.sampleBilinear(u, v);
        }
        color = fog.apply(
            DcGpuTexture.shade(color, texel, off, tsp), z, off, tsp,
            hasOffset: fogOffset);
        _addFragment(index, z, color, tsp, writeDepth, order);
      }
    }
  }

  /// The rows of [_triangle] between [top] and [bottom] when they all take
  /// its flat loop: one color, no texture, sorting or visibility pass.
  @pragma('vm:unsafe:no-bounds-checks')
  void _flatRows(
      int top,
      int bottom,
      int left,
      int right,
      int originX,
      int originY,
      double offset,
      _Vertex a,
      _Vertex b,
      _Vertex c,
      double step0,
      double step1,
      double step2,
      double e0x,
      double e1x,
      double e2x,
      double e0y,
      double e1y,
      double e2y,
      bool tl0,
      bool tl1,
      bool tl2,
      double za,
      double zb,
      double zc,
      double inverseArea,
      int compare,
      bool writeDepth,
      bool flatReplace,
      int flatColor,
      int tsp) {
    final depthBuffer = _depth, colorBuffer = _colors;
    final ax = a.x, ay = a.y, bx = b.x, by = b.y, cx = c.x, cy = c.y;
    final slope0 = cy - by, slope1 = ay - cy, slope2 = by - ay;
    final base = originX + offset;
    for (var y = top; y < bottom; y++) {
      // The narrowing of the loop in [_triangle], edge by edge.
      final rowY = originY + y + offset;
      var rowLeft = left, rowRight = right;
      if (slope0 > 0) {
        rowRight = _narrowRight(
            rowLeft, rowRight, bx + step0 * (rowY - by) - base + 2);
      } else if (slope0 < 0) {
        rowLeft =
            _narrowLeft(rowLeft, rowRight, bx + step0 * (rowY - by) - base - 1);
      }
      if (slope1 > 0) {
        rowRight = _narrowRight(
            rowLeft, rowRight, cx + step1 * (rowY - cy) - base + 2);
      } else if (slope1 < 0) {
        rowLeft =
            _narrowLeft(rowLeft, rowRight, cx + step1 * (rowY - cy) - base - 1);
      }
      if (slope2 > 0) {
        rowRight = _narrowRight(
            rowLeft, rowRight, ax + step2 * (rowY - ay) - base + 2);
      } else if (slope2 < 0) {
        rowLeft =
            _narrowLeft(rowLeft, rowRight, ax + step2 * (rowY - ay) - base - 1);
      }
      final row0 = e0x * (rowY - by),
          row1 = e1x * (rowY - cy),
          row2 = e2x * (rowY - ay);
      final x0 = originX + rowLeft + offset;
      // The columns that every edge accepts, so that the row needs no
      // coverage test.
      final count = rowRight - rowLeft;
      var low = _spanLow(row0 - e0y * (x0 - bx), e0y, tl0, 0, count);
      low = _spanLow(row1 - e1y * (x0 - cx), e1y, tl1, low, count);
      low = _spanLow(row2 - e2y * (x0 - ax), e2y, tl2, low, count);
      var high = _spanHigh(row0 - e0y * (x0 - bx), e0y, tl0, low, count);
      high = _spanHigh(row1 - e1y * (x0 - cx), e1y, tl1, low, high);
      high = _spanHigh(row2 - e2y * (x0 - ax), e2y, tl2, low, high);
      if (low >= high) continue;
      for (var x = rowLeft + low; x < rowLeft + high; x++) {
        final px = originX + x + offset;
        final e0 = row0 - e0y * (px - bx),
            e1 = row1 - e1y * (px - cx),
            e2 = row2 - e2y * (px - ax);
        final z = za * (e0 * inverseArea) +
            zb * (e1 * inverseArea) +
            zc * (e2 * inverseArea);
        if (!z.isFinite) {
          throw const DcUnsupported('CORE nonfinite interpolated depth');
        }
        final index = y * 32 + x, previous = depthBuffer[index];
        if (compare & (z < previous ? 1 : (z == previous ? 2 : 4)) == 0) {
          continue;
        }
        if (flatReplace) {
          colorBuffer[index] = flatColor;
        } else {
          _composite(index, flatColor, tsp);
        }
        if (writeDepth) depthBuffer[index] = z;
      }
    }
  }

  /// The right end of a row narrowed to [bound], as [_triangle] does.
  @pragma('vm:prefer-inline')
  static int _narrowRight(int rowLeft, int rowRight, double bound) =>
      bound < rowRight ? (bound < rowLeft ? rowLeft : bound.toInt()) : rowRight;

  static final _noTexels = Uint32List(0);

  /// The first of the columns from [low] up to [high] where an edge of
  /// value [e] at column 0, falling by [d] per column, accepts the pixel,
  /// or [high] when it accepts none; [topLeft] accepts a zero value.
  @pragma('vm:prefer-inline')
  static int _spanLow(double e, double d, bool topLeft, int low, int high) {
    if (d >= 0) {
      return d == 0 && !(e > 0 || (e == 0 && topLeft)) ? high : low;
    }
    final limit = e / d;
    if (!(limit >= low)) return low;
    if (limit >= high) return high;
    final whole = limit.toInt();
    return whole == limit && topLeft ? whole : whole + 1;
  }

  /// The end of the columns from [low] up to [high] that an edge as in
  /// [_spanLow] accepts.
  @pragma('vm:prefer-inline')
  static int _spanHigh(double e, double d, bool topLeft, int low, int high) {
    if (!(d > 0)) return high;
    final limit = e / d;
    if (limit < low) return low;
    if (limit >= high) return high;
    final whole = limit.toInt();
    return whole == limit && !topLeft ? whole : whole + 1;
  }

  /// The fragments of a span of [_perspectiveRow].
  static const _span = 16;

  /// The left end of a row narrowed to [bound], as [_triangle] does.
  @pragma('vm:prefer-inline')
  static int _narrowLeft(int rowLeft, int rowRight, double bound) =>
      bound > rowLeft ? (bound > rowRight ? rowRight : bound.toInt()) : rowLeft;

  /// The quick row loop of perspective texels replacing the color buffer,
  /// apart from the loop of [_triangle] so that its values stay in
  /// registers. A nonzero [inverseArea] interpolates the vertex colors with
  /// [colors] and the offset colors with [offsets] as the first vertex,
  /// where they are given. A [gray] value of 0 or more shades as
  /// [DcGpuTexture.shadeGray]. Where [wraps], texel positions scaled by
  /// [uScale] and [vScale] are sampled in 16.16 fixed point.
  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void _perspectiveRow(
      DcGpuTexture texture,
      int index,
      int count,
      double e0,
      double e1,
      double e2,
      double e0y,
      double e1y,
      double e2y,
      bool tl0,
      bool tl1,
      bool tl2,
      double z,
      double dz,
      double uz,
      double duz,
      double vz,
      double dvz,
      int compare,
      bool writeDepth,
      double inverseArea,
      double za,
      double zb,
      double zc,
      _Vertex? colors,
      _Vertex? offsets,
      _Vertex b,
      _Vertex c,
      int quickColor,
      int quickOffset,
      int opaqueAlpha,
      int gray,
      int ignoredAlpha,
      int tsp,
      bool quickFog,
      bool fogOffset,
      bool wraps,
      double uScale,
      double vScale,
      int offsetLanes,
      bool varying,
      bool spans,
      bool covered) {
    final depthBuffer = _depth, colorBuffer = _colors;
    final cache = texture.cache;
    final texels = cache == null ? _noTexels : cache.texels,
        texelBase = cache == null ? 0 : cache.levelOffsets[0];
    final width = texture.width, height = texture.height;
    final flipU = texture.flipU, flipV = texture.flipV;
    final gouraud = varying && colors != null;
    // With [spans], texel positions and color weights are exact at the
    // ends of spans of [_span] fragments and step linearly between them.
    var span = 0, linear = false;
    var su = 0, sv = 0, dsu = 0, dsv = 0, wb = 0, wc = 0, dwb = 0, dwc = 0;
    // Table fog without a color clamp steps its weight the same way.
    final tableFog =
        spans && quickFog && !tsp.bit21 && (tsp >> 22) & 3 == 0;
    var fw = 0, dfw = 0;
    for (final end = index + count;
        index < end;
        index++,
        e0 -= e0y,
        e1 -= e1y,
        e2 -= e2y,
        z += dz,
        uz += duz,
        vz += dvz,
        span--,
        su += dsu,
        sv += dsv,
        wb += dwb,
        wc += dwc,
        fw += dfw) {
      if (spans && span == 0) {
        span = end - index < _span ? end - index : _span;
        final z1 = z + dz * span;
        linear = z > 0 && z1 > 0 && z.isFinite && z1.isFinite;
        if (linear) {
          final i0 = 1 / z, i1 = 1 / z1, step = 1 / span;
          final u0 = uz * i0 * uScale, u1 = (uz + duz * span) * i1 * uScale;
          final v0 = vz * i0 * vScale, v1 = (vz + dvz * span) * i1 * vScale;
          linear = u0.abs() < 1 << 40 &&
              u1.abs() < 1 << 40 &&
              v0.abs() < 1 << 40 &&
              v1.abs() < 1 << 40;
          if (linear) {
            su = u0.toInt();
            sv = v0.toInt();
            dsu = ((u1 - u0) * step).toInt();
            dsv = ((v1 - v0) * step).toInt();
            if (tableFog) {
              final f0 = fog.tableWeight(z), f1 = fog.tableWeight(z1);
              fw = f0.toInt() + 0x8000;
              dfw = ((f1 - f0) * step).toInt();
            }
            if (gouraud) {
              final b0 = e1 * inverseArea * zb * i0 * 65536,
                  b1 = (e1 - e1y * span) * inverseArea * zb * i1 * 65536;
              final c0 = e2 * inverseArea * zc * i0 * 65536,
                  c1 = (e2 - e2y * span) * inverseArea * zc * i1 * 65536;
              linear = b0.abs() < 1 << 40 &&
                  b1.abs() < 1 << 40 &&
                  c0.abs() < 1 << 40 &&
                  c1.abs() < 1 << 40;
              if (linear) {
                wb = b0.toInt();
                wc = c0.toInt();
                dwb = ((b1 - b0) * step).toInt();
                dwc = ((c1 - c0) * step).toInt();
              }
            }
          }
        }
        if (!linear) dsu = dsv = dwb = dwc = dfw = 0;
      }
      if (!covered &&
              (e0 < 0 ||
                  e1 < 0 ||
          e2 < 0 ||
          (e0 == 0 && !tl0) ||
          (e1 == 0 && !tl1) ||
                  (e2 == 0 && !tl2))) {
        continue;
      }
      if (!z.isFinite) {
        throw const DcUnsupported('CORE nonfinite interpolated depth');
      }
      final previous = depthBuffer[index];
      // Compare modes are masks of less (1), equal (2) and greater (4). A
      // zero depth has no perspective; such fragments are dropped.
      if (compare &
                  (z < previous
                      ? 1
                      : z == previous
                          ? 2
                          : 4) ==
              0 ||
          z == 0) {
        continue;
      }
      var color = quickColor, off = quickOffset;
      if (spans && linear) {
        if (gouraud) {
          color = _gouraudWeights(colors.color, b.color, c.color, wb, wc) |
              opaqueAlpha;
        }
        var shaded = DcGpuTexture.lanesWrapped(
            texels, texelBase, width, height, flipU, flipV, su, sv);
        shaded = gray >= 0
            ? DcGpuTexture.shadeGrayLanes(
                shaded, gray, offsetLanes, ignoredAlpha)
            : DcGpuTexture.shade(
                color, DcGpuTexture.packLanes(shaded), off, tsp);
        if (tableFog) {
          shaded = fog.blendTable(shaded, fw >> 16);
        } else if (quickFog) {
          shaded = fog.apply(shaded, z, off, tsp, hasOffset: fogOffset);
        }
        colorBuffer[index] = shaded;
        if (writeDepth) depthBuffer[index] = z;
        continue;
      }
      final inverse = 1 / z;
      if (varying) {
        final pa = e0 * inverseArea * za * inverse,
            pb = e1 * inverseArea * zb * inverse,
            pc = e2 * inverseArea * zc * inverse;
        if (colors != null) {
          color = _gouraud(colors.color, b.color, c.color, pa, pb, pc) |
              opaqueAlpha;
        }
        if (offsets != null) {
          off = _gouraud(
              offsets.offsetColor, b.offsetColor, c.offsetColor, pa, pb, pc);
        }
      }
      var lanes = -1;
      if (wraps) {
        final fu = uz * inverse * uScale, fv = vz * inverse * vScale;
        if (fu.abs() < 1 << 40 && fv.abs() < 1 << 40) {
          lanes = DcGpuTexture.lanesWrapped(texels, texelBase, width, height,
              flipU, flipV, fu.toInt(), fv.toInt());
        }
      }
      int shaded;
      if (lanes >= 0 && gray >= 0) {
        shaded = DcGpuTexture.shadeGrayLanes(
            lanes, gray, offsetLanes, ignoredAlpha);
      } else {
        final texel = lanes >= 0
            ? DcGpuTexture.packLanes(lanes)
            : texture.sampleBilinear(uz * inverse, vz * inverse);
        shaded = gray >= 0
            ? DcGpuTexture.shadeGray(texel, gray, quickOffset, ignoredAlpha)
            : DcGpuTexture.shade(color, texel, off, tsp);
      }
      if (quickFog) {
        shaded = fog.apply(shaded, z, off, tsp, hasOffset: fogOffset);
      }
      colorBuffer[index] = shaded;
      if (writeDepth) depthBuffer[index] = z;
    }
  }

  void _composite(int index, int color, int tsp) {
    color = _sourceColor(index, color, tsp);
    final destinationSecondary = tsp.bit24;
    var destination = _colors[index];
    if (destinationSecondary) {
      final sourceFactor = (tsp >> 29).mask3;
      final destinationFactor = (tsp >> 26).mask3;
      final needsDestination =
          destinationFactor != 0 || (0xcc >> sourceFactor).bit0;
      if (needsDestination && _secondaryValid[index] == 0) {
        throw const DcUnsupported(
            'CORE secondary destination pixel is uninitialized');
      }
      destination = _secondaryValid[index] != 0 ? _secondary[index] : 0;
    }
    final result = _blend(color, destination, tsp);
    _storeColor(index, result, tsp);
  }

  void _storeColor(int index, int color, int tsp) {
    if (tsp.bit24) {
      _secondary[index] = color;
      _secondaryValid[index] = 1;
    } else {
      _colors[index] = color;
    }
  }

  static int _factor(
          int instruction, int other, int sourceAlpha, int destinationAlpha) =>
      switch (instruction) {
        0 => 0,
        1 => 255,
        2 => other,
        3 => 255 - other,
        4 => sourceAlpha,
        5 => 255 - sourceAlpha,
        6 => destinationAlpha,
        _ => 255 - destinationAlpha,
      };

  static int _blendChannel(int src, int dst, int sourceInstruction,
      int destinationInstruction, int sourceAlpha, int destinationAlpha) {
    final sum = div255(src *
            _factor(sourceInstruction, dst, sourceAlpha, destinationAlpha) +
        dst *
            _factor(
                destinationInstruction, src, sourceAlpha, destinationAlpha) +
        127);
    return sum > 255 ? 255 : sum;
  }

  /// [_blendChannel] at bit [shift] with factors the same for every channel.
  @pragma('vm:prefer-inline')
  static int _scaleChannel(
      int source, int destination, int sf, int df, int shift) {
    final sum = div255(((source >> shift).mask8) * sf +
        ((destination >> shift).mask8) * df +
        127);
    return (sum > 255 ? 255 : sum) << shift;
  }

  static int _blend(int source, int destination, int tsp) {
    final sourceInstruction = (tsp >> 29).mask3;
    final destinationInstruction = (tsp >> 26).mask3;
    // ONE/ZERO: (s * 255 + 127) ~/ 255 is s for every channel.
    if (sourceInstruction == 1 && destinationInstruction == 0) {
      return source.mask32;
    }
    final sa = (source >> 24).mask8, da = (destination >> 24).mask8;
    if (sourceInstruction & 6 != 2 && destinationInstruction & 6 != 2) {
      // Alpha and constant factors are the same for every channel; with a
      // factor sum up to 255 no channel saturates and 16-bit lanes suffice.
      final sf = _factor(sourceInstruction, 0, sa, da),
          df = _factor(destinationInstruction, 0, sa, da);
      if (sf + df <= 255) {
        const lanes = 0x00ff00ff00ff00ff;
        final x = DcGpuTexture.toLanes(source) * sf +
            DcGpuTexture.toLanes(destination) * df +
            0x007f007f007f007f;
        // div255 of each lane, exact below 2^16.
        return DcGpuTexture.packLanes(
            ((x + ((x >>> 8) & lanes) + 0x0001000100010001) >>> 8) & lanes);
      }
      // A larger factor sum can saturate: each channel on its own.
      return _scaleChannel(source, destination, sf, df, 0) |
          _scaleChannel(source, destination, sf, df, 8) |
          _scaleChannel(source, destination, sf, df, 16) |
          _scaleChannel(source, destination, sf, df, 24);
    }
    return _blendChannel(source.mask8, destination.mask8, sourceInstruction,
            destinationInstruction, sa, da) |
        (_blendChannel((source >> 8).mask8, (destination >> 8).mask8,
                sourceInstruction, destinationInstruction, sa, da) <<
            8) |
        (_blendChannel((source >> 16).mask8, (destination >> 16).mask8,
                sourceInstruction, destinationInstruction, sa, da) <<
            16) |
        (_blendChannel(
                sa, da, sourceInstruction, destinationInstruction, sa, da) <<
            24);
  }

  bool _flushVerticalScale({bool finalSource = true}) {
    // Framebuffer output stages the scene; strip output retains only required source rows.
    // Hardware line-buffer latency and channel rounding remain unmeasured.
    final factor = read(0xf4).mask16;
    // Type B stores alternating filtered source lines in a half-height frame.
    // Field Select has no effect when type-B interlacing is disabled.
    final fieldOffset = read(0xf4) & 0x60000 == 0x60000 ? 1024 : 0;
    var minX = 2048, minY = 2048, maxX = -1, maxY = -1;
    for (final key in _scalerTiles.keys) {
      final x = (key.mask6) * 32, y = (key >> 6) * 32;
      if (x < minX) minX = x;
      if (y < minY) minY = y;
      if (x + 31 > maxX) maxX = x + 31;
      if (y + 31 > maxY) maxY = y + 31;
    }
    final xClip = read(0x68), yClip = read(0x6c);
    final xStep = read(0xf4).bit16 ? 2 : 1;
    final sourceMinX = (xClip.mask11) * xStep;
    final sourceMaxX = ((xClip >> 16) + 1) * xStep - 1;
    if (minX < sourceMinX) minX = sourceMinX;
    if (maxX > sourceMaxX) maxX = sourceMaxX;
    if (minX > maxX || minY > maxY) {
      _scalerTiles.clear();
      _stripScaleRow = -1;
      return true;
    }
    var first = (minY * 1024 + factor - 1) ~/ factor;
    var end = (maxY + 1) * 1024 ~/ factor;
    if (first < (yClip.mask10)) first = yClip.mask10;
    if (end > (yClip >> 16) + 1) end = (yClip >> 16) + 1;
    int source(int x, int y) {
      y = y.clamp(minY, maxY);
      final tile = _scalerTiles[(y ~/ 32) * 64 + x ~/ 32];
      if (tile == null) {
        throw const DcUnsupported(
            'CORE vertical scaler source has missing tiles');
      }
      return tile[(y.mask5) * 32 + (x.mask5)];
    }

    final outer = read(0x118).mask8, center = (read(0x118) >> 8).mask8;
    int filtered(int x, int y) {
      final b = source(x, y);
      if (factor <= 1024) return b;
      final a = source(x, y - 1), c = source(x, y + 1);
      var result = 0;
      for (var shift = 0; shift < 32; shift += 8) {
        final value = ((((a >> shift).mask8) * outer +
                    ((b >> shift).mask8) * center +
                    ((c >> shift).mask8) * outer) ~/
                256)
            .clamp(0, 255);
        result |= value << shift;
      }
      return result;
    }

    final retained = Uint32List.fromList(_colors);
    try {
      final firstTile = _stripScaleRow < 0
          ? first ~/ 32
          : (first ~/ 32 > _stripScaleRow ? first ~/ 32 : _stripScaleRow);
      for (var ty = firstTile; ty * 32 < end; ty++) {
        if (!finalSource) {
          final lastRow = ((ty + 1) * 32 - 1).clamp(0, yClip >> 16);
          final lastPosition = lastRow * factor + fieldOffset;
          final needed = lastPosition ~/ 1024 +
              (lastPosition & 1023 != 0 ? 1 : 0) +
              (factor > 1024 ? 1 : 0);
          if (lastRow >= end || needed > maxY) break;
        }
        if (_stripLines != 0 && ty * 32 ~/ _stripLines > _stripConsumed + 2) {
          _stripScaleRow = ty;
          _stripWaiting = true;
          return false;
        }
        for (var tx = minX ~/ 32; tx <= maxX ~/ 32; tx++) {
          _colors.setRange(0, 1024, _zeroWords);
          for (var y = 0; y < 32; y++) {
            final py = ty * 32 + y;
            if (py < first || py >= end) continue;
            final position = py * factor + fieldOffset;
            final row = position ~/ 1024, fraction = position.mask10;
            for (var x = 0; x < 32; x++) {
              final px = tx * 32 + x;
              if (px < minX || px > maxX) continue;
              final a = filtered(px, row);
              if (fraction == 0) {
                _colors[y * 32 + x] = a;
                continue;
              }
              final b = filtered(px, row + 1);
              var color = 0;
              for (var shift = 0; shift < 32; shift += 8) {
                color |= (((((a >> shift).mask8) * (1024 - fraction) +
                            ((b >> shift).mask8) * fraction) ~/
                        1024)) <<
                    shift;
              }
              _colors[y * 32 + x] = color;
            }
          }
          _writeTile(tx * 32, ty * 32, scaledFirst: first, scaledEnd: end);
        }
        if (_stripLines != 0 &&
            ((finalSource && (ty + 1) * 32 >= end) ||
                (ty + 1) * 32 > (yClip >> 16) ||
                (ty + 1) * 32 % _stripLines == 0)) {
          _stripProduced = ty * 32 ~/ _stripLines;
        }
        if (_stripLines != 0) _stripScaleRow = ty + 1;
      }
    } finally {
      _colors.setAll(0, retained);
      if (!finalSource && _stripScaleRow >= 0) {
        final nextPosition = _stripScaleRow * 32 * factor + fieldOffset;
        final firstNeeded = nextPosition ~/ 1024 - (factor > 1024 ? 1 : 0);
        _scalerTiles
            .removeWhere((key, _) => (key >> 6) * 32 + 31 < firstNeeded);
      }
    }
    if (!finalSource) return true;
    _scalerTiles.clear();
    _stripScaleRow = -1;
    return true;
  }

  /// Defers the tiles of the render that was just recorded on [compute],
  /// unless they go through the strip buffer or the scaler.
  void _deferRender(DcCompute compute) {
    _deferring =
        deferTiles && _stripLines == 0 && read(0xf4) & 0xffff == 1024;
    if (!_deferring) return;
    _deferredCompute = compute;
    const offsets = [0x48, 0x4c, 0x60, 0x64, 0x68, 0x6c, 0xf4];
    for (var i = 0; i < offsets.length; i++) {
      _deferredRegisters[i] = read(offsets[i]);
    }
  }

  /// FB_W_CTRL if the program can pack the deferred tiles: into a 16-bit
  /// format at full width and in one bank.
  int? get _packControl {
    final control = _deferredRegisters[0], start = _deferredRegisters[2];
    return _deferring &&
            control.mask3 <= 3 &&
            start & 0x01000001 == 0 &&
            !_deferredRegisters[6].bit16 &&
            Endian.host == Endian.little
        ? control
        : null;
  }

  void _deferTile(int tile) {
    if (_deferred.isEmpty) _watchTiles();
    _deferred.add(tile);
  }

  /// Watches the bytes that the deferred tiles may write, so that a writer
  /// of them writes the tiles first.
  void _watchTiles() {
    final start = _deferredRegisters[2], stride = _deferredRegisters[1] * 8;
    final first = start & 0x7fffff;
    // Up to 2048 pixels of 4 bytes after the start of the last row.
    final end = first + (_deferredRegisters[5] >> 16) * stride + 2048 * 4;
    _pages.onWatched = flushTiles;
    if (!start.bit24) {
      _pages.watch(first, end, 0, 0);
    } else {
      final low = (first >> 1) & 0x3ffffc, high = (end >> 1) + 4;
      _pages.watch(low, high, low + 0x400000, high + 0x400000);
    }
  }

  bool _waitRequested = false;

  /// Whether STARTRENDER came before the results of the last render: the core
  /// stops for them, and then the render starts.
  bool _startQueued = false;

  /// The register writes since [_startQueued] was set, which take effect after
  /// the render: without the stop it would have ended before them.
  final _lateWrites = <(int, int)>[];

  void _writeLate() {
    final writes = [..._lateWrites];
    _lateWrites.clear();
    for (final (offset, value) in writes) {
      write(offset, value);
    }
  }

  /// The renders for which the scanout holds the rows whose tiles have not
  /// come, because the results of a render were late for the next one. A core
  /// that renders each field would otherwise show the picture before.
  int _holdingRenders = 0;
  static const _holdAfterLate = 60;

  /// Whether the scanout holds its rows until the results of the render come,
  /// instead of repeating the picture before.
  bool get holdsScanout => _holdingRenders > 0;

  /// Keeps [holdsScanout] for the next renders.
  void keepHolding() => _holdingRenders = _holdAfterLate;

  /// Whether results that have not come may write the VRAM bytes [start, end).
  bool awaits(int start, int end) =>
      _deferred.isNotEmpty &&
      _pages.watches(start, end) &&
      computeWait != null;

  /// Whether a CPU/DMA access or scanout hit deferred tiles whose GPU
  /// results had not arrived yet.
  bool get waitRequested => _waitRequested;

  /// Writes the deferred tiles to VRAM. On a sink that cannot wait, tiles
  /// whose results have not come stay deferred and are written at a later
  /// call, after the bytes that wanted them; the core stops for the results
  /// after the end of the render ([computeWait]), so this happens only when
  /// a reader comes within the batch of devices that ends the render.
  void flushTiles() {
    if (_deferred.isEmpty) return;
    final compute = _deferredCompute!;
    if (compute.fetching != null) {
      _waitRequested = true;
      _watchTiles();
      return;
    }
    _waitRequested = false;
    if (_holdingRenders > 0) _holdingRenders--;
    _pages.unwatch();
    _flushing = true;
    try {
      final out = compute.output;
      for (final tile in _deferred) {
        final slot = compute.entrySlot(tile.mask16);
        if (compute.packed && slot >= 0) {
          final x = ((tile >> 16).mask6) * 32, y = (tile >> 24) * 32;
          final pixels = compute.output16, base = compute.packedBase(slot);
          final metrics = RenderMetrics.active;
          if (metrics == null) {
            _writePackedTile(x, y, pixels, base);
          } else {
            metrics.measure(
                'writeTile', () => _writePackedTile(x, y, pixels, base));
          }
          continue;
        }
        _writeTile(((tile >> 16).mask6) * 32, (tile >> 24) * 32,
            pixels: slot >= 0 ? out : _colors,
            pixelBase: slot >= 0 ? slot * 1024 : 0);
      }
    } finally {
      _flushing = false;
      _deferred.clear();
    }
  }

  /// Writes the deferred tiles, or drops them when their results have not
  /// come, as the next render or a new program reuses the buffers.
  void settleTiles() {
    if (computeWait != null) {
      _dropTiles();
    } else {
      flushTiles();
    }
  }

  /// The results of the GPU that the deferred tiles wait for, while they
  /// are not on the host; null on a sink that waits by itself.
  Future<void>? get computeWait =>
      _deferred.isEmpty ? null : _deferredCompute!.fetching;

  /// Whether the core should stop for [computeWait] before it runs on: the
  /// render has ended, so the next CPU steps may read its tiles.
  bool get waitsForCompute => !busy && computeWait != null;

  void _dropTiles() {
    _waitRequested = false;
    _deferred.clear();
    _pages.unwatch();
  }

  /// Writes the deferred tiles first if they may write any of the VRAM
  /// bytes [start, end), which are about to be read.
  void touch(int start, int end) {
    if (_deferred.isNotEmpty && _pages.watches(start, end)) flushTiles();
  }

  /// Whether tiles wait for their writes to VRAM.
  bool get deferred => _deferred.isNotEmpty;

  /// A register that [_writeTile] reads, as it was at the render of the
  /// deferred tiles while they are written.
  int _tileRegister(int offset) => _flushing
      ? _deferredRegisters[switch (offset) {
          0x48 => 0,
          0x4c => 1,
          0x60 => 2,
          0x64 => 3,
          0x68 => 4,
          0x6c => 5,
          _ => 6,
        }]
      : read(offset);

  void _writeTile(int originX, int originY,
      {int? scaledFirst,
      int? scaledEnd,
      Uint32List? pixels,
      int pixelBase = 0}) {
    final metrics = RenderMetrics.active;
    if (metrics == null) {
      return _writeTilePixels(originX, originY, scaledFirst: scaledFirst,
          scaledEnd: scaledEnd, pixels: pixels, pixelBase: pixelBase);
    }
    return metrics.measure('writeTile', () => _writeTilePixels(originX, originY,
        scaledFirst: scaledFirst, scaledEnd: scaledEnd, pixels: pixels,
        pixelBase: pixelBase));
  }

  /// Writes a tile of 16-bit [pixels] from [base] to the framebuffer, as
  /// [_writeTilePixels] writes one of colors.
  void _writePackedTile(int originX, int originY, Uint16List pixels, int base) {
    final xClip = _tileRegister(0x68), yClip = _tileRegister(0x6c);
    final stride = _tileRegister(0x4c) * 8;
    if (stride == 0) throw const DcUnsupported('CORE zero framebuffer stride');
    final start = _tileRegister(0x60) & 0x7fffff;
    var left = xClip.mask11 - originX, right = (xClip >> 16) + 1 - originX;
    var top = yClip.mask10 - originY, bottom = (yClip >> 16) + 1 - originY;
    if (left < 0) left = 0;
    if (right > 32) right = 32;
    if (top < 0) top = 0;
    if (bottom > 32) bottom = 32;
    if (left >= right) return;
    final halves = _vramHalves;
    final words = isDart2Wasm ? _deferredCompute!.output : null;
    for (var y = top; y < bottom; y++) {
      final row = (start + (originY + y) * stride + originX * 2) >> 1;
      final first = row + left, end = row + right;
      if (end > halves.length) {
        throw const DcUnsupported('CORE framebuffer write outside retail VRAM');
      }
      _pages.mark(first * 2);
      _pages.mark(end * 2 - 1);
      final from = base + y * 32 + left;
      if (words == null) {
        halves.setRange(first, end, pixels, from);
        continue;
      }
      final bytes = memory, shift = from - first;
      for (var i = first; i < end; i++) {
        final k = i + shift, pixel = words[k >> 1] >> (k.mask1 << 4);
        bytes[i * 2] = pixel;
        bytes[i * 2 + 1] = pixel >> 8;
      }
    }
  }

  void _writeTilePixels(int originX, int originY,
      {int? scaledFirst,
      int? scaledEnd,
      Uint32List? pixels,
      int pixelBase = 0}) {
    final src = pixels ?? _colors;
    if (scaledFirst == null && _tileRegister(0xf4) & 0xffff != 1024) {
      _scalerTiles[(originY ~/ 32) * 64 + originX ~/ 32] =
          Uint32List(1024)..setRange(0, 1024, src, pixelBase);
      return;
    }
    final xClip = _tileRegister(0x68);
    final yClip = scaledFirst == null
        ? _tileRegister(0x6c)
        : scaledFirst | ((scaledEnd! - 1) << 16);
    final pack = _tileRegister(0x48);
    final mode = pack.mask3, kval = (pack >> 8).mask8;
    final threshold = (pack >> 16).mask8;
    final dither = mode <= 3 && pack.bit3;
    final bytes = mode <= 3
        ? 2
        : mode == 4
            ? 3
            : 4;
    final stride = _tileRegister(0x4c) * 8;
    final halfWidth = _tileRegister(0xf4).bit16;
    if (stride == 0) throw const DcUnsupported('CORE zero framebuffer stride');
    final ranks = dither
        ? const [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]
        : null;
    final rgbShift = mode == 2 ? 4 : 3, greenShift = mode == 1 ? 2 : rgbShift;
    final step = halfWidth ? 2 : 1;
    for (var y = 0; y < 32; y++) {
      final py = originY + y;
      if (py < (yClip.mask10) || py > (yClip >> 16)) continue;
      final start = _tileRegister(
          _stripLines != 0 && (py ~/ _stripLines).isOdd ? 0x64 : 0x60);
      final memoryRow = _stripLines == 0 ? py : py % _stripLines;
      final rowAddress = (start & 0x7fffff) + memoryRow * stride;
      final interleaved = start.bit24;
      final first = rowAddress + originX * 2;
      if (bytes == 2 &&
          !halfWidth &&
          !interleaved &&
          originX >= (xClip.mask11) &&
          originX + 31 <= (xClip >> 16) &&
          first >= 0 &&
          first + 64 <= memory.length) {
        _writeRow16(src, pixelBase + y * 32, first, mode, kval, threshold,
            ranks == null ? null : (py.mask2) * 4, rgbShift, greenShift);
        continue;
      }
      // One stamp per run of bytes on the same page keeps the newest stamp.
      var markedPage = -1;
      for (var x = 0; x < 32; x += step) {
        final px = halfWidth ? (originX + x) ~/ 2 : originX + x;
        if (px < (xClip.mask11) || px > (xClip >> 16)) continue;
        var color = src[pixelBase + y * 32 + x];
        if (halfWidth) {
          // System Architecture 3.4.11.1: average adjacent accumulation pixels.
          // Half-integer channels truncate here; physical rounding is unverified.
          final other = src[pixelBase + y * 32 + x + 1];
          var average = 0;
          for (var shift = 0; shift < 32; shift += 8) {
            average |=
                ((((color >> shift).mask8) + ((other >> shift).mask8)) ~/ 2) <<
                    shift;
          }
          color = average.mask32;
        }
        final a = color >> 24;
        var r = (color >> 16).mask8, g = (color >> 8).mask8, b = color.mask8;
        if (ranks != null) {
          // Provisional ordered pattern; the manual specifies enable/formats, not the matrix.
          final rank = ranks[(py.mask2) * 4 + (px.mask2)];
          r = (r + ((rank << rgbShift) >> 4)).clamp(0, 255);
          b = (b + ((rank << rgbShift) >> 4)).clamp(0, 255);
          g = (g + ((rank << greenShift) >> 4)).clamp(0, 255);
        }
        final value = switch (mode) {
          0 =>
            ((kval & 128) << 8) | ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3),
          1 => ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3),
          2 => ((a >> 4) << 12) | ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4),
          3 => ((a >= threshold ? 1 : 0) << 15) |
              ((r >> 3) << 10) |
              ((g >> 3) << 5) |
              (b >> 3),
          5 => (kval << 24) | (color.mask24),
          _ => color,
        };
        final address = rowAddress + px * bytes;
        if (address < 0 || address + bytes > memory.length) {
          throw const DcUnsupported(
              'CORE framebuffer write outside retail VRAM');
        }
        if ((address.mask2) + bytes <= 4) {
          // Within one 4-byte group the bytes stay consecutive and on one page.
          final offset = interleaved
              ? (address.mask2) |
                  ((address >> 1) & 0x3ffffc) |
                  ((address & 4) << 20)
              : address;
          if (offset >> 12 != markedPage) {
            markedPage = offset >> 12;
            _pages.mark(offset);
          }
          memory[offset] = value.mask8;
          memory[offset + 1] = (value >> 8).mask8;
          if (bytes == 4) {
            memory[offset + 2] = (value >> 16).mask8;
            memory[offset + 3] = (value >> 24).mask8;
          } else if (bytes == 3) {
            memory[offset + 2] = (value >> 16).mask8;
          }
          continue;
        }
        for (var i = 0; i < bytes; i++) {
          final byte = address + i;
          final offset = interleaved
              ? (byte.mask2) | ((byte >> 1) & 0x3ffffc) | ((byte & 4) << 20)
              : byte;
          if (offset >> 12 != markedPage) {
            markedPage = offset >> 12;
            _pages.mark(offset);
          }
          memory[offset] = (value >> (8 * i)).mask8;
        }
      }
    }
  }
}

extension on DcGpuRender {
  /// One unclipped tile row of 16-bit pixels in linear VRAM; the same
  /// conversion as the general [DcGpuRender._writeTile] loop.
  @pragma('vm:prefer-inline')
  static int _pack565(int color, int add) {
    var lanes =
        (((color & 0xff0000) << 4) | ((color & 0xff00) << 2) | (color.mask8)) +
            add;
    final sat = (lanes >> 8) & 0x100401;
    lanes |= (sat << 8) - sat;
    return ((lanes >> 12) & 0xf800) |
        ((lanes >> 7) & 0x7e0) |
        ((lanes >> 3).mask5);
  }

  static const _native64 = !identical(0, 0.0);

  @pragma('vm:prefer-inline')
  static int _pack565Pair(int c0, int c1, int addPair) {
    var lanes =
        ((((c0 & 0xff0000) << 4) | ((c0 & 0xff00) << 2) | (c0.mask8)) |
                ((((c1 & 0xff0000) << 4) | ((c1 & 0xff00) << 2) | (c1.mask8)) <<
                    30)) +
            addPair;
    final sat = (lanes >> 8) & 0x4010040100401;
    lanes |= (sat << 8) - sat;
    final p0 = ((lanes >> 12) & 0xf800) |
        ((lanes >> 7) & 0x7e0) |
        ((lanes >> 3).mask5);
    final hi = lanes >>> 30;
    final p1 = ((hi >> 12) & 0xf800) | ((hi >> 7) & 0x7e0) | ((hi >> 3).mask5);
    return p0 | (p1 << 16);
  }

  static final _ranks = Int32List.fromList(
      const [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]);
  static final _dither565 = Int32List.fromList([
    for (final rank in const [
      0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5
    ])
      (((rank << 3) >> 4) << 20) |
          (((rank << 2) >> 4) << 10) |
          ((rank << 3) >> 4),
  ]);

  @pragma('vm:prefer-inline')
  static int _pack565Plain(int c) =>
      ((c >> 8) & 0xf800) | ((c >> 5) & 0x7e0) | ((c >> 3).mask5);

  @pragma('vm:unsafe:no-bounds-checks')
  void _writeRow16(Uint32List colors, int row, int first, int mode, int kval,
      int threshold, int? rankRow, int rgbShift, int greenShift) {
    final words = _vramWords;
    _pages.mark(first);
    _pages.mark(first + 63);
    if (mode == 1 && !first.bit0) {
      if (rankRow == null) {
        if (first & 3 == 0) {
          final u32 = _vramU32;
          final at = first >> 2;
          for (var x = 0; x < 16; x++) {
            final i = row + (x << 1);
            u32[at + x] =
                _pack565Plain(colors[i]) | (_pack565Plain(colors[i + 1]) << 16);
          }
          return;
        }
        final halves = _vramHalves;
        final at = first >> 1;
        for (var x = 0; x < 32; x += 4) {
          halves[at + x] = _pack565Plain(colors[row + x]);
          halves[at + x + 1] = _pack565Plain(colors[row + x + 1]);
          halves[at + x + 2] = _pack565Plain(colors[row + x + 2]);
          halves[at + x + 3] = _pack565Plain(colors[row + x + 3]);
        }
        return;
      }
      // R, G and B in 10-bit lanes: one add applies the dither, and the
      // carry out of each lane saturates it.
      final d = _dither565;
      final a0 = d[rankRow],
          a1 = d[rankRow + 1],
          a2 = d[rankRow + 2],
          a3 = d[rankRow + 3];
      if (first & 3 == 0) {
        final u32 = _vramU32;
        final at = first >> 2;
        if (_native64) {
          final pair0 = a0 | (a1 << 30);
          final pair1 = a2 | (a3 << 30);
          for (var x = 0; x < 16; x += 2) {
            final i = row + (x << 1);
            u32[at + x] = _pack565Pair(colors[i], colors[i + 1], pair0);
            u32[at + x + 1] = _pack565Pair(colors[i + 2], colors[i + 3], pair1);
          }
        } else {
          for (var x = 0; x < 16; x += 2) {
            final i = row + (x << 1);
            u32[at + x] =
                _pack565(colors[i], a0) | (_pack565(colors[i + 1], a1) << 16);
            u32[at + x + 1] = _pack565(colors[i + 2], a2) |
                (_pack565(colors[i + 3], a3) << 16);
          }
        }
        return;
      }
      final halves = _vramHalves;
      final at = first >> 1;
      for (var x = 0; x < 32; x += 4) {
        halves[at + x] = _pack565(colors[row + x], a0);
        halves[at + x + 1] = _pack565(colors[row + x + 1], a1);
        halves[at + x + 2] = _pack565(colors[row + x + 2], a2);
        halves[at + x + 3] = _pack565(colors[row + x + 3], a3);
      }
      return;
    }
    if (rankRow == null && first & 3 == 0) {
      final u32 = _vramU32;
      final at = first >> 2;
      if (mode == 0) {
        final kBit = (kval & 128) << 8;
        for (var x = 0; x < 16; x++) {
          final i = row + (x << 1);
          final c0 = colors[i], c1 = colors[i + 1];
          final p0 = kBit |
              ((c0 >> 9) & 0x7c00) |
              ((c0 >> 6) & 0x3e0) |
              ((c0 >> 3).mask5);
          final p1 = kBit |
              ((c1 >> 9) & 0x7c00) |
              ((c1 >> 6) & 0x3e0) |
              ((c1 >> 3).mask5);
          u32[at + x] = p0 | (p1 << 16);
        }
        return;
      }
      if (mode == 2) {
        for (var x = 0; x < 16; x++) {
          final i = row + (x << 1);
          final c0 = colors[i], c1 = colors[i + 1];
          final p0 = ((c0 >> 16) & 0xf000) |
              ((c0 >> 12) & 0x0f00) |
              ((c0 >> 8) & 0x00f0) |
              ((c0 >> 4).mask4);
          final p1 = ((c1 >> 16) & 0xf000) |
              ((c1 >> 12) & 0x0f00) |
              ((c1 >> 8) & 0x00f0) |
              ((c1 >> 4).mask4);
          u32[at + x] = p0 | (p1 << 16);
        }
        return;
      }
    }
    final ranks = _ranks;
    for (var x = 0; x < 32; x++) {
      final color = colors[row + x];
      var r = (color >> 16).mask8, g = (color >> 8).mask8, b = color.mask8;
      if (rankRow != null) {
        final rank = ranks[rankRow + (x.mask2)];
        final rgb = (rank << rgbShift) >> 4, green = (rank << greenShift) >> 4;
        r += rgb;
        b += rgb;
        g += green;
        if (r > 255) r = 255;
        if (g > 255) g = 255;
        if (b > 255) b = 255;
      }
      final value = switch (mode) {
        0 =>
          ((kval & 128) << 8) | ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3),
        1 => ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3),
        2 =>
          ((color >> 28) << 12) | ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4),
        _ => ((color >> 24 >= threshold ? 1 : 0) << 15) |
            ((r >> 3) << 10) |
            ((g >> 3) << 5) |
            (b >> 3),
      };
      words.setUint16LE(first + x * 2, value);
    }
  }
}

class _Vertex {
  _Vertex(this.x, this.y, this.z, this.color);
  double x, y, z, u = 0, v = 0;
  int color, offsetColor = 0;
}

class _Fragment {
  const _Fragment(
      this.depth, this.color, this.tsp, this.writeDepth, this.order);
  final double depth;
  final int color, tsp, order;
  final bool writeDepth;
}
