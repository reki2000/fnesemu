import 'dart:math' as math;
import 'dart:typed_data';

import '../../../util/int.dart';
import '../../../util/state.dart';

import 'sink.dart';
import 'vertex.dart';

/// The transform unit (XF): the matrix, normal, dual texture and light
/// memories (0x0000..0x07ff), the registers (0x1000..0x1057), and the
/// per-vertex transform, lighting and texture coordinate generation.
///
/// [transform] writes a clip-space vertex in the [GxVertex] layout with
/// the clip x, y, z, w in the first four values.
///
/// Projection (YAGCD 5.11.4): perspective `x' = A x + B z, y' = C y + D z,
/// z' = E z + F, w = -z`; orthographic `x' = A x + B, y' = C y + D,
/// z' = E z + F, w = 1`. With the documented E and F the visible depth is
/// z'/w in -1 (near) .. 0 (far), which the viewport maps to
/// `z'/w * ScaleZ + OffsetZ`.
class GcXf {
  final Uint32List memoryBits, registerBits;
  final Float32List memory, registers;
  final Map<String, int> unimplemented;

  /// Bumped when a register that the rasterizer state depends on changes.
  int generation = 0;

  GcXf(Map<String, int> unimplemented)
      : this._(Uint32List(0x800), Uint32List(0x58), unimplemented);

  GcXf._(this.memoryBits, this.registerBits, this.unimplemented)
      : memory = Float32List.view(memoryBits.buffer),
        registers = Float32List.view(registerBits.buffer);

  void reset() {
    memoryBits.fillRange(0, memoryBits.length, 0);
    registerBits.fillRange(0, registerBits.length, 0);
    // the reset values of YAGCD 5.11.4
    registerBits[0x08] = 1;
    registerBits[0x0c] = registerBits[0x0d] = 0xffffffff;
    registerBits[0x0e] = registerBits[0x0f] = 0x0401;
    registerBits[0x10] = registerBits[0x11] = 0x0401;
    registerBits[0x12] = 1;
    generation++;
  }

  void save(StateWriter s) {
    s.ints(memoryBits);
    s.ints(registerBits);
  }

  void load(StateReader s) {
    s.intsInto(memoryBits);
    s.intsInto(registerBits);
    generation++;
  }

  void write(int address, int value) {
    if (address < 0x800) {
      memoryBits[address] = value;
    } else if (address >= 0x1000 && address < 0x1058) {
      registerBits[address - 0x1000] = value;
      generation++;
    } else {
      unimplemented['xf 0x${address.hex}'] =
          (unimplemented['xf 0x${address.hex}'] ?? 0) + 1;
    }
  }

  int read(int address) {
    if (address < 0x800) return memoryBits[address];
    if (address >= 0x1000 && address < 0x1058) {
      return registerBits[address - 0x1000];
    }
    return 0;
  }

  int get colorCount {
    final n = registerBits[0x09].mask2;
    return n > 2 ? 2 : n;
  }

  int get texCount {
    final n = registerBits[0x3f].mask4;
    return n > 8 ? 8 : n;
  }

  double get scaleX => registers[0x1a];
  double get scaleY => registers[0x1b];
  double get scaleZ => registers[0x1c];
  double get offsetX => registers[0x1d];
  double get offsetY => registers[0x1e];
  double get offsetZ => registers[0x1f];

  // the eye-space position and normal of the vertex being lit
  double _ex = 0, _ey = 0, _ez = 0, _nx = 0, _ny = 0, _nz = 1;

  /// Transforms [v] into the clip-space vertex at [o] of [out].
  void transform(GcRawVertex v, Float64List out, int o) {
    final m = memory, r = registers;
    final p = v.matrix[0] * 4;
    final x = v.position[0], y = v.position[1], z = v.position[2];
    final ex = m[p] * x + m[p + 1] * y + m[p + 2] * z + m[p + 3];
    final ey = m[p + 4] * x + m[p + 5] * y + m[p + 6] * z + m[p + 7];
    final ez = m[p + 8] * x + m[p + 9] * y + m[p + 10] * z + m[p + 11];
    if (registerBits[0x26] != 0) {
      out[o] = r[0x20] * ex + r[0x21];
      out[o + 1] = r[0x22] * ey + r[0x23];
      out[o + 2] = r[0x24] * ez + r[0x25];
      out[o + 3] = 1.0;
    } else {
      out[o] = r[0x20] * ex + r[0x21] * ez;
      out[o + 1] = r[0x22] * ey + r[0x23] * ez;
      out[o + 2] = r[0x24] * ez + r[0x25];
      out[o + 3] = -ez;
    }

    final colors = colorCount;
    if (colors > 0) {
      _ex = ex;
      _ey = ey;
      _ez = ez;
      if (v.hasNormal) {
        // the normal matrix of the position matrix index (rows of 3)
        final q = 0x400 + (v.matrix[0].mask5) * 3;
        final nx = v.normal[0], ny = v.normal[1], nz = v.normal[2];
        _nx = m[q] * nx + m[q + 1] * ny + m[q + 2] * nz;
        _ny = m[q + 3] * nx + m[q + 4] * ny + m[q + 5] * nz;
        _nz = m[q + 6] * nx + m[q + 7] * ny + m[q + 8] * nz;
      } else {
        _nx = _ny = 0.0;
        _nz = 1.0;
      }
      for (var c = 0; c < colors; c++) {
        _channel(c, v, out, o + GxVertex.color0 + c * 4);
      }
    }
    for (var c = colors; c < 2; c++) {
      final q = o + GxVertex.color0 + c * 4;
      out[q] = out[q + 1] = out[q + 2] = out[q + 3] = 0.0;
    }

    final texCoords = texCount;
    for (var t = 0; t < texCoords; t++) {
      _texgen(t, v, out, o + GxVertex.tex + t * 3, o);
    }
  }

  /// Computes color channel [c] (COLORnCNTRL and ALPHAnCNTRL) into RGBA at
  /// [q] of [out].
  ///
  /// A missing vertex color reads as white (assumption).
  @pragma('vm:prefer-inline')
  void _channel(int c, GcRawVertex v, Float64List out, int q) {
    final rb = registerBits;
    final colorControl = rb[0x0e + c], alphaControl = rb[0x10 + c];
    final vertex = c == 0
        ? (v.hasColor0 ? v.color[0] : 0xffffffff)
        : (v.hasColor1 ? v.color[1] : 0xffffffff);
    final material = rb[0x0c + c], ambient = rb[0x0a + c];
    for (var ch = 0; ch < 4; ch++) {
      final control = ch < 3 ? colorControl : alphaControl;
      final shift = 24 - ch * 8;
      final mat = ((control & 1 != 0 ? vertex : material) >> shift).mask8;
      if (!control.bit1) {
        out[q + ch] = mat + 0.0;
        continue;
      }
      final amb = ((control & 0x40 != 0 ? vertex : ambient) >> shift).mask8;
      var illum = amb * (1 / 255);
      final lights = ((control >> 2).mask4) | (control >> 7 & 0xf0);
      if (lights != 0) {
        for (var n = 0; n < 8; n++) {
          if (lights & 1 << n == 0) continue;
          final color = (memoryBits[0x603 + n * 16] >> shift).mask8;
          illum += color * (1 / 255) * _light(n, control);
        }
      }
      illum = illum < 0 ? 0.0 : (illum > 1 ? 1.0 : illum);
      out[q + ch] = mat * illum;
    }
  }

  /// The diffuse and attenuation factor of light [n] for the channel
  /// control [control].
  ///
  /// Assumptions after the GX light model: the diffuse function is 1, N.L
  /// or max(N.L, 0); the spot attenuation (ATTENSELECT 1) is
  /// `max(0, a0 + a1 cos + a2 cos^2) / (k0 + k1 d + k2 d^2)` with
  /// cos = L.dir, L the unit vector from the vertex to the light and dir
  /// the stored direction (the SDK stores it negated); the specular
  /// attenuation (ATTENSELECT 0) takes cos = max(N.H, 0) with H in the
  /// direction slot, uses cos in place of d, and is zero where N.L <= 0.
  double _light(int n, int control) {
    final m = memory, b = 0x600 + n * 16;
    var lx = m[b + 10] - _ex, ly = m[b + 11] - _ey, lz = m[b + 12] - _ez;
    final d = math.sqrt(lx * lx + ly * ly + lz * lz);
    if (d > 0) {
      final inv = 1 / d;
      lx *= inv;
      ly *= inv;
      lz *= inv;
    }
    final nl = _nx * lx + _ny * ly + _nz * lz;
    double diffuse;
    switch ((control >> 7).mask2) {
      case 0:
        diffuse = 1.0;
      case 1:
        diffuse = nl;
      default:
        diffuse = nl < 0 ? 0.0 : nl;
    }
    if (!control.bit9) return diffuse;
    double cos, dist;
    if (control.bit10) {
      cos = lx * m[b + 13] + ly * m[b + 14] + lz * m[b + 15];
      dist = d;
    } else {
      final nh = _nx * m[b + 13] + _ny * m[b + 14] + _nz * m[b + 15];
      cos = nl > 0 && nh > 0 ? nh : 0.0;
      dist = cos;
    }
    var angle = m[b + 4] + m[b + 5] * cos + m[b + 6] * cos * cos;
    if (angle < 0) angle = 0.0;
    final distance = m[b + 7] + m[b + 8] * dist + m[b + 9] * dist * dist;
    if (!(distance > 0)) return 0.0;
    return diffuse * angle / distance;
  }

  /// Generates texture coordinate [t] (XF TEXn, the regular transform)
  /// into s, t, q at [q] of [out]; [o] is the start of the vertex in [out].
  ///
  /// The texgen types 2 and 3 (YAGCD: the color texgens of color channel
  /// 0 and 1) take s and t from the red and green of the lit channel,
  /// scaled to 0..1, with q = 1.
  void _texgen(int t, GcRawVertex v, Float64List out, int q, int o) {
    final control = registerBits[0x40 + t];
    final type = (control >> 4).mask3;
    if (type == 2 || type == 3) {
      final c = o + GxVertex.color0 + (type - 2) * 4;
      out[q] = out[c] * (1 / 255);
      out[q + 1] = out[c + 1] * (1 / 255);
      out[q + 2] = 1.0;
      return;
    }
    if (type != 0) {
      final key = 'texgen type $type';
      unimplemented[key] = (unimplemented[key] ?? 0) + 1;
      out[q] = out[q + 1] = 0.0;
      out[q + 2] = 1.0;
      return;
    }
    final row = (control >> 7).mask5;
    double a, b, c;
    switch (row) {
      case 0:
        a = v.position[0];
        b = v.position[1];
        c = v.position[2];
      case 1:
      case 3:
      case 4:
        final k = row == 1 ? 0 : (row - 2) * 3;
        a = v.normal[k];
        b = v.normal[k + 1];
        c = v.normal[k + 2];
      default:
        if (row >= 5 && row <= 12) {
          a = v.tex[(row - 5) * 2];
          b = v.tex[(row - 5) * 2 + 1];
        } else {
          unimplemented['texgen row $row'] =
              (unimplemented['texgen row $row'] ?? 0) + 1;
          a = b = 0.0;
        }
        c = 1.0;
    }
    // AB11 takes (A, B, 1, 1), ABC1 takes (A, B, C, 1)
    if (!control.bit2) c = 1.0;
    final m = memory, i = v.matrix[1 + t] * 4;
    var s = m[i] * a + m[i + 1] * b + m[i + 2] * c + m[i + 3];
    var tt = m[i + 4] * a + m[i + 5] * b + m[i + 6] * c + m[i + 7];
    var w = control.bit1
        ? m[i + 8] * a + m[i + 9] * b + m[i + 10] * c + m[i + 11]
        : 1.0;
    if (registerBits[0x12].bit0) {
      final dual = registerBits[0x50 + t];
      if (dual.bit8) {
        final len = math.sqrt(s * s + tt * tt + w * w);
        if (len > 0) {
          final inv = 1 / len;
          s *= inv;
          tt *= inv;
          w *= inv;
        }
      }
      final d = 0x500 + (dual.mask6) * 4;
      final s2 = m[d] * s + m[d + 1] * tt + m[d + 2] * w + m[d + 3];
      final t2 = m[d + 4] * s + m[d + 5] * tt + m[d + 6] * w + m[d + 7];
      final w2 = m[d + 8] * s + m[d + 9] * tt + m[d + 10] * w + m[d + 11];
      s = s2;
      tt = t2;
      w = w2;
    }
    out[q] = s;
    out[q + 1] = tt;
    out[q + 2] = w;
  }
}
