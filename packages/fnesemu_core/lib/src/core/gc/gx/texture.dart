import 'dart:typed_data';

import 'sink.dart';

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

  /// SETMODE0, SETIMAGE0, SETIMAGE3 and SETTLUT of each map.
  final mode0 = Uint32List(8), image0 = Uint32List(8);
  final image3 = Uint32List(8), tlut = Uint32List(8);

  GcTextureRegs(this.ram);

  void reset() {
    tlutMemory.fillRange(0, tlutMemory.length, 0);
    for (var i = 0; i < 8; i++) {
      mode0[i] = image0[i] = image3[i] = tlut[i] = 0;
    }
    tlutGeneration++;
  }

  /// Stores a write to the texture registers BP 0x80..0xbb.
  void writeBp(int reg, int value) {
    final map = (reg & 3) | (reg >= 0xa0 ? 4 : 0);
    switch ((reg & 0x1f) >> 2) {
      case 0:
        mode0[map] = value;
      case 2:
        image0[map] = value;
      case 5:
        image3[map] = value;
      case 6:
        tlut[map] = value;
    }
    // SETMODE1, SETIMAGE1 and SETIMAGE2 (LOD range and TMEM placement)
    // do not change the sampling of this renderer.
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
    final target = (bp65 & 0x3ff) << 9 & 0x7ffff;
    final bytes = (bp65 >> 10 & 0x7ff) * 32;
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
      out[o + GxTex.format] = i0 >> 20 & 0xf;
      out[o + GxTex.width] = (i0 & 0x3ff) + 1;
      out[o + GxTex.height] = (i0 >> 10 & 0x3ff) + 1;
      out[o + GxTex.address] = (image3[m] & 0xffffff) << 5 & 0x3ffffff;
      out[o + GxTex.wrapS] = m0 & 3;
      out[o + GxTex.wrapT] = m0 >> 2 & 3;
      out[o + GxTex.tlutAddress] = (t & 0x3ff) << 9 & 0x7ffff;
      out[o + GxTex.tlutFormat] = t >> 10 & 3;
    }
  }
}

/// The texel decode of the CPU renderer. Sampling is nearest at LOD 0 (no
/// filtering, no mipmaps).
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

  /// Samples the texture of descriptor [o] of [d] at the normalized
  /// coordinates [s], [t] into [r], [g], [b] and [a].
  void sample(Int32List d, int o, double s, double t) {
    final w = d[o + GxTex.width], h = d[o + GxTex.height];
    // guard the conversion against NaN and infinities
    final fs = s * w, ft = t * h;
    var u = fs > -1e9 && fs < 1e9 ? fs.floor() : 0;
    var v = ft > -1e9 && ft < 1e9 ? ft.floor() : 0;
    u = _wrap(u, w, d[o + GxTex.wrapS]);
    v = _wrap(v, h, d[o + GxTex.wrapT]);
    texel(d[o + GxTex.format], d[o + GxTex.address], w, u, v,
        d[o + GxTex.tlutAddress], d[o + GxTex.tlutFormat]);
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
      address + 1 < ram.length ? ram[address] << 8 | ram[address + 1] : 0;

  /// Decodes texel ([u], [v]) of a texture of format [format] at [base]
  /// that is [width] texels wide into [r], [g], [b] and [a].
  void texel(int format, int base, int width, int u, int v, int tlutBase,
      int tlutFormat) {
    switch (format) {
      case 0: // I4
        final tile = base + ((v >> 3) * ((width + 7) >> 3) + (u >> 3)) * 32;
        final byte = _byte(tile + (((v & 7) << 3 | (u & 7)) >> 1));
        final i = (u & 1 == 0 ? byte >> 4 : byte & 15) * 0x11;
        r = g = b = a = i;
      case 1: // I8
        final tile = base + ((v >> 2) * ((width + 7) >> 3) + (u >> 3)) * 32;
        r = g = b = a = _byte(tile + ((v & 3) << 3 | (u & 7)));
      case 2: // IA4: alpha in the high nibble (assumption)
        final tile = base + ((v >> 2) * ((width + 7) >> 3) + (u >> 3)) * 32;
        final byte = _byte(tile + ((v & 3) << 3 | (u & 7)));
        r = g = b = (byte & 15) * 0x11;
        a = (byte >> 4) * 0x11;
      case 3: // IA8: alpha in the first byte (assumption)
        final tile = base + ((v >> 2) * ((width + 3) >> 2) + (u >> 2)) * 32;
        final o = tile + ((v & 3) << 2 | (u & 3)) * 2;
        a = _byte(o);
        r = g = b = _byte(o + 1);
      case 4: // RGB565
        final tile = base + ((v >> 2) * ((width + 3) >> 2) + (u >> 2)) * 32;
        _rgb565(_half(tile + ((v & 3) << 2 | (u & 3)) * 2));
      case 5: // RGB5A3
        final tile = base + ((v >> 2) * ((width + 3) >> 2) + (u >> 2)) * 32;
        _rgb5a3(_half(tile + ((v & 3) << 2 | (u & 3)) * 2));
      case 6: // RGBA8
        final tile = base + ((v >> 2) * ((width + 3) >> 2) + (u >> 2)) * 64;
        final o = tile + ((v & 3) << 2 | (u & 3)) * 2;
        a = _byte(o);
        r = _byte(o + 1);
        g = _byte(o + 32);
        b = _byte(o + 33);
      case 8: // C4
        final tile = base + ((v >> 3) * ((width + 7) >> 3) + (u >> 3)) * 32;
        final byte = _byte(tile + (((v & 7) << 3 | (u & 7)) >> 1));
        _palette(u & 1 == 0 ? byte >> 4 : byte & 15, tlutBase, tlutFormat);
      case 9: // C8
        final tile = base + ((v >> 2) * ((width + 7) >> 3) + (u >> 3)) * 32;
        _palette(_byte(tile + ((v & 3) << 3 | (u & 7))), tlutBase, tlutFormat);
      case 10: // C14X2
        final tile = base + ((v >> 2) * ((width + 3) >> 2) + (u >> 2)) * 32;
        _palette(_half(tile + ((v & 3) << 2 | (u & 3)) * 2) & 0x3fff, tlutBase,
            tlutFormat);
      case 14: // CMPR
        _cmpr(base, width, u, v);
      default:
        r = g = b = a = 0;
    }
  }

  void _palette(int index, int base, int format) {
    final o = (base + index * 2) & 0x7fffe;
    final entry = tlutMemory[o] << 8 | tlutMemory[o + 1];
    switch (format) {
      case 0: // IA8
        a = entry >> 8;
        r = g = b = entry & 0xff;
      case 1:
        _rgb565(entry);
      default:
        _rgb5a3(entry);
    }
  }

  @pragma('vm:prefer-inline')
  void _rgb565(int c) {
    final r5 = c >> 11, g6 = c >> 5 & 0x3f, b5 = c & 0x1f;
    r = r5 << 3 | r5 >> 2;
    g = g6 << 2 | g6 >> 4;
    b = b5 << 3 | b5 >> 2;
    a = 0xff;
  }

  /// Bit 15 set: RGB555 and opaque; clear: A3 RGB444.
  @pragma('vm:prefer-inline')
  void _rgb5a3(int c) {
    if (c & 0x8000 != 0) {
      final r5 = c >> 10 & 0x1f, g5 = c >> 5 & 0x1f, b5 = c & 0x1f;
      r = r5 << 3 | r5 >> 2;
      g = g5 << 3 | g5 >> 2;
      b = b5 << 3 | b5 >> 2;
      a = 0xff;
    } else {
      final a3 = c >> 12 & 7;
      a = a3 << 5 | a3 << 2 | a3 >> 1;
      r = (c >> 8 & 15) * 0x11;
      g = (c >> 4 & 15) * 0x11;
      b = (c & 15) * 0x11;
    }
  }

  /// A CMPR tile of 8x8 texels holds four 4x4 blocks in the order top left,
  /// top right, bottom left, bottom right. A block is two RGB565 colors
  /// followed by one byte per row with the 2-bit selectors of the four
  /// texels, the leftmost in the highest bits (assumption). The colors of
  /// selectors 2 and 3 follow YAGCD 17.14.1.
  void _cmpr(int base, int width, int u, int v) {
    final tile = base + ((v >> 3) * ((width + 7) >> 3) + (u >> 3)) * 32;
    final block = tile + ((v & 4) >> 1 | (u & 4) >> 2) * 8;
    final c0 = _half(block), c1 = _half(block + 2);
    final sel = _byte(block + 4 + (v & 3)) >> (6 - 2 * (u & 3)) & 3;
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
