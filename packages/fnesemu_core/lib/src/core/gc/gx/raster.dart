import 'dart:typed_data';

import '../../../util/int.dart';
import 'efb.dart';
import 'fog.dart';
import 'sink.dart';
import 'tev.dart';
import 'texture.dart';

/// The CPU renderer: rasterizes the triangles of the front end into the
/// [GcEfb], shading each pixel with the TEV, and performs the copies,
/// clears, peeks and pokes.
///
/// A pixel is covered when its center (x + 0.5, y + 0.5) is inside the
/// triangle; a center on an edge belongs to the triangle when the edge is
/// a top or a left edge. Depth is interpolated linearly on the screen, the
/// colors and the texture coordinates with perspective correction.
class GcRaster implements GxRasterSink {
  static const _s = GxVertex.stride;

  final GcEfb efb;
  final GxSampler sampler;
  final GxTevUnit tev;

  int _bound = -1;
  bool _early = false, _textured = false;
  GxDrawState? _state;

  Int32List _fog = Int32List(GxFog.fields);
  bool _fogged = false;
  int _fogR = 0, _fogG = 0, _fogB = 0;

  /// The Z texture operation (0 none, 1 add, 2 replace) and bias.
  int _zOp = 0, _zBias = 0;
  int _colors = 0, _texCoords = 0;
  int _left = 0, _top = 0, _right = 0, _bottom = 0;

  /// The attributes of the three vertices multiplied by their 1/w.
  final _pre = Float64List(3 * _s);

  GcRaster(Uint8List ram, Uint8List tlutMemory, Map<String, int> unimplemented)
      : this._(GcEfb(ram, unimplemented), GxSampler(ram, tlutMemory));

  GcRaster._(this.efb, this.sampler) : tev = GxTevUnit(sampler);

  @override
  void reset() {
    efb.reset();
    _bound = -1;
  }

  void _bind(GxDrawState s) {
    _bound = s.id;
    _state = s;
    tev.bind(s);
    efb.bind(s);
    final zOp = s.zOp;
    _zOp = zOp == 1 || zOp == 2 ? zOp : 0;
    _zBias = s.zEnv0.mask24;
    // Assumption: with a Z texture the depth test follows the TEV.
    _early = s.control.bit6 && _zOp == 0;
    _textured = s.usesTexture;
    _fog = s.fog;
    _fogged = _fog[GxFog.select] != 0;
    final fc = _fog[GxFog.color];
    _fogR = fc.mask8;
    _fogG = (fc >> 8).mask8;
    _fogB = (fc >> 16).mask8;
    _colors = s.colors;
    _texCoords = s.texCoords;
    _left = s.scissorLeft < 0 ? 0 : s.scissorLeft;
    _top = s.scissorTop < 0 ? 0 : s.scissorTop;
    _right = s.scissorRight >= GcEfb.width ? GcEfb.width - 1 : s.scissorRight;
    _bottom =
        s.scissorBottom >= GcEfb.height ? GcEfb.height - 1 : s.scissorBottom;
  }

  @override
  void triangles(GxDrawState state, Float64List vertices, int count) {
    if (state.id != _bound) _bind(state);
    for (var t = 0; t < count; t++) {
      _triangle(vertices, t * 3 * _s);
    }
  }

  @pragma('vm:prefer-inline')
  static bool _topLeft(double dx, double dy) => dy < 0 || (dy == 0 && dx > 0);

  void _triangle(Float64List v, int o0) {
    final o1 = o0 + _s, o2 = o1 + _s;
    final x0 = v[o0], y0 = v[o0 + 1], x1 = v[o1], y1 = v[o1 + 1];
    final x2 = v[o2], y2 = v[o2 + 1];
    final area = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0);
    if (!(area > 0 || area < 0)) return;
    final sign = area > 0 ? 1.0 : -1.0;
    final invArea = 1 / (area * sign);

    // the edge functions, oriented to be positive inside
    final a0 = -(y2 - y1) * sign, b0 = (x2 - x1) * sign;
    final c0 = -(a0 * x1 + b0 * y1);
    final a1 = -(y0 - y2) * sign, b1 = (x0 - x2) * sign;
    final c1 = -(a1 * x2 + b1 * y2);
    final a2 = -(y1 - y0) * sign, b2 = (x1 - x0) * sign;
    final c2 = -(a2 * x0 + b2 * y0);
    final tl0 = _topLeft(b0, -a0), tl1 = _topLeft(b1, -a1);
    final tl2 = _topLeft(b2, -a2);

    var minX = x0 < x1 ? x0 : x1, maxX = x0 > x1 ? x0 : x1;
    var minY = y0 < y1 ? y0 : y1, maxY = y0 > y1 ? y0 : y1;
    if (x2 < minX) minX = x2;
    if (x2 > maxX) maxX = x2;
    if (y2 < minY) minY = y2;
    if (y2 > maxY) maxY = y2;
    var left = minX < _left ? _left : minX.floor();
    var top = minY < _top ? _top : minY.floor();
    var right = maxX > _right + 1 ? _right : maxX.ceil();
    var bottom = maxY > _bottom + 1 ? _bottom : maxY.ceil();
    if (left < _left) left = _left;
    if (top < _top) top = _top;
    if (right > _right) right = _right;
    if (bottom > _bottom) bottom = _bottom;
    if (left > right || top > bottom) return;
    if (_textured) GxLod.triangle(_state!, v, o0, tev.lod);

    // the attributes times 1/w
    final colors = _colors, texCoords = _texCoords, pre = _pre;
    final iw0 = v[o0 + 3], iw1 = v[o1 + 3], iw2 = v[o2 + 3];
    final end = GxVertex.tex + texCoords * 3;
    for (var k = GxVertex.color0; k < end; k++) {
      pre[k] = v[o0 + k] * iw0;
      pre[_s + k] = v[o1 + k] * iw1;
      pre[2 * _s + k] = v[o2 + k] * iw2;
    }
    final z0 = v[o0 + 2], z1 = v[o1 + 2], z2 = v[o2 + 2];
    final early = _early, ras = tev.ras, texS = tev.texS, texT = tev.texT;
    final efb = this.efb;

    for (var py = top; py <= bottom; py++) {
      final cy = py + 0.5;
      final row = py * GcEfb.width;
      for (var px = left; px <= right; px++) {
        final cx = px + 0.5;
        final e0 = a0 * cx + b0 * cy + c0;
        if (e0 < 0 || (e0 == 0 && !tl0)) continue;
        final e1 = a1 * cx + b1 * cy + c1;
        if (e1 < 0 || (e1 == 0 && !tl1)) continue;
        final e2 = a2 * cx + b2 * cy + c2;
        if (e2 < 0 || (e2 == 0 && !tl2)) continue;
        final l0 = e0 * invArea, l1 = e1 * invArea, l2 = e2 * invArea;

        final zf = l0 * z0 + l1 * z1 + l2 * z2;
        final z = zf > 0 ? (zf < 16777215 ? (zf + 0.5).toInt() : 0xffffff) : 0;
        final i = row + px;
        if (early && !efb.depthTest(i, z)) continue;

        final iw = l0 * iw0 + l1 * iw1 + l2 * iw2;
        final w = iw != 0 ? 1 / iw : 0.0;
        for (var c = 0; c < colors * 4; c++) {
          final k = GxVertex.color0 + c;
          final f = (l0 * pre[k] + l1 * pre[_s + k] + l2 * pre[2 * _s + k]) * w;
          ras[c] = f > 0 ? (f < 255 ? (f + 0.5).toInt() : 255) : 0;
        }
        for (var t = 0; t < texCoords; t++) {
          final k = GxVertex.tex + t * 3;
          final s = l0 * pre[k] + l1 * pre[_s + k] + l2 * pre[2 * _s + k];
          final tt =
              l0 * pre[k + 1] + l1 * pre[_s + k + 1] + l2 * pre[2 * _s + k + 1];
          final q =
              l0 * pre[k + 2] + l1 * pre[_s + k + 2] + l2 * pre[2 * _s + k + 2];
          final iq = q != 0 ? 1 / q : 0.0;
          texS[t] = s * iq;
          texT[t] = tt * iq;
        }

        tev.run();
        if (!tev.alphaTest(tev.outA)) continue;
        if (!early) {
          // Assumption: the sum wraps to 24 bits.
          final zt = _zOp == 0
              ? z
              : ((_zOp == 1 ? z : 0) + tev.zTexel + _zBias).mask24;
          if (!efb.depthTest(i, zt)) continue;
        }
        if (_fogged) {
          final f = GxFog.amount(_fog, z, px), keep = 256 - f;
          efb.put(
              i,
              (tev.outR * keep + _fogR * f + 128) >> 8,
              (tev.outG * keep + _fogG * f + 128) >> 8,
              (tev.outB * keep + _fogB * f + 128) >> 8,
              tev.outA);
        } else {
          efb.put(i, tev.outR, tev.outG, tev.outB, tev.outA);
        }
      }
    }
  }

  @override
  void copy(GxCopy copy) => efb.copy(copy);

  @override
  void clear(int x, int y, int width, int height, int color, int z) =>
      efb.clear(x, y, width, height, color, z);

  @override
  void syncRam(int from, int to) {}

  @override
  void readEfb(Uint32List color, Uint32List depth) {
    color.setAll(0, efb.color);
    depth.setAll(0, efb.depth);
  }

  @override
  void writeEfb(Uint32List color, Uint32List depth) {
    efb.color.setAll(0, color);
    efb.depth.setAll(0, depth);
  }

  @override
  int peek(int x, int y, bool depth) => efb.peek(x, y, depth);

  @override
  void poke(int x, int y, bool depth, int value) =>
      efb.poke(x, y, depth, value);
}
