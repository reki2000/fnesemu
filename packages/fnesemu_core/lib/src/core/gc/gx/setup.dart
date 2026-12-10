import 'dart:typed_data';

import 'sink.dart';
import 'xf.dart';

/// The primitive setup of the front end: clips the triangles of clip-space
/// vertices at the near plane, maps them through the viewport into EFB
/// coordinates, culls them, rounds the positions to the subpixel grid and
/// collects them for a [GxRasterSink].
///
/// Clipping is against the near plane (z' >= -w) only; x and y are left to
/// the scissor of the rasterizer and depths beyond the far plane are
/// clamped by it (assumption: a guard band covers the screen).
///
/// Culling (GEN_MODE bits 14-15): with the y axis pointing down, mode 1
/// rejects triangles whose screen area is negative (counter-clockwise on
/// the screen, the back faces of the SDK) and mode 2 those whose area is
/// positive, after the names "negative" and "positive" of YAGCD; mode 3
/// rejects all. Lines and points are not culled.
class GcSetup {
  static const _s = GxVertex.stride;
  static const _batchTriangles = 1024;

  final GcXf xf;

  /// The collected triangles, three [GxVertex] records each.
  final batch = Float64List(_batchTriangles * 3 * _s);
  int count = 0;

  /// Called when [batch] is full.
  void Function() onFull = _nothing;

  // per draw: culling, the attributes to carry, the viewport, the offset
  int cull = 0, _attributes = GxVertex.tex;
  double _sx = 0, _sy = 0, _sz = 0, _ox = 0, _oy = 0, _oz = 0;

  /// The width of lines and the size of points in pixels.
  double lineWidth = 1, pointSize = 1;

  final _polyA = Float64List(8 * _s), _polyB = Float64List(8 * _s);
  final _screen = Float64List(8 * _s);

  GcSetup(this.xf);

  static void _nothing() {}

  /// Latches the viewport and the scissor offset for the next primitives.
  /// [offsetX] and [offsetY] are the EFB origin in screen coordinates.
  void begin(int cullMode, int texCoords, double offsetX, double offsetY) {
    cull = cullMode;
    _attributes = GxVertex.tex + texCoords * 3;
    _sx = xf.scaleX;
    _sy = xf.scaleY;
    _sz = xf.scaleZ;
    _ox = xf.offsetX - offsetX;
    _oy = xf.offsetY - offsetY;
    _oz = xf.offsetZ;
  }

  @pragma('vm:prefer-inline')
  static bool _inside(Float64List v, int o) => v[o + 2] + v[o + 3] >= 0;

  /// Sets up the triangle of the clip-space vertices at [a], [b], [c] of
  /// [v].
  void triangle(Float64List v, int a, int b, int c) {
    final n = _attributes;
    var poly = _polyA;
    var count = 3;
    for (var i = 0; i < n; i++) {
      poly[i] = v[a + i];
      poly[_s + i] = v[b + i];
      poly[2 * _s + i] = v[c + i];
    }
    if (!(_inside(poly, 0) && _inside(poly, _s) && _inside(poly, 2 * _s))) {
      count = _clip(poly, count, _polyB, n);
      poly = _polyB;
      if (count < 3) return;
    }
    for (var i = 0; i < count; i++) {
      if (!_project(poly, i * _s, _screen, i * _s, n)) return;
    }
    final s = _screen;
    for (var i = 1; i + 1 < count; i++) {
      _emit(s, 0, i * _s, (i + 1) * _s, n, true);
    }
  }

  /// Clips the polygon [count] vertices of [src] at the near plane into
  /// [dst]; returns the new count.
  static int _clip(Float64List src, int count, Float64List dst, int n) {
    var out = 0;
    for (var i = 0; i < count; i++) {
      final p = i * _s, q = ((i + 1) % count) * _s;
      final dp = src[p + 2] + src[p + 3], dq = src[q + 2] + src[q + 3];
      if (dp >= 0) {
        final o = out * _s;
        for (var k = 0; k < n; k++) {
          dst[o + k] = src[p + k];
        }
        out++;
      }
      if ((dp >= 0) != (dq >= 0)) {
        final t = dp / (dp - dq), o = out * _s;
        for (var k = 0; k < n; k++) {
          dst[o + k] = src[p + k] + (src[q + k] - src[p + k]) * t;
        }
        out++;
      }
    }
    return out;
  }

  /// Maps the clip-space vertex at [p] of [src] to the screen vertex at [o]
  /// of [dst]. Returns false for a vertex that cannot be drawn.
  bool _project(Float64List src, int p, Float64List dst, int o, int n) {
    final w = src[p + 3];
    if (!(w > 1e-12)) return false;
    final iw = 1 / w;
    final x = src[p] * iw * _sx + _ox, y = src[p + 1] * iw * _sy + _oy;
    if (!(x > -1e6 && x < 1e6 && y > -1e6 && y < 1e6)) return false;
    dst[o] = _round(x);
    dst[o + 1] = _round(y);
    dst[o + 2] = src[p + 2] * iw * _sz + _oz;
    dst[o + 3] = iw;
    for (var k = GxVertex.color0; k < n; k++) {
      dst[o + k] = src[p + k];
    }
    return true;
  }

  /// The one place where screen positions are rounded to the subpixel
  /// grid.
  @pragma('vm:prefer-inline')
  static double _round(double v) =>
      (v * GxVertex.subpixel + 0.5).floorToDouble() * (1 / GxVertex.subpixel);

  void _emit(Float64List s, int a, int b, int c, int n, bool cullable) {
    if (cullable && cull != 0) {
      final area = (s[b] - s[a]) * (s[c + 1] - s[a + 1]) -
          (s[c] - s[a]) * (s[b + 1] - s[a + 1]);
      switch (cull) {
        case 1:
          if (area < 0) return;
        case 2:
          if (area > 0) return;
        default:
          return;
      }
    }
    final o = count * 3 * _s;
    final out = batch;
    for (var k = 0; k < n; k++) {
      out[o + k] = s[a + k];
      out[o + _s + k] = s[b + k];
      out[o + 2 * _s + k] = s[c + k];
    }
    count++;
    if (count == _batchTriangles) onFull();
  }

  /// Sets up a line of the clip-space vertices at [a] and [b] of [v] as a
  /// quad of [lineWidth] pixels, widened across its minor axis.
  void line(Float64List v, int a, int b) {
    final n = _attributes, s = _screen;
    if (!_inside(v, a) || !_inside(v, b)) return;
    if (!_project(v, a, s, 4 * _s, n) || !_project(v, b, s, 5 * _s, n)) {
      return;
    }
    final dx = s[5 * _s] - s[4 * _s], dy = s[5 * _s + 1] - s[4 * _s + 1];
    final h = lineWidth * 0.5;
    final ox = dx.abs() >= dy.abs() ? 0.0 : h, oy = ox == 0 ? h : 0.0;
    _corner(4 * _s, 0, -ox, -oy, n);
    _corner(4 * _s, _s, ox, oy, n);
    _corner(5 * _s, 2 * _s, ox, oy, n);
    _corner(5 * _s, 3 * _s, -ox, -oy, n);
    _emit(s, 0, _s, 2 * _s, n, false);
    _emit(s, 0, 2 * _s, 3 * _s, n, false);
  }

  /// Sets up a point of the clip-space vertex at [a] of [v] as a square of
  /// [pointSize] pixels.
  void point(Float64List v, int a) {
    final n = _attributes, s = _screen;
    if (!_inside(v, a) || !_project(v, a, s, 4 * _s, n)) return;
    final h = pointSize * 0.5;
    _corner(4 * _s, 0, -h, -h, n);
    _corner(4 * _s, _s, h, -h, n);
    _corner(4 * _s, 2 * _s, h, h, n);
    _corner(4 * _s, 3 * _s, -h, h, n);
    _emit(s, 0, _s, 2 * _s, n, false);
    _emit(s, 0, 2 * _s, 3 * _s, n, false);
  }

  void _corner(int from, int to, double dx, double dy, int n) {
    final s = _screen;
    for (var k = 0; k < n; k++) {
      s[to + k] = s[from + k];
    }
    s[to] = _round(s[from] + dx);
    s[to + 1] = _round(s[from + 1] + dy);
  }
}
