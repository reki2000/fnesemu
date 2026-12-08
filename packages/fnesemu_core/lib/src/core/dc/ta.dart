import 'dart:typed_data';

import '../../benchmark_metrics.dart';
import '../../state.dart';
import '../../util/uint8list.dart';
import 'fault.dart';
import 'vram_pages.dart';

/// Functional HOLLY2 parameter conversion and object lists, System Architecture §3.7.
/// Input and VRAM writes complete synchronously; FIFO and cache timing are pending.
class DcTa {
  DcTa(this.memory, {required this.onNormal, required this.onError})
      : _memU32 = memory.offsetInBytes & 3 == 0
            ? Uint32List.view(
                memory.buffer, memory.offsetInBytes, memory.length >> 2)
            : null;
  final Uint8List memory;
  final Uint32List? _memU32;
  late final _pages = DcVramPages.of(memory);
  final void Function(int) onNormal, onError;
  int objectBase = 0, parameterBase = 0, objectLimit = 0, parameterLimit = 0;
  int nextObject = 0, currentParameter = 0, globalClip = 0, allocation = 0;
  int nextObjectInitial = 0;
  int _activeAllocation = 0;
  int _width = 1, _height = 1, _list = -1, _ended = 0;
  int _pcw = 0, _isp = 0, _tsp = 0, _texture = 0, _tsp1 = 0, _texture1 = 0;
  int _stripLength = 1, _clipMode = 0, _triangle = 0;
  bool _sprite = false, _modifier = false;
  int _spriteColor = 0, _spriteOffset = 0;
  List<double>? _face, _faceOffset, _face1;
  final _packet = Uint32List(16);
  bool _hasPending = false;
  List<int> _clip = [0, 0, 39, 14];
  final _vertexBuf = List<Uint32List>.generate(8, (_) => Uint32List(11));
  final _vx = Float64List(8);
  final _vy = Float64List(8);
  var _vertexLen = Int32List(8);
  int _vertexCount = 0;

  /// The tile masks of the primitive [_emit] writes, reused across calls.
  final _tileMasks = Uint32List(1024);
  final _tileSeen = Uint8List(1024);
  final _touchedTiles = Int32List(1024);
  int _touchedCount = 0;
  final _blocks = <List<_Block>>[];
  // the tiles that the triangles of the open modifier volume reach
  final _volumeTileSeen = Uint8List(1024);
  final _volumeTileList = Int32List(1024);
  int _volumeTileCount = 0;
  bool _initialized = false, _header = false;

  void _clearVolumeTiles() {
    for (var i = 0; i < _volumeTileCount; i++) {
      _volumeTileSeen[_volumeTileList[i]] = 0;
    }
    _volumeTileCount = 0;
  }

  void saveState(StateWriter writer) {
    writer.section('dc.gpu.ta');
    writer.int64(memory.length);
    writer.ints([
      objectBase,
      parameterBase,
      objectLimit,
      parameterLimit,
      nextObject,
      currentParameter,
      globalClip,
      allocation,
      nextObjectInitial,
      _activeAllocation,
      _width,
      _height,
      _list,
      _ended,
      _pcw,
      _isp,
      _tsp,
      _texture,
      _tsp1,
      _texture1,
      _stripLength,
      _clipMode,
      _triangle,
      _spriteColor,
      _spriteOffset
    ]);
    for (final flag in [_sprite, _modifier, _initialized, _header]) {
      writer.boolean(flag);
    }
    for (final face in [_face, _faceOffset, _face1]) {
      writer.boolean(face != null);
      if (face != null) writer.floats(face);
    }
    writer.boolean(_hasPending);
    if (_hasPending) writer.ints(_packet.sublist(0, 8));
    writer.ints(_clip);
    writer.int32(_vertexCount);
    for (var i = 0; i < _vertexCount; i++) {
      writer.ints(_vertexBuf[i].sublist(0, _vertexLen[i]));
    }
    writer.int32(_blocks.length);
    for (final list in _blocks) {
      writer.int32(list.length);
      for (final block in list) {
        writer.ints([block.address, block.words, block.used]);
      }
    }
    final volumeTiles = [
      for (var i = 0; i < _volumeTileCount; i++) _volumeTileList[i]
    ]..sort();
    writer.ints(volumeTiles);
  }

  void loadState(StateReader reader) {
    reader.section('dc.gpu.ta');
    final memorySize = reader.int64(), v = reader.ints();
    final flags = [for (var i = 0; i < 4; i++) reader.boolean()];
    final faces = [
      for (var i = 0; i < 3; i++) reader.boolean() ? reader.floats() : null
    ];
    final packet = reader.boolean() ? reader.ints() : null;
    final clip = reader.ints();
    bool words(List<int> values) =>
        values.every((value) => value >= 0 && value <= 0xffffffff);
    if (memorySize != memory.length ||
        v.length != 25 ||
        [
          for (var i = 0; i < v.length; i++)
            if (i != 4 && i != 12 && i != 22) v[i]
        ].any((value) => value < 0 || value > 0xffffffff) ||
        v[4] < -128 ||
        v[4] > 0xffffffff ||
        v[10] < 1 ||
        v[10] > 64 ||
        v[11] < 1 ||
        v[11] > 16 ||
        v[12] < -1 ||
        v[12] > 4 ||
        v[13] & ~31 != 0 ||
        ![1, 2, 4, 6].contains(v[20]) ||
        v[21] > 3 ||
        v[22] < 0 ||
        faces.any((face) =>
            face != null &&
            (face.length != 4 ||
                face.any(
                    (value) => !value.isFinite || value < 0 || value > 1))) ||
        (packet != null && (packet.length != 8 || !words(packet))) ||
        clip.length != 4 ||
        clip.any((value) => value < 0) ||
        clip[0] > 63 ||
        clip[1] > 15 ||
        clip[2] > 63 ||
        clip[3] > 15) {
      throw const StateMismatch('TA registers or input state');
    }
    final vertexCount = reader.int32();
    if (vertexCount < 0 || vertexCount > memory.length ~/ 4) {
      throw const StateMismatch('TA vertex layout');
    }
    final vertices = <List<int>>[];
    for (var i = 0; i < vertexCount; i++) {
      final vertex = reader.ints();
      if (vertex.length < 3 || vertex.length > 11 || !words(vertex)) {
        throw const StateMismatch('TA vertex state');
      }
      vertices.add(vertex);
    }
    final listCount = reader.int32();
    if (listCount < 0 || listCount > 5) {
      throw const StateMismatch('TA list layout');
    }
    final blocks = <List<_Block>>[];
    for (var i = 0; i < listCount; i++) {
      final count = reader.int32();
      if (count < 0 || count > 1024) {
        throw const StateMismatch('TA tile layout');
      }
      final list = <_Block>[];
      for (var tile = 0; tile < count; tile++) {
        final fields = reader.ints();
        if (fields.length != 3 ||
            fields[0] < 0 ||
            fields[0] & 3 != 0 ||
            ![8, 16, 32].contains(fields[1]) ||
            fields[0] + fields[1] * 4 > memory.length ||
            fields[2] < 0 ||
            fields[2] >= fields[1]) {
          throw const StateMismatch('TA object-list cursor');
        }
        list.add(_Block(fields[0], fields[1])..used = fields[2]);
      }
      blocks.add(list);
    }
    final volumeTiles = reader.ints();
    if (volumeTiles.any((tile) => tile < 0 || tile >= 1024)) {
      throw const StateMismatch('TA modifier volume tiles');
    }
    objectBase = v[0];
    parameterBase = v[1];
    objectLimit = v[2];
    parameterLimit = v[3];
    nextObject = v[4];
    currentParameter = v[5];
    globalClip = v[6];
    allocation = v[7];
    nextObjectInitial = v[8];
    _activeAllocation = v[9];
    _width = v[10];
    _height = v[11];
    _list = v[12];
    _ended = v[13];
    _pcw = v[14];
    _isp = v[15];
    _tsp = v[16];
    _texture = v[17];
    _tsp1 = v[18];
    _texture1 = v[19];
    _stripLength = v[20];
    _clipMode = v[21];
    _triangle = v[22];
    _spriteColor = v[23];
    _spriteOffset = v[24];
    _sprite = flags[0];
    _modifier = flags[1];
    _initialized = flags[2];
    _header = flags[3];
    _face = faces[0];
    _faceOffset = faces[1];
    _face1 = faces[2];
    _hasPending = packet != null;
    if (packet != null) {
      for (var i = 0; i < 8; i++) {
        _packet[i] = packet[i];
      }
    }
    _clip = clip;
    if (vertices.length > _vertexBuf.length) {
      while (_vertexBuf.length < vertices.length) {
        _vertexBuf.add(Uint32List(11));
      }
      _vertexLen = Int32List(_vertexBuf.length);
    }
    _vertexCount = vertices.length;
    for (var i = 0; i < vertices.length; i++) {
      final src = vertices[i], dst = _vertexBuf[i];
      for (var j = 0; j < src.length; j++) {
        dst[j] = src[j];
      }
      _vertexLen[i] = src.length;
    }
    _blocks
      ..clear()
      ..addAll(blocks);
    _clearVolumeTiles();
    for (final tile in volumeTiles) {
      if (_volumeTileSeen[tile] == 0) {
        _volumeTileSeen[tile] = 1;
        _volumeTileList[_volumeTileCount++] = tile;
      }
    }
  }

  static final _fBits = Uint32List(1);
  static final _fVal = Float32List.view(_fBits.buffer);

  @pragma('vm:prefer-inline')
  double _value(int bits) {
    _fBits[0] = bits;
    return _fVal[0];
  }

  @pragma('vm:prefer-inline')
  void _writeU32(int addr, int word) {
    final u32 = _memU32;
    if (u32 != null) {
      u32[addr >> 2] = word;
    } else {
      memory.setUint32LE(addr, word);
    }
  }

  @pragma('vm:prefer-inline')
  int _readU32(int addr) {
    final u32 = _memU32;
    return u32 != null ? u32[addr >> 2] : memory.getUint32LE(addr);
  }

  Never _illegal(String reason) {
    onError(1 << 4);
    throw DcUnsupported('TA $reason');
  }

  void reset({bool registers = true}) {
    if (registers) {
      objectBase = parameterBase = objectLimit = parameterLimit = 0;
      globalClip = allocation = nextObjectInitial = 0;
    }
    nextObject = currentParameter = 0;
    _activeAllocation = 0;
    _initialized = _header = _sprite = _modifier = false;
    _spriteColor = _spriteOffset = 0;
    _list = -1;
    _ended = _pcw = _isp = _tsp = _texture = _triangle = _clipMode = 0;
    _tsp1 = _texture1 = 0;
    _stripLength = 1;
    _face = _faceOffset = _face1 = null;
    _hasPending = false;
    _vertexCount = 0;
    _blocks.clear();
    _clearVolumeTiles();
    _clip = [0, 0, 39, 14];
  }

  int read(int offset) => switch (offset) {
        0x124 => objectBase,
        0x128 => parameterBase,
        0x12c => objectLimit,
        0x130 => parameterLimit,
        0x134 => nextObject,
        0x138 => currentParameter,
        0x13c => globalClip,
        0x140 => allocation,
        0x144 || 0x160 => 0,
        0x164 => nextObjectInitial,
        _ => throw DcUnsupported('unimplemented TA register: $offset'),
      };

  void write(int offset, int value) {
    switch (offset) {
      case 0x124:
        objectBase = value & 0xffffe0;
      case 0x128:
        parameterBase = value & 0xfffffc;
      case 0x12c:
        objectLimit = value & 0xffffe0;
      case 0x130:
        parameterLimit = value & 0xfffffc;
      case 0x134:
      case 0x138:
        return;
      case 0x13c:
        globalClip = value & 0xf003f;
      case 0x140:
        allocation = value & 0x133333;
      case 0x164:
        nextObjectInitial = value & 0xffffe0;
      case 0x144:
        if (value & 0x80000000 != 0) initialize();
      case 0x160:
        if (value & 0x80000000 != 0) initialize(continuation: true);
      default:
        throw DcUnsupported('unimplemented TA register: $offset');
    }
  }

  int _words(int list) {
    final code = (_activeAllocation >> (list * 4)) & 3;
    return code == 0 ? 0 : 4 << code;
  }

  void initialize({bool continuation = false}) {
    if (continuation && !_initialized) {
      _illegal('continuation before initialization');
    }
    if (_vertexCount != 0 || _hasPending) {
      _illegal('initialization interrupts an unfinished strip or packet');
    }
    _width = (globalClip & 63) + 1;
    _height = ((globalClip >> 16) & 15) + 1;
    // Bring-up accepts the full encoded clip field used by the retail BIOS.
    // This provisionally accepts values that the manual marks as prohibited.
    if (!continuation) {
      nextObject = nextObjectInitial;
      currentParameter = parameterBase;
      _face = _faceOffset = _face1 = null;
      _hasPending = false;
      _stripLength = 1;
      _clipMode = 0;
    }
    _activeAllocation = allocation;
    _blocks.clear();
    var address = objectBase;
    for (var list = 0; list < 5; list++) {
      final words = _words(list);
      final entries = <_Block>[];
      if (words != 0) {
        for (var tile = 0; tile < _width * _height; tile++) {
          _checkObject(address, words * 4);
          // Allocated lists must already be empty before any polygons arrive.
          _pages.markRange(address, 4);
          memory.setUint32LE(address, 0xf0000000);
          entries.add(_Block(address, words));
          address += words * 4;
        }
      }
      _blocks.add(entries);
    }
    _initialized = true;
    _header = false;
    _list = -1;
    _ended = 0;
    _triangle = 0;
    _clearVolumeTiles();
    _clip = [0, 0, 39, 14];
  }

  void _checkObject(int address, int length) {
    // OL_LIMIT identifies the final permitted 32-byte block, not its first byte only.
    if (address < 0 ||
        address + length > memory.length ||
        (_activeAllocation & 0x100000 == 0
            ? address + length > objectLimit + 32
            : address < objectLimit)) {
      onError(1 << 3);
      throw const DcUnsupported('TA object-list allocation overflow');
    }
  }

  void _selectList(int pcw) {
    if (_list >= 0) {
      return; // List type is sampled only at the first header/object set.
    }
    final list = (pcw >> 24) & 7;
    if (list > 4 || _ended & (1 << list) != 0) {
      _illegal('prohibited or repeated list');
    }
    _list = list;
  }

  void accept(Uint8List bytes) {
    final metrics = RenderMetrics.active;
    if (metrics == null) return _accept(bytes);
    return metrics.measure('ta', () => _accept(bytes));
  }

  void _accept(Uint8List bytes) {
    if (bytes.length != 32) {
      throw const DcUnsupported('TA input requires a 32-byte burst');
    }
    if (!_initialized) _illegal('parameter before list initialization');
    final words = _packet;
    final base = _hasPending ? 8 : 0;
    if (bytes.offsetInBytes & 3 == 0) {
      final src = Uint32List.view(bytes.buffer, bytes.offsetInBytes, 8);
      for (var i = 0; i < 8; i++) {
        words[base + i] = src[i];
      }
    } else {
      for (var i = 0; i < 8; i++) {
        words[base + i] = bytes.getUint32LE(i * 4);
      }
    }
    if (_hasPending) {
      _hasPending = false;
    } else {
      final w0 = words[0];
      final type = w0 >> 29;
      final list = _list >= 0 ? _list : (w0 >> 24) & 7;
      final longGlobal = type == 4 &&
          list != 1 &&
          list != 3 &&
          ((w0 >> 4) & 3) == 2 &&
          w0 & 0x44 != 0;
      final longVertex = type == 7 &&
          _header &&
          _list >= 0 &&
          (_sprite ||
              _modifier ||
              (_pcw & 8 != 0 && (_pcw & 0x40 != 0 || ((_pcw >> 4) & 3) == 1)));
      if (longGlobal || longVertex) {
        _hasPending = true;
        return;
      }
    }
    final pcw = words[0], type = pcw >> 29;
    switch (type) {
      case 0:
        _endList();
      case 1:
        _clip = [words[4] & 63, words[5] & 15, words[6] & 63, words[7] & 15];
        if (_clip[0] > _clip[2] ||
            _clip[1] > _clip[3] ||
            _clip[2] > 39 ||
            _clip[3] > 14) {
          _illegal('invalid user clip');
        }
      case 2:
        if (_vertexCount != 0) _illegal('object set interrupts a strip');
        _selectList(pcw);
        _register(words[1], words[4] & 63, words[5] & 15, words[6] & 63,
            words[7] & 15);
      case 4:
        _global(words);
      case 5:
        _global(words, sprite: true);
      case 7:
        _vertex(words);
      default:
        _illegal('unsupported parameter type $type');
    }
  }

  void _global(List<int> words, {bool sprite = false}) {
    if (_vertexCount != 0) _illegal('global header interrupts a strip');
    _selectList(words[0]);
    _pcw = words[0];
    _modifier = _list == 1 || _list == 3;
    if (_modifier) {
      if (sprite || _pcw & 0x80 != 0) _illegal('reserved modifier format');
      final last = _pcw & 0x40 != 0;
      var instruction = last ? words[1] >> 29 : 0;
      // Some input streams place the terminal opcode in bits 25:24. Convert
      // that form to the documented CORE opcode. This compatibility encoding
      // is not established by the available hardware parameter tables.
      if (last && instruction == 0) instruction = (words[1] >> 24) & 3;
      if (last && (instruction == 0 || instruction > 2)) {
        _illegal('modifier last flag and volume instruction disagree '
            '(PCW=${_pcw.toRadixString(16)}, ISP=${words[1].toRadixString(16)})');
      }
      _sprite = false;
      // The PCW marks volume termination. For continuation headers, normalize
      // unused instruction bits to accumulation; behavior of contradictory
      // input fields is a functional tolerance, not hardware-verified.
      _isp = (words[1] & 0x18000000) | (instruction << 29);
      _tsp = _texture = 0;
      _group();
      _header = true;
      return;
    }
    final twoVolumes = _pcw & 0x40 != 0;
    if (twoVolumes && (sprite || _pcw & 0x80 == 0 || ((_pcw >> 4) & 3) == 1)) {
      _illegal('reserved two-volume format');
    }
    if (sprite && ((_pcw & 0x32) != 0 || (_pcw & 8 != 0 && _pcw & 1 == 0))) {
      _illegal('sprite requires packed flat color and 16-bit textured UV');
    }
    _sprite = sprite;
    _spriteColor = words[4];
    _spriteOffset = words[5];
    _group();
    final colorType = (_pcw >> 4) & 3;
    if (twoVolumes && colorType == 2) {
      _face = [for (var i = 8; i < 12; i++) _component(words[i])];
      _face1 = [for (var i = 12; i < 16; i++) _component(words[i])];
      _faceOffset = _face;
    } else if (colorType == 2) {
      final start = _pcw & 4 != 0 ? 8 : 4;
      _face = [for (var i = start; i < start + 4; i++) _component(words[i])];
      if (_pcw & 4 != 0) {
        _faceOffset = [for (var i = 12; i < 16; i++) _component(words[i])];
      }
    } else if (colorType == 3 &&
        (_face == null || (twoVolumes && _face1 == null))) {
      _illegal('intensity mode 2 has no preceding face color');
    }
    // Non-textured parameters force Offset to zero (System Architecture section 3.7.6.2).
    final flags = (_pcw & 15) & (_pcw & 8 != 0 ? 15 : 11);
    _isp = (words[1] & 0xfc3fffff) | (flags << 22);
    _tsp = words[2];
    _texture = words[3];
    _tsp1 = twoVolumes ? words[4] : 0;
    _texture1 = twoVolumes ? words[5] : 0;
    if (_pcw & 8 != 0 &&
        colorType >= 2 &&
        (((_texture >> 27) & 7) == 4 ||
            (twoVolumes && ((_texture1 >> 27) & 7) == 4))) {
      _illegal('bump mapping cannot use intensity color input');
    }
    _header = true;
    _triangle = 0;
  }

  void _group() {
    if (_pcw & 0x800000 != 0) {
      _stripLength = const [1, 2, 4, 6][(_pcw >> 18) & 3];
      _clipMode = (_pcw >> 16) & 3;
      if (_clipMode == 1) _illegal('reserved user-clip mode');
    }
  }

  double _component(int word) {
    final value = _value(word);
    if (!value.isFinite) _illegal('nonfinite color');
    return value < 0.0 ? 0.0 : (value > 1.0 ? 1.0 : value);
  }

  int _floatingColor(List<int> words, int start) {
    var color = 0;
    for (var i = start; i < start + 4; i++) {
      color = (color << 8) | (_component(words[i]) * 255).truncate();
    }
    return color & 0xffffffff;
  }

  int _intensityColor(List<int> words, List<double>? face, int index) {
    if (face == null) _illegal('intensity color has no preceding face');
    final intensity = _component(words[index]);
    var color = (face[0] * 255).truncate() << 24;
    for (var i = 1; i < 4; i++) {
      color |= (face[i] * intensity * 255).truncate() << (24 - 8 * i);
    }
    return color & 0xffffffff;
  }

  void _vertex(List<int> words) {
    if (!_header || _list < 0) _illegal('vertex without a global parameter');
    if (_modifier) {
      _modifierVertex(words);
      return;
    }
    if (_sprite) {
      _spriteVertex(words);
      return;
    }
    for (var i = 1; i < 4; i++) {
      if (!_value(words[i]).isFinite) _illegal('nonfinite vertex coordinate');
    }
    if (_pcw & 0x40 != 0) {
      _twoVolumeVertex(words);
      return;
    }
    final colorType = (_pcw >> 4) & 3;
    final textured = _pcw & 8 != 0, offset = textured && _pcw & 4 != 0;
    final color = switch (colorType) {
      0 => words[6],
      1 => _floatingColor(words, textured ? 8 : 4),
      _ => _intensityColor(words, _face, 6),
    };
    final vertex = _vertexBuf[_vertexCount];
    vertex[0] = words[1];
    vertex[1] = words[2];
    vertex[2] = words[3];
    var len = 3;
    if (textured) {
      if (_pcw & 1 != 0) {
        if (!_value(words[4] & 0xffff0000).isFinite ||
            !_value((words[4] & 0xffff) << 16).isFinite) {
          _illegal('nonfinite UV coordinate');
        }
        vertex[len++] = words[4];
      } else {
        if (!_value(words[4]).isFinite || !_value(words[5]).isFinite) {
          _illegal('nonfinite UV coordinate');
        }
        vertex[len++] = words[4];
        vertex[len++] = words[5];
      }
    }
    vertex[len++] = color & 0xffffffff;
    if (offset) {
      vertex[len++] = switch (colorType) {
        0 => words[7],
        1 => _floatingColor(words, 12),
        _ => _intensityColor(words, _faceOffset, 7),
      };
    }
    _finishVertex(len, words[0]);
  }

  void _twoVolumeVertex(List<int> words) {
    final textured = _pcw & 8 != 0, offset = textured && _pcw & 4 != 0;
    final packed = (_pcw >> 4) & 3 == 0;
    final vertex = _vertexBuf[_vertexCount];
    vertex[0] = words[1];
    vertex[1] = words[2];
    vertex[2] = words[3];
    var len = 3;
    for (var slot = 0; slot < 2; slot++) {
      final start = textured ? 4 + slot * 4 : 4 + slot;
      if (textured) {
        if (_pcw & 1 != 0) {
          if (!_value(words[start] & 0xffff0000).isFinite ||
              !_value((words[start] & 0xffff) << 16).isFinite) {
            _illegal('nonfinite two-volume UV');
          }
          vertex[len++] = words[start];
        } else {
          if (!_value(words[start]).isFinite ||
              !_value(words[start + 1]).isFinite) {
            _illegal('nonfinite two-volume UV');
          }
          vertex[len++] = words[start];
          vertex[len++] = words[start + 1];
        }
      }
      final face = slot == 0 ? _face : _face1;
      final baseIdx = textured ? start + 2 : start;
      vertex[len++] = packed
          ? words[baseIdx]
          : _twoVolumeIntensity(words, face, baseIdx);
      if (offset) {
        vertex[len++] = packed
            ? words[start + 3]
            : _twoVolumeIntensity(words, face, start + 3);
      }
    }
    _finishVertex(len, words[0]);
  }

  int _twoVolumeIntensity(List<int> words, List<double>? face, int index) {
    if (face == null) {
      _illegal('two-volume intensity has no preceding face');
    }
    final intensity = _component(words[index]);
    var result = (face[0] * 255).truncate() << 24;
    for (var channel = 1; channel < 4; channel++) {
      result |= (face[channel] * intensity * 255).truncate() <<
          (24 - channel * 8);
    }
    return result & 0xffffffff;
  }

  void _finishVertex(int length, int pcw) {
    _vertexLen[_vertexCount++] = length;
    final end = pcw & 0x10000000 != 0;
    if (end && _vertexCount < 3) {
      _illegal('strip has fewer than three vertices');
    }
    if (end || _vertexCount == _stripLength + 2) {
      _emit();
      if (end) {
        _vertexCount = 0;
        _triangle = 0;
      } else {
        final n = _vertexCount;
        final a = _vertexBuf[n - 2], b = _vertexBuf[n - 1];
        _vertexBuf[n - 2] = _vertexBuf[0];
        _vertexBuf[n - 1] = _vertexBuf[1];
        _vertexBuf[0] = a;
        _vertexBuf[1] = b;
        _vertexLen[0] = _vertexLen[n - 2];
        _vertexLen[1] = _vertexLen[n - 1];
        _vertexCount = 2;
      }
    }
  }

  void _modifierVertex(List<int> words) {
    if (words[0] & 0x10000000 == 0) {
      _illegal('modifier vertex must end its object');
    }
    for (var i = 1; i <= 9; i++) {
      if (!_value(words[i]).isFinite) _illegal('nonfinite modifier coordinate');
    }
    for (var i = 0; i < 3; i++) {
      final base = 1 + i * 3;
      final v = _vertexBuf[i];
      v[0] = words[base];
      v[1] = words[base + 1];
      v[2] = words[base + 2];
      _vertexLen[i] = 3;
    }
    _vertexCount = 3;
    _emit(modifier: true);
    _vertexCount = 0;
    _triangle = 0;
  }

  void _spriteVertex(List<int> words) {
    if (words[0] & 0x10000000 == 0) {
      _illegal('sprite vertex must end its object');
    }
    for (var i = 1; i <= 11; i++) {
      if (!_value(words[i]).isFinite) _illegal('nonfinite sprite coordinate');
    }
    final textured = _pcw & 8 != 0, offset = textured && _pcw & 4 != 0;
    for (var i = 0; i < 4; i++) {
      final vertex = _vertexBuf[i];
      if (i < 3) {
        final base = 1 + i * 3;
        vertex[0] = words[base];
        vertex[1] = words[base + 1];
        vertex[2] = words[base + 2];
      } else {
        vertex[0] = words[10];
        vertex[1] = words[11];
        vertex[2] = 0;
      }
      var len = 3;
      if (textured) {
        final uv = i < 3 ? words[13 + i] : 0;
        if (!_value(uv & 0xffff0000).isFinite ||
            !_value((uv & 0xffff) << 16).isFinite) {
          _illegal('nonfinite sprite UV');
        }
        vertex[len++] = uv;
      }
      vertex[len++] = i < 3 ? _spriteColor : 0;
      if (offset) vertex[len++] = i < 3 ? _spriteOffset : 0;
      _vertexLen[i] = len;
    }
    _vertexCount = 4;
    _emit(quad: true);
    _vertexCount = 0;
    _triangle = 0;
  }

  bool _visible(int x, int y) {
    if (x < 0 || y < 0 || x >= _width || y >= _height) return false;
    final inside =
        x >= _clip[0] && x <= _clip[2] && y >= _clip[1] && y <= _clip[3];
    return _clipMode == 0 || (_clipMode == 2 ? inside : !inside);
  }

  @pragma('vm:unsafe:no-bounds-checks')
  void _emit({bool quad = false, bool modifier = false}) {
    final vCount = _vertexCount;
    final triangles = quad || modifier ? 1 : vCount - 2;
    final tileMasks = _tileMasks, tileSeen = _tileSeen;
    final touchedTiles = _touchedTiles;
    for (var i = 0; i < _touchedCount; i++) {
      final tile = touchedTiles[i];
      tileSeen[tile] = 0;
      tileMasks[tile] = 0;
    }
    final vx = _vx, vy = _vy, vBuf = _vertexBuf;
    for (var j = 0; j < vCount; j++) {
      final v = vBuf[j];
      vx[j] = _value(v[0]).truncateToDouble();
      vy[j] = _value(v[1]).truncateToDouble();
    }
    var touchedCount = 0;
    final width = _width, height = _height;
    final maxBoundX = 0.0 + (width * 32 - 1);
    final maxBoundY = 0.0 + (height * 32 - 1);
    final clipMode = _clipMode;
    final clipL = _clip[0], clipT = _clip[1], clipR = _clip[2], clipB = _clip[3];
    for (var i = 0; i < triangles; i++) {
      // The bounds of the triangle's vertices, or of all for a quad, taken
      // in vertex order as a reduce with math.min and math.max does.
      final first = quad ? 0 : i, end = quad ? vCount : i + 3;
      var minX = vx[first], maxX = minX;
      var minY = vy[first], maxY = minY;
      for (var j = first + 1; j < end; j++) {
        final x = vx[j], y = vy[j];
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
      }
      final left = minX > 0.0 ? minX : 0.0;
      final right = maxX < maxBoundX ? maxX : maxBoundX;
      final top = minY > 0.0 ? minY : 0.0;
      final bottom = maxY < maxBoundY ? maxY : maxBoundY;
      if (left > right || top > bottom) continue;
      final bit = quad || modifier ? 0 : 1 << (30 - i);
      var x0 = left.toInt() >> 5, x1 = right.toInt() >> 5;
      var y0 = top.toInt() >> 5, y1 = bottom.toInt() >> 5;
      if (clipMode == 2) {
        if (x0 < clipL) x0 = clipL;
        if (x1 > clipR) x1 = clipR;
        if (y0 < clipT) y0 = clipT;
        if (y1 > clipB) y1 = clipB;
        if (x0 > x1 || y0 > y1) continue;
      }
      if (clipMode != 3) {
        if (x1 >= width) x1 = width - 1;
        if (y1 >= height) y1 = height - 1;
        for (var y = y0; y <= y1; y++) {
          final row = y * width;
          for (var x = x0; x <= x1; x++) {
            final tile = row + x;
            if (tileSeen[tile] == 0) {
              tileSeen[tile] = 1;
              touchedTiles[touchedCount++] = tile;
            }
            if (bit != 0) tileMasks[tile] |= bit;
          }
        }
      } else {
        for (var y = y0; y <= y1; y++) {
          final row = y * width;
          for (var x = x0; x <= x1; x++) {
            if (_visible(x, y)) {
              final tile = row + x;
              if (tileSeen[tile] == 0) {
                tileSeen[tile] = 1;
                touchedTiles[touchedCount++] = tile;
              }
              if (bit != 0) tileMasks[tile] |= bit;
            }
          }
        }
      }
    }
    if (modifier) {
      // The ISP closes a volume only at its last polygon, so a tile that an
      // earlier triangle of the volume reaches also needs the last polygon,
      // even when that triangle does not reach the tile. The documents do not
      // describe how the TA bins it; this keeps every listed volume closed.
      final volSeen = _volumeTileSeen, volList = _volumeTileList;
      var volCount = _volumeTileCount;
      for (var i = 0; i < touchedCount; i++) {
        final tile = touchedTiles[i];
        if (volSeen[tile] == 0) {
          volSeen[tile] = 1;
          volList[volCount++] = tile;
        }
      }
      if (_isp >> 29 != 0) {
        for (var i = 0; i < volCount; i++) {
          final tile = volList[i];
          if (tileSeen[tile] == 0) {
            tileSeen[tile] = 1;
            touchedTiles[touchedCount++] = tile;
          }
          volSeen[tile] = 0;
        }
        volCount = 0;
      }
      _volumeTileCount = volCount;
    }
    _touchedCount = touchedCount;
    // Provisional BIOS conversion-only path: no OPB means tile coverage must
    // not discard the converted parameters consumed separately by the CPU.
    if (touchedCount != 0 || _blocks[_list].isEmpty) {
      final stride = _vertexLen[0];
      final twoVolumes = !_modifier && !_sprite && _pcw & 0x40 != 0;
      final header = twoVolumes ? 5 : 3;
      final size = (header + _vertexCount * stride) * 4;
      if (currentParameter < 0 ||
          currentParameter + size > memory.length ||
          currentParameter + size - 4 > parameterLimit) {
        onError(1 << 2);
        throw const DcUnsupported('TA ISP/TSP parameter overflow');
      }
      _pages.markRange(currentParameter, size);
      var cursor = currentParameter;
      _writeU32(cursor, _isp);
      cursor += 4;
      _writeU32(cursor, _tsp);
      cursor += 4;
      _writeU32(cursor, _texture);
      cursor += 4;
      if (twoVolumes) {
        _writeU32(cursor, _tsp1);
        cursor += 4;
        _writeU32(cursor, _texture1);
        cursor += 4;
      }
      // One-triangle partitions retain the original strip's alternating winding.
      final swap = !quad && _triangle.isOdd;
      for (var i = 0; i < _vertexCount; i++) {
        final idx = swap && i < 2 ? 1 - i : i;
        final vertex = _vertexBuf[idx];
        final len = _vertexLen[idx];
        for (var j = 0; j < len; j++) {
          _writeU32(cursor, vertex[j]);
          cursor += 4;
        }
      }
      final pointer = (modifier
              ? 0x80000000
              : quad
                  ? 0xa0000000
                  : 0) |
          ((_pcw & 0x80) << 17) |
          (((stride - 3) ~/ (twoVolumes ? 2 : 1)) << 21) |
          // CORE adds its 1 MiB-aligned PARAM_BASE when following this pointer.
          ((currentParameter - (parameterBase & 0xf00000)) >> 2);
      for (var i = 0; i < touchedCount; i++) {
        final tile = touchedTiles[i];
        _append(tile, pointer | tileMasks[tile], merge: modifier);
      }
      currentParameter += size;
    }
    _triangle += triangles;
  }

  void _register(int pointer, int left, int top, int right, int bottom) {
    if (left > right || top > bottom || right > 39 || bottom > 14) {
      _illegal('invalid object-set bounding box');
    }
    for (var y = top; y <= bottom; y++) {
      for (var x = left; x <= right; x++) {
        if (_visible(x, y)) _append(y * _width + x, pointer);
      }
    }
  }

  void _append(int tile, int pointer, {bool merge = false}) {
    // No List suppresses OPB output; BIOS still uses parameter conversion.
    if (_blocks[_list].isEmpty) return;
    final block = _blocks[_list][tile];
    if (merge && block.used > 0) {
      // A modifier triangle that directly follows the last triangle array of
      // the tile in parameter memory joins that array, up to 16 triangles.
      // The renderer reads the same triangles in the same order, and the
      // lists take far less object memory. The documents do not say whether
      // the TA itself packs volumes this way; one game's shadow volumes
      // overflow its object list area without it.
      final last = block.address + (block.used - 1) * 4;
      final previous = _readU32(last);
      final count = (previous >> 25) & 15;
      if (previous >> 29 == 4 &&
          count < 15 &&
          (previous ^ pointer) & 0x01e00000 == 0 &&
          (previous & 0x1fffff) + (count + 1) * 12 == pointer & 0x1fffff) {
        _pages.markRange(last, 4);
        _writeU32(last, previous + (1 << 25));
        return;
      }
    }
    if (block.used == block.words - 1) {
      final bytes = block.words * 4;
      final descending = _activeAllocation & 0x100000 != 0;
      // In descending mode the cursor is the upper boundary of the new block.
      // Subtract this list's block size before linking it (Fig. 3-78).
      final address = descending ? nextObject - bytes : nextObject;
      _checkObject(address, bytes);
      _pages.markRange(block.address + block.used * 4, 4);
      _writeU32(block.address + block.used * 4, 0xe0000000 | address);
      nextObject = descending ? address : address + bytes;
      block.address = address;
      block.used = 0;
    }
    final slot = block.address + block.used++ * 4;
    _pages.markRange(slot, 4);
    _writeU32(slot, pointer);
  }

  void _endList() {
    // With no list open there is no list to terminate or to report. One game
    // sends End of List again after a list ended; the documents do not
    // describe this case, so it is ignored without the parameter error.
    if (_list < 0) return;
    if (_vertexCount != 0) {
      _illegal('end before the last vertex ends its strip');
    }
    for (final block in _blocks[_list]) {
      _pages.markRange(block.address + block.used * 4, 4);
      memory.setUint32LE(block.address + block.used * 4, 0xf0000000);
    }
    final list = _list;
    _ended |= 1 << list;
    _list = -1;
    _clearVolumeTiles();
    _header = false;
    onNormal(1 << [7, 8, 9, 10, 21][list]);
  }
}

class _Block {
  _Block(this.address, this.words);
  int address, used = 0;
  final int words;
}
