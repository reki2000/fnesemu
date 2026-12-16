import 'dart:typed_data';

import '../../../field_output.dart' show FieldProducer, createFieldOutput;
import '../../../types.dart';
import '../../../util/int.dart';
import '../../../util/state.dart';

/// per-BG register group (BG1-4 share the same register shapes).
class BgRegs {
  int tilemapAddr = 0; // word address of the 32x32-tile tilemap base
  bool wideX = false; // tilemap horizontally doubled (64 tiles wide)
  bool wideY = false; // tilemap vertically doubled (64 tiles tall)
  int charBase = 0; // word address of the character (tile graphics) data
  bool bigChar = false; // 16x16 tiles instead of 8x8 (BGMODE bit)
  int hofs = 0; // 10-bit horizontal scroll
  int vofs = 0; // 10-bit vertical scroll
}

/// The PPU renders BG modes 0 through 4 and 7, including 2-, 4- and 8-bit
/// tiles, offset-per-tile modes 2 and 4, and mode 7 transforms for BG1 only.
/// It also renders sprites and receives DMA and HDMA updates. Windows, color
/// math and horizontal mosaic apply to modes 0 through 4, not mode 7. Modes 5
/// and 6 render BG1 and BG2 at 512 pixels; sprites and mode 7 remain at 256
/// pixels. EXTBG, vertical mosaic and direct color are unimplemented.
class Ppu {
  static const widthNormal = 256;
  static const widthHires = 512;
  static const height = 224;

  /// the width that the rows are rendered at: 256 normally, 512 in BG modes
  /// 5/6. The picture has the width of the canvas, which a low-resolution
  /// row is widened to after composition and brightness.
  int width = widthNormal;

  int setini = 0;
  bool _oddField = false;
  bool get oddField => _oddField;

  /// the field changes: a scan of the other field that is under way stops
  set oddField(bool value) {
    if (value == _oddField) return;
    _oddField = value;
    if (_scanOpen) {
      _scanOpen = false;
      _video.abandonScan();
    }
  }

  bool get interlaced => setini.bit0;

  /// whether the rows of the registers are rows of a field: SETINI bit 0
  /// outside the modes of 512 pixels only changes the timing of the sync, and
  /// shows the same lines in both fields, which is a progressive picture
  bool get fieldRows => setini.bit0 && (bgMode == 5 || bgMode == 6);
  int get displayLines => setini.bit2 ? 239 : height;
  int get outputHeight => displayLines * (fieldRows ? 2 : 1);

  /// the picture to show
  ImageBuffer get picture => _video.picture!;

  final FieldProducer _video;

  // The canvas is the shape of the raw picture of [_video]: [_rawWidth]
  // pixels wide, [_rawLines] lines of a field, twice as many rows when
  // [_rawInterlaced]. It does not follow the registers: a write to SETINI
  // or BGMODE changes no shape, and one field may draw rows of several
  // shapes (a game that sets the hi-res and interlaced modes below a line of
  // the picture and clears them above it). A row that needs more than the
  // canvas has grows it (see [_grow]); a row of a lower resolution is written
  // to the canvas as it is: widened, and in the row of its field when the
  // canvas is interlaced. The canvas shrinks at the end of a field, to the
  // largest shape that the rows of the field needed.
  int _rawWidth = widthNormal, _rawLines = height;
  bool _rawInterlaced = false;
  int get _rawHeight => _rawLines * (_rawInterlaced ? 2 : 1);

  // the largest shape that the rows drawn in this field needed
  int _needWidth = widthNormal, _needLines = height;
  bool _needInterlaced = false;

  // the scan of the field under way: output row y of it is at
  // _outBase + y * _outStride of [out]
  bool _scanOpen = false;
  int _outBase = 0, _outStride = 0;

  // the rows of the field under way that are drawn
  int _drawn = 0;

  /// the list that the rows of the field under way are written into
  Uint32List out = _noPixels;
  static final _noPixels = Uint32List(0);

  /// Gives the picture the shape of a canvas now, ending the scan under way.
  /// A new shape is a new picture of opaque black, whatever its length.
  Uint32List _configureCanvas(int width, int lines, bool interlaced,
      {bool clear = false}) {
    _scanOpen = false;
    out = _noPixels;
    _rawWidth = width;
    _rawLines = lines;
    _rawInterlaced = interlaced;
    return _video.configureRaw(width, _rawHeight, widthNormal, lines,
        clear: clear);
  }

  /// the canvas as it is, with the pixels that it has when [clear] is false
  Uint32List _configureRaw({bool clear = false}) =>
      _configureCanvas(_rawWidth, _rawLines, _rawInterlaced, clear: clear);

  /// Makes the canvas hold the row [y] of the registers: it grows to the
  /// largest of its shape and the one of the row. Nothing is drawn before the
  /// first row of a field, and then the new picture is black. Rows drawn
  /// before it are kept: the picture shown, as the rows of the new shape (a
  /// row of a line twice when the canvas becomes interlaced, a pixel twice
  /// when it becomes wider), and over it the rows of the field under way.
  /// The field resumes as raw rows, with no history, from the row [y].
  void _ensureCanvas(int y) {
    final wide = width > _rawWidth ? width : _rawWidth;
    final lines = displayLines > _rawLines ? displayLines : _rawLines;
    final inter = fieldRows || _rawInterlaced;
    if (wide == _rawWidth && lines == _rawLines && inter == _rawInterlaced) {
      return;
    }
    if (y == 0) {
      _configureCanvas(wide, lines, inter, clear: true);
      return;
    }
    final oldWidth = _rawWidth, oldHeight = _rawHeight;
    final oldInterlaced = _rawInterlaced;
    // The rows of the field under way are written to the raw picture, the
    // progressive ones in both fields, and it is the picture to grow from: a
    // filtered picture is not.
    _video.abandonScan();
    final old = _video.rawPicture!.buffer;
    final raw = _configureCanvas(wide, lines, inter, clear: true);
    final rows = _rawHeight;
    final scale = wide ~/ oldWidth;
    for (var r = 0; r < rows; r++) {
      // a canvas that becomes interlaced shows a line in both of its rows
      final from = oldInterlaced == inter ? r : r >> 1;
      if (from >= oldHeight) continue;
      _widen(raw, r * wide, old, from * oldWidth, oldWidth, scale);
    }
  }

  /// [count] pixels of [from] at [source], each [scale] times, at [target]
  static void _widen(Uint32List to, int target, Uint32List from, int source,
      int count, int scale) {
    if (scale == 1) {
      to.setRange(target, target + count, from, source);
      return;
    }
    for (var x = 0; x < count; x++) {
      to[target + 2 * x] = to[target + 2 * x + 1] = from[source + x];
    }
  }

  /// Shrinks the canvas to the shape that the field needed, at the end of the
  /// field: the rows of the field are the picture of the new shape, and the
  /// rows of the other field are black, as in any new picture. A field of a
  /// lower resolution is not a field of the filter.
  void _shrink() {
    final field = out, base = _outBase, stride = _outStride;
    final oldWidth = _rawWidth;
    final parity = oddField ? 1 : 0;
    final lines = displayLines;
    // the rows are read before the picture goes
    final rows = Uint32List(_needWidth * lines);
    final scale = oldWidth ~/ _needWidth;
    for (var k = 0; k < lines; k++) {
      final from = base + k * stride;
      final to = k * _needWidth;
      if (scale == 1) {
        rows.setRange(to, to + _needWidth, field, from);
      } else {
        for (var x = 0; x < _needWidth; x++) {
          rows[to + x] = field[from + x * scale];
        }
      }
    }
    _video.abandonScan();
    final raw = _configureCanvas(_needWidth, _needLines, _needInterlaced,
        clear: true);
    for (var k = 0; k < lines && k < _needLines; k++) {
      final to = (_needInterlaced ? k * 2 + parity : k) * _needWidth;
      raw.setRange(to, to + _needWidth, rows, k * _needWidth);
    }
  }

  /// the index in [out] of the output row [y] of the field, which starts the
  /// scan of the field when it is the first row drawn. The row is counted in
  /// the shape that the field needs, and the canvas grows to hold it.
  @pragma('vm:prefer-inline')
  int beginRow(int y) {
    if (y == 0) {
      _needWidth = width;
      _needLines = displayLines;
      _needInterlaced = fieldRows;
    } else {
      if (width > _needWidth) _needWidth = width;
      if (displayLines > _needLines) _needLines = displayLines;
      if (fieldRows) _needInterlaced = true;
    }
    _ensureCanvas(y);
    if (!_scanOpen) {
      final target = _video.beginScan(
          interlaced: _rawInterlaced, parity: oddField ? 1 : 0, firstRow: y);
      out = target.buffer;
      _outBase = target.offset;
      _outStride = target.stride;
      _scanOpen = true;
      _drawn = y;
    }
    return _outBase + y * _outStride;
  }

  /// the output row [y] at [row] of [out] is drawn, at the render width; the
  /// last one completes the field, before the HDMA of the line
  @pragma('vm:prefer-inline')
  void endRow(int y, int row) {
    if (_rawWidth > width) {
      // a low-resolution row of a wider canvas: every pixel twice
      final pixels = out;
      for (var x = widthNormal - 1; x >= 0; x--) {
        pixels[row + 2 * x] = pixels[row + 2 * x + 1] = pixels[row + x];
      }
    }
    // a progressive row of a canvas of fields is in both of them
    if (_rawInterlaced && !fieldRows) _video.progressiveRow(y);
    _video.scanRows(y + 1);
    _drawn = y + 1;
    if (y == displayLines - 1) {
      if (_needWidth != _rawWidth ||
          _needLines != _rawLines ||
          _needInterlaced != _rawInterlaced) {
        _shrink();
      } else {
        _scanOpen = false;
        _video.endScan();
      }
    }
  }

  // Reused sprite row scratch space; renderer resets it before evaluation.
  final objLineColor = Int16List(widthNormal);
  final objLinePalette = Uint8List(widthNormal);
  final objLinePriority = Uint8List(widthNormal);

  // Packed BG samples: color [7:0], palette [10:8], priority [11];
  // renderer uses -1 for entries not yet fetched and 0 for transparency.
  final bgLinePixels = List.generate(4, (_) => Int32List(widthHires));
  // Tile-row cache: VRAM address and bit depth key, plus two groups of four
  // decoded pixels. Each byte in bgRowLow/bgRowHigh holds a color index.
  final bgRowKey = Int32List(4);
  // Per-line window areas of BG1-4, OBJ and the color window (1 = inside),
  // computed on first use in a line. windowLineReady has a bit per layer.
  final windowLine = List.generate(6, (_) => Uint8List(widthHires));
  int windowLineReady = 0;
  // The layer slots of the main and the sub screen for one line, in
  // priority order, and the CGRAM index base and palette step of each BG.
  final screenSlots = Int32List(32);
  // Per-line composited screen buffers and priority ranks for fast layer-pass
  // composition (normal 256px width).
  final mainLine = Int32List(widthNormal);
  final mainRank = Uint8List(widthNormal);
  final subLine = Int32List(widthNormal);
  final subRank = Uint8List(widthNormal);
  final layerRankLo = Uint8List(4);
  final layerRankHi = Uint8List(4);
  final objRank = Uint8List(4);
  // Rows of -1 to reset the OBJ colors and the BG samples of a line with a
  // copy, which is faster than fillRange.
  final noObjLine = Int16List(widthNormal)..fillRange(0, widthNormal, -1);
  final notFetchedLine = Int32List(widthHires)..fillRange(0, widthHires, -1);
  // Four plane bits spread into four bytes, in left-to-right pixel order.
  // For example, 0b1010 becomes [1, 0, 1, 0], packed as 0x00010001.
  final expandPlane = Uint32List.fromList([
    for (var bits = 0; bits < 16; bits++)
      (bits >> 3 & 1) | (bits >> 2 & 1) << 8 | (bits >> 1 & 1) << 16 | (bits & 1) << 24
  ]);
  final bgPaletteBase = Int32List(4);
  final bgPaletteStep = Int32List(4);
  final bgRowLow = Uint32List(4);
  final bgRowHigh = Uint32List(4);

  // ------------------------------------------------------------- memory
  final vram = Uint8List(0x10000); // 64KB, byte-addressed (word reg * 2)
  final cgram = Uint8List(512); // 256 entries x 2 bytes, BGR555 in low 15 bits
  final cgram15 = Uint16List(256); // cached 15-bit BGR555 per CGRAM entry
  final cgramRgba = Uint32List(256)..fillRange(0, 256, 0xff000000);
  final oam = Uint8List(544); // 512-byte sprite table + 32-byte high table

  @pragma('vm:prefer-inline')
  void updateCgramEntry(int index) {
    final base = index << 1;
    final c = cgram[base] | (cgram[base + 1] << 8);
    cgram15[index] = c;
    final r5 = c & 0x1f;
    final g5 = (c >> 5) & 0x1f;
    final b5 = (c >> 10) & 0x1f;
    final r = (r5 << 3) | (r5 >> 2);
    final g = (g5 << 3) | (g5 >> 2);
    final b = (b5 << 3) | (b5 >> 2);
    cgramRgba[index] = 0xff000000 | (b << 16) | (g << 8) | r;
  }

  void rebuildCgram() {
    for (int i = 0; i < 256; i++) {
      updateCgramEntry(i);
    }
  }

  /// [video] is the output of the picture, or a new one.
  Ppu({FieldProducer? video})
      : _video = video ?? createFieldOutput().producer {
    reset();
  }

  void reset() {
    width = widthNormal;
    setini = 0;
    oddField = false;
    _configureCanvas(widthNormal, height, false, clear: true);
    _needWidth = widthNormal;
    _needLines = height;
    _needInterlaced = false;
    brightness = 0;
    forcedBlank = true;
    bgMode = 0;
    bg3Priority = false;
    for (final bg in bgs) {
      bg.tilemapAddr = 0;
      bg.wideX = false;
      bg.wideY = false;
      bg.charBase = 0;
      bg.bigChar = false;
      bg.hofs = 0;
      bg.vofs = 0;
    }
    _bgOfsLatch = 0;
    _hofsLatch = 0;
    vramAddr = 0;
    vramIncHigh = false;
    vramIncAmount = 1;
    _vramReadBuf = 0;
    cgramAddr = 0;
    cgramLatchHigh = false;
    _cgramLowByte = 0;
    oamAddr = 0;
    _oamByte = 0;
    _oamLowByte = 0;
    mainScreenEnable = 0;
    subScreenEnable = 0;
    objBase = 0;
    objGap = 0;
    objSizeSel = 0;
    rangeOver = false;
    timeOver = false;
    m7sel = 0;
    m7a = 0x0100;
    m7b = 0;
    m7c = 0;
    m7d = 0x0100;
    m7x = 0;
    m7y = 0;
    m7hofs = 0;
    m7vofs = 0;
    _m7Latch = 0;
    _m7bByte = 0;
    mpyResult = 0;
    w12sel = 0;
    w34sel = 0;
    wobjsel = 0;
    w1Left = 0;
    w1Right = 0;
    w2Left = 0;
    w2Right = 0;
    wbglog = 0;
    wobjlog = 0;
    windowLineReady = 0;
    tmw = 0;
    tsw = 0;
    cgwsel = 0;
    cgadsub = 0;
    fixedColorR = 0;
    fixedColorG = 0;
    fixedColorB = 0;
    mosaicSize = 0;
    mosaicEnable = 0;
  }

  // ------------------------------------------------------ $2100 INIDISP
  int brightness = 0; // 0-15
  bool forcedBlank = true;

  // ------------------------------------------------------ $2101 OBSEL
  int objSizeSel = 0; // 0-7, see _objSizeTable in ppu_render.dart
  int objGap = 0; // "name select", 0-3
  int objBase = 0; // "name base", 0-7 (word addr = base << 13)

  // ------------------------------------------------- $2102/2103 OAMADD
  int oamAddr = 0; // OAMADD: the 9-bit word address that $2102/$2103 set
  int _oamByte = 0; // the 10-bit byte address of the next OAMDATA access
  int _oamLowByte = 0;

  /// the start of vblank reloads the address from OAMADD, unless the
  /// screen is forced blank
  void onVBlank() {
    if (!forcedBlank) _oamByte = oamAddr.shl1;
  }

  // the bytes above the 512-byte table mirror the 32-byte high table
  static int _oamIndex(int byte) => byte < 0x200 ? byte : 0x200 | byte.mask5;

  // ----------------------------------------------------------- $2104 OAMDATA
  // the low table is written by words: an even byte is latched and the odd
  // byte writes both. the high table is written by bytes.
  void _oamWrite(int val) {
    if (_oamByte >= 0x200) {
      oam[_oamIndex(_oamByte)] = val;
    } else if (!_oamByte.bit0) {
      _oamLowByte = val;
    } else {
      oam[_oamByte - 1] = _oamLowByte;
      oam[_oamByte] = val;
    }
    _oamByte = (_oamByte + 1).mask10;
  }

  int _oamRead() {
    final v = oam[_oamIndex(_oamByte)];
    _oamByte = (_oamByte + 1).mask10;
    return v;
  }

  // ------------------------------------------------------- $2105 BGMODE
  int bgMode = 0;
  bool bg3Priority = false;

  // ------------------------------------------------- $2107-210A BGxSC
  // ------------------------------------------------- $210B/210C BGxNBA
  final bgs = List.generate(4, (_) => BgRegs());

  // --------------------------------------------- $210D-2114 BGxH/VOFS
  int _bgOfsLatch = 0; // shared "Prev" latch across all 8 scroll regs
  int _hofsLatch = 0; // the last byte written to any of the 4 HOFS regs

  // the upper bits come from the byte before (any scroll reg), the lowest 3
  // bits from the byte before written to a HOFS reg (the bghofs_latch of the
  // nesdev wiki PPU registers page)
  void _writeHofs(BgRegs bg, int val) {
    bg.hofs = (val.shl8 | _bgOfsLatch & ~7 | _hofsLatch.mask3).mask10;
    _bgOfsLatch = val;
    _hofsLatch = val;
  }

  void _writeVofs(BgRegs bg, int val) {
    bg.vofs = (val.shl8 | _bgOfsLatch).mask10;
    _bgOfsLatch = val;
  }

  // --------------------------------------------------- $2115-2117 VMAIN/ADD
  int vramAddr = 0; // word address, 0-0x7fff
  bool vramIncHigh = false; // increment after high-byte access
  int vramIncAmount = 1;
  int _vramReadBuf = 0;

  void _refreshVramReadBuf() {
    final a = vramAddr.mask15 * 2;
    _vramReadBuf = vram[a] | vram[a + 1].shl8;
  }

  // ----------------------------------------------------- $2118/2119 VMDATA
  void _vramWrite(int hi, int val) {
    final a = vramAddr.mask15 * 2;
    if (hi == 0) {
      vram[a] = val;
    } else {
      vram[a + 1] = val;
    }
    if (hi == (vramIncHigh ? 1 : 0)) {
      vramAddr = (vramAddr + vramIncAmount).mask15;
    }
  }

  // --------------------------------------------------- $2121/2122 CGRAM
  int cgramAddr = 0; // 0-255 (color index)
  bool cgramLatchHigh = false;
  int _cgramLowByte = 0;

  void _cgramWrite(int val) {
    final base = cgramAddr * 2;
    if (!cgramLatchHigh) {
      _cgramLowByte = val;
      cgramLatchHigh = true;
    } else {
      cgram[base] = _cgramLowByte;
      cgram[base + 1] = val.mask7;
      updateCgramEntry(cgramAddr);
      cgramAddr = (cgramAddr + 1).mask8;
      cgramLatchHigh = false;
    }
  }

  int _cgramRead() {
    final base = cgramAddr * 2;
    final result = !cgramLatchHigh ? cgram[base] : cgram[base + 1];
    if (cgramLatchHigh) cgramAddr = (cgramAddr + 1).mask8;
    cgramLatchHigh = !cgramLatchHigh;
    return result;
  }

  // ----------------------------------------------- $212C/212D TM/TS
  int mainScreenEnable = 0; // bit0-3 BG1-4, bit4 OBJ
  int subScreenEnable = 0;

  // --------------------------------------------- $2123-212B windows
  // W12SEL/W34SEL/WOBJSEL: 4 bits/layer = [invert2,enable2,invert1,enable1]
  int w12sel = 0, w34sel = 0, wobjsel = 0;
  int w1Left = 0, w1Right = 0, w2Left = 0, w2Right = 0;
  int wbglog = 0, wobjlog = 0; // window1/2 combine logic, 2 bits/layer
  int tmw = 0,
      tsw = 0; // apply windows to main/sub screen, bit0-3=BG1-4,bit4=OBJ

  // --------------------------------------------- $2130-2132 color math
  int cgwsel = 0; // ccmm--sd
  int cgadsub = 0; // shbo4321
  int fixedColorR = 0, fixedColorG = 0, fixedColorB = 0; // $2132, 5-bit each

  // --------------------------------------------------------- $2115.. mosaic
  int mosaicSize = 0; // 0-15 (0/1 = off)
  int mosaicEnable = 0; // bit0-3 = BG1-4

  // --------------------------------------------------- Mode 7 ($211A-2120)
  // M7HOFS/M7VOFS share $210D/$210E with BG1's HOFS/VOFS: each write there
  // updates BOTH the BG1 shadow regs (via _bgOfsLatch above) and these mode7
  // shadow regs. the two "Prev" latches really are separate pieces of state
  // on hardware (BG_old and M7_old in the fullsnes documentation).
  int m7sel = 0; // screen-over (bits7-6) + flip (bits1-0)
  int m7a = 0x0100, m7b = 0, m7c = 0, m7d = 0x0100; // 8.8 fixed, signed 16-bit
  int m7x = 0, m7y = 0; // signed 13-bit pivot point
  int m7hofs = 0, m7vofs = 0; // signed 13-bit scroll (mode7-private copies)
  int _m7Latch = 0; // shared write-twice latch across $210D/E and $211B-2120
  int _m7bByte = 0; // last byte written to $211C, used by the MPY multiply
  int mpyResult = 0; // $2134-2136: signed 24-bit result of m7a * _m7bByte

  int _writeM7(int val) {
    final r = (val.shl8 | _m7Latch).mask16;
    _m7Latch = val;
    return r;
  }

  void _updateMpy() {
    mpyResult = (m7a.rel16 * _m7bByte.rel8).mask24;
  }

  // -------------------------------------------------------- $213E/213F
  bool rangeOver = false; // >32 sprites on a scanline

  /// the dot (0-340) and the scanline of the beam, packed as dot << 16 |
  /// line (set up by the owning core, which knows the timing)
  int Function() beam = () => 0;

  // $213C/$213D: the latched beam position, read low byte first
  int _latchedDot = 0, _latchedLine = 0;
  bool _dotHigh = false, _lineHigh = false, _latched = false;
  bool timeOver = false; // >34 tiles on a scanline

  /// Saves VRAM, CGRAM and OAM, every register and write latch, the per-BG register groups and the rendered image; the per-scanline renderer caches are rebuilt from the registers on the next line and are not saved.
  void saveState(StateWriter w) {
    w.section('snes-ppu');
    w.ints([
      _rawWidth, setini, brightness, objSizeSel, objGap, objBase, oamAddr,
      _oamByte, _oamLowByte, bgMode, _bgOfsLatch, _hofsLatch, vramAddr,
      vramIncAmount, _vramReadBuf, cgramAddr, _cgramLowByte, mainScreenEnable,
      subScreenEnable, w12sel, w34sel, wobjsel, w1Left, w1Right, w2Left,
      w2Right, wbglog, wobjlog, tmw, tsw, cgwsel, cgadsub, fixedColorR,
      fixedColorG, fixedColorB, mosaicSize, mosaicEnable, m7sel, m7a, m7b,
      m7c, m7d, m7x, m7y, m7hofs, m7vofs, _m7Latch, _m7bByte, mpyResult,
      _latchedDot, _latchedLine,
    ]);
    w.boolean(oddField);
    w.boolean(forcedBlank);
    w.boolean(bg3Priority);
    w.boolean(vramIncHigh);
    w.boolean(cgramLatchHigh);
    w.boolean(rangeOver);
    w.boolean(timeOver);
    w.boolean(_dotHigh);
    w.boolean(_lineHigh);
    w.boolean(_latched);
    for (final bg in bgs) {
      w.ints([bg.tilemapAddr, bg.charBase, bg.hofs, bg.vofs]);
      w.boolean(bg.wideX);
      w.boolean(bg.wideY);
      w.boolean(bg.bigChar);
    }
    w.bytes(vram);
    w.bytes(cgram);
    w.bytes(oam);
    w.bytes(_video.picture!.bytes);
  }

  /// Restores the state written by [saveState] into the existing buffers.
  void loadState(StateReader s) {
    s.section('snes-ppu');
    final v = s.fields(51, 'snes ppu');
    final canvasWidth = v[0];
    if (canvasWidth != widthNormal && canvasWidth != widthHires) {
      throw const StateMismatch('snes ppu width');
    }
    setini = v[1];
    brightness = v[2];
    objSizeSel = v[3];
    objGap = v[4];
    objBase = v[5];
    oamAddr = v[6];
    _oamByte = v[7];
    _oamLowByte = v[8];
    bgMode = v[9];
    _bgOfsLatch = v[10];
    _hofsLatch = v[11];
    vramAddr = v[12];
    vramIncAmount = v[13];
    _vramReadBuf = v[14];
    cgramAddr = v[15];
    _cgramLowByte = v[16];
    mainScreenEnable = v[17];
    subScreenEnable = v[18];
    w12sel = v[19];
    w34sel = v[20];
    wobjsel = v[21];
    w1Left = v[22];
    w1Right = v[23];
    w2Left = v[24];
    w2Right = v[25];
    wbglog = v[26];
    wobjlog = v[27];
    tmw = v[28];
    tsw = v[29];
    cgwsel = v[30];
    cgadsub = v[31];
    fixedColorR = v[32];
    fixedColorG = v[33];
    fixedColorB = v[34];
    mosaicSize = v[35];
    mosaicEnable = v[36];
    m7sel = v[37];
    m7a = v[38];
    m7b = v[39];
    m7c = v[40];
    m7d = v[41];
    m7x = v[42];
    m7y = v[43];
    m7hofs = v[44];
    m7vofs = v[45];
    _m7Latch = v[46];
    _m7bByte = v[47];
    mpyResult = v[48];
    _latchedDot = v[49];
    _latchedLine = v[50];
    oddField = s.boolean();
    forcedBlank = s.boolean();
    bg3Priority = s.boolean();
    vramIncHigh = s.boolean();
    cgramLatchHigh = s.boolean();
    rangeOver = s.boolean();
    timeOver = s.boolean();
    _dotHigh = s.boolean();
    _lineHigh = s.boolean();
    _latched = s.boolean();
    for (final bg in bgs) {
      final bv = s.fields(4, 'snes ppu');
      bg.tilemapAddr = bv[0];
      bg.charBase = bv[1];
      bg.hofs = bv[2];
      bg.vofs = bv[3];
      bg.wideX = s.boolean();
      bg.wideY = s.boolean();
      bg.bigChar = s.boolean();
    }
    s.bytesInto(vram);
    s.bytesInto(cgram);
    rebuildCgram();
    windowLineReady = 0;
    s.bytesInto(oam);
    final image = s.bytes();
    // the picture has the saved canvas width, and a height that a canvas
    // can have: it is checked before anything is made
    final rowBytes = canvasWidth * 4;
    final rows = image.length ~/ rowBytes;
    if (image.length % rowBytes != 0 ||
        (rows != 224 && rows != 239 && rows != 448 && rows != 478)) {
      throw const StateMismatch('snes ppu picture');
    }
    width = bgMode == 5 || bgMode == 6 ? widthHires : widthNormal;
    final interlaced = rows > 239;
    final lines = interlaced ? rows ~/ 2 : rows;
    final raw = _configureCanvas(canvasWidth, lines, interlaced, clear: true);
    Uint8List.view(raw.buffer, raw.offsetInBytes, raw.lengthInBytes)
        .setAll(0, image);
    // nothing is known of the rows that were drawn before the state: the
    // canvas stays until a field that is drawn all the way says otherwise
    _needWidth = canvasWidth;
    _needLines = lines;
    _needInterlaced = interlaced;
  }

  // -------------------------------------------------------------- ports
  /// handles a CPU write to a PPU register in $2100-$213F.
  void write(int addr, int val) {
    val &= 0xff;
    switch (addr) {
      case 0x2100: // INIDISP
        brightness = val.mask4;
        forcedBlank = val.bit7;
      case 0x2101: // OBSEL
        objSizeSel = val.shr5.mask3;
        objGap = val.shr3.mask2;
        objBase = val.mask3;
      case 0x2102:
        oamAddr = (oamAddr & 0x100) | val;
        _oamByte = oamAddr.shl1;
      case 0x2103:
        oamAddr = oamAddr.mask8 | val.mask1.shl8;
        _oamByte = oamAddr.shl1;
      case 0x2104:
        _oamWrite(val);
      case 0x2105: // BGMODE
        bgMode = val.mask3;
        bg3Priority = val.bit3;
        bgs[0].bigChar = val.bit4;
        bgs[1].bigChar = val.bit5;
        bgs[2].bigChar = val.bit6;
        bgs[3].bigChar = val.bit7;
      case 0x2107:
      case 0x2108:
      case 0x2109:
      case 0x210a:
        {
          final bg = bgs[addr - 0x2107];
          bg.tilemapAddr = val.shr2.mask6.shl10;
          bg.wideX = val.bit0;
          bg.wideY = val.bit1;
        }
      case 0x210b: // BG12NBA
        bgs[0].charBase = val.mask4.shl12;
        bgs[1].charBase = val.shr4.mask4.shl12;
      case 0x210c: // BG34NBA
        bgs[2].charBase = val.mask4.shl12;
        bgs[3].charBase = val.shr4.mask4.shl12;
      case 0x210d:
        _writeHofs(bgs[0], val);
        m7hofs = _writeM7(val);
      case 0x210e:
        _writeVofs(bgs[0], val);
        m7vofs = _writeM7(val);
      case 0x210f:
        _writeHofs(bgs[1], val);
      case 0x2110:
        _writeVofs(bgs[1], val);
      case 0x2111:
        _writeHofs(bgs[2], val);
      case 0x2112:
        _writeVofs(bgs[2], val);
      case 0x2113:
        _writeHofs(bgs[3], val);
      case 0x2114:
        _writeVofs(bgs[3], val);
      case 0x2115: // VMAIN
        vramIncHigh = val.bit7;
        vramIncAmount = const [1, 32, 128, 128][val.mask2];
      case 0x2116: // VMADDL
        vramAddr = (vramAddr & 0x7f00) | val;
        _refreshVramReadBuf();
      case 0x2117: // VMADDH
        vramAddr = vramAddr.mask8 | val.mask7.shl8;
        _refreshVramReadBuf();
      case 0x2118: // VMDATAL
        _vramWrite(0, val);
      case 0x2119: // VMDATAH
        _vramWrite(1, val);
      case 0x2121: // CGADD
        cgramAddr = val;
        cgramLatchHigh = false;
      case 0x2122: // CGDATA
        _cgramWrite(val);
      case 0x211a: // M7SEL
        m7sel = val;
      case 0x211b: // M7A (also the 16-bit MPY operand)
        m7a = _writeM7(val);
        _updateMpy();
      case 0x211c: // M7B (also the 8-bit MPY operand)
        m7b = _writeM7(val);
        _m7bByte = val;
        _updateMpy();
      case 0x211d: // M7C
        m7c = _writeM7(val);
      case 0x211e: // M7D
        m7d = _writeM7(val);
      case 0x211f: // M7X
        m7x = _writeM7(val);
      case 0x2120: // M7Y
        m7y = _writeM7(val);
      case 0x212c: // TM
        mainScreenEnable = val.mask5;
      case 0x212d: // TS
        subScreenEnable = val.mask5;
      case 0x2106: // MOSAIC
        mosaicSize = val.shr4.mask4;
        mosaicEnable = val.mask4;
      case 0x2123: // W12SEL
        if (w12sel != val) {
          w12sel = val;
          windowLineReady = 0;
        }
      case 0x2124: // W34SEL
        if (w34sel != val) {
          w34sel = val;
          windowLineReady = 0;
        }
      case 0x2125: // WOBJSEL
        if (wobjsel != val) {
          wobjsel = val;
          windowLineReady = 0;
        }
      case 0x2126: // WH0 (window1 left)
        if (w1Left != val) {
          w1Left = val;
          windowLineReady = 0;
        }
      case 0x2127: // WH1 (window1 right)
        if (w1Right != val) {
          w1Right = val;
          windowLineReady = 0;
        }
      case 0x2128: // WH2 (window2 left)
        if (w2Left != val) {
          w2Left = val;
          windowLineReady = 0;
        }
      case 0x2129: // WH3 (window2 right)
        if (w2Right != val) {
          w2Right = val;
          windowLineReady = 0;
        }
      case 0x212a: // WBGLOG
        if (wbglog != val) {
          wbglog = val;
          windowLineReady = 0;
        }
      case 0x212b: // WOBJLOG
        if (wobjlog != val) {
          wobjlog = val;
          windowLineReady = 0;
        }
      case 0x212e: // TMW
        tmw = val.mask5;
      case 0x212f: // TSW
        tsw = val.mask5;
      case 0x2130: // CGWSEL
        cgwsel = val;
      case 0x2131: // CGADSUB
        cgadsub = val;
      case 0x2133: // SETINI
        final objInterlaceChanged = (setini ^ val).bit1;
        setini = val;
        if (objInterlaceChanged && _rawInterlaced) {
          // the sprites now come from other rows: the field under way is a
          // mix of two samplings, so it stays raw and starts no history; the
          // rows that were written are kept
          _configureRaw();
        }
        if (_scanOpen && _drawn >= displayLines) {
          // the field is shorter than the rows that it drew: it ends here, as
          // rows that stay and not as part of the history
          _scanOpen = false;
          _video.abandonScan();
        }
      case 0x2132: // COLDATA
        {
          final c = val.mask5;
          if (val.bit5) fixedColorR = c;
          if (val.bit6) fixedColorG = c;
          if (val.bit7) fixedColorB = c;
        }
      default:
        break; // unmodeled write-only registers: ignored (reads are open
      // bus on real hardware; read() returns 0 as an approximation)
    }
  }

  /// handles a CPU read from a PPU register in $2100-$213F.
  int read(int addr) {
    switch (addr) {
      case 0x2134: // MPYL
        return mpyResult.mask8;
      case 0x2135: // MPYM
        return mpyResult.shr8.mask8;
      case 0x2136: // MPYH
        return mpyResult.shr16.mask8;
      case 0x2138: // OAMDATAREAD
        return _oamRead();
      case 0x2139: // VMDATALREAD
        {
          final v = _vramReadBuf.mask8;
          if (!vramIncHigh) {
            // the buffer reloads from the current address, then it moves
            _refreshVramReadBuf();
            vramAddr = (vramAddr + vramIncAmount).mask15;
          }
          return v;
        }
      case 0x213a: // VMDATAHREAD
        {
          final v = _vramReadBuf.shr8.mask8;
          if (vramIncHigh) {
            _refreshVramReadBuf();
            vramAddr = (vramAddr + vramIncAmount).mask15;
          }
          return v;
        }
      case 0x213b: // CGDATAREAD
        return _cgramRead();
      case 0x2137: // SLHV: latch the beam position
        final b = beam();
        _latchedDot = b.shr16;
        _latchedLine = b.mask16;
        _latched = true;
        return 0;
      case 0x213c: // OPHCT
        _dotHigh = !_dotHigh;
        return _dotHigh ? _latchedDot.mask8 : _latchedDot.shr8;
      case 0x213d: // OPVCT
        _lineHigh = !_lineHigh;
        return _lineHigh ? _latchedLine.mask8 : _latchedLine.shr8;
      case 0x213e: // STAT77
        return (rangeOver ? 0x40 : 0) | (timeOver ? 0x80 : 0) | 0x01;
      case 0x213f: // STAT78: version=1, NTSC; resets the OPHCT/OPVCT order
        final v = (oddField ? 0x80 : 0) | (_latched ? 0x40 : 0) | 0x01;
        _latched = _dotHigh = _lineHigh = false;
        return v;
      default:
        return 0; // open bus / write-only registers
    }
  }
}
