import 'dart:math' as math;
import 'dart:typed_data';

import '../../../util/int.dart';
import '../state.dart';
import 'gs.dart';
import 'gs_memory.dart';

/// Draws primitives into the GS local memory.
///
/// Mipmapping follows TEX1: the LOD is K, or log2(1/|Q|) << L plus K, per pixel. A LOD of 0 or less uses the magnify filter on level 0, and a larger LOD the minify filter MMIN on up to MXL levels. MTBA computes the base pointers of levels 1-3 from the size of the level before, which halves the buffer width; this is unverified. The region clamp of a level uses the bounds shifted by the level, which is also unverified.
///
/// Dithering adds the DIMX entry of the pixel to RGB before a 16-bit frame stores it. AFAIL 3 keeps the alpha bits of the frame. The destination alpha test passes every pixel of a 24-bit frame (ps2tek).
///
/// Not implemented: antialiasing (AA1) and the texture cache, so a draw that reads its own frame as a texture sees the pixels it already wrote.
class GsRaster {
  final Gs gs;
  final GsMemory _mem;

  GsRaster(this.gs) : _mem = gs.mem;

  // ---- state decoded at the start of a primitive ----
  late GsContext _ctx;
  int _fbp = 0, _fbw = 0, _fpsm = 0, _fbmsk = 0, _fba = 0;

  /// the color format of the frame and texture bits (Z formats as colors)
  int _fcolor = 0, _tcolor = 0;
  int _zbp = 0, _zpsm = 0, _zmax = 0;
  late GsLayout _frameLayout, _zLayout, _texLayout;
  int _framePages = 0, _zPages = 0, _texPages = 0;
  bool _zmsk = false;
  int _ofx = 0, _ofy = 0;
  int _sx0 = 0, _sx1 = 0, _sy0 = 0, _sy1 = 0;
  bool _ate = false, _date = false, _datm = false, _zte = true;
  int _atst = 0, _aref = 0, _afail = 0, _ztst = 0;
  bool _tme = false, _fge = false, _abe = false, _fst = false, _iip = false;
  bool _pabe = false, _colclamp = false;
  int _blendA = 0, _blendB = 0, _blendC = 0, _blendD = 0, _fix = 0;

  // texture
  int _tbp = 0, _tbw = 0, _tpsm = 0, _tw = 0, _th = 0, _tcc = 0, _tfx = 0;
  int _clutPsm = 0, _clutOffset = 0;
  int _wms = 0, _wmt = 0, _minu = 0, _maxu = 0, _minv = 0, _maxv = 0;
  bool _linear = false;
  int _ta0 = 0, _ta1 = 0;

  /// whether _pixel samples the texture through the direct path of
  /// [_sampleFast] instead of the general [_texture]
  bool _texFast = false;

  // mipmapping: TEX1 fields and the base pointer, layout pages, width and
  // height exponents of each level
  bool _lcm = false, _mipmap = false;
  int _mxl = 0, _mmin = 0, _l = 0;
  double _k = 0;
  final _mipTbp = Int32List(7), _mipPages = Int32List(7);
  final _mipTw = Int32List(7), _mipTh = Int32List(7);
  bool _aem = false;

  // per-pixel scratch
  int _tr = 0, _tg = 0, _tb = 0, _ta = 0;
  int _dr = 0, _dg = 0, _db = 0, _da = 0;

  void _setup(int ctxIndex, int attrs) {
    final mem = gs.mem;
    _ctx = gs.contexts[ctxIndex];
    final frame = _ctx.frame;
    _fbp = (frame.mask9) * 32;
    _fbw = (frame >> 16).mask6;
    _fpsm = (frame >> 24).mask6;
    _fcolor = GsPsm.colorFormat(_fpsm);
    _fbmsk = (frame >> 32).mask32;
    _fba = _ctx.fba;
    final zbuf = _ctx.zbuf;
    _zbp = (zbuf.mask9) * 32;
    _zpsm = 0x30 | ((zbuf >> 24).mask4);
    // The manual prohibits ZTE=0. For compatibility a draw with it writes
    // no depth, whatever ZMSK says: a clear with ZTE=0 and ZMSK=0 must not
    // overwrite a buffer that shares memory with the depth buffer.
    _zmsk = (zbuf >> 32).bit0 || !_ctx.test.bit16;
    _zmax = switch (_zpsm) {
      GsPsm.z24 => 0xffffff,
      GsPsm.z16 || GsPsm.z16s => 0xffff,
      _ => 0xffffffff,
    };
    _frameLayout = mem.layout(_fpsm);
    _framePages = _frameLayout.pagesInRow(_fbw);
    _zLayout = mem.layout(_zpsm);
    // the Z buffer has the width of the frame buffer
    _zPages = _zLayout.pagesInRow(_fbw);
    _ofx = _ctx.xyoffset.mask16;
    _ofy = (_ctx.xyoffset >> 32).mask16;
    final sc = _ctx.scissor;
    _sx0 = sc.mask11;
    _sx1 = (sc >> 16).mask11;
    _sy0 = (sc >> 32).mask11;
    _sy1 = (sc >> 48).mask11;
    final test = _ctx.test;
    _ate = test.bit0;
    _atst = (test >> 1).mask3;
    _aref = (test >> 4).mask8;
    _afail = (test >> 12).mask2;
    _date = test.bit14;
    _datm = test.bit15;
    _zte = test.bit16;
    _ztst = (test >> 17).mask2;
    _tme = attrs.bit4;
    _fge = attrs.bit5;
    _abe = attrs.bit6;
    _fst = attrs.bit8;
    _iip = attrs.bit3;
    _pabe = gs.pabe != 0;
    _colclamp = gs.colclamp != 0;
    final alpha = _ctx.alpha;
    _blendA = alpha.mask2;
    _blendB = (alpha >> 2).mask2;
    _blendC = (alpha >> 4).mask2;
    _blendD = (alpha >> 6).mask2;
    _fix = (alpha >> 32).mask8;
    if (_tme) {
      final t0 = _ctx.tex0;
      _tbp = t0.mask14;
      _tbw = (t0 >> 14).mask6;
      _tpsm = (t0 >> 20).mask6;
      _tcolor = GsPsm.colorFormat(_tpsm);
      // the size is at most 1024 (ps2tek)
      _tw = math.min((t0 >> 26).mask4, 10);
      _th = math.min((t0 >> 30).mask4, 10);
      _tcc = (t0 >> 34).mask1;
      _tfx = (t0 >> 35).mask2;
      _clutPsm = _clutFormat(t0);
      _clutOffset = _clutStart(t0, _clutPsm);
      _texLayout = mem.layout(_tpsm);
      _texPages = _texLayout.pagesInRow(_tbw);
      final c = _ctx.clamp;
      _wms = c.mask2;
      _wmt = (c >> 2).mask2;
      _minu = (c >> 4).mask10;
      _maxu = (c >> 14).mask10;
      _minv = (c >> 24).mask10;
      _maxv = (c >> 34).mask10;
      _setupMipmap();
      _texFast = !_mipmap &&
          !_linear &&
          _tpsm == GsPsm.ct32 &&
          _tfx <= 1 &&
          _wms <= 1 &&
          _wmt <= 1;
      final texa = gs.texa;
      _ta0 = texa.mask8;
      _aem = texa.bit15;
      _ta1 = (texa >> 32).mask8;
    }
  }

  /// Draws one primitive. [type] is a Gs.prim* value, [attrs] the PRIM
  /// attribute bits in effect.
  /// A [Gs.residentSink] takes the primitive instead, with its vertices.
  void draw(Gs gs, int type, int attrs, GsVertex a, GsVertex b, GsVertex c) {
    final resident = gs.residentSink;
    if (resident != null) {
      // the lists are reused; the sink copies the vertices it keeps
      final List<GsVertex> v;
      switch (type) {
        case Gs.primPoint:
          v = _one..[0] = a;
        case Gs.primTriangle:
          v = _three
            ..[0] = a
            ..[1] = b
            ..[2] = c;
        default:
          v = _two
            ..[0] = a
            ..[1] = b;
      }
      resident.primitive(type, attrs, v);
      return;
    }
    _setup((attrs >> 9).mask1, attrs);
    switch (type) {
      case Gs.primPoint:
        _point(a, attrs);
      case Gs.primLine:
        _line(a, b);
      case Gs.primTriangle:
        _triangle(a, b, c);
      case Gs.primSprite:
        _sprite(a, b);
    }
  }

  // ---- primitives ----

  final _one = List<GsVertex>.filled(1, GsVertex()),
      _two = List<GsVertex>.filled(2, GsVertex()),
      _three = List<GsVertex>.filled(3, GsVertex());

  void _point(GsVertex v, int attrs) {
    final x = (v.x - _ofx) >> 4, y = (v.y - _ofy) >> 4;
    if (x < _sx0 || x > _sx1 || y < _sy0 || y > _sy1) return;
    _s = v.s;
    _t = v.t;
    _q = v.q;
    _uu = v.u / 16;
    _vv = v.v / 16;
    _pixel(x, y, v.z, v.r, v.g, v.b, v.a, v.f);
  }

  void _line(GsVertex a, GsVertex b) {
    final x0 = (a.x - _ofx) / 16, y0 = (a.y - _ofy) / 16;
    final x1 = (b.x - _ofx) / 16, y1 = (b.y - _ofy) / 16;
    final dx = x1 - x0, dy = y1 - y0;
    final steps = math.max(dx.abs(), dy.abs()).ceil();
    if (steps == 0) return;
    for (var i = 0; i < steps; i++) {
      final t = i / steps;
      final x = (x0 + dx * t).floor(), y = (y0 + dy * t).floor();
      if (x < _sx0 || x > _sx1 || y < _sy0 || y > _sy1) continue;
      _lerp(a, b, t);
      _pixel(x, y, (a.z + (b.z - a.z) * t).round(), _cr, _cg, _cb, _ca, _cf);
    }
  }

  int _cr = 0, _cg = 0, _cb = 0, _ca = 0, _cf = 0;

  void _lerp(GsVertex a, GsVertex b, double t) {
    if (_iip) {
      _cr = (a.r + (b.r - a.r) * t).round();
      _cg = (a.g + (b.g - a.g) * t).round();
      _cb = (a.b + (b.b - a.b) * t).round();
      _ca = (a.a + (b.a - a.a) * t).round();
    } else {
      _cr = b.r;
      _cg = b.g;
      _cb = b.b;
      _ca = b.a;
    }
    _cf = (a.f + (b.f - a.f) * t).round();
    _s = a.s + (b.s - a.s) * t;
    _t = a.t + (b.t - a.t) * t;
    _q = a.q + (b.q - a.q) * t;
    _uu = (a.u + (b.u - a.u) * t) / 16;
    _vv = (a.v + (b.v - a.v) * t) / 16;
  }

  void _sprite(GsVertex a, GsVertex b) {
    // a is the upper left corner and b the lower right one
    final x0 = a.x - _ofx, y0 = a.y - _ofy, x1 = b.x - _ofx, y1 = b.y - _ofy;
    final left = math.min(x0, x1), right = math.max(x0, x1);
    final top = math.min(y0, y1), bottom = math.max(y0, y1);
    final width = right - left, height = bottom - top;
    if (width == 0 || height == 0) return;
    // The GS samples a pixel at its integer coordinate: the sprite covers
    // the pixels from the one at or after its left/top edge up to the one
    // before its right/bottom edge, and the texture coordinate is the one
    // at that point. A game that copies a buffer through 8-bit texture views
    // picks the bytes by these exact coordinates.
    var px0 = (left + 15) >> 4;
    var py0 = (top + 15) >> 4;
    if (px0 < _sx0) px0 = _sx0;
    if (py0 < _sy0) py0 = _sy0;
    final textured = _tme, fixed = _fst;
    for (var py = py0; py <= _sy1 && py * 16 < bottom; py++) {
      if (textured) {
        final ty = (py * 16 - top) / height;
        if (fixed) {
          _vv = (a.v + (b.v - a.v) * ty) / 16;
        } else {
          _t = a.t + (b.t - a.t) * ty;
          _q = b.q;
        }
      }
      for (var px = px0; px <= _sx1 && px * 16 < right; px++) {
        if (textured) {
          final tx = (px * 16 - left) / width;
          if (fixed) {
            _uu = (a.u + (b.u - a.u) * tx) / 16;
          } else {
            _s = a.s + (b.s - a.s) * tx;
          }
        }
        _pixel(px, py, b.z, b.r, b.g, b.b, b.a, b.f);
      }
    }
  }

  void _triangle(GsVertex a, GsVertex b, GsVertex c) {
    var ax = a.x - _ofx, ay = a.y - _ofy;
    var bx = b.x - _ofx, by = b.y - _ofy;
    var cx = c.x - _ofx, cy = c.y - _ofy;
    var area = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);
    if (area == 0) return;
    GsVertex va = a, vb = b, vc = c;
    if (area < 0) {
      // make the orientation positive by swapping b and c
      (bx, cx) = (cx, bx);
      (by, cy) = (cy, by);
      vb = c;
      vc = b;
      area = -area;
    }
    final minX = math.max(math.min(ax, math.min(bx, cx)) >> 4, _sx0);
    final maxX = math.min((math.max(ax, math.max(bx, cx)) + 15) >> 4, _sx1);
    final minY = math.max(math.min(ay, math.min(by, cy)) >> 4, _sy0);
    final maxY = math.min((math.max(ay, math.max(by, cy)) + 15) >> 4, _sy1);
    // edge setup: E(p) = (x1 - x0) * (py - y0) - (y1 - y0) * (px - x0)
    final topLeftAb = _topLeft(bx - ax, by - ay);
    final topLeftBc = _topLeft(cx - bx, cy - by);
    final topLeftCa = _topLeft(ax - cx, ay - cy);
    final inv = 1.0 / area;
    // the edge values step by a multiple of 16 per pixel
    final dAbX = -(by - ay) * 16,
        dBcX = -(cy - by) * 16,
        dCaX = -(ay - cy) * 16;
    final needColor = _iip, needFog = _fge;
    final needStq = _tme && !_fst, needUv = _tme && _fst;
    for (var py = minY; py <= maxY; py++) {
      // the pixel's integer coordinate is its sample point
      final qy = py * 16, qx = minX * 16;
      var eab = (bx - ax) * (qy - ay) - (by - ay) * (qx - ax);
      var ebc = (cx - bx) * (qy - by) - (cy - by) * (qx - bx);
      var eca = (ax - cx) * (qy - cy) - (ay - cy) * (qx - cx);
      for (var px = minX;
          px <= maxX;
          px++, eab += dAbX, ebc += dBcX, eca += dCaX) {
        if (eab < 0 || ebc < 0 || eca < 0) continue;
        if ((eab == 0 && !topLeftAb) ||
            (ebc == 0 && !topLeftBc) ||
            (eca == 0 && !topLeftCa)) {
          continue;
        }
        // the weights are not negative, so _round rounds as round() does
        final wa = ebc * inv, wb = eca * inv, wc = eab * inv;
        final z = _round(va.z * wa + vb.z * wb + vc.z * wc);
        if (needColor) {
          _cr = _round(va.r * wa + vb.r * wb + vc.r * wc);
          _cg = _round(va.g * wa + vb.g * wb + vc.g * wc);
          _cb = _round(va.b * wa + vb.b * wb + vc.b * wc);
          _ca = _round(va.a * wa + vb.a * wb + vc.a * wc);
        } else {
          _cr = c.r;
          _cg = c.g;
          _cb = c.b;
          _ca = c.a;
        }
        if (needFog) _cf = _round(va.f * wa + vb.f * wb + vc.f * wc);
        if (needStq) {
          _s = va.s * wa + vb.s * wb + vc.s * wc;
          _t = va.t * wa + vb.t * wb + vc.t * wc;
          _q = va.q * wa + vb.q * wb + vc.q * wc;
        } else if (needUv) {
          _uu = (va.u * wa + vb.u * wb + vc.u * wc) / 16;
          _vv = (va.v * wa + vb.v * wb + vc.v * wc) / 16;
        }
        _pixel(px, py, z, _cr, _cg, _cb, _ca, _cf);
      }
    }
  }

  static bool _topLeft(int dx, int dy) => (dy == 0 && dx > 0) || dy < 0;

  // ---- pixel pipeline ----

  double _s = 0, _t = 0, _q = 1, _uu = 0, _vv = 0;

  static int _clamp8(int v) => v < 0 ? 0 : (v > 255 ? 255 : v);

  void _pixel(int x, int y, int z, int r, int g, int b, int a, int f) {
    final mem = _mem;
    if (z < 0) z = 0;
    if (z > _zmax) z = _zmax;
    // Texture and destination reads have no side effects, so a failed depth
    // test can reject the pixel before sampling. Writes still follow the
    // alpha and destination tests.
    var zi = -1;
    if (_zte) {
      if (_ztst == 0) return;
      if (_ztst >= 2) {
        zi = _zLayout.index(_zbp, _zPages, x, y);
        final zold = _zpsm == GsPsm.z32 ? mem.word(zi) : mem.readAt(_zpsm, zi);
        if (_ztst == 2 ? z < zold : z <= zold) return;
      }
    }
    if (_tme) {
      if (_texFast) {
        final texel = _sampleFast(mem);
        final tr = texel.mask8, tg = (texel >> 8).mask8;
        final tb = (texel >> 16).mask8, ta = (texel >> 24).mask8;
        if (_tfx == 0) {
          r = _clamp8((tr * r) >> 7);
          g = _clamp8((tg * g) >> 7);
          b = _clamp8((tb * b) >> 7);
          a = _tcc != 0 ? _clamp8((ta * a) >> 7) : a;
        } else {
          r = tr;
          g = tg;
          b = tb;
          a = _tcc != 0 ? ta : a;
        }
      } else {
        _texture(r, g, b, a);
        r = _tr;
        g = _tg;
        b = _tb;
        a = _ta;
      }
    }
    if (_fge) {
      final fc = gs.fogcol;
      r = (f * r + (255 - f) * (fc.mask8)) >> 8;
      g = (f * g + (255 - f) * ((fc >> 8).mask8)) >> 8;
      b = (f * b + (255 - f) * ((fc >> 16).mask8)) >> 8;
    }
    var writeColor = true, writeZ = !_zmsk, keepAlpha = false;
    if (_ate && !_alphaPasses(a)) {
      switch (_afail) {
        case 0:
          return;
        case 1:
          writeZ = false;
        case 2:
          writeColor = false;
        default:
          writeZ = false;
          keepAlpha = true;
      }
    }
    final fi = _frameLayout.index(_fbp, _framePages, x, y);
    // The old frame word feeds only the DATE test, blending and the write
    // mask merge, so read it only when one of them applies; the read stays
    // ahead of the depth write below, as the frame and depth buffers can
    // share memory. The 32-bit formats read as a plain word, without the
    // format switch of readAt on the per-pixel path.
    final needFraw = (_date && _fcolor != GsPsm.ct24) ||
        (_abe && (!_pabe || a.bit7)) ||
        _fbmsk != 0 ||
        keepAlpha;
    final fraw = !needFraw
        ? 0
        : _fpsm == GsPsm.ct32 || _fpsm == GsPsm.z32
            ? mem.word(fi)
            : mem.readAt(_fpsm, fi);
    if (_date && _fcolor != GsPsm.ct24) {
      final bit = _fcolor == GsPsm.ct32 ? (fraw >> 31).mask1 : (fraw >> 15).mask1;
      if ((bit != 0) != _datm) return;
    }
    if (writeZ) {
      if (zi < 0) zi = _zLayout.index(_zbp, _zPages, x, y);
      if (_zpsm == GsPsm.z32) {
        mem.setWord(zi, z);
      } else {
        mem.writeAt(_zpsm, zi, z);
      }
    }
    if (!writeColor) return;
    if (_abe && (!_pabe || a.bit7)) {
      _decodeFrame(fraw);
      final coef = _blendC == 0 ? a : (_blendC == 1 ? _da : _fix);
      final clamp = _colclamp;
      r = _blend(r, _dr, coef, clamp);
      g = _blend(g, _dg, coef, clamp);
      b = _blend(b, _db, coef, clamp);
    }
    if (gs.dthe.bit0 && (_fcolor == GsPsm.ct16 || _fcolor == GsPsm.ct16s)) {
      final d = ((gs.dimx >> ((y & 3) * 16 + (x & 3) * 4)).mask3).toSigned(3);
      final clamp = _colclamp;
      r = clamp ? _clamp8(r + d) : (r + d).mask8;
      g = clamp ? _clamp8(g + d) : (g + d).mask8;
      b = clamp ? _clamp8(b + d) : (b + d).mask8;
    }
    _writeFrame(fi, fraw, r.mask8, g.mask8, b.mask8, a.mask8, keepAlpha);
  }

  /// one channel of (A - B) * C >> 7 + D from source [cs] and destination
  /// [cd]
  int _blend(int cs, int cd, int coef, bool clamp) {
    final pa = _blendA == 0 ? cs : (_blendA == 1 ? cd : 0);
    final pb = _blendB == 0 ? cs : (_blendB == 1 ? cd : 0);
    final pd = _blendD == 0 ? cs : (_blendD == 1 ? cd : 0);
    final v = (((pa - pb) * coef) >> 7) + pd;
    return clamp ? _clamp8(v) : v.mask8;
  }

  bool _alphaPasses(int a) => switch (_atst) {
        0 => false,
        1 => true,
        2 => a < _aref,
        3 => a <= _aref,
        4 => a == _aref,
        5 => a >= _aref,
        6 => a > _aref,
        _ => a != _aref,
      };

  void _decodeFrame(int raw) {
    switch (_fcolor) {
      case GsPsm.ct16 || GsPsm.ct16s:
        _dr = (raw.mask5) << 3;
        _dg = ((raw >> 5).mask5) << 3;
        _db = ((raw >> 10).mask5) << 3;
        _da = raw.bit15 ? 0x80 : 0;
      case GsPsm.ct24:
        _dr = raw.mask8;
        _dg = (raw >> 8).mask8;
        _db = (raw >> 16).mask8;
        _da = 0x80;
      default:
        _dr = raw.mask8;
        _dg = (raw >> 8).mask8;
        _db = (raw >> 16).mask8;
        _da = (raw >> 24).mask8;
    }
  }

  void _writeFrame(int fi, int old, int r, int g, int b, int a,
      [bool keepAlpha = false]) {
    int packed;
    int mask;
    switch (_fcolor) {
      case GsPsm.ct16 || GsPsm.ct16s:
        packed =
            (r >> 3) | ((g >> 3) << 5) | ((b >> 3) << 10) | ((a >> 7) << 15);
        if (_fba != 0) packed |= 0x8000;
        mask = _fbmsk.mask16;
      case GsPsm.ct24:
        packed = r | (g << 8) | (b << 16);
        mask = _fbmsk.mask24;
      default:
        packed = r | (g << 8) | (b << 16) | (a << 24);
        if (_fba != 0) packed |= 0x80000000;
        mask = _fbmsk;
    }
    if (keepAlpha) {
      mask |= switch (_fcolor) {
        GsPsm.ct16 || GsPsm.ct16s => 0x8000,
        GsPsm.ct24 => 0,
        _ => 0xff000000,
      };
    }
    final merged = (old & mask) | (packed & ~mask);
    // the 32-bit formats store as a plain word, without the format switch
    // of writeAt on the per-pixel path
    if (_fpsm == GsPsm.ct32 || _fpsm == GsPsm.z32) {
      _mem.setWord(fi, merged);
    } else {
      _mem.writeAt(_fpsm, fi, merged);
    }
  }

  // ---- texturing ----

  /// decodes TEX1 and the base pointers of the mipmap levels
  void _setupMipmap() {
    final t1 = _ctx.tex1;
    _lcm = t1.bit0;
    _mxl = math.min((t1 >> 2).mask3, 6);
    _linear = t1.bit5;
    _mmin = (t1 >> 6).mask3;
    _l = (t1 >> 19).mask2;
    _k = (t1 >> 32).rel12 / 16;
    final minLinear = _mmin == 1 || _mmin >= 4;
    // the LOD matters when it changes the filter or the level
    _mipmap = minLinear != _linear || _mxl > 0 && _mmin >= 2;
    _mipTbp[0] = _tbp;
    _mipPages[0] = _texPages;
    _mipTw[0] = _tw;
    _mipTh[0] = _th;
    if (!_mipmap || _mxl == 0) return;
    final auto = t1.bit9;
    var tbw = _tbw;
    for (var n = 1; n <= _mxl; n++) {
      _mipTw[n] = math.max(_tw - n, 0);
      _mipTh[n] = math.max(_th - n, 0);
      if (auto && n <= 3) {
        final bits = GsPsm.bits(_tpsm);
        final words = ((1 << _mipTw[n - 1]) * (1 << _mipTh[n - 1]) * bits) >> 5;
        _mipTbp[n] = (_mipTbp[n - 1] + (words >> 6)).mask14;
        tbw = math.max(tbw >> 1, 1);
      } else {
        final reg = n <= 3 ? _ctx.miptbp1 : _ctx.miptbp2;
        final f = reg >> (((n - 1) % 3) * 20);
        _mipTbp[n] = f.mask14;
        tbw = (f >> 14).mask6;
      }
      _mipPages[n] = _texLayout.pagesInRow(tbw);
    }
  }

  void _texture(int r, int g, int b, int a) {
    final size = 1 << _tw, height = 1 << _th;
    double u, v;
    if (_fst) {
      u = _uu;
      v = _vv;
    } else {
      final q = _q == 0 ? 1.0 : _q;
      u = _finite(_s / q * size);
      v = _finite(_t / q * height);
    }
    int texel;
    if (!_mipmap) {
      texel = _sample(u, v, _linear);
    } else {
      texel = _sampleMipmap(u, v);
    }
    final tr = texel.mask8, tg = (texel >> 8).mask8;
    final tb = (texel >> 16).mask8, ta = (texel >> 24).mask8;
    switch (_tfx) {
      case 0:
        _tr = _clamp8((tr * r) >> 7);
        _tg = _clamp8((tg * g) >> 7);
        _tb = _clamp8((tb * b) >> 7);
        _ta = _tcc != 0 ? _clamp8((ta * a) >> 7) : a;
      case 1:
        _tr = tr;
        _tg = tg;
        _tb = tb;
        _ta = _tcc != 0 ? ta : a;
      case 2:
        _tr = _clamp8(((tr * r) >> 7) + a);
        _tg = _clamp8(((tg * g) >> 7) + a);
        _tb = _clamp8(((tb * b) >> 7) + a);
        _ta = _tcc != 0 ? _clamp8(ta + a) : a;
      default:
        _tr = _clamp8(((tr * r) >> 7) + a);
        _tg = _clamp8(((tg * g) >> 7) + a);
        _tb = _clamp8(((tb * b) >> 7) + a);
        _ta = _tcc != 0 ? ta : a;
    }
  }

  /// The texel of the configuration [_texFast] covers: no mipmapping,
  /// nearest filtering, a 32-bit texture and repeat or clamp wrapping.
  /// The coordinate and wrap arithmetic is [_texture]'s, [_sample]'s and
  /// [_texel]'s, in the same order.
  int _sampleFast(GsMemory mem) {
    final size = 1 << _tw, height = 1 << _th;
    double u, v;
    if (_fst) {
      u = _uu;
      v = _vv;
    } else {
      final q = _q == 0 ? 1.0 : _q;
      u = _finite(_s / q * size);
      v = _finite(_t / q * height);
    }
    final ui = u.floor(), vi = v.floor();
    final x = _wms == 0
        ? ui & (size - 1)
        : (ui < 0 ? 0 : (ui > size - 1 ? size - 1 : ui));
    final y = _wmt == 0
        ? vi & (height - 1)
        : (vi < 0 ? 0 : (vi > height - 1 ? height - 1 : vi));
    return mem.word(_texLayout.index(_tbp, _texPages, x, y));
  }

  /// the texel at (u, v) of the level the texture fields point to
  int _sample(double u, double v, bool linear) {
    final size = 1 << _tw, height = 1 << _th;
    if (!linear) {
      return _texel(_wrap(u.floor(), _wms, size, _minu, _maxu),
          _wrap(v.floor(), _wmt, height, _minv, _maxv));
    }
    final u0 = (u - 0.5).floor(), v0 = (v - 0.5).floor();
    final fu = u - 0.5 - u0, fv = v - 0.5 - v0;
    final ua = _wrap(u0, _wms, size, _minu, _maxu);
    final ub = _wrap(u0 + 1, _wms, size, _minu, _maxu);
    final va = _wrap(v0, _wmt, height, _minv, _maxv);
    final vb = _wrap(v0 + 1, _wmt, height, _minv, _maxv);
    final c00 = _texel(ua, va), c10 = _texel(ub, va);
    final c01 = _texel(ua, vb), c11 = _texel(ub, vb);
    // equal texels mix to the same texel within the rounding
    return c00 == c10 && c00 == c01 && c00 == c11
        ? c00
        : _bilinear(c00, c10, c01, c11, fu, fv);
  }

  /// the texel at (u, v) of level 0 coordinates with the LOD of TEX1
  int _sampleMipmap(double u, double v) {
    double lod;
    if (_lcm) {
      lod = _k;
    } else {
      // UV coordinates carry no Q, so their LOD is K
      final q = _fst ? 1.0 : _q.abs();
      lod = q == 0 ? _k : -math.log(q) / math.ln2 * (1 << _l) + _k;
    }
    if (lod <= 0) return _sample(u, v, _linear);
    final linear = _mmin == 1 || _mmin >= 4;
    if (_mmin < 2 || _mxl == 0) return _sample(u, v, linear);
    final blend = _mmin == 3 || _mmin == 5;
    final top = lod > _mxl ? _mxl.toDouble() : lod;
    if (!blend) return _sampleLevel((top + 0.5).floor(), u, v, linear);
    final n = top.floor();
    final c0 = _sampleLevel(n, u, v, linear);
    final frac = top - n;
    if (frac == 0 || n >= _mxl) return c0;
    final c1 = _sampleLevel(n + 1, u, v, linear);
    return _bilinear(c0, c1, c0, c1, frac, 0);
  }

  /// samples level [n] at level 0 coordinates (u, v)
  int _sampleLevel(int n, double u, double v, bool linear) {
    if (n == 0) return _sample(u, v, linear);
    final tbp = _tbp, pages = _texPages, tw = _tw, th = _th;
    final minu = _minu, maxu = _maxu, minv = _minv, maxv = _maxv;
    _tbp = _mipTbp[n];
    _texPages = _mipPages[n];
    _tw = _mipTw[n];
    _th = _mipTh[n];
    if (_wms == 2) {
      _minu >>= n;
      _maxu >>= n;
    }
    if (_wmt == 2) {
      _minv >>= n;
      _maxv >>= n;
    }
    final scale = 1.0 / (1 << n);
    final texel = _sample(u * scale, v * scale, linear);
    _tbp = tbp;
    _texPages = pages;
    _tw = tw;
    _th = th;
    _minu = minu;
    _maxu = maxu;
    _minv = minv;
    _maxv = maxv;
    return texel;
  }

  /// the bilinear mix of four texels in the RGBA8888 layout of [_texel]
  static int _bilinear(
      int c00, int c10, int c01, int c11, double fu, double fv) {
    final r =
        _round(_mix(c00.mask8, c10.mask8, c01.mask8, c11.mask8, fu, fv));
    final g = _round(_mix((c00 >> 8).mask8, (c10 >> 8).mask8,
        (c01 >> 8).mask8, (c11 >> 8).mask8, fu, fv));
    final b = _round(_mix((c00 >> 16).mask8, (c10 >> 16).mask8,
        (c01 >> 16).mask8, (c11 >> 16).mask8, fu, fv));
    final a = _round(_mix((c00 >> 24).mask8, (c10 >> 24).mask8,
        (c01 >> 24).mask8, (c11 >> 24).mask8, fu, fv));
    return r | g << 8 | b << 16 | a << 24;
  }

  /// [v] limited to the range of the texel coordinates; NaN gives 0. S, T
  /// and Q are floats that may hold anything, while the GS works on fixed
  /// point coordinates.
  static double _finite(double v) =>
      v.isNaN ? 0 : (v < -32768.0 ? -32768.0 : (v > 32768.0 ? 32768.0 : v));

  /// rounds a value that is not negative, as round() does
  static int _round(double v) => (v + 0.5).toInt();

  static double _mix(
          int c00, int c10, int c01, int c11, double fu, double fv) =>
      (c00 * (1 - fu) + c10 * fu) * (1 - fv) + (c01 * (1 - fu) + c11 * fu) * fv;

  static int _wrap(int c, int mode, int size, int minv, int maxv) {
    switch (mode) {
      case 0:
        return c & (size - 1);
      case 1:
        return c < 0 ? 0 : (c > size - 1 ? size - 1 : c);
      case 2:
        return c < minv ? minv : (c > maxv ? maxv : c);
      default:
        return (c & minv) | maxv;
    }
  }

  /// the texel at the wrapped coordinates (u, v) in RGBA8888
  int _texel(int u, int v) {
    final mem = _mem;
    final i = _texLayout.index(_tbp, _texPages, u, v);
    if (_tpsm == GsPsm.ct32) return mem.word(i);
    switch (_tpsm) {
      case GsPsm.t8 || GsPsm.t8h:
        return _clut(mem.readAt(_tpsm, i));
      case GsPsm.t4 || GsPsm.t4hl || GsPsm.t4hh:
        return _clut(mem.readAt(_tpsm, i));
      default:
        return _color(_tcolor, mem.readAt(_tpsm, i));
    }
  }

  /// decodes a texel or CLUT entry of format [psm] into RGBA8888
  @pragma('vm:prefer-inline')
  int _color(int psm, int raw) {
    switch (psm) {
      case GsPsm.ct32:
        return raw.mask32;
      case GsPsm.ct24:
        final rgb = raw.mask24;
        return rgb | (_aem && rgb == 0 ? 0 : _ta0) << 24;
      default:
        final alpha =
            _aem && raw & 0x7fff == 0 ? 0 : (raw.bit15 ? _ta1 : _ta0);
        return (raw.mask5) << 3 |
            ((raw >> 5).mask5) << 11 |
            ((raw >> 10).mask5) << 19 |
            alpha << 24;
    }
  }

  // ---- CLUT buffer ----

  // The CLUT buffer holds 256 entries of a 32-bit format or 512 entries of a
  // 16-bit format, as raw values.
  final _clutBuffer = Uint32List(512);
  int _cbp0 = 0, _cbp1 = 0;
  Uint32List get residentClut => Uint32List.fromList(_clutBuffer);
  set residentClut(Uint32List entries) => _clutBuffer.setAll(0, entries);

  /// The CLUT buffer is the only state kept between primitives.
  void saveState(StateWriter w) {
    w.typed(_clutBuffer);
    w.ints([_cbp0, _cbp1]);
  }

  void loadState(StateReader s) {
    s.typed(_clutBuffer);
    final v = s.fields(2, 'gs clut');
    _cbp0 = v[0];
    _cbp1 = v[1];
  }

  static int _clutFormat(int tex0) => switch ((tex0 >> 51).mask4) {
        0 => GsPsm.ct32,
        1 => GsPsm.ct24,
        0xa => GsPsm.ct16s,
        _ => GsPsm.ct16,
      };

  static bool _isIndexed(int psm) =>
      psm == GsPsm.t8 ||
      psm == GsPsm.t8h ||
      psm == GsPsm.t4 ||
      psm == GsPsm.t4hl ||
      psm == GsPsm.t4hh;

  /// the first buffer entry of the texture: CSA selects a group of 16
  /// entries for the 4-bit formats and for the 16-bit CLUT formats
  static int _clutStart(int tex0, int clutPsm) {
    final csa = (tex0 >> 56).mask5;
    if (GsPsm.bits(clutPsm) == 16) return csa * 16;
    return GsPsm.pixelBits((tex0 >> 20).mask6) == 4 ? (csa.mask4) * 16 : 0;
  }

  /// Loads the CLUT buffer from local memory when CLD of a TEX0 or TEX2
  /// write asks for it. The load is done for the indexed formats only.
  void loadClut(int tex0) {
    final psm = (tex0 >> 20).mask6;
    if (!_isIndexed(psm)) return;
    final cbp = (tex0 >> 37).mask14;
    switch ((tex0 >> 61).mask3) {
      case 1:
        break;
      case 2:
        _cbp0 = cbp;
      case 3:
        _cbp1 = cbp;
      case 4:
        if (cbp == _cbp0) return;
        _cbp0 = cbp;
      case 5:
        if (cbp == _cbp1) return;
        _cbp1 = cbp;
      default:
        return;
    }
    final cpsm = _clutFormat(tex0);
    final start = _clutStart(tex0, cpsm);
    final eight = GsPsm.pixelBits(psm) == 8;
    final count = eight ? 256 : 16;
    final resident = gs.residentSink;
    final mem = gs.mem;
    final csm2 = (tex0 >> 55).bit0;
    final layout = mem.layout(cpsm);
    final pages = layout.pagesInRow(csm2 ? gs.texclut.mask6 : 1);
    final cou = ((gs.texclut >> 6).mask6) * 16;
    final cov = (gs.texclut >> 12).mask10;
    // the units depend only on these, so a table of them is reused
    final key = cbp |
        cpsm << 14 |
        (eight ? 1 << 20 : 0) |
        (csm2 ? 1 << 21 : 0) |
        pages << 22 |
        (csm2 ? (cou >> 4) << 29 : 0) |
        (csm2 ? cov << 35 : 0);
    final slot = (key ^ key >> 13 ^ key >> 27) & (_clutTables.length - 1);
    var table = _clutTables[slot];
    if (table == null || table.key != key) {
      // the resident sink keeps tables, so one does not change after this
      table = _clutTables[slot] = GsClutTable();
      _buildClutTable(table, key, layout, cpsm, cbp, pages, csm2, eight, cou,
          cov);
    }
    final index = table.index;
    if (resident != null) {
      resident.loadClutBlock(start, count, cpsm, table);
      return;
    }
    for (var i = 0; i < count; i++) {
      _clutBuffer[(start + i).mask9] = mem.readAt(cpsm, index[i]);
    }
  }

  /// The tables of the CLUTs seen lately, by a hash of the key. A frame can
  /// load several hundred CLUTs, so a small cache would build them again.
  final _clutTables = List<GsClutTable?>.filled(1024, null);

  static void _buildClutTable(GsClutTable table, int key, GsLayout layout,
      int cpsm, int cbp, int pages, bool csm2, bool eight, int cou, int cov) {
    table.key = key;
    final shift = layout.unitShift + 11;
    final seen = Uint32List(16);
    var n = 0;
    for (var i = 0; i < (eight ? 256 : 16); i++) {
      // CSM1 swaps bits 3 and 4 in the 16x16 image. CSM2 reads a row.
      final x = csm2 ? cou + i : eight ? (i.mask3) | (i & 0x10) >> 1 : i.mask3;
      final y = csm2 ? cov : eight ? (i & 0xe0) >> 4 | (i >> 3).mask1 : i >> 3;
      final index = layout.index(cbp, pages, x, y);
      table.setEntry(i, cpsm, index);
      final page = (index >> shift).mask9;
      if (seen[page >> 5] & (1 << (page.mask5)) == 0) {
        seen[page >> 5] |= 1 << (page.mask5);
        table.pages[n++] = page;
      }
    }
    table.pageCount = n;
  }

  int _clut(int index) =>
      _color(_clutPsm, _clutBuffer[(_clutOffset + index).mask9]);
}
