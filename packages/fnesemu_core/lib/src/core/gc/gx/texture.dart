import 'dart:math' as math;
import 'dart:typed_data';

import '../../../util/int.dart';
import '../../../util/state.dart';

import 'sink.dart';
import '../../../util/uint8list.dart';

/// The texture registers of the eight texture maps (BP 0x80..0xbb) and the
/// TLUT bank of the texture memory, on the front end side.
///
/// Textures are read straight from main memory by [GxSampler]; the
/// preloaded TMEM mode and the texture cache are not modelled.
class GcTextureRegs {
  final Uint8List ram;

  /// The TLUT bank of the texture memory (the upper 512 KiB of TMEM).
  final tlutMemory = Uint8List(0x80000);

  /// Counts the TLUT loads.
  int tlutGeneration = 0;

  /// SETMODE0, SETMODE1, SETIMAGE0, SETIMAGE3 and SETTLUT of each map.
  final mode0 = Uint32List(8), mode1 = Uint32List(8), image0 = Uint32List(8);
  final image3 = Uint32List(8), tlut = Uint32List(8);

  GcTextureRegs(this.ram);

  void reset() {
    tlutMemory.fillRange(0, tlutMemory.length, 0);
    for (var i = 0; i < 8; i++) {
      mode0[i] = mode1[i] = image0[i] = image3[i] = tlut[i] = 0;
    }
    tlutGeneration++;
  }

  void save(StateWriter s) {
    s.bytes(tlutMemory);
    for (final list in [mode0, mode1, image0, image3, tlut]) {
      s.ints(list);
    }
  }

  void load(StateReader s) {
    s.bytesInto(tlutMemory);
    for (final list in [mode0, mode1, image0, image3, tlut]) {
      s.intsInto(list);
    }
    tlutGeneration++;
  }

  /// Stores a write to the texture registers BP 0x80..0xbb.
  @pragma('vm:prefer-inline')
  void writeBp(int reg, int value) {
    final map = (reg.mask2) | (reg >= 0xa0 ? 4 : 0);
    switch ((reg.mask5) >> 2) {
      case 0:
        mode0[map] = value;
      case 1:
        mode1[map] = value;
      case 2:
        image0[map] = value;
      case 5:
        image3[map] = value;
      case 6:
        tlut[map] = value;
    }
    // SETIMAGE1 and SETIMAGE2 (the TMEM placement) do not change the
    // sampling of this renderer.
  }

  /// Copies a TLUT from main memory into the TLUT bank (BP 0x65).
  ///
  /// Assumption: BP 0x64 holds the source address >> 5; BP 0x65 bits 0-9
  /// hold the TMEM address >> 9 and bits 10-20 the count of 16-entry lines
  /// (32 bytes). The TMEM address is taken modulo the 512 KiB bank, so an
  /// absolute TMEM address and one relative to the bank select the same
  /// place, as does the TMEM offset of SETTLUT.
  void loadTlut(int bp64, int bp65) {
    final source = (bp64 & 0x1fffff) << 5;
    final target = (bp65.mask10) << 9 & 0x7ffff;
    final bytes = ((bp65 >> 10).mask11) * 32;
    for (var i = 0; i < bytes; i++) {
      final s = source + i;
      tlutMemory[(target + i) & 0x7ffff] = s < ram.length ? ram[s] : 0;
    }
    tlutGeneration++;
  }

  /// Writes the descriptors of the eight maps into [out].
  void describe(Int32List out) {
    for (var m = 0; m < 8; m++) {
      final i0 = image0[m], m0 = mode0[m], t = tlut[m];
      final o = m * GxTex.fields;
      out[o + GxTex.format] = (i0 >> 20).mask4;
      out[o + GxTex.width] = (i0.mask10) + 1;
      out[o + GxTex.height] = ((i0 >> 10).mask10) + 1;
      out[o + GxTex.address] = ((image3[m] & 0xffffff) << 5).mask26;
      out[o + GxTex.wrapS] = m0.mask2;
      out[o + GxTex.wrapT] = (m0 >> 2).mask2;
      out[o + GxTex.tlutAddress] = (t.mask10) << 9 & 0x7ffff;
      out[o + GxTex.tlutFormat] = (t >> 10).mask2;
      out[o + GxTex.filter] = (m0 >> 4).mask4;
      out[o + GxTex.diagonalLod] = (m0 >> 8).mask1;
      out[o + GxTex.lodBias] = ((m0 >> 9).mask8) - (m0 >> 9 & 0x80) * 2;
      out[o + GxTex.minLod] = mode1[m].mask8;
      out[o + GxTex.maxLod] = (mode1[m] >> 8).mask8;
    }
  }
}

/// The LOD of the texture of each stage for a triangle, shared by the
/// renderers so that they select the same levels.
///
/// Assumption: the LOD is constant over a triangle. It comes from the
/// screen-space derivatives of the projected texture coordinates (s/q,
/// t/q) of the plane through the three vertices, scaled to the texels of
/// level 0: with edge LOD, rho is the larger length of the x and the y
/// derivative; with diagonal LOD, of the derivatives along the two
/// diagonals divided by the square root of 2. The LOD log2(rho) is taken in
/// 1/32 (rounded down), the bias of TX_SETMODE0 (s2.5) is added, the
/// magnification filter applies when the result is not above 0, and the
/// result is clamped to the minimum and maximum LOD of TX_SETMODE1 (u4.4)
/// and to 0. The LOD and bias clamp bit and the anisotropy are not
/// modelled.
abstract final class GxLod {
  static final _ln2 = math.log(2);

  /// Writes the [GxLodValue] of each stage of [st] that samples a texture,
  /// for the triangle of the three [GxVertex] records at [o0] of [v], into
  /// [out].
  static void triangle(GxDrawState st, Float64List v, int o0, Int32List out) {
    const n = GxVertex.stride;
    final o1 = o0 + n, o2 = o1 + n;
    final x0 = v[o0], y0 = v[o0 + 1], x1 = v[o1], y1 = v[o1 + 1];
    final x2 = v[o2], y2 = v[o2 + 1];
    final area = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0);
    for (var s = 0; s < st.stageCount; s++) {
      final o = s * GxStage.fields;
      if (st.stages[o + GxStage.texEnable] == 0) {
        out[s] = 0;
        continue;
      }
      final c = st.stages[o + GxStage.texCoord];
      final d = st.stages[o + GxStage.texMap] * GxTex.fields;
      var sx = 0.0, sy = 0.0, tx = 0.0, ty = 0.0;
      if (c < st.texCoords && (area > 0 || area < 0)) {
        final k = GxVertex.tex + c * 3;
        double pr(int at, int i) {
          final q = v[at + k + 2];
          return q != 0 ? v[at + k + i] / q : 0.0;
        }

        final s0 = pr(o0, 0), s1 = pr(o1, 0), s2 = pr(o2, 0);
        final t0 = pr(o0, 1), t1 = pr(o1, 1), t2 = pr(o2, 1);
        final w = st.textures[d + GxTex.width].toDouble();
        final h = st.textures[d + GxTex.height].toDouble();
        sx = ((s1 - s0) * (y2 - y0) - (s2 - s0) * (y1 - y0)) / area * w;
        sy = ((s2 - s0) * (x1 - x0) - (s1 - s0) * (x2 - x0)) / area * w;
        tx = ((t1 - t0) * (y2 - y0) - (t2 - t0) * (y1 - y0)) / area * h;
        ty = ((t2 - t0) * (x1 - x0) - (t1 - t0) * (x2 - x0)) / area * h;
      }
      double rho2;
      if (st.textures[d + GxTex.diagonalLod] != 0) {
        final ps = sx + sy, pt = tx + ty, ms = sx - sy, mt = tx - ty;
        final a2 = ps * ps + pt * pt, b2 = ms * ms + mt * mt;
        rho2 = (a2 > b2 ? a2 : b2) * 0.5;
      } else {
        final a2 = sx * sx + tx * tx, b2 = sy * sy + ty * ty;
        rho2 = a2 > b2 ? a2 : b2;
      }
      // log2(rho) in 1/32 is 16 log2(rho^2)
      var lod = -4096;
      if (rho2 > 0 && rho2 < double.infinity) {
        final l = math.log(rho2) / _ln2 * 16;
        lod = l < -4096 ? -4096 : (l > 4096 ? 4096 : l.floor());
      }
      lod += st.textures[d + GxTex.lodBias];
      final magnify = lod <= 0;
      final lo = st.textures[d + GxTex.minLod] * 2;
      final hi = st.textures[d + GxTex.maxLod] * 2;
      if (lod > hi) lod = hi;
      if (lod < lo) lod = lo;
      if (lod < 0) lod = 0;
      out[s] = lod | (magnify ? GxLodValue.magnify : 0);
    }
  }
}

/// The texel decode and the filters of the CPU renderer.
///
/// [sample] filters within a level with the nearest texel or bilinearly,
/// and between the levels of a mipmap with the nearest level or linearly,
/// as the filter bits of the texture and the [GxLodValue] of the stage
/// select. Assumptions on the precision: a bilinear sample takes the
/// coordinate in 1/128 texel (rounded down, the texel centers at 1/2) and
/// weights the four texels with 7-bit fractions, rounded to nearest; the
/// linear blend between two levels takes the LOD fraction in 1/32, rounded
/// to nearest. Level n is max(1, size >> n) texels in each direction and
/// follows level n - 1 in memory, each level a whole number of tiles; the
/// levels stop at the one that is 1 texel in the larger direction.
///
/// The tile layouts follow the GX texture format descriptions: I4, C4 and
/// CMPR use 8x8 texel tiles, I8, IA4 and C8 8x4, and IA8, RGB565, RGB5A3,
/// RGBA8 and C14X2 4x4. A tile is 32 bytes, except RGBA8 whose 64-byte tile
/// holds the AR pairs in its first 32 bytes and the GB pairs in the second.
/// Tiles run left to right, then top to bottom.
class GxSampler {
  final Uint8List ram, tlutMemory;

  /// The texel of the last [sample]: red, green, blue and alpha bytes.
  int r = 0, g = 0, b = 0, a = 0;

  GxSampler(this.ram, this.tlutMemory);

  /// The bytes of a level of a texture of [format] of [w] x [h] texels,
  /// 0 for the formats this renderer does not decode.
  static int levelBytes(int format, int w, int h) {
    int tw, th, bytes = 32;
    switch (format) {
      case 0:
      case 8:
      case 14:
        tw = th = 8;
      case 1:
      case 2:
      case 9:
        tw = 8;
        th = 4;
      case 3:
      case 4:
      case 5:
      case 10:
        tw = th = 4;
      case 6:
        tw = th = 4;
        bytes = 64;
      default:
        return 0;
    }
    return ((w + tw - 1) ~/ tw) * ((h + th - 1) ~/ th) * bytes;
  }

  /// The last mip level of a texture of [w] x [h] texels.
  static int lastLevel(int w, int h) => (w > h ? w : h).bitLength - 1;

  /// The normalized coordinate [s] in 1/128 texels of a texture [size]
  /// texels wide, rounded down; 0 when it is beyond +-2^23 texels (NaN and
  /// infinities included).
  @pragma('vm:prefer-inline')
  static int coordinate(double s, int size) {
    final f = s * size * 128;
    return f > -1073741824 && f < 1073741824 ? f.floor() : 0;
  }

  /// Samples the texture of descriptor [o] of [d] at ([x], [y]) in 1/128
  /// texels of level 0 with the [GxLodValue] [lod] into [r], [g], [b] and
  /// [a]. Level n takes the coordinates shifted right by n.
  void sample(Int32List d, int o, int x, int y, int lod) {
    final s = x, t = y;
    final filter = d[o + GxTex.filter];
    bool linear;
    var mip = 0;
    if (lod & GxLodValue.magnify != 0) {
      linear = filter.bit0;
    } else {
      linear = filter.bit3;
      mip = (filter >> 1).mask2;
    }
    final l = lod & GxLodValue.mask;
    switch (mip) {
      case 1:
        _level(d, o, (l + 16) >> 5, s, t, linear);
      case 2:
        final l0 = l >> 5, f = l.mask5;
        _level(d, o, l0, s, t, linear);
        if (f != 0) {
          final r0 = r, g0 = g, b0 = b, a0 = a;
          _level(d, o, l0 + 1, s, t, linear);
          r = (r0 * (32 - f) + r * f + 16) >> 5;
          g = (g0 * (32 - f) + g * f + 16) >> 5;
          b = (b0 * (32 - f) + b * f + 16) >> 5;
          a = (a0 * (32 - f) + a * f + 16) >> 5;
        }
      default: // no mipmap (3 is reserved)
        _level(d, o, 0, s, t, linear);
    }
  }

  void _level(Int32List d, int o, int level, int s, int t, bool linear) {
    final w0 = d[o + GxTex.width], h0 = d[o + GxTex.height];
    final format = d[o + GxTex.format];
    final last = lastLevel(w0, h0);
    if (level > last) level = last;
    var base = d[o + GxTex.address];
    var w = w0, h = h0;
    for (var k = 0; k < level; k++) {
      base += levelBytes(format, w, h);
      w = w > 1 ? w >> 1 : 1;
      h = h > 1 ? h >> 1 : 1;
    }
    final ws = d[o + GxTex.wrapS], wt = d[o + GxTex.wrapT];
    final tb = d[o + GxTex.tlutAddress], tf = d[o + GxTex.tlutFormat];
    final fs = s >> level, ft = t >> level;
    if (!linear) {
      final u = _wrap(fs >> 7, w, ws), v = _wrap(ft >> 7, h, wt);
      texel(format, base, w, u, v, tb, tf);
      return;
    }
    // the texel centers at 0
    final x = fs - 64, y = ft - 64;
    final fx = x.mask7, fy = y.mask7;
    final u0 = _wrap(x >> 7, w, ws), u1 = _wrap((x >> 7) + 1, w, ws);
    final v0 = _wrap(y >> 7, h, wt), v1 = _wrap((y >> 7) + 1, h, wt);
    final w00 = (128 - fx) * (128 - fy), w10 = fx * (128 - fy);
    final w01 = (128 - fx) * fy, w11 = fx * fy;
    texel(format, base, w, u0, v0, tb, tf);
    var sr = r * w00, sg = g * w00, sb = b * w00, sa = a * w00;
    texel(format, base, w, u1, v0, tb, tf);
    sr += r * w10;
    sg += g * w10;
    sb += b * w10;
    sa += a * w10;
    texel(format, base, w, u0, v1, tb, tf);
    sr += r * w01;
    sg += g * w01;
    sb += b * w01;
    sa += a * w01;
    texel(format, base, w, u1, v1, tb, tf);
    r = (sr + r * w11 + 8192) >> 14;
    g = (sg + g * w11 + 8192) >> 14;
    b = (sb + b * w11 + 8192) >> 14;
    a = (sa + a * w11 + 8192) >> 14;
  }

  @pragma('vm:prefer-inline')
  static int _wrap(int u, int size, int mode) {
    switch (mode) {
      case 1:
        return u % size;
      case 2:
        final m = u % (2 * size);
        return m >= size ? 2 * size - 1 - m : m;
      default:
        return u < 0 ? 0 : (u >= size ? size - 1 : u);
    }
  }

  @pragma('vm:prefer-inline')
  int _byte(int address) => address < ram.length ? ram[address] : 0;

  @pragma('vm:prefer-inline')
  int _half(int address) =>
      address + 1 < ram.length ? ram.getUint16BE(address) : 0;

  /// Decodes texel ([u], [v]) of a texture of format [format] at [base]
  /// that is [width] texels wide into [r], [g], [b] and [a].
  void texel(int format, int base, int width, int u, int v, int tlutBase,
      int tlutFormat) {
    switch (format) {
      case 0: // I4
        final tile = base + ((v >> 3) * ((width + 7) >> 3) + (u >> 3)) * 32;
        final byte = _byte(tile + (((v.mask3) << 3 | (u.mask3)) >> 1));
        final i = (!u.bit0 ? byte >> 4 : byte.mask4) * 0x11;
        r = g = b = a = i;
      case 1: // I8
        final tile = base + ((v >> 2) * ((width + 7) >> 3) + (u >> 3)) * 32;
        r = g = b = a = _byte(tile + ((v.mask2) << 3 | (u.mask3)));
      case 2: // IA4: alpha in the high nibble (assumption)
        final tile = base + ((v >> 2) * ((width + 7) >> 3) + (u >> 3)) * 32;
        final byte = _byte(tile + ((v.mask2) << 3 | (u.mask3)));
        r = g = b = (byte.mask4) * 0x11;
        a = (byte >> 4) * 0x11;
      case 3: // IA8: alpha in the first byte (assumption)
        final tile = base + ((v >> 2) * ((width + 3) >> 2) + (u >> 2)) * 32;
        final o = tile + ((v.mask2) << 2 | (u.mask2)) * 2;
        a = _byte(o);
        r = g = b = _byte(o + 1);
      case 4: // RGB565
        final tile = base + ((v >> 2) * ((width + 3) >> 2) + (u >> 2)) * 32;
        _rgb565(_half(tile + ((v.mask2) << 2 | (u.mask2)) * 2));
      case 5: // RGB5A3
        final tile = base + ((v >> 2) * ((width + 3) >> 2) + (u >> 2)) * 32;
        _rgb5a3(_half(tile + ((v.mask2) << 2 | (u.mask2)) * 2));
      case 6: // RGBA8
        final tile = base + ((v >> 2) * ((width + 3) >> 2) + (u >> 2)) * 64;
        final o = tile + ((v.mask2) << 2 | (u.mask2)) * 2;
        a = _byte(o);
        r = _byte(o + 1);
        g = _byte(o + 32);
        b = _byte(o + 33);
      case 8: // C4
        final tile = base + ((v >> 3) * ((width + 7) >> 3) + (u >> 3)) * 32;
        final byte = _byte(tile + (((v.mask3) << 3 | (u.mask3)) >> 1));
        _palette(!u.bit0 ? byte >> 4 : byte.mask4, tlutBase, tlutFormat);
      case 9: // C8
        final tile = base + ((v >> 2) * ((width + 7) >> 3) + (u >> 3)) * 32;
        _palette(_byte(tile + ((v.mask2) << 3 | (u.mask3))), tlutBase, tlutFormat);
      case 10: // C14X2
        final tile = base + ((v >> 2) * ((width + 3) >> 2) + (u >> 2)) * 32;
        _palette(_half(tile + ((v & 3) << 2 | (u & 3)) * 2).mask14, tlutBase,
            tlutFormat);
      case 14: // CMPR
        _cmpr(base, width, u, v);
      default:
        r = g = b = a = 0;
    }
  }

  void _palette(int index, int base, int format) {
    final o = (base + index * 2) & 0x7fffe;
    final entry = tlutMemory.getUint16BE(o);
    switch (format) {
      case 0: // IA8
        a = entry >> 8;
        r = g = b = entry.mask8;
      case 1:
        _rgb565(entry);
      default:
        _rgb5a3(entry);
    }
  }

  @pragma('vm:prefer-inline')
  void _rgb565(int c) {
    final r5 = c >> 11, g6 = (c >> 5).mask6, b5 = c.mask5;
    r = r5 << 3 | r5 >> 2;
    g = g6 << 2 | g6 >> 4;
    b = b5 << 3 | b5 >> 2;
    a = 0xff;
  }

  /// Bit 15 set: RGB555 and opaque; clear: A3 RGB444.
  @pragma('vm:prefer-inline')
  void _rgb5a3(int c) {
    if (c.bit15) {
      final r5 = (c >> 10).mask5, g5 = (c >> 5).mask5, b5 = c.mask5;
      r = r5 << 3 | r5 >> 2;
      g = g5 << 3 | g5 >> 2;
      b = b5 << 3 | b5 >> 2;
      a = 0xff;
    } else {
      final a3 = (c >> 12).mask3;
      a = a3 << 5 | a3 << 2 | a3 >> 1;
      r = ((c >> 8).mask4) * 0x11;
      g = ((c >> 4).mask4) * 0x11;
      b = (c.mask4) * 0x11;
    }
  }

  /// A CMPR tile of 8x8 texels holds four 4x4 blocks in the order top left,
  /// top right, bottom left, bottom right. A block is two RGB565 colors
  /// followed by one byte per row with the 2-bit selectors of the four
  /// texels, the leftmost in the highest bits (assumption). The colors of
  /// selectors 2 and 3 follow YAGCD 17.14.1.
  void _cmpr(int base, int width, int u, int v) {
    final tile = base + ((v >> 3) * ((width + 7) >> 3) + (u >> 3)) * 32;
    final block = tile + ((v & 4) >> 1 | (u >> 2).mask1) * 8;
    final c0 = _half(block), c1 = _half(block + 2);
    final sel = (_byte(block + 4 + (v & 3)) >> (6 - 2 * (u & 3))).mask2;
    switch (sel) {
      case 0:
        _rgb565(c0);
      case 1:
        _rgb565(c1);
      default:
        _rgb565(c0);
        final r0 = r, g0 = g, b0 = b;
        _rgb565(c1);
        final r1 = r, g1 = g, b1 = b;
        if (c0 > c1) {
          if (sel == 2) {
            r = (2 * r0 + r1) ~/ 3;
            g = (2 * g0 + g1) ~/ 3;
            b = (2 * b0 + b1) ~/ 3;
          } else {
            r = (r0 + 2 * r1) ~/ 3;
            g = (g0 + 2 * g1) ~/ 3;
            b = (b0 + 2 * b1) ~/ 3;
          }
          a = 0xff;
        } else if (sel == 2) {
          r = (r0 + r1) >> 1;
          g = (g0 + g1) >> 1;
          b = (b0 + b1) >> 1;
          a = 0xff;
        } else {
          r = (r0 + 2 * r1) ~/ 3;
          g = (g0 + 2 * g1) ~/ 3;
          b = (b0 + 2 * b1) ~/ 3;
          a = 0;
        }
    }
  }
}
