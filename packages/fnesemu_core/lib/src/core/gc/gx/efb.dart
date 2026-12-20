import 'dart:typed_data';

import '../../../util/int.dart';
import 'sink.dart';

/// The embedded framebuffer of the CPU renderer: 640x528 colors (RGBA, R in
/// the low byte) and 24-bit depths, the pixel engine operations (depth
/// test, blending, logic operations, masks) and the copies to main memory.
///
/// The EFB keeps 8 bits per channel and 24-bit depth for every pixel
/// format; RGBA6 and RGB565 reduce the written colors to their precision,
/// and the formats without alpha write an alpha of 255. RGB565_Z16 keeps
/// the 24-bit depth (assumption: the compressed depth formats are not
/// modelled).
class GcEfb {
  static const width = 640, height = 528;

  final Uint8List ram;
  final color = Uint32List(width * height);
  final depth = Uint32List(width * height);
  final Map<String, int> unimplemented;

  // the modes of the bound state
  bool _zEnable = false, _zUpdate = false;
  int _zFunc = 7, _cmode0 = 0, _cmode1 = 0, _format = 0;

  GcEfb(this.ram, this.unimplemented);

  void reset() {
    color.fillRange(0, color.length, 0);
    depth.fillRange(0, depth.length, 0xffffff);
  }

  void bind(GxDrawState s) {
    final z = s.zMode;
    _zEnable = z.bit0;
    _zFunc = (z >> 1).mask3;
    _zUpdate = z.bit4;
    _cmode0 = s.colorMode;
    _cmode1 = s.alphaMode;
    _format = s.control.mask3;
  }

  /// Whether the depth test passes at pixel [i] for depth [z]; updates the
  /// depth when it passes and the update is enabled. Without the depth
  /// enable bit the depth is neither tested nor written (assumption).
  @pragma('vm:prefer-inline')
  bool depthTest(int i, int z) {
    if (!_zEnable) return true;
    final d = depth[i];
    bool pass;
    switch (_zFunc) {
      case 0:
        pass = false;
      case 1:
        pass = z < d;
      case 2:
        pass = z == d;
      case 3:
        pass = z <= d;
      case 4:
        pass = z > d;
      case 5:
        pass = z != d;
      case 6:
        pass = z >= d;
      default:
        pass = true;
    }
    if (pass && _zUpdate) depth[i] = z;
    return pass;
  }

  /// Blends the color [r], [g], [b], [a] into pixel [i] (PE_CMODE0/1).
  void put(int i, int r, int g, int b, int a) {
    final cm = _cmode0;
    final colorMask = cm.bit3, alphaMask = cm.bit4;
    if (!colorMask && !alphaMask) return;
    final dst = color[i];
    final dr = dst.mask8, dg = (dst >> 8).mask8, db = (dst >> 16).mask8;
    final da = dst >> 24;
    var nr = r, ng = g, nb = b, na = a;
    if (cm.bit11) {
      // subtract: destination - source
      nr = _sat(dr - r);
      ng = _sat(dg - g);
      nb = _sat(db - b);
      na = _sat(da - a);
    } else if (cm.bit0) {
      final sf = (cm >> 8).mask3, df = (cm >> 5).mask3;
      nr = _sat(
          (r * _factor(sf, dr, a, da) + dr * _factor(df, r, a, da) + 127) ~/
              255);
      ng = _sat(
          (g * _factor(sf, dg, a, da) + dg * _factor(df, g, a, da) + 127) ~/
              255);
      nb = _sat(
          (b * _factor(sf, db, a, da) + db * _factor(df, b, a, da) + 127) ~/
              255);
      na = _sat(
          (a * _factor(sf, da, a, da) + da * _factor(df, a, a, da) + 127) ~/
              255);
    } else if (cm.bit1) {
      final op = (cm >> 12).mask4;
      nr = _logic(op, r, dr);
      ng = _logic(op, g, dg);
      nb = _logic(op, b, db);
      na = _logic(op, a, da);
    }
    if (_cmode1.bit8) na = _cmode1.mask8;
    switch (_format) {
      case 1: // RGBA6
        nr = nr & 0xfc | nr >> 6;
        ng = ng & 0xfc | ng >> 6;
        nb = nb & 0xfc | nb >> 6;
        na = alphaMask ? na & 0xfc | na >> 6 : da;
      case 2: // RGB565
        nr = nr & 0xf8 | nr >> 5;
        ng = ng & 0xfc | ng >> 6;
        nb = nb & 0xf8 | nb >> 5;
        na = 0xff;
      default:
        na = 0xff;
    }
    if (!colorMask) {
      nr = dr;
      ng = dg;
      nb = db;
    }
    color[i] = nr | ng << 8 | nb << 16 | na << 24;
  }

  @pragma('vm:prefer-inline')
  static int _sat(int v) => v < 0 ? 0 : (v > 255 ? 255 : v);

  /// The blend factor [f] in 0..255. [other] is the color of the other
  /// side (the destination for the source factor, the source for the
  /// destination factor).
  @pragma('vm:prefer-inline')
  static int _factor(int f, int other, int sa, int da) {
    switch (f) {
      case 0:
        return 0;
      case 1:
        return 255;
      case 2:
        return other;
      case 3:
        return 255 - other;
      case 4:
        return sa;
      case 5:
        return 255 - sa;
      case 6:
        return da;
      default:
        return 255 - da;
    }
  }

  @pragma('vm:prefer-inline')
  static int _logic(int op, int s, int d) {
    switch (op) {
      case 0:
        return 0;
      case 1:
        return s & d;
      case 2:
        return (s & ~d).mask8;
      case 3:
        return s;
      case 4:
        return (~s & d).mask8;
      case 5:
        return d;
      case 6:
        return s ^ d;
      case 7:
        return s | d;
      case 8:
        return (~(s | d)).mask8;
      case 9:
        return (~(s ^ d)).mask8;
      case 10:
        return (~d).mask8;
      case 11:
        return (s | ~d).mask8;
      case 12:
        return (~s).mask8;
      case 13:
        return (~s | d).mask8;
      case 14:
        return (~(s & d)).mask8;
      default:
        return 0xff;
    }
  }

  void clear(int x, int y, int w, int h, int value, int z) {
    for (var row = y; row < y + h && row < height; row++) {
      for (var col = x; col < x + w && col < width; col++) {
        color[row * width + col] = value;
        depth[row * width + col] = z;
      }
    }
  }

  int peek(int x, int y, bool z) {
    if (x < 0 || y < 0 || x >= width || y >= height) return 0;
    return z ? depth[y * width + x] : color[y * width + x];
  }

  void poke(int x, int y, bool z, int value) {
    if (x < 0 || y < 0 || x >= width || y >= height) return;
    if (z) {
      depth[y * width + x] = value.mask24;
    } else {
      color[y * width + x] = value;
    }
  }

  @pragma('vm:prefer-inline')
  int _pixel(int x, int y) {
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (x >= width) x = width - 1;
    if (y >= height) y = height - 1;
    return color[y * width + x];
  }

  void copy(GxCopy c) {
    if (c.toXfb) {
      _copyXfb(c);
    } else {
      _copyTexture(c);
    }
  }

  /// Copies to the XFB: pairs of pixels as Y1 Cb Y2 Cr with the formula of
  /// YAGCD 17.1, the chroma from the average of the pair. With a vertical
  /// scale, output line j takes source line `j * yScale / 256`.
  void _copyXfb(GxCopy c) {
    final scale = c.yScale == 0 ? 256 : c.yScale;
    final lines = c.height * 256 ~/ scale;
    for (var j = 0; j < lines; j++) {
      final sy = c.y + (j * scale >> 8);
      var out = c.address + j * c.stride;
      for (var x = 0; x < c.width; x += 2, out += 4) {
        if (out < 0 || out + 4 > ram.length) continue;
        final p1 = _pixel(c.x + x, sy), p2 = _pixel(c.x + x + 1, sy);
        final r1 = p1.mask8, g1 = (p1 >> 8).mask8, b1 = (p1 >> 16).mask8;
        final r2 = p2.mask8, g2 = (p2 >> 8).mask8, b2 = (p2 >> 16).mask8;
        final r = (r1 + r2) >> 1, g = (g1 + g2) >> 1, b = (b1 + b2) >> 1;
        ram[out] = (77 * r1 + 150 * g1 + 29 * b1) >> 8;
        ram[out + 1] = _sat(((-44 * r - 87 * g + 131 * b) >> 8) + 128);
        ram[out + 2] = (77 * r2 + 150 * g2 + 29 * b2) >> 8;
        ram[out + 3] = _sat(((131 * r - 110 * g - 21 * b) >> 8) + 128);
      }
    }
  }

  /// Copies to a texture in the tiled layout of its format.
  ///
  /// Assumptions on the copy formats (BP 0x52 bits 4-6 and bit 3 as bit 3
  /// of the format, bit 15 intensity): with intensity, 0..3 give I4, I8,
  /// IA4 and IA8 of the luminance; without it, 0 R4, 1 R8, 2 RA4, 3 RA8,
  /// 7 A8, 8 R8, 9 G8, 10 B8, 11 RG8 and 12 GB8 (the 16-bit ones in the IA8
  /// layout with the first channel in the first byte). 4, 5 and 6 are
  /// RGB565, RGB5A3 and RGBA8.
  void _copyTexture(GxCopy c) {
    if (c.control & 7 == 3) {
      unimplemented['efb depth copy'] =
          (unimplemented['efb depth copy'] ?? 0) + 1;
    }
    final w = c.half ? c.width >> 1 : c.width;
    final h = c.half ? c.height >> 1 : c.height;
    final f = c.format;
    // the layout: 0 4-bit, 1 8-bit, 2 16-bit, 3 RGBA8
    int layout, tw, th;
    switch (f) {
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
    for (var v = 0; v < h; v++) {
      for (var u = 0; u < w; u++) {
        int r, g, b, a;
        if (c.half) {
          final sx = c.x + u * 2, sy = c.y + v * 2;
          final p0 = _pixel(sx, sy), p1 = _pixel(sx + 1, sy);
          final p2 = _pixel(sx, sy + 1), p3 = _pixel(sx + 1, sy + 1);
          r = ((p0.mask8) + (p1.mask8) + (p2.mask8) + (p3.mask8)) >> 2;
          g = (((p0 >> 8).mask8) +
                  ((p1 >> 8).mask8) +
                  ((p2 >> 8).mask8) +
                  ((p3 >> 8).mask8)) >>
              2;
          b = (((p0 >> 16).mask8) +
                  ((p1 >> 16).mask8) +
                  ((p2 >> 16).mask8) +
                  ((p3 >> 16).mask8)) >>
              2;
          a = ((p0 >> 24) + (p1 >> 24) + (p2 >> 24) + (p3 >> 24)) >> 2;
        } else {
          final p = _pixel(c.x + u, c.y + v);
          r = p.mask8;
          g = (p >> 8).mask8;
          b = (p >> 16).mask8;
          a = p >> 24;
        }
        final i = c.intensity ? (77 * r + 150 * g + 29 * b) >> 8 : r;
        final tile = c.address + (v ~/ th) * c.stride + (u ~/ tw) * tileBytes;
        final lu = u % tw, lv = v % th;
        switch (layout) {
          case 0:
            final o = tile + ((lv * 8 + lu) >> 1);
            if (o >= ram.length) continue;
            final nib = i >> 4;
            ram[o] =
                !lu.bit0 ? ram[o].mask4 | nib << 4 : ram[o] & 0xf0 | nib;
          case 1:
            final o = tile + lv * 8 + lu;
            if (o >= ram.length) continue;
            switch (f) {
              case 2:
                ram[o] = (a >> 4) << 4 | i >> 4;
              case 7:
                ram[o] = a;
              case 9:
                ram[o] = g;
              case 10:
                ram[o] = b;
              default:
                ram[o] = i;
            }
          case 2:
            final o = tile + (lv * 4 + lu) * 2;
            if (o + 1 >= ram.length) continue;
            int value;
            switch (f) {
              case 4:
                value = (r >> 3) << 11 | (g >> 2) << 5 | b >> 3;
              case 5:
                value = a >= 0xe0
                    ? 0x8000 | (r >> 3) << 10 | (g >> 3) << 5 | b >> 3
                    : (a >> 5) << 12 | (r >> 4) << 8 | (g >> 4) << 4 | b >> 4;
              case 11:
                value = r << 8 | g;
              case 12:
                value = g << 8 | b;
              default: // IA8 / RA8
                value = a << 8 | i;
            }
            ram[o] = value >> 8;
            ram[o + 1] = value.mask8;
          default:
            final o = tile + (lv * 4 + lu) * 2;
            if (o + 33 >= ram.length) continue;
            ram[o] = a;
            ram[o + 1] = r;
            ram[o + 32] = g;
            ram[o + 33] = b;
        }
      }
    }
  }
}
