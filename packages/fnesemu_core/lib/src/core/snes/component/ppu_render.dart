import 'dart:typed_data';

import '../../../util/int.dart';
import '../../../video_debug.dart';

import 'ppu.dart';

part 'video_debug.dart';

/// a single layer slot in a mode's front-to-back priority order.
/// isObj=true: `hi` is the OBJ priority level (0-3), `bg` unused.
/// isObj=false: `bg` is the BG index (0-3 = BG1-4), `hi` is the tile's own
/// priority bit (0 or 1) that this slot matches.
typedef _Layer = (bool isObj, int bg, int hi);

/// BG sample stored as an int: color [7:0], palette [10:8], priority [11].
/// Zero means transparent; -1 marks a scanline-cache entry not yet fetched.
/// These static helpers keep the representation allocation-free.
abstract final class _BgSample {
  static const colorMask = 0xff;
  static const paletteMask = 0x7;
  static const paletteShift = 8;
  static const priorityShift = 11;
  static const transparent = 0;
  static const notFetched = -1;

  @pragma('vm:prefer-inline')
  static int pack(int colorIndex, int palette, int priority) =>
      colorIndex | (palette << paletteShift) | (priority << priorityShift);

  @pragma('vm:prefer-inline')
  static int colorIndex(int sample) => sample & colorMask;

  @pragma('vm:prefer-inline')
  static int palette(int sample) => (sample >> paletteShift) & paletteMask;

  @pragma('vm:prefer-inline')
  static int priority(int sample) => sample >> priorityShift;
}

/// Composited screen pixel: CGRAM index [7:0], source [10:8], OBJ palette [13:11].
/// Source 0-3 selects BG1-4, 4 selects OBJ, and 5 selects the backdrop.
/// This differs from _BgSample: the middle field identifies the winning layer,
/// and the upper field is its OBJ palette, not a BG priority bit.
abstract final class _ScreenPixel {
  static const cgramMask = 0xff;
  static const sourceMask = 0x7;
  static const sourceShift = 8;
  static const objPaletteShift = 11;
  static const objSource = 4;
  static const backdropSource = 5;
  static const backdrop = backdropSource << sourceShift;

  @pragma('vm:prefer-inline')
  static int pack(int cgramIndex, int source, int objPalette) =>
      cgramIndex | (source << sourceShift) | (objPalette << objPaletteShift);

  @pragma('vm:prefer-inline')
  static int cgramIndex(int pixel) => pixel & cgramMask;

  @pragma('vm:prefer-inline')
  static int source(int pixel) => (pixel >> sourceShift) & sourceMask;

  @pragma('vm:prefer-inline')
  static int objPalette(int pixel) => pixel >> objPaletteShift;
}

extension PpuRenderer on Ppu {
  // OBJ size table indexed by OBSEL's size-select field: [smallW,smallH,largeW,largeH]
  static const _objSizeTable = [
    [8, 8, 16, 16],
    [8, 8, 32, 32],
    [8, 8, 64, 64],
    [16, 16, 32, 32],
    [16, 16, 64, 64],
    [32, 32, 64, 64],
    [16, 32, 32, 64], // undocumented
    [16, 32, 32, 32], // undocumented
  ];

  // BG bit depth per implemented mode; index 0-3 = BG1-4, 0 = BG not present.
  // Modes 5/6 sample 512-wide BG rows; OBJ remains 256-wide and is stretched.
  static const _bgBpp = <int, List<int>>{
    0: [2, 2, 2, 2],
    1: [4, 4, 2, 0],
    2: [4, 4, 0, 0], // BG3 repurposed as offset-per-tile table
    3: [8, 4, 0, 0],
    4: [8, 2, 0, 0], // BG3 repurposed as offset-per-tile table
    5: [4, 2, 0, 0], // hi-res (512px); see class doc for the approximation
    6: [4, 0, 0, 0], // hi-res; BG3 repurposed as offset-per-tile table
  };

  static List<_Layer> _priorityOrder(int mode, bool bg3prio) {
    const obj = true, bgL = false;
    switch (mode) {
      case 0:
        return const [
          (obj, 0, 3), (bgL, 0, 1), (bgL, 1, 1), (obj, 0, 2),
          (bgL, 0, 0), (bgL, 1, 0), (obj, 0, 1), (bgL, 2, 1),
          (bgL, 3, 1), (obj, 0, 0), (bgL, 2, 0), (bgL, 3, 0), //
        ];
      case 1:
        if (bg3prio) {
          return const [
            (bgL, 2, 1), (obj, 0, 3), (bgL, 0, 1), (bgL, 1, 1),
            (obj, 0, 2), (bgL, 0, 0), (bgL, 1, 0), (obj, 0, 1),
            (obj, 0, 0), (bgL, 2, 0), //
          ];
        }
        return const [
          (obj, 0, 3), (bgL, 0, 1), (bgL, 1, 1), (obj, 0, 2),
          (bgL, 0, 0), (bgL, 1, 0), (obj, 0, 1), (bgL, 2, 1),
          (obj, 0, 0), (bgL, 2, 0), //
        ];
      case 2:
      case 3:
      case 4:
      case 5:
        return const [
          (obj, 0, 3), (bgL, 0, 1), (obj, 0, 2), (bgL, 1, 1),
          (obj, 0, 1), (bgL, 0, 0), (obj, 0, 0), (bgL, 1, 0), //
        ];
      case 6:
        return const [
          (obj, 0, 3), (bgL, 0, 1), (obj, 0, 2), //
          (obj, 0, 1), (bgL, 0, 0), (obj, 0, 0), //
        ];
      default:
        return const [];
    }
  }

  /// converts a CGRAM color index (0-255) into a 0xAABBGGRR pixel.
  int _rgba(int cgramIndex) {
    final base = cgramIndex.mask8 * 2;
    final c = cgram[base] | cgram[base + 1].shl8;
    final r5 = c.mask5;
    final g5 = c.shr5.mask5;
    final b5 = c.shr10.mask5;
    final r = (r5.shl3) | (r5.shr2);
    final g = (g5.shl3) | (g5.shr2);
    final b = (b5.shl3) | (b5.shr2);
    return 0xff000000 | b.shl16 | g.shl8 | r;
  }

  int _bgPaletteIndex(
      int mode, int bgIdx, int bpp, int paletteNum, int colorIndex) {
    if (bpp == 8) return colorIndex; // mode3 BG1: direct 256-color index
    if (mode == 0) return bgIdx * 32 + paletteNum * 4 + colorIndex;
    if (bpp == 2) return paletteNum * 4 + colorIndex;
    return paletteNum * 16 + colorIndex; // 4bpp
  }

  /// raw 16-bit tilemap entry for BG [bgIdx] at map pixel position (px,py),
  /// respecting that BG's own tilemap address/size. used both for normal
  /// tile lookup and, for BG3, as the offset-per-tile source table.
  int _tilemapEntryRaw(int bgIdx, int px, int py) {
    final bg = bgs[bgIdx];
    final tileSizePx = bg.bigChar ? 16 : 8;
    final mapPxW = (bg.wideX ? 64 : 32) * tileSizePx;
    final mapPxH = (bg.wideY ? 64 : 32) * tileSizePx;

    final sx = px & (mapPxW - 1);
    final sy = py & (mapPxH - 1);
    final cellCol = sx ~/ tileSizePx;
    final cellRow = sy ~/ tileSizePx;
    final quadX = (bg.wideX && cellCol >= 32) ? 1 : 0;
    final quadY = (bg.wideY && cellRow >= 32) ? 1 : 0;
    final localCol = cellCol.mask5;
    final localRow = cellRow.mask5;

    int extra;
    if (bg.wideX && bg.wideY) {
      extra = quadY * 0x800 + quadX * 0x400;
    } else if (bg.wideX) {
      extra = quadX * 0x400;
    } else if (bg.wideY) {
      extra = quadY * 0x400;
    } else {
      extra = 0;
    }

    final entryAddr =
        (bg.tilemapAddr + extra + localRow * 32 + localCol).mask15;
    return vram[entryAddr * 2] | vram[entryAddr * 2 + 1].shl8;
  }

  /// offset-per-tile (modes 2/4/6): BG3's tilemap is repurposed as a table
  /// of per-column scroll overrides for BG1/BG2, with the entry format of
  /// the fullsnes documentation (bit 13/14 = apply to BG1/BG2, bit 15 = H or
  /// V in mode 4, bits 0-9 = the offset, its low 3 bits ignored for H).
  ///
  /// returns the (x,y) position in BG [bgIdx]'s map for screen pixel (x,y):
  /// normally (x+hofs, y+vofs), with the OPT overrides applied in 2/4/6.
  (int, int) _bgMapPos(int bgIdx, int x, int y) {
    final bg = bgs[bgIdx];
    var mapX = x + bg.hofs, mapY = y + bg.vofs;
    if (bgIdx > 1 || (bgMode != 2 && bgMode != 4 && bgMode != 6)) {
      return (mapX, mapY);
    }

    final offsetX = x + bg.hofs.mask3;
    if (offsetX < 8) return (mapX, mapY); // leftmost tile column: unaffected

    final bg3 = bgs[2];
    final validMask = bgIdx == 0 ? 0x2000 : 0x4000;
    final lookupX = (offsetX - 8) + (bg3.hofs & ~7);
    final hval = _tilemapEntryRaw(2, lookupX, bg3.vofs);

    if (bgMode == 4) {
      // single OPT row: bit15 of the same word picks horizontal or vertical
      if (hval & validMask != 0) {
        if (hval.bit15) {
          mapY = y + hval.mask10;
        } else {
          mapX = offsetX + (hval & 0x3f8);
        }
      }
    } else {
      final vval = _tilemapEntryRaw(2, lookupX, bg3.vofs + 8);
      if (hval & validMask != 0) mapX = offsetX + (hval & 0x3f8);
      if (vval & validMask != 0) mapY = y + vval.mask10;
    }
    return (mapX, mapY);
  }

  /// Fills the packed BG samples of BG [bgIdx] for the whole line [y], storing
  /// 0 for transparent and `0x200 | (priority << 8) | cgramIndex` for opaque.
  @pragma('vm:unsafe:no-bounds-checks')
  void _fillBgLine(
      int bgIdx, int bpp, int y, Int32List out, int palBase, int palStep) {
    final bg = bgs[bgIdx];
    final big = bg.bigChar;
    final tileShift = big ? 4 : 3;
    final tileMask = big ? 15 : 7;
    final wideX = bg.wideX;
    final wideY = bg.wideY;
    final mapPxW = (wideX ? 64 : 32) << tileShift;
    final mapPxH = (wideY ? 64 : 32) << tileShift;
    final sy = (y + bg.vofs) & (mapPxH - 1);
    final yInCell = sy & tileMask;
    final cellRow = sy >> tileShift;
    final quadYOff = (wideY && cellRow >= 32) ? (wideX ? 0x800 : 0x400) : 0;
    final rowTmBase = bg.tilemapAddr + quadYOff + ((cellRow & 31) << 5);
    final wordsPerTile = bpp << 2;
    final charBase = bg.charBase;
    final hofs = bg.hofs;
    final mapMaskW = mapPxW - 1;
    final vr = vram;
    final exp = expandPlane;
    final w = width;

    int x = 0;
    while (x < w) {
      final sx = (x + hofs) & mapMaskW;
      final sub = sx & 7;
      final rem = w - x;
      final run = 8 - sub < rem ? 8 - sub : rem;

      final cellCol = sx >> tileShift;
      final quadXOff = (wideX && cellCol >= 32) ? 0x400 : 0;
      final entryAddr = (rowTmBase + quadXOff + (cellCol & 31)) & 0x7fff;
      final entryByte = entryAddr << 1;
      final entry = vr[entryByte] | (vr[entryByte + 1] << 8);

      final tileNum = entry & 0x3ff;
      final hFlip = (entry & 0x4000) != 0;
      final vFlip = (entry & 0x8000) != 0;
      final cgramBase = palBase + ((entry >> 10) & 7) * palStep;
      final priFlag = 0x200 | ((entry >> 5) & 0x100);

      final xInCell = sx & tileMask;
      final srcX = hFlip ? (tileMask - xInCell) : xInCell;
      final srcY = vFlip ? (tileMask - yInCell) : yInCell;
      final subTile = tileNum + (srcX >> 3) + ((srcY >> 3) << 4);
      final byteBase = ((charBase + subTile * wordsPerTile) << 1) & 0xffff;
      final rowAddress = (byteBase + ((srcY & 7) << 1)) & 0xffff;

      int low, high;
      if (bpp == 4) {
        final a0 = vr[rowAddress], b0 = vr[(rowAddress + 1) & 0xffff];
        final r1 = (rowAddress + 16) & 0xffff;
        final a1 = vr[r1], b1 = vr[(r1 + 1) & 0xffff];
        low = (exp[a0 >> 4] | (exp[b0 >> 4] << 1)) |
            ((exp[a1 >> 4] | (exp[b1 >> 4] << 1)) << 2);
        high = (exp[a0 & 15] | (exp[b0 & 15] << 1)) |
            ((exp[a1 & 15] | (exp[b1 & 15] << 1)) << 2);
      } else if (bpp == 2) {
        final a0 = vr[rowAddress], b0 = vr[(rowAddress + 1) & 0xffff];
        low = exp[a0 >> 4] | (exp[b0 >> 4] << 1);
        high = exp[a0 & 15] | (exp[b0 & 15] << 1);
      } else {
        low = 0;
        high = 0;
        for (var plane = 0; plane < bpp; plane += 2) {
          final addr = (rowAddress + (plane << 3)) & 0xffff;
          final a = vr[addr], b = vr[(addr + 1) & 0xffff];
          low |= (exp[a >> 4] | (exp[b >> 4] << 1)) << plane;
          high |= (exp[a & 15] | (exp[b & 15] << 1)) << plane;
        }
      }

      if ((low | high) == 0) {
        for (int k = 0; k < run; k++) {
          out[x + k] = 0;
        }
      } else if (!hFlip) {
        int col = sub;
        for (int k = 0; k < run; k++, col++) {
          final rowPixels = col < 4 ? low : high;
          final ci = (rowPixels >> ((col & 3) << 3)) & 0xff;
          out[x + k] = ci == 0 ? 0 : (priFlag | (cgramBase + ci));
        }
      } else {
        int col = 7 - sub;
        for (int k = 0; k < run; k++, col--) {
          final rowPixels = col < 4 ? low : high;
          final ci = (rowPixels >> ((col & 3) << 3)) & 0xff;
          out[x + k] = ci == 0 ? 0 : (priFlag | (cgramBase + ci));
        }
      }
      x += run;
    }
  }

  /// Fetches a packed _BgSample, including its palette and tile priority.
  int _bgPixel(int bgIdx, int bpp, int x, int y) {
    final bg = bgs[bgIdx];
    final tileSizePx = bg.bigChar ? 16 : 8;
    final mapPxW = (bg.wideX ? 64 : 32) * tileSizePx;
    final mapPxH = (bg.wideY ? 64 : 32) * tileSizePx;

    final (mapX, mapY) = _bgMapPos(bgIdx, x, y);
    final sx = mapX & (mapPxW - 1);
    final sy = mapY & (mapPxH - 1);

    final entry = _tilemapEntryRaw(bgIdx, sx, sy);
    final tileNum = entry.mask10;
    final paletteNum = entry.shr10.mask3;
    final priority = entry.shr13.mask1;
    final hFlip = entry.bit14;
    final vFlip = entry.bit15;

    final xInCell = sx % tileSizePx;
    final yInCell = sy % tileSizePx;
    final srcX = hFlip ? (tileSizePx - 1 - xInCell) : xInCell;
    final srcY = vFlip ? (tileSizePx - 1 - yInCell) : yInCell;
    final subTile = tileNum + (srcX ~/ 8) + (srcY ~/ 8) * 16;
    final col8 = srcX % 8;
    final row8 = srcY % 8;

    final wordsPerTile = bpp * 4;
    final byteBase = ((bg.charBase + subTile * wordsPerTile) * 2).mask16;

    final rowAddress = (byteBase + row8 * 2).mask16;
    // The cache key combines the 16-bit VRAM row address with its bit depth.
    final key = rowAddress | bpp.shl16;
    if (bgRowKey[bgIdx] != key) {
      var low = 0, high = 0;
      for (var plane = 0; plane < bpp; plane += 2) {
        final addr = (rowAddress + plane * 8).mask16;
        final a = vram[addr], b = vram[(addr + 1).mask16];
        low |= (expandPlane[a.shr4] | expandPlane[b.shr4].shl1) << plane;
        high |= (expandPlane[a.mask4] | expandPlane[b.mask4].shl1) << plane;
      }
      bgRowKey[bgIdx] = key;
      bgRowLow[bgIdx] = low;
      bgRowHigh[bgIdx] = high;
    }
    final rowPixels = col8 < 4 ? bgRowLow[bgIdx] : bgRowHigh[bgIdx];
    final colorIndex = (rowPixels >> (col8.mask2 * 8)) & _BgSample.colorMask;
    if (colorIndex == 0) return _BgSample.transparent;
    return _BgSample.pack(colorIndex, paletteNum, priority);
  }

  /// evaluates OAM for one scanline, filling per-column output arrays.
  /// outColor[x] stays -1 (transparent) where no sprite drew a pixel.
  @pragma('vm:unsafe:no-bounds-checks')
  void _evalSprites(int y, Int16List outColor, Uint8List outPalette,
      Uint8List outPriority) {
    rangeOver = false;
    timeOver = false;
    final sizes = _objSizeTable[objSizeSel.mask3];
    final smallW = sizes[0], smallH = sizes[1];
    final largeW = sizes[2], largeH = sizes[3];
    final oamBuf = oam;
    final vr = vram;
    final exp = expandPlane;
    final objInterlace = setini.bit1;
    final oddBit = oddField ? 1 : 0;
    final base0 = objBase.shl13;
    final base1 = (base0 + (objGap + 1).shl12) & 0x7fff;

    int found = 0;
    int tileBudget = 34;

    for (int i = 0; i < 128; i++) {
      final base = i << 2;
      final hiByte = oamBuf[512 + (i >> 2)];
      final hiShift = (i & 3) << 1;
      final xMsb = (hiByte >> hiShift) & 1;
      final large = (hiByte & (1 << (hiShift + 1))) != 0;

      final rawX = oamBuf[base] | (xMsb << 8);
      final x = rawX >= 256 ? rawX - 512 : rawX; // sign-extend 9-bit
      final oy = oamBuf[base + 1];

      final w = large ? largeW : smallW;
      final h = large ? largeH : smallH;

      final fieldY = (y - oy) & 0xff;
      final dy = objInterlace ? (fieldY << 1) + oddBit : fieldY;
      if (dy >= h) continue;
      // fully off-screen (OBJ is always 256px)
      if (x <= -w || x >= Ppu.widthNormal) continue;

      if (found >= 32) {
        rangeOver = true;
        break;
      }
      found++;

      final tilesWide = w >> 3;
      if (tileBudget <= 0) {
        timeOver = true;
        continue; // still counts for Range, but draws nothing more
      }
      tileBudget -= tilesWide;

      final tileLow = oamBuf[base + 2];
      final attr = oamBuf[base + 3];
      final vFlip = (attr & 0x80) != 0;
      final hFlip = (attr & 0x40) != 0;
      final priority = (attr >> 4) & 3;
      final palette = (attr >> 1) & 7;
      final tileBase24 = (attr & 1) != 0 ? base1 : base0;

      final srcY = vFlip ? (h - 1 - dy) : dy;
      final cellRow = srcY >> 3;
      final row8x2 = (srcY & 7) << 1;
      final rowNib = (tileLow + (cellRow << 4)) & 0xf0;

      final startSx = x < 0 ? -x : 0;
      final endSx = x + w > Ppu.widthNormal ? Ppu.widthNormal - x : w;
      int lastCellCol = -1;
      int low = 0, high = 0;

      for (int sx = startSx; sx < endSx; sx++) {
        final screenX = x + sx;
        if (outColor[screenX] != -1) continue;

        final srcX = hFlip ? (w - 1 - sx) : sx;
        final cellCol = srcX >> 3;
        if (cellCol != lastCellCol) {
          lastCellCol = cellCol;
          // OBJ name table wraps independently in each nibble (16-wide grid)
          final subTile = rowNib | ((tileLow + cellCol) & 0x0f);
          final r0 = (((tileBase24 + (subTile << 4)) << 1) + row8x2) & 0xffff;
          final a0 = vr[r0], b0 = vr[(r0 + 1) & 0xffff];
          final r1 = (r0 + 16) & 0xffff;
          final a1 = vr[r1], b1 = vr[(r1 + 1) & 0xffff];
          low = (exp[a0 >> 4] | (exp[b0 >> 4] << 1)) |
              ((exp[a1 >> 4] | (exp[b1 >> 4] << 1)) << 2);
          high = (exp[a0 & 15] | (exp[b0 & 15] << 1)) |
              ((exp[a1 & 15] | (exp[b1 & 15] << 1)) << 2);
        }

        final col8 = srcX & 7;
        final rowPixels = col8 < 4 ? low : high;
        final colorIndex = (rowPixels >> ((col8 & 3) << 3)) & 0xff;
        if (colorIndex == 0) continue;
        outColor[screenX] = colorIndex;
        outPalette[screenX] = palette;
        outPriority[screenX] = priority;
      }
    }
  }

  /// layer: 0-3=BG1-4, 4=OBJ, 5=color window (the ccmm bits of CGWSEL).
  /// the area of a line is computed once (windows only change between lines)
  @pragma('vm:prefer-inline')
  bool _insideWindow(int layer, int x) {
    final line = windowLine[layer];
    if (windowLineReady & (1 << layer) == 0) {
      _fillWindowLine(layer, line);
      windowLineReady |= 1 << layer;
    }
    return line[x] != 0;
  }

  /// the window area of [layer] for the whole line. a column is inside a
  /// window when it is in its raw range ($2126-2129), combined per the
  /// layer's select bits and logic. window bounds are always 8-bit (0-255); in
  /// hi-res mode (width==512) this means windows only ever cover the left half
  /// of the screen - not modeled precisely, documented simplification
  /// alongside the rest of modes 5/6's approximation (see renderScanline's doc).
  void _fillWindowLine(int layer, Uint8List line) {
    final (wsel4, logic2) = switch (layer) {
      0 => (w12sel.mask4, wbglog.mask2),
      1 => (w12sel.shr4.mask4, wbglog.shr2.mask2),
      2 => (w34sel.mask4, wbglog.shr4.mask2),
      3 => (w34sel.shr4.mask4, wbglog.shr6.mask2),
      4 => (wobjsel.mask4, wobjlog.mask2),
      _ => (wobjsel.shr4.mask4, wobjlog.shr2.mask2),
    };
    final inv1 = wsel4.bit0, en1 = wsel4.bit1;
    final inv2 = wsel4.bit2, en2 = wsel4.bit3;
    if (!en1 && !en2) {
      line.fillRange(0, width, 0);
      return;
    }
    final l1 = w1Left, r1 = w1Right, l2 = w2Left, r2 = w2Right;
    // the area changes only at the window edges: fill the runs between them
    var x = 0;
    while (x < width) {
      var next = width;
      if (l1 > x && l1 < next) next = l1;
      if (r1 + 1 > x && r1 + 1 < next) next = r1 + 1;
      if (l2 > x && l2 < next) next = l2;
      if (r2 + 1 > x && r2 + 1 < next) next = r2 + 1;
      final a = en1 && ((x >= l1 && x <= r1) != inv1);
      final b = en2 && ((x >= l2 && x <= r2) != inv2);
      final inside = !en2
          ? a
          : !en1
              ? b
              : switch (logic2) {
                  0 => a || b,
                  1 => a && b,
                  2 => a != b,
                  _ => a == b,
                };
      line.fillRange(x, next, inside ? 1 : 0);
      x = next;
    }
  }

  /// whether a layer's pixel is masked (hidden) at column x for the given
  /// screen (TMW for main / TSW for sub): masked when that screen's window
  /// bit is set for the layer AND the column is inside its window.
  bool _layerMasked(int layer, int x, int windowApplyMask) =>
      windowApplyMask.bit(layer) && _insideWindow(layer, x);

  // A screen slot: the layer (0-3 BG1-4, 4 OBJ) in bits 0-2, the priority
  // it matches in bits 4-5 and whether the screen's window hides the layer
  // in bit 7.
  static const _slotWindowed = 0x80;

  /// Writes the slots of the layers that [screenEnable] shows, in the
  /// priority [order], from [start] in screenSlots, and returns the end.
  /// [windowApplyMask] is the screen's TMW or TSW; the window lines of the
  /// windowed layers are filled here.
  int _fillSlots(List<_Layer> order, List<int> bpp, int screenEnable,
      int windowApplyMask, int start) {
    var end = start;
    for (var i = 0; i < order.length; i++) {
      final (isObj, bgIdx, hi) = order[i];
      final layer = isObj ? 4 : bgIdx;
      if (!screenEnable.bit(layer) || (!isObj && bpp[bgIdx] == 0)) continue;
      var slot = layer | hi << 4;
      if (windowApplyMask.bit(layer)) {
        _windowLineOf(layer);
        slot |= _slotWindowed;
      }
      screenSlots[end++] = slot;
    }
    return end;
  }

  /// The window area of [layer] for the current line, see _insideWindow.
  Uint8List _windowLineOf(int layer) {
    final line = windowLine[layer];
    if (windowLineReady & (1 << layer) == 0) {
      _fillWindowLine(layer, line);
      windowLineReady |= 1 << layer;
    }
    return line;
  }

  /// Populates [outPix] and [outRank] for a 256px screen using one sequential
  /// pass per active layer instead of scanning priority slots per pixel.
  /// Ranks come from [layerRankLo], [layerRankHi], [objRank] (higher = closer
  /// to front; 0 = backdrop).
  @pragma('vm:unsafe:no-bounds-checks')
  void _composeScreenLayers(Int32List outPix, Uint8List outRank,
      int screenEnable, int winMask, List<int> bpp) {
    final bgLines = bgLinePixels;
    var initialized = false;
    for (var b = 0; b < 4; b++) {
      if ((screenEnable & (1 << b)) == 0 || bpp[b] == 0) continue;
      final bg = bgLines[b];
      final rLo = layerRankLo[b];
      final rHi = layerRankHi[b];
      final layerBits = b << _ScreenPixel.sourceShift;
      final Uint8List? win = (winMask & (1 << b)) != 0 ? _windowLineOf(b) : null;
      if (!initialized) {
        initialized = true;
        if (win == null) {
          for (int x = 0; x < Ppu.widthNormal; x++) {
            final s = bg[x];
            if (s != 0) {
              outRank[x] = (s & 0x100) != 0 ? rHi : rLo;
              outPix[x] = (s & 0xff) | layerBits;
            } else {
              outRank[x] = 0;
              outPix[x] = _ScreenPixel.backdrop;
            }
          }
        } else {
          for (int x = 0; x < Ppu.widthNormal; x++) {
            final s = bg[x];
            if (s != 0 && win[x] == 0) {
              outRank[x] = (s & 0x100) != 0 ? rHi : rLo;
              outPix[x] = (s & 0xff) | layerBits;
            } else {
              outRank[x] = 0;
              outPix[x] = _ScreenPixel.backdrop;
            }
          }
        }
      } else if (win == null) {
        for (int x = 0; x < Ppu.widthNormal; x++) {
          final s = bg[x];
          if (s == 0) continue;
          final r = (s & 0x100) != 0 ? rHi : rLo;
          if (r > outRank[x]) {
            outRank[x] = r;
            outPix[x] = (s & 0xff) | layerBits;
          }
        }
      } else {
        for (int x = 0; x < Ppu.widthNormal; x++) {
          final s = bg[x];
          if (s == 0 || win[x] != 0) continue;
          final r = (s & 0x100) != 0 ? rHi : rLo;
          if (r > outRank[x]) {
            outRank[x] = r;
            outPix[x] = (s & 0xff) | layerBits;
          }
        }
      }
    }
    if (!initialized) {
      outRank.fillRange(0, Ppu.widthNormal, 0);
      outPix.fillRange(0, Ppu.widthNormal, _ScreenPixel.backdrop);
    }
    if ((screenEnable & 0x10) != 0) {
      final objColor = objLineColor;
      final objPal = objLinePalette;
      final objPri = objLinePriority;
      final oRank = objRank;
      final Uint8List? win = (winMask & 0x10) != 0 ? _windowLineOf(4) : null;
      const objBits = _ScreenPixel.objSource << _ScreenPixel.sourceShift;
      if (win == null) {
        for (int x = 0; x < Ppu.widthNormal; x++) {
          final oc = objColor[x];
          if (oc == -1) continue;
          final r = oRank[objPri[x]];
          if (r > outRank[x]) {
            outRank[x] = r;
            final pal = objPal[x];
            outPix[x] = (128 + (pal << 4) + oc) |
                objBits |
                (pal << _ScreenPixel.objPaletteShift);
          }
        }
      } else {
        for (int x = 0; x < Ppu.widthNormal; x++) {
          final oc = objColor[x];
          if (oc == -1 || win[x] != 0) continue;
          final r = oRank[objPri[x]];
          if (r > outRank[x]) {
            outRank[x] = r;
            final pal = objPal[x];
            outPix[x] = (128 + (pal << 4) + oc) |
                objBits |
                (pal << _ScreenPixel.objPaletteShift);
          }
        }
      }
    }
  }

  /// Fast composite when all active BGs were prefetched by _fillBgLine.
  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int _compositeFast(Int32List slots, int start, int end, int bgX, int objX) {
    final objColor = objLineColor;
    final bgLines = bgLinePixels;
    for (var i = start; i < end; i++) {
      final slot = slots[i];
      final layer = slot & 7;
      if ((slot & _slotWindowed) != 0 && windowLine[layer][bgX] != 0) continue;
      final hi = (slot >> 4) & 3;
      if (layer == 4) {
        final color = objColor[objX];
        if (color != -1 && objLinePriority[objX] == hi) {
          final palette = objLinePalette[objX];
          return (128 + (palette << 4) + color) |
              (_ScreenPixel.objSource << _ScreenPixel.sourceShift) |
              (palette << _ScreenPixel.objPaletteShift);
        }
      } else {
        final sample = bgLines[layer][bgX];
        if (sample > 0 && ((sample >> 8) & 1) == hi) {
          return (sample & 0xff) | (layer << _ScreenPixel.sourceShift);
        }
      }
    }
    return _ScreenPixel.backdrop;
  }

  /// Composites one screen at column x from its slots [start] to [end] of
  /// screenSlots, returning _ScreenPixel's packed int format. Its OBJ
  /// palette is meaningful only for an OBJ source. bgX is the BG-side
  /// column (0..width-1, hires-aware); objX is the OBJ-side column (always
  /// 0..255 - sprites stay 256px-wide and are stretched 2x when
  /// width==512, matching real hardware).
  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int _composite(Int32List slots, int start, int end, int bgX, int objX,
      int y, List<int> bpp) {
    for (var i = start; i < end; i++) {
      final slot = slots[i];
      final layer = slot & 7;
      if (slot & _slotWindowed != 0 && windowLine[layer][bgX] != 0) continue;
      final hi = (slot >> 4) & 3;
      if (layer == 4) {
        final color = objLineColor[objX];
        if (color != -1 && objLinePriority[objX] == hi) {
          final palette = objLinePalette[objX];
          return _ScreenPixel.pack(
              128 + (palette << 4) + color, _ScreenPixel.objSource, palette);
        }
      } else {
        final pixels = bgLinePixels[layer];
        var sample = pixels[bgX];
        if (sample == _BgSample.notFetched) {
          final mx = (mosaicEnable.bit(layer) && mosaicSize > 0)
              ? (bgX ~/ (mosaicSize + 1)) * (mosaicSize + 1)
              : bgX;
          final raw = _bgPixel(layer, bpp[layer], mx, y);
          sample = raw == _BgSample.transparent
              ? 0
              : (0x200 |
                  (_BgSample.priority(raw) << 8) |
                  (bgPaletteBase[layer] +
                      _BgSample.palette(raw) * bgPaletteStep[layer] +
                      _BgSample.colorIndex(raw)));
          pixels[bgX] = sample;
        }
        if (sample > 0 && ((sample >> 8) & 1) == hi) {
          return (sample & 0xff) | (layer << _ScreenPixel.sourceShift);
        }
      }
    }
    return _ScreenPixel.backdrop;
  }

  /// clamped RGB channel add/subtract for color math, 5-bit channels.
  /// halving applies to both addition and subtraction.
  @pragma('vm:prefer-inline')
  int _mathChannel(int a, int b, bool subtract, bool half) {
    var r = subtract ? a - b : a + b;
    if (r < 0) r = 0;
    if (half) r >>= 1;
    return r > 31 ? 31 : r;
  }

  @pragma('vm:prefer-inline')
  int _rgb555(int r5, int g5, int b5) {
    final r = (r5.shl3) | (r5.shr2);
    final g = (g5.shl3) | (g5.shr2);
    final b = (b5.shl3) | (b5.shr2);
    return 0xff000000 | b.shl16 | g.shl8 | r;
  }

  /// Renders visible scanlines numbered from 1, ignoring lines outside the
  /// display height. BG samples row `line + vofs`, while sprites use the
  /// preceding line; the first visible line therefore samples BG row vofs+1
  /// and OAM y=0. Modes 5 and 6 sample BG at 512 pixels and stretch 256-pixel
  /// sprites by two. The hardware's even and odd main-screen and sub-screen
  /// interleaving for pseudo-hires transparency is not reproduced.
  @pragma('vm:unsafe:no-bounds-checks')
  void renderScanline(int line) {
    if (line < 1 || line > displayLines) return;
    final y = line - 1; // output row and OBJ line
    final bgY = interlaced && (bgMode == 5 || bgMode == 6)
        ? line * 2 + (oddField ? 1 : 0)
        : line;

    final prevWidth = width;
    width = bgMode == 5 || bgMode == 6 ? Ppu.widthHires : Ppu.widthNormal;
    if (width != prevWidth) windowLineReady = 0;
    // the row goes where the output of the field says, and the passes that
    // follow (mode 7, brightness) read and write it there
    final row = beginRow(y);
    _drawRow(row, y, bgY);
    endRow(y, row);
  }

  @pragma('vm:unsafe:no-bounds-checks')
  void _drawRow(int row, int y, int bgY) {
    if (forcedBlank) {
      out.fillRange(row, row + width, 0xff000000);
      return;
    }

    // Keep backdrop cache fresh even if a test wrote cgram[0..1] directly.
    updateCgramEntry(0);

    if (bgMode == 7) {
      _renderMode7Scanline(row, y, bgY);
      _applyBrightness(row, width);
      return;
    }

    final bpp = _bgBpp[bgMode];
    final rgba = cgramRgba;
    final c15 = cgram15;

    if (bpp == null) {
      // unimplemented mode: backdrop only (see class doc)
      out.fillRange(row, row + width, rgba[0]);
      _applyBrightness(row, width);
      return;
    }

    // the palette and the priority of a column are read only where a
    // sprite set its color
    final objColor = objLineColor..setRange(0, Ppu.widthNormal, noObjLine);
    final objPalette = objLinePalette;
    final objPriority = objLinePriority;
    if (mainScreenEnable.bit4 || subScreenEnable.bit4) {
      _evalSprites(y, objColor, objPalette, objPriority);
    }

    for (var i = 0; i < 4; i++) {
      final depth = bpp[i];
      bgPaletteBase[i] = depth != 8 && bgMode == 0 ? i * 32 : 0;
      bgPaletteStep[i] = depth == 8 ? 0 : (bgMode == 0 || depth == 2 ? 4 : 16);
    }

    // VRAM and registers can change between lines, so caches never survive
    // a scanline. Main/sub screens and priority slots share each BG sample.
    final shown = mainScreenEnable | (cgwsel.bit1 ? subScreenEnable : 0);
    final opt = bgMode == 2 || bgMode == 4 || bgMode == 6;
    var allPrefetched = true;
    for (var i = 0; i < 4; i++) {
      final depth = bpp[i];
      if (depth == 0 || !shown.bit(i)) continue;
      final pixels = bgLinePixels[i];
      if (!(opt && i < 2) && !(mosaicEnable.bit(i) && mosaicSize > 0)) {
        _fillBgLine(i, depth, bgY, pixels, bgPaletteBase[i], bgPaletteStep[i]);
      } else {
        bgRowKey[i] = -1;
        pixels.setRange(0, width, notFetchedLine);
        allPrefetched = false;
      }
    }
    final order = _priorityOrder(bgMode, bg3Priority);
    final subscreenMode = cgwsel.bit1;
    final hires = width == Ppu.widthHires;

    // color math settings of the line (CGWSEL, CGADSUB)
    final cgad = cgadsub;
    final subtract = cgad.bit7;
    final halfBit = cgad.bit6;
    final ccBits = cgwsel.shr6.mask2;
    final mmBits = cgwsel.shr4.mask2;
    final outBuf = out;
    final w = width;

    // Fast layer-pass composition for normal 256px width when all active BGs
    // were prefetched by _fillBgLine.
    if (allPrefetched && !hires) {
      final orderLen = order.length;
      for (var i = 0; i < orderLen; i++) {
        final (isObj, bgIdx, hi) = order[i];
        final rank = orderLen - i;
        if (isObj) {
          objRank[hi] = rank;
        } else if (hi != 0) {
          layerRankHi[bgIdx] = rank;
        } else {
          layerRankLo[bgIdx] = rank;
        }
      }
      final mLine = mainLine;
      _composeScreenLayers(mLine, mainRank, mainScreenEnable, tmw, bpp);

      if (((cgad & 0x3f) == 0 || mmBits == 3) && ccBits == 0) {
        for (int x = 0; x < Ppu.widthNormal; x++) {
          outBuf[row + x] = rgba[mLine[x] & 0xff];
        }
        _applyBrightness(row, w);
        return;
      }

      final sLine = subLine;
      if (subscreenMode) {
        _composeScreenLayers(sLine, subRank, subScreenEnable, tsw, bpp);
      }
      final colorWindow =
          ccBits == 1 || ccBits == 2 || mmBits == 1 || mmBits == 2
              ? _windowLineOf(5)
              : null;
      final fR = fixedColorR, fG = fixedColorG, fB = fixedColorB;

      for (int x = 0; x < Ppu.widthNormal; x++) {
        final main = mLine[x];
        final mainIdx = _ScreenPixel.cgramIndex(main);
        final mainKind = _ScreenPixel.source(main);

        final insideColorWindow = colorWindow != null && colorWindow[x] != 0;
        final clipToBlack = ccBits == 0
            ? false
            : ccBits == 1
                ? !insideColorWindow
                : ccBits == 2
                    ? insideColorWindow
                    : true;
        final mathEnabled = mmBits == 0
            ? true
            : mmBits == 1
                ? insideColorWindow
                : mmBits == 2
                    ? !insideColorWindow
                    : false;

        final allowed = mathEnabled &&
            (cgad & (1 << mainKind)) != 0 &&
            (mainKind != _ScreenPixel.objSource ||
                _ScreenPixel.objPalette(main) >= 4);

        if (!allowed) {
          outBuf[row + x] = clipToBlack ? 0xff000000 : rgba[mainIdx];
          continue;
        }

        int subR = fR, subG = fG, subB = fB;
        bool subIsBackdrop = false;
        if (subscreenMode) {
          final sub = sLine[x];
          subIsBackdrop =
              _ScreenPixel.source(sub) == _ScreenPixel.backdropSource;
          if (!subIsBackdrop) {
            final c = c15[sub & 0xff];
            subR = c & 0x1f;
            subG = (c >> 5) & 0x1f;
            subB = (c >> 10) & 0x1f;
          }
        }

        final base = clipToBlack ? 0 : c15[mainIdx];
        var r = base & 0x1f;
        var g = (base >> 5) & 0x1f;
        var b = (base >> 10) & 0x1f;
        final half = halfBit && !clipToBlack && !subIsBackdrop;
        r = _mathChannel(r, subR, subtract, half);
        g = _mathChannel(g, subG, subtract, half);
        b = _mathChannel(b, subB, subtract, half);
        outBuf[row + x] = _rgb555(r, g, b);
      }
      _applyBrightness(row, w);
      return;
    }

    final slots = screenSlots;
    final mainEnd = _fillSlots(order, bpp, mainScreenEnable, tmw, 0);
    final subEnd = subscreenMode
        ? _fillSlots(order, bpp, subScreenEnable, tsw, mainEnd)
        : mainEnd;

    // Fast path: no color math and no clip-to-black on this scanline.
    if (((cgad & 0x3f) == 0 || mmBits == 3) && ccBits == 0) {
      for (int x = 0; x < w; x++) {
        final objX = hires ? (x >> 1) : x;
        final main = allPrefetched
            ? _compositeFast(slots, 0, mainEnd, x, objX)
            : _composite(slots, 0, mainEnd, x, objX, bgY, bpp);
        outBuf[row + x] = rgba[main & 0xff];
      }
      _applyBrightness(row, w);
      return;
    }

    final colorWindow = ccBits == 1 || ccBits == 2 || mmBits == 1 || mmBits == 2
        ? _windowLineOf(5)
        : null;
    final fR = fixedColorR, fG = fixedColorG, fB = fixedColorB;

    for (int x = 0; x < w; x++) {
      final objX = hires ? (x >> 1) : x;
      final main = allPrefetched
          ? _compositeFast(slots, 0, mainEnd, x, objX)
          : _composite(slots, 0, mainEnd, x, objX, bgY, bpp);
      final mainIdx = _ScreenPixel.cgramIndex(main);
      final mainKind = _ScreenPixel.source(main);

      final insideColorWindow = colorWindow != null && colorWindow[x] != 0;
      final clipToBlack = ccBits == 0
          ? false
          : ccBits == 1
              ? !insideColorWindow
              : ccBits == 2
                  ? insideColorWindow
                  : true;
      final mathEnabled = mmBits == 0
          ? true
          : mmBits == 1
              ? insideColorWindow
              : mmBits == 2
                  ? !insideColorWindow
                  : false;

      // does this main-screen source permit color math? (CGADSUB bits5-0;
      // OBJ only with palettes 4-7)
      final allowed = mathEnabled &&
          (cgad & (1 << mainKind)) != 0 &&
          (mainKind != _ScreenPixel.objSource ||
              _ScreenPixel.objPalette(main) >= 4);

      if (!allowed) {
        outBuf[row + x] = clipToBlack ? 0xff000000 : rgba[mainIdx];
        continue;
      }

      int subR = fR, subG = fG, subB = fB;
      bool subIsBackdrop = false;
      if (subscreenMode) {
        final sub = allPrefetched
            ? _compositeFast(slots, mainEnd, subEnd, x, objX)
            : _composite(slots, mainEnd, subEnd, x, objX, bgY, bpp);
        // the sub screen's backdrop is the fixed color, not CGRAM[0]
        subIsBackdrop =
            ((sub >> _ScreenPixel.sourceShift) & 7) == _ScreenPixel.backdropSource;
        if (!subIsBackdrop) {
          final c = c15[sub & 0xff];
          subR = c & 0x1f;
          subG = (c >> 5) & 0x1f;
          subB = (c >> 10) & 0x1f;
        }
      }

      final base = clipToBlack ? 0 : c15[mainIdx];
      var r = base & 0x1f;
      var g = (base >> 5) & 0x1f;
      var b = (base >> 10) & 0x1f;
      // no halving when the main pixel is clipped to black or when the
      // sub screen shows its backdrop (the fixed color)
      final half = halfBit && !clipToBlack && !subIsBackdrop;
      r = _mathChannel(r, subR, subtract, half);
      g = _mathChannel(g, subG, subtract, half);
      b = _mathChannel(b, subB, subtract, half);
      outBuf[row + x] = _rgb555(r, g, b);
    }
    _applyBrightness(row, w);
  }

  /// scales one rendered row by the INIDISP master brightness (0-15).
  @pragma('vm:unsafe:no-bounds-checks')
  void _applyBrightness(int row, int w) {
    final br = brightness;
    if (br == 15) return;
    final outBuf = out;
    final end = row + w;
    for (int i = row; i < end; i++) {
      final c = outBuf[i];
      final r = (c & 0xff) * br ~/ 15;
      final g = ((c >> 8) & 0xff) * br ~/ 15;
      final b = ((c >> 16) & 0xff) * br ~/ 15;
      outBuf[i] = 0xff000000 | (b << 16) | (g << 8) | r;
    }
  }

  /// fetches the mode7 tilemap byte (tile number 0-255) for tile cell
  /// (tileX,tileY), each 0-127. tilemap occupies the LOW byte of VRAM words
  /// $0000-$3FFF, one word per cell in row-major order.
  int _m7TilemapByte(int tileX, int tileY) {
    final word = tileY.mask7 * 128 + tileX.mask7;
    return vram[word * 2];
  }

  /// fetches one pixel (0-255, direct CGRAM index) from mode7 character
  /// (tile graphics) data: 8bpp, occupies the HIGH byte of 64 consecutive
  /// VRAM words per tile (8x8 pixels, row-major).
  int _m7CharByte(int tileNum, int px, int py) {
    final word = tileNum * 64 + py * 8 + px;
    return vram[word * 2 + 1];
  }

  /// renders one scanline in BG mode 7 (rotation/scaling). BG1 only -
  /// EXTBG (mode7 BG2) is not implemented; see Ppu's class doc.
  @pragma('vm:unsafe:no-bounds-checks')
  void _renderMode7Scanline(int row, int y, int bgY) {
    final rgba = cgramRgba;
    final backdrop = rgba[0];

    // the palette and the priority of a column are read only where a
    // sprite set its color
    final objColor = objLineColor..setRange(0, Ppu.widthNormal, noObjLine);
    final objPalette = objLinePalette;
    final objPriority = objLinePriority;
    if (mainScreenEnable.bit4) {
      _evalSprites(y, objColor, objPalette, objPriority);
    }

    final bg1Enabled = mainScreenEnable.bit0;
    final hFlipScreen = m7sel.bit0;
    final vFlipScreen = m7sel.bit1;
    final overMode = m7sel.shr6.mask2;

    final a = m7a.rel16, b = m7b.rel16, c = m7c.rel16, d = m7d.rel16;
    final x0 = m7x.rel13, y0 = m7y.rel13;
    final hofs = m7hofs.rel13, vofs = m7vofs.rel13;

    final sy = vFlipScreen ? (255 - bgY) : bgY;

    // the hardware formula: the scroll offsets relative to the center are
    // wrapped to a signed 10 bit range, and every product is truncated to a
    // multiple of 64 before summing.
    // https://wiki.superfamicom.org/mode-7
    final dh = hofs - x0;
    final dv = vofs - y0;
    final h = dh.bit13 ? (dh | ~0x3ff) : dh.mask10;
    final vv = dv.bit13 ? (dv | ~0x3ff) : dv.mask10;
    final baseX =
        ((a * h) & ~63) + ((b * vv) & ~63) + ((b * sy) & ~63) + x0.shl8;
    final baseY =
        ((c * h) & ~63) + ((d * vv) & ~63) + ((d * sy) & ~63) + y0.shl8;

    final vr = vram;
    final outBuf = out;
    int mx = hFlipScreen ? baseX + a * (Ppu.widthNormal - 1) : baseX;
    int my = hFlipScreen ? baseY + c * (Ppu.widthNormal - 1) : baseY;
    final stepX = hFlipScreen ? -a : a;
    final stepY = hFlipScreen ? -c : c;

    for (int x = 0; x < Ppu.widthNormal; x++, mx += stepX, my += stepY) {
      final oc = objColor[x];
      if (oc != -1 && objPriority[x] >= 1) {
        outBuf[row + x] = rgba[128 + (objPalette[x] << 4) + oc];
        continue;
      }
      if (bg1Enabled) {
        final u = mx >> 8;
        final v = my >> 8;
        final outOfRange = (u | v) & ~0x3ff != 0;

        int bg1Pixel = 0;
        if (!outOfRange || overMode < 2) {
          final tileNum = vr[(((v >> 3) & 0x7f) << 8) | (((u >> 3) & 0x7f) << 1)];
          bg1Pixel = vr[((tileNum << 6) | ((v & 7) << 3) | (u & 7)) * 2 + 1];
        } else if (overMode == 3) {
          bg1Pixel = vr[(((v & 7) << 3) | (u & 7)) * 2 + 1];
        }

        if (bg1Pixel != 0) {
          outBuf[row + x] = rgba[bg1Pixel];
          continue;
        }
      }
      outBuf[row + x] =
          oc != -1 ? rgba[128 + (objPalette[x] << 4) + oc] : backdrop;
    }
  }
}
