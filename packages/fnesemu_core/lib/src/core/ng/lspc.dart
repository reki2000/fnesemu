import 'dart:typed_data';

import '../../types.dart';
import '../../util/int.dart';
import '../../util/state.dart';

/// LSPC2-A2 video controller and line renderer for the NG system.
///
/// Renders the 320x224 NTSC active frame (scanlines 0x10..0xEF of the 264-line
/// frame) from 381 vertical sprite strips (SCB1..SCB4) and the 40x32 fix layer
/// tilemap into an ABGR `Uint32List` framebuffer.
class Lspc {
  static const width = 320;
  static const height = 224;

  // Frame timing in 24 MHz master clocks (pixel clock = 6 MHz = mclk / 4).
  static const totalPixelsPerLine = 384;
  static const totalScanlines = 264;
  static const mclksPerPixel = 4;
  static const mclksPerLine = totalPixelsPerLine * mclksPerPixel; // 1536
  static const mclksPerM68k = 2; // 12 MHz = 24 MHz / 2
  static const m68kClocksPerLine = mclksPerLine ~/ mclksPerM68k; // 768

  // Vertical counter offsets (as reported by REG_LSPCMODE bits 15..7):
  //   0..7   -> V-counter 0x0F8..0x0FF (vertical sync)
  //   8..23  -> V-counter 0x100..0x10F (top border)
  //   24..247 -> V-counter 0x110..0x1EF (224 active display lines)
  //   248..263 -> V-counter 0x1F0..0x1FF (bottom border)
  static const firstActiveLine = 24;
  static const vBlankLine = 248; // line right after the 224 active lines

  static const maxSprites = 381;
  static const maxSpritesPerLine = 96;

  // Exact horizontal shrink bitmasks (bit i = 1 draws pixel i of the 16px row).
  // Matches the LSPC2 internal pixel-skip sequence for H-shrink 0..15.
  static const _hShrinkMasks = <int>[
    0x0100, // 0: 1 px  (8)
    0x0110, // 1: 2 px  (4,8)
    0x1110, // 2: 3 px  (4,8,12)
    0x1114, // 3: 4 px  (2,4,8,12)
    0x5114, // 4: 5 px  (2,4,8,12,14)
    0x5154, // 5: 6 px  (2,4,6,8,12,14)
    0x5554, // 6: 7 px  (2,4,6,8,10,12,14)
    0x5555, // 7: 8 px  (0,2,4,6,8,10,12,14)
    0x5755, // 8: 9 px  (0,2,4,6,8,9,10,12,14)
    0x575d, // 9: 10 px (+3)
    0xd75d, // A: 11 px (+15)
    0xd7dd, // B: 12 px (+7)
    0xf7dd, // C: 13 px (+13)
    0xf7df, // D: 14 px (+1)
    0xf7ff, // E: 15 px (+5)
    0xffff, // F: 16 px (all)
  ];

  // Lower VRAM: 0x0000..0x7FFF (32K 16-bit words = 64 KiB)
  // Upper VRAM: 0x8000..0x87FF (2K 16-bit words = 4 KiB)
  final vramLow = Uint16List(0x8000);
  final vramHigh = Uint16List(0x800);

  // Two banks of 256 palettes x 16 colors (16-bit palette color format).
  final paletteRam = Uint16List(2 * 4096);
  final _paletteRgba = Uint32List(2 * 4096);
  final _paletteShadowRgba = Uint32List(2 * 4096);

  // Framebuffer (320 x 224 ABGR)
  final framebuffer = Uint32List(width * height);

  // Precomputed or loaded L0 vertical shrink ROM (256 tables x 256 bytes).
  final Uint8List _loRom = Uint8List(0x10000);

  // External ROM references attached by the core.
  Uint8List cRom = Uint8List(0);
  Uint8List sRom = Uint8List(0);
  Uint8List? boardFixRom;

  // LSPC registers
  int vramAddr = 0;
  int vramMod = 1;
  int lspcMode = 0;
  int timerReload = 0;
  int timerCounter = 0;
  bool timerStop = false; // PAL/timer-stop flag

  // Latch flags controlled via $3A0000-$3A001F
  bool useBoardFix = false;
  int paletteBank = 0;
  bool shadowEnabled = false;

  // Auto-animation state
  int autoAnimCounter = 0;
  int autoAnimTimer = 0;

  // Current scanline (0..263) and sub-line pixel accumulator
  int scanline = 0;
  int _timerPixelRemainder = 0;

  // Precomputed sprite row lookup cache (active sprite index per line)
  final _lineSprites = Int32List(maxSpritesPerLine);
  final _lineSpriteLine = Int32List(maxSpritesPerLine);
  final _lineSpriteYZoom = Int32List(maxSpritesPerLine);

  // Interrupt callback (1 = VBlank, 2 = Timer, 3 = Cold boot)
  void Function(int level)? onIrq;
  void Function(int level)? onClearIrq;

  Lspc() {
    _buildDefaultLoRom();
    _recomputeAllPalettes();
  }

  /// Installs an optional 64 KiB (or 128 KiB) vertical shrink ROM.
  void setLoRom(Uint8List? rom) {
    if (rom != null && rom.length >= 0x10000) {
      _loRom.setRange(0, 0x10000, rom);
    } else {
      _buildDefaultLoRom();
    }
  }

  /// Generates a proportional vertical shrink table matching the L0 ROM layout
  /// when no external lookup ROM is supplied.
  void _buildDefaultLoRom() {
    for (var zoom = 0; zoom < 256; zoom++) {
      final base = zoom << 8;
      final span = zoom + 1;
      for (var y = 0; y < 256; y++) {
        // Maps destination line y into source lines 0..255 proportionally so
        // zoom == 255 is 1:1 and smaller zoom values subsample evenly.
        final src = (y * 256) ~/ span;
        _loRom[base + y] = src > 255 ? 255 : src;
      }
    }
  }

  void reset() {
    vramLow.fillRange(0, vramLow.length, 0);
    vramHigh.fillRange(0, vramHigh.length, 0);
    paletteRam.fillRange(0, paletteRam.length, 0);
    _recomputeAllPalettes();
    framebuffer.fillRange(0, framebuffer.length, 0xff000000);
    vramAddr = 0;
    vramMod = 1;
    lspcMode = 0;
    timerReload = 0;
    timerCounter = 0;
    timerStop = false;
    useBoardFix = false;
    paletteBank = 0;
    shadowEnabled = false;
    autoAnimCounter = 0;
    autoAnimTimer = 0;
    scanline = 0;
    _timerPixelRemainder = 0;
  }

  ImageBuffer imageBuffer() => ImageBuffer(width, height, framebuffer);

  // ---- VRAM access ----

  int readVram() {
    if (vramAddr < 0x8000) {
      return vramLow[vramAddr];
    }
    return vramHigh[vramAddr.mask11];
  }

  void writeVram(int value) {
    final v = value.mask16;
    if (vramAddr < 0x8000) {
      vramLow[vramAddr] = v;
      vramAddr = (vramAddr + vramMod).mask15;
    } else {
      vramHigh[vramAddr.mask11] = v;
      vramAddr = 0x8000 | ((vramAddr + vramMod).mask11);
    }
  }

  void writeVramAddr(int value) {
    vramAddr = value.mask16;
  }

  void writeVramMod(int value) {
    vramMod = value.rel16;
  }

  // ---- Palette RAM ----

  int readPalette16(int byteOffset) {
    final index = (paletteBank << 12) | ((byteOffset >> 1).mask12);
    return paletteRam[index];
  }

  void writePalette16(int byteOffset, int value) {
    final index = (paletteBank << 12) | ((byteOffset >> 1).mask12);
    final v = value.mask16;
    paletteRam[index] = v;
    final rgba = _decodeColor(v, shadow: false);
    _paletteRgba[index] = rgba;
    _paletteShadowRgba[index] = _decodeColor(v, shadow: true);
  }

  void _recomputeAllPalettes() {
    for (var i = 0; i < paletteRam.length; i++) {
      final v = paletteRam[i];
      _paletteRgba[i] = _decodeColor(v, shadow: false);
      _paletteShadowRgba[i] = _decodeColor(v, shadow: true);
    }
  }

  /// Converts 16-bit color (`D R0 G0 B0 R4..R1 G4..G1 B4..B1`) to ABGR.
  @pragma('vm:prefer-inline')
  static int _decodeColor(int color, {required bool shadow}) {
    final dark = (color >> 15).mask1;
    // 5-bit component from upper 4 bits plus per-channel LSB.
    var r5 = (((color >> 8).mask4) << 1) | ((color >> 14).mask1);
    var g5 = (((color >> 4).mask4) << 1) | ((color >> 13).mask1);
    var b5 = ((color.mask4) << 1) | ((color >> 12).mask1);
    // Dark bit extends resolution to 6 bits by shifting down when clear?
    // On hardware, dark bit clear makes color slightly dimmer;
    // scale 6-bit value (c5 << 1 | dark) into 8-bit 0..255.
    var r = ((r5 << 1) | (dark ^ 1)) * 255 ~/ 63;
    var g = ((g5 << 1) | (dark ^ 1)) * 255 ~/ 63;
    var b = ((b5 << 1) | (dark ^ 1)) * 255 ~/ 63;
    if (shadow) {
      r >>= 1;
      g >>= 1;
      b >>= 1;
    }
    return 0xff000000 | (b << 16) | (g << 8) | r;
  }

  // ---- LSPC registers ($3C0000..$3C000E) ----

  int readReg16(int addr) {
    switch (addr & 0x0e) {
      case 0x00:
      case 0x02:
        return readVram();
      case 0x04:
        return vramMod.mask16;
      case 0x06:
        return readLspcMode();
      default:
        return 0;
    }
  }

  void writeReg16(int addr, int value) {
    switch (addr & 0x0e) {
      case 0x00:
        writeVramAddr(value);
      case 0x02:
        writeVram(value);
      case 0x04:
        writeVramMod(value);
      case 0x06:
        lspcMode = value.mask16;
      case 0x08:
        timerReload = (timerReload.mask16) | ((value.mask16) << 16);
      case 0x0a:
        timerReload = (timerReload & 0xffff0000) | (value.mask16);
        if (lspcMode.bit5) {
          timerCounter = timerReload;
        }
      case 0x0c:
        // Bit 2: VBlank ack (IRQ1), Bit 1: Timer ack (IRQ2), Bit 0: Reset ack (IRQ3)
        if (value.bit2) onClearIrq?.call(1);
        if (value.bit1) onClearIrq?.call(2);
        if (value.bit0) onClearIrq?.call(3);
      case 0x0e:
        timerStop = value.bit0;
    }
  }

  int readLspcMode() {
    // Bits 15..7: vertical counter (0x0F8..0x1FF)
    final vCounter =
        scanline < 8 ? (0x0f8 + scanline) : (0x100 + (scanline - 8));
    // Bits 2..0: auto-animation counter
    return ((vCounter.mask9) << 7) | (autoAnimCounter.mask3);
  }

  // ---- Timer and scanline progression ----

  /// Advances the 6 MHz pixel-clock raster timer by [m68Clocks] (12 MHz cycles).
  void advanceTimer(int m68Clocks) {
    if (timerStop || !lspcMode.bit4) return;

    // 1 pixel clock (6 MHz) = 2 M68K clocks (12 MHz).
    final total = _timerPixelRemainder + m68Clocks;
    final pixels = total >> 1;
    _timerPixelRemainder = total.mask1;
    if (pixels <= 0) return;

    var rem = pixels;
    while (rem > 0) {
      if (timerCounter >= rem) {
        timerCounter -= rem;
        return;
      }
      rem -= timerCounter + 1;
      onIrq?.call(2); // Timer interrupt = autovector 2 ($68)
      if (lspcMode.bit7) {
        timerCounter = timerReload;
        // Avoid spinning forever on a zero reload value.
        if (timerReload == 0) return;
      } else {
        timerCounter = 0;
        return;
      }
    }
  }

  /// Renders the current scanline (if in the 224-line active area) and advances
  /// to the next scanline. Returns true when a full frame completes.
  bool renderLine() {
    final line = scanline;

    // Timer auto-reload at the start of VBlank (mode bit 6).
    if (line == vBlankLine && lspcMode.bit6 && !timerStop) {
      timerCounter = timerReload;
    }

    if (line >= firstActiveLine && line < firstActiveLine + height) {
      final y = line - firstActiveLine;
      _renderActiveLine(y);
    }

    var frameDone = false;
    scanline++;
    if (scanline == vBlankLine) {
      _tickAutoAnimation();
      onIrq?.call(1); // VBlank interrupt = autovector 1 ($64)
    } else if (scanline >= totalScanlines) {
      scanline = 0;
      frameDone = true;
    }
    return frameDone;
  }

  void _tickAutoAnimation() {
    if (lspcMode.bit3) return; // AA disabled
    final speed = (lspcMode >> 8).mask8;
    autoAnimTimer++;
    if (autoAnimTimer > speed) {
      autoAnimTimer = 0;
      autoAnimCounter = (autoAnimCounter + 1).mask3;
    }
  }

  void _renderActiveLine(int y) {
    final rowOffset = y * width;
    final palBase = paletteBank << 12;
    final palTable = shadowEnabled ? _paletteShadowRgba : _paletteRgba;
    // Backdrop color is palette entry 0xFFF (last color of palette 255).
    final backdrop = _paletteRgba[palBase | 0xfff];
    framebuffer.fillRange(rowOffset, rowOffset + width, backdrop);

    _renderSpritesOnLine(y, rowOffset, palBase, palTable);
    _renderFixOnLine(y, rowOffset, palBase, palTable);
  }

  void _renderSpritesOnLine(
      int y, int rowOffset, int palBase, Uint32List palTable) {
    if (cRom.isEmpty) return;

    final maxTileIndex = (cRom.length ~/ 128) - 1;
    if (maxTileIndex < 0) return;

    // Display line in hardware coordinates (active area starts at 0x10 = 16).
    final screenY = y + 0x10;
    final aa = autoAnimCounter;

    // Pass 1: collect up to 96 sprites intersecting this scanline.
    var count = 0;
    var lastX = 0;
    var lastY = 0;
    var lastHeight = 0;
    var lastVZoom = 0xff;
    var lastHShrink = 0x0f;

    for (var s = 0; s < maxSprites; s++) {
      final scb2 = vramHigh[s]; // $8000..$81FF
      final scb3 = vramHigh[0x200 + s]; // $8200..$83FF
      final scb4 = vramHigh[0x400 + s]; // $8400..$85FF

      final sticky = scb3.bit6;
      final hShrink = (scb2 >> 8).mask4;
      int spriteX;
      int spriteY;
      int tileCount;
      int vZoom;

      if (sticky) {
        spriteX = (lastX + lastHShrink + 1).mask9;
        spriteY = lastY;
        tileCount = lastHeight;
        vZoom = lastVZoom;
      } else {
        final rawY = (scb3 >> 7).mask9;
        spriteY = (496 - rawY).mask9;
        spriteX = (scb4 >> 7).mask9;
        tileCount = scb3.mask6;
        vZoom = scb2.mask8;
      }

      lastX = spriteX;
      lastY = spriteY;
      lastHeight = tileCount;
      lastVZoom = vZoom;
      lastHShrink = hShrink;

      if (tileCount == 0) continue;

      // SCB3 sets the display window independently of vertical shrinking.
      final windowHeight = tileCount > 32 ? (vZoom + 1) << 1 : tileCount << 4;

      final dy = (screenY - spriteY).mask9;
      if (dy >= windowHeight) continue;

      _lineSprites[count] = s;
      _lineSpriteLine[count] = (spriteX << 16) | (dy.mask12);
      _lineSpriteYZoom[count] = (vZoom << 8) | hShrink;
      count++;
      if (count >= maxSpritesPerLine) break;
    }

    // Pass 2: draw collected sprites in order (later sprites overlap earlier).
    for (var i = 0; i < count; i++) {
      final s = _lineSprites[i];
      final packedPos = _lineSpriteLine[i];
      var sx = (packedPos >> 16).mask9;
      if (sx >= 512 - 16) sx -= 512;
      if (sx >= width) continue;
      final dy = packedPos.mask12;

      final packedAttr = _lineSpriteYZoom[i];
      final vZoom = packedAttr >> 8;
      final hShrink = packedAttr.mask4;

      // Map destination line dy through the L0 vertical shrink table.
      int tileSlot;
      int tileRow;
      if (dy < 256) {
        final entry = _loRom[(vZoom << 8) | dy];
        tileSlot = (entry >> 4).mask4;
        tileRow = entry.mask4;
      } else {
        final idx = (511 - dy).mask8;
        final entry = _loRom[(vZoom << 8) | idx];
        tileSlot = ((entry >> 4).mask4) ^ 0x1f;
        tileRow = (entry.mask4) ^ 0x0f;
      }

      final scb1Addr = (s << 6) | (tileSlot << 1);
      var tileIndex = vramLow[scb1Addr];
      final attr = vramLow[scb1Addr + 1];
      final palIndex = (attr >> 8).mask8;
      tileIndex |= (attr & 0x00f0) << 12;

      if (attr.bit3) {
        tileIndex = (tileIndex & ~0x07) | aa;
      } else if (attr.bit2) {
        tileIndex = (tileIndex & ~0x03) | (aa.mask2);
      }

      if (tileIndex > maxTileIndex) tileIndex %= (maxTileIndex + 1);

      final vFlip = attr.bit1;
      final hFlip = attr.bit0;
      final srcRow = vFlip ? (15 - tileRow) : tileRow;

      _drawSpriteRow(
        rowOffset: rowOffset,
        x: sx,
        tileIndex: tileIndex,
        srcRow: srcRow,
        hFlip: hFlip,
        hShrink: hShrink,
        palBase: palBase | (palIndex << 4),
        palTable: palTable,
      );
    }
  }

  @pragma('vm:prefer-inline')
  void _drawSpriteRow({
    required int rowOffset,
    required int x,
    required int tileIndex,
    required int srcRow,
    required bool hFlip,
    required int hShrink,
    required int palBase,
    required Uint32List palTable,
  }) {
    final tileBase = tileIndex * 128;
    // Block order inside a 128-byte tile: TR(0), BR(32), TL(64), BL(96).
    final bottom = srcRow >= 8;
    final subRow = srcRow.mask3;
    final leftOff = tileBase + (bottom ? 96 : 64) + (subRow << 2);
    final rightOff = tileBase + (bottom ? 32 : 0) + (subRow << 2);

    final l0 = cRom[leftOff];
    final l2 = cRom[leftOff + 1];
    final l1 = cRom[leftOff + 2];
    final l3 = cRom[leftOff + 3];

    final r0 = cRom[rightOff];
    final r2 = cRom[rightOff + 1];
    final r1 = cRom[rightOff + 2];
    final r3 = cRom[rightOff + 3];

    final mask = _hShrinkMasks[hShrink];
    var dstX = x;

    for (var px = 0; px < 16; px++) {
      if (!mask.bit(px)) continue;
      final screenX = dstX++;
      if (screenX < 0 || screenX >= width) continue;

      final srcPx = hFlip ? (15 - px) : px;
      final int color;
      if (srcPx < 8) {
        final bit = srcPx;
        color = ((l0 >> bit).mask1) |
            (((l1 >> bit).mask1) << 1) |
            (((l2 >> bit).mask1) << 2) |
            (((l3 >> bit).mask1) << 3);
      } else {
        final bit = srcPx - 8;
        color = ((r0 >> bit).mask1) |
            (((r1 >> bit).mask1) << 1) |
            (((r2 >> bit).mask1) << 2) |
            (((r3 >> bit).mask1) << 3);
      }
      if (color != 0) {
        framebuffer[rowOffset + screenX] = palTable[palBase | color];
      }
    }
  }

  void _renderFixOnLine(
      int y, int rowOffset, int palBase, Uint32List palTable) {
    final rom = (useBoardFix && boardFixRom != null) ? boardFixRom! : sRom;
    if (rom.isEmpty) return;

    final maxTile = rom.length ~/ 32;
    if (maxTile == 0) return;

    // Fix layer skips the top 2 rows (16 pixels) in 224-line NTSC mode.
    final fixY = y + 16;
    final tileRow = fixY >> 3;
    final fineY = fixY.mask3;

    for (var col = 0; col < 40; col++) {
      final entry = vramLow[0x7000 + (col << 5) + tileRow];
      final palIndex = (entry >> 12).mask4;
      var tileIndex = entry.mask12;
      if (tileIndex >= maxTile) tileIndex %= maxTile;

      final base = (tileIndex << 5) + fineY;
      // Column order left-to-right in S-ROM/SFIX: C(16), D(24), A(0), B(8).
      // Within each byte: low nibble = left pixel, high nibble = right pixel.
      final p01 = rom[base + 16];
      final p23 = rom[base + 24];
      final p45 = rom[base];
      final p67 = rom[base + 8];

      final dst = rowOffset + (col << 3);
      final pBase = palBase | (palIndex << 4);

      final c0 = p01.mask4;
      final c1 = p01 >> 4;
      final c2 = p23.mask4;
      final c3 = p23 >> 4;
      final c4 = p45.mask4;
      final c5 = p45 >> 4;
      final c6 = p67.mask4;
      final c7 = p67 >> 4;

      if (c0 != 0) framebuffer[dst] = palTable[pBase | c0];
      if (c1 != 0) framebuffer[dst + 1] = palTable[pBase | c1];
      if (c2 != 0) framebuffer[dst + 2] = palTable[pBase | c2];
      if (c3 != 0) framebuffer[dst + 3] = palTable[pBase | c3];
      if (c4 != 0) framebuffer[dst + 4] = palTable[pBase | c4];
      if (c5 != 0) framebuffer[dst + 5] = palTable[pBase | c5];
      if (c6 != 0) framebuffer[dst + 6] = palTable[pBase | c6];
      if (c7 != 0) framebuffer[dst + 7] = palTable[pBase | c7];
    }
  }

  void saveState(StateWriter w) {
    w.section('ng.lspc');
    w.bytes(vramLow.buffer.asUint8List());
    w.bytes(vramHigh.buffer.asUint8List());
    w.bytes(paletteRam.buffer.asUint8List());
    w.bytes(framebuffer.buffer.asUint8List());
    w.int32(vramAddr);
    w.int32(vramMod);
    w.int32(lspcMode);
    w.int32(timerReload);
    w.int32(timerCounter);
    w.boolean(timerStop);
    w.boolean(useBoardFix);
    w.int32(paletteBank);
    w.boolean(shadowEnabled);
    w.int32(autoAnimCounter);
    w.int32(autoAnimTimer);
    w.int32(scanline);
    w.int32(_timerPixelRemainder);
  }

  void loadState(StateReader s) {
    s.section('ng.lspc');
    vramLow.buffer.asUint8List().setAll(0, s.bytes());
    vramHigh.buffer.asUint8List().setAll(0, s.bytes());
    paletteRam.buffer.asUint8List().setAll(0, s.bytes());
    _recomputeAllPalettes();
    framebuffer.buffer.asUint8List().setAll(0, s.bytes());
    vramAddr = s.int32();
    vramMod = s.int32();
    lspcMode = s.int32();
    timerReload = s.int32();
    timerCounter = s.int32();
    timerStop = s.boolean();
    useBoardFix = s.boolean();
    paletteBank = s.int32();
    shadowEnabled = s.boolean();
    autoAnimCounter = s.int32();
    autoAnimTimer = s.int32();
    scanline = s.int32();
    _timerPixelRemainder = s.int32();
  }
}
