import 'dart:typed_data';

import '../../../util/int.dart';
import '../../../util/state.dart';
import '../../../util/bytedata.dart';

/// A vertex as the loader reads it, before the transform.
class GcRawVertex {
  /// The position/normal matrix index, then the texture matrix indices
  /// 0..7, all in rows of the matrix memory.
  final matrix = Int32List(9);

  /// x, y, z.
  final position = Float64List(3);

  /// The normal, then the binormal and the tangent of an NBT vertex.
  final normal = Float64List(9);

  /// Color 0 and color 1 as 0xRRGGBBAA.
  final color = Uint32List(2);

  /// s, t of the eight texture coordinates.
  final tex = Float64List(16);

  bool hasNormal = false, hasColor0 = false, hasColor1 = false;
}

/// The vertex loader: the vertex descriptor (CP 0x50/0x60), the vertex
/// attribute tables (CP 0x70/0x80/0x90), the arrays (CP 0xa0/0xb0) and the
/// default matrix indices (CP 0x30/0x40).
///
/// The attributes of a vertex come in the order PNMTXIDX, TEX0MTXIDX ..
/// TEX7MTXIDX, POS, NRM, CLR0, CLR1, TEX0 .. TEX7 (YAGCD 5.11.5.2).
///
/// Assumption: YAGCD lists CP 0x50..0x57 and 0x60..0x67 as one VCD per
/// format; the descriptor is taken as one register for all formats, and a
/// write to any of the eight addresses sets it.
class GcVertexLoader {
  static const _attributes = 21, _fields = 4;
  static const _pos = 9, _nrm = 10, _col0 = 11, _col1 = 12, _tex0 = 13;

  final Uint8List ram;
  final ByteData _ram;
  final Map<String, int> unimplemented;

  int vcdLo = 0, vcdHi = 0, matrixA = 0, matrixB = 0;
  final vatA = Uint32List(8), vatB = Uint32List(8), vatC = Uint32List(8);
  final arrayBase = Uint32List(16), arrayStride = Uint32List(16);

  /// Per format and attribute: mode (0 none, 1 direct, 2 8-bit index,
  /// 3 16-bit index), component count, component format, element size.
  final _plan = Int32List(8 * _attributes * _fields);
  final _scale = Float64List(8 * _attributes);
  final _size = Int32List(8);
  final _normal3 = Uint8List(8);
  int _dirty = 0xff;

  /// Bumped when a register that changes the loaded vertices is written.
  int generation = 0;

  GcVertexLoader(this.ram, this.unimplemented)
      : _ram = ram.buffer.asByteData(ram.offsetInBytes, ram.lengthInBytes);

  void reset() {
    vcdLo = vcdHi = matrixA = matrixB = 0;
    for (var i = 0; i < 8; i++) {
      vatA[i] = vatB[i] = vatC[i] = 0;
    }
    arrayBase.fillRange(0, 16, 0);
    arrayStride.fillRange(0, 16, 0);
    _dirty = 0xff;
  }

  void saveState(StateWriter s) {
    s.ints([vcdLo, vcdHi, matrixA, matrixB]);
    for (final list in [vatA, vatB, vatC, arrayBase, arrayStride]) {
      s.ints(list);
    }
  }

  void loadState(StateReader s) {
    final f = s.fields(4, 'gc-vertex');
    vcdLo = f[0];
    vcdHi = f[1];
    matrixA = f[2];
    matrixB = f[3];
    for (final list in [vatA, vatB, vatC, arrayBase, arrayStride]) {
      s.intsInto(list);
    }
    _dirty = 0xff;
    generation++;
  }

  void write(int reg, int value) {
    final i = reg.mask3;
    switch (reg & 0xf0) {
      case 0x30:
        matrixA = value;
      case 0x40:
        matrixB = value;
      case 0x50:
        vcdLo = value;
        _dirty = 0xff;
      case 0x60:
        vcdHi = value;
        _dirty = 0xff;
      case 0x70:
        vatA[i] = value;
        _dirty |= 1 << i;
      case 0x80:
        vatB[i] = value;
        _dirty |= 1 << i;
      case 0x90:
        vatC[i] = value;
        _dirty |= 1 << i;
      case 0xa0:
        arrayBase[reg.mask4] = value.mask26;
      case 0xb0:
        arrayStride[reg.mask4] = value.mask8;
      case 0x20:
        // YAGCD lists CP 0x20 without a description. Assumption: it selects
        // what the vertex cache performance counters count, so it does not
        // change the vertices.
        break;
      default:
        final key = 'cp reg 0x${reg.hex}';
        unimplemented[key] = (unimplemented[key] ?? 0) + 1;
    }
    generation++;
  }

  int read(int reg) {
    final i = reg.mask3;
    switch (reg & 0xf0) {
      case 0x30:
        return matrixA;
      case 0x40:
        return matrixB;
      case 0x50:
        return vcdLo;
      case 0x60:
        return vcdHi;
      case 0x70:
        return vatA[i];
      case 0x80:
        return vatB[i];
      case 0x90:
        return vatC[i];
      case 0xa0:
        return arrayBase[reg.mask4];
      case 0xb0:
        return arrayStride[reg.mask4];
      default:
        return 0;
    }
  }

  /// The size in bytes of a vertex of format [vat].
  int vertexSize(int vat) {
    if (_dirty & 1 << vat != 0) _build(vat);
    return _size[vat];
  }

  static const _coordSize = [1, 1, 2, 2, 4, 0, 0, 0];
  static const _colorSize = [2, 3, 4, 2, 3, 4, 0, 0];

  void _build(int vat) {
    _dirty &= ~(1 << vat);
    final a = vatA[vat], b = vatB[vat], c = vatC[vat];
    final dequant = a.bit30;
    _normal3[vat] = (a >> 31).mask1;
    var size = 0;
    for (var n = 0; n < _attributes; n++) {
      final o = (vat * _attributes + n) * _fields;
      int mode, count = 0, format = 0, shift = 0;
      if (n == 0) {
        mode = vcdLo.mask1;
      } else if (n < _pos) {
        mode = (vcdLo >> n).mask1;
      } else if (n < _tex0) {
        mode = (vcdLo >> (9 + (n - _pos) * 2)).mask2;
      } else {
        mode = (vcdHi >> ((n - _tex0) * 2)).mask2;
      }
      var element = 1;
      switch (n) {
        case _pos:
          count = (a.mask1) + 2;
          format = (a >> 1).mask3;
          shift = (a >> 4).mask5;
          element = count * _coordSize[format];
        case _nrm:
          count = a.bit9 ? 9 : 3;
          format = (a >> 10).mask3;
          // the fraction of the normals is fixed: 6 bits for bytes, 14 for
          // halfwords
          shift = _coordSize[format] == 1 ? 6 : 14;
          element = count * _coordSize[format];
        case _col0:
          format = (a >> 14).mask3;
          element = _colorSize[format];
        case _col1:
          format = (a >> 18).mask3;
          element = _colorSize[format];
        default:
          if (n >= _tex0) {
            final t = n - _tex0;
            int bits;
            switch (t) {
              case 0:
                bits = (a >> 21).mask1 | ((a >> 22).mask3) << 1 | ((a >> 25).mask5) << 4;
              case 1:
                bits = b.mask9;
              case 2:
                bits = (b >> 9).mask9;
              case 3:
                bits = (b >> 18).mask9;
              case 4:
                bits = (b >> 27).mask4 | (c.mask5) << 4;
              case 5:
                bits = (c >> 5).mask9;
              case 6:
                bits = (c >> 14).mask9;
              default:
                bits = (c >> 23).mask9;
            }
            count = (bits.mask1) + 1;
            format = (bits >> 1).mask3;
            shift = (bits >> 4).mask5;
            element = count * _coordSize[format];
          }
      }
      if ((n == _pos || n >= _tex0) && _coordSize[format] == 1 && !dequant) {
        shift = 0;
      }
      _plan[o] = mode;
      _plan[o + 1] = count;
      _plan[o + 2] = format;
      _plan[o + 3] = element;
      _scale[vat * _attributes + n] = 1.0 / (1 << shift);
      switch (mode) {
        case 1:
          size += element;
        case 2:
          size += n == _nrm && _normal3[vat] != 0 && count == 9 ? 3 : 1;
        case 3:
          size += n == _nrm && _normal3[vat] != 0 && count == 9 ? 6 : 2;
      }
    }
    _size[vat] = size;
  }

  /// Reads the vertex of format [vat] at [p] of [src] into [v]. Indexed
  /// attributes are read from main memory.
  void load(ByteData src, int p, int vat, GcRawVertex v) {
    if (_dirty & 1 << vat != 0) _build(vat);
    final plan = _plan, base = vat * _attributes;
    final m = v.matrix;
    // the default matrix indices
    m[0] = matrixA.mask6;
    m[1] = (matrixA >> 6).mask6;
    m[2] = (matrixA >> 12).mask6;
    m[3] = (matrixA >> 18).mask6;
    m[4] = (matrixA >> 24).mask6;
    m[5] = matrixB.mask6;
    m[6] = (matrixB >> 6).mask6;
    m[7] = (matrixB >> 12).mask6;
    m[8] = (matrixB >> 18).mask6;
    for (var n = 0; n < 9; n++) {
      if (plan[(base + n) * _fields] != 0) {
        m[n] = src.getUint8(p).mask6;
        p++;
      }
    }
    v.hasNormal = v.hasColor0 = v.hasColor1 = false;
    final tex = v.tex;
    for (var t = 0; t < 16; t++) {
      tex[t] = 0.0;
    }
    for (var n = _pos; n < _attributes; n++) {
      final o = (base + n) * _fields;
      final mode = plan[o];
      if (mode == 0) continue;
      final count = plan[o + 1], format = plan[o + 2], element = plan[o + 3];
      final scale = _scale[base + n];
      ByteData data;
      int address;
      final array = n - _pos;
      if (mode == 1) {
        data = src;
        address = p;
        p += element;
      } else {
        if (n == _nrm && count == 9 && _normal3[vat] != 0) {
          // three indices, one per vector, biased by the vector size
          final wide = mode == 3;
          for (var k = 0; k < 3; k++) {
            final index = wide ? src.getUint16BE(p) : src.getUint8(p);
            p += wide ? 2 : 1;
            final at = arrayBase[1] +
                index * arrayStride[1] +
                k * 3 * _coordSize[format];
            _readCoords(_ram, at, format, 3, scale, v.normal, k * 3);
          }
          v.hasNormal = true;
          continue;
        }
        final index = mode == 3 ? src.getUint16BE(p) : src.getUint8(p);
        p += mode == 3 ? 2 : 1;
        data = _ram;
        address = arrayBase[array] + index * arrayStride[array];
        if (address + element > ram.length) {
          // outside main memory: zero
          address = -1;
        }
      }
      switch (n) {
        case _pos:
          final pos = v.position;
          pos[2] = 0.0;
          _readCoords(data, address, format, count, scale, pos, 0);
        case _nrm:
          _readCoords(data, address, format, count, scale, v.normal, 0);
          v.hasNormal = true;
        case _col0:
          v.color[0] = address < 0 ? 0 : _readColor(data, address, format);
          v.hasColor0 = true;
        case _col1:
          v.color[1] = address < 0 ? 0 : _readColor(data, address, format);
          v.hasColor1 = true;
        default:
          _readCoords(
              data, address, format, count, scale, tex, (n - _tex0) * 2);
      }
    }
  }

  static void _readCoords(ByteData d, int address, int format, int count,
      double scale, Float64List out, int o) {
    if (address < 0 || address + count * _coordSize[format] > d.lengthInBytes) {
      for (var i = 0; i < count; i++) {
        out[o + i] = 0.0;
      }
      return;
    }
    for (var i = 0; i < count; i++) {
      switch (format) {
        case 0:
          out[o + i] = d.getUint8(address + i) * scale;
        case 1:
          out[o + i] = d.getInt8(address + i) * scale;
        case 2:
          out[o + i] = d.getUint16BE(address + i * 2) * scale;
        case 3:
          out[o + i] = d.getInt16BE(address + i * 2) * scale;
        case 4:
          out[o + i] = d.getFloat32BE(address + i * 4);
        default:
          out[o + i] = 0.0;
      }
    }
  }

  static int _readColor(ByteData d, int a, int format) {
    switch (format) {
      case 0: // RGB565
        final c = d.getUint16BE(a);
        final r = c >> 11, g = (c >> 5).mask6, b = c.mask5;
        return (r << 3 | r >> 2) << 24 |
            (g << 2 | g >> 4) << 16 |
            (b << 3 | b >> 2) << 8 |
            0xff;
      case 1: // RGB888
        return d.getUint8(a) << 24 |
            d.getUint8(a + 1) << 16 |
            d.getUint8(a + 2) << 8 |
            0xff;
      case 2: // RGB888x
        return d.getUint32BE(a) | 0xff;
      case 3: // RGBA4444
        final c = d.getUint16BE(a);
        return (c >> 12) * 0x11 << 24 |
            ((c >> 8).mask4) * 0x11 << 16 |
            ((c >> 4).mask4) * 0x11 << 8 |
            (c.mask4) * 0x11;
      case 4: // RGBA6666
        final c =
            d.getUint8(a) << 16 | d.getUint8(a + 1) << 8 | d.getUint8(a + 2);
        final r = c >> 18, g = (c >> 12).mask6, b = (c >> 6).mask6, al = c.mask6;
        return (r << 2 | r >> 4) << 24 |
            (g << 2 | g >> 4) << 16 |
            (b << 2 | b >> 4) << 8 |
            (al << 2 | al >> 4);
      default: // RGBA8888
        return d.getUint32BE(a);
    }
  }
}
