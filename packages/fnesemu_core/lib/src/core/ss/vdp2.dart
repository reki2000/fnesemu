import 'dart:typed_data';

import '../../field_output.dart' show FieldProducer, createFieldOutput;
import '../../state.dart';
import '../../types.dart';
import '../../util/int.dart';
import '../../video_debug.dart';
import 'vdp1.dart';
import '../../util/bytedata.dart';

part 'vdp2_rotation.dart';
part 'video_debug.dart';

/// map configuration of a scroll screen (NBG / RBG)
class _MapCfg {
  int colorMode = 0; // 0:16, 1:256, 2:2048, 3:32K, 4:16M
  bool bitmap = false;
  int bitmapW = 512, bitmapH = 256;
  int bitmapAddr = 0;
  int bitmapPalette = 0;
  bool char16 = false; // 2x2 cells
  int pnSize = 2; // pattern name data size in bytes
  int pncn = 0; // pattern name control register
  int planeW = 1, planeH = 1; // pages per plane
  int mapW = 2; // planes per map row (2 for NBG, 4 for RBG)
  final planeAddr = List<int>.filled(16, 0);
  int craOffset = 0;
  bool transparentEnabled = true;
  int priority = 0;
  bool ccEnabled = false;
  int sfprMode = 0;

  @pragma('vm:prefer-inline')
  int get pageBytes =>
      pnSize == 2 ? (char16 ? 0x800 : 0x2000) : (char16 ? 0x1000 : 0x4000);

  @pragma('vm:prefer-inline')
  int get planeDotsW => planeW * 512;
  @pragma('vm:prefer-inline')
  int get planeDotsH => planeH * 512;
  @pragma('vm:prefer-inline')
  int get mapDotsW => planeDotsW * mapW;
  @pragma('vm:prefer-inline')
  int get mapDotsH => planeDotsH * mapW;

  // the address of a plane from its map number
  int planeAddrOf(int mapNum) {
    final pages = planeW * planeH;
    final shift = pages == 1 ? 0 : (pages == 2 ? 1 : 2);
    final mask = pnSize == 2 ? (char16 ? 0xff : 0x3f) : (char16 ? 0x7f : 0x1f);
    return ((mapNum & mask) >> shift) * pages * pageBytes;
  }
}

/// VDP2: scroll screens, priority and color calculation
class Vdp2 {
  late Vdp1 vdp1;

  /// [video] is the output of the picture, or a new one.
  Vdp2({FieldProducer? video})
      : this._(Uint8List(0x80000), Uint8List(0x1000),
            video ?? createFieldOutput(fill: 0).producer);
  Vdp2._(this.vram, this.cram, this._video)
      : vramData = ByteData.sublistView(vram),
        cramData = ByteData.sublistView(cram) {
    _configureRaw(320, 224);
  }
  final Uint8List vram;
  final ByteData vramData;
  final Uint8List cram;
  final ByteData cramData;

  final regs = Uint16List(0x100);

  // color RAM decoded into 0x00bbggrr
  final _colors = Int32List(2048);

  // timing states updated by the core
  int line = 0;
  bool vblank = false;
  bool hblank = false;
  bool oddField = false;
  int frame = 0;

  static const scanlinesNtsc = 263;

  static const maxWidth = 704;
  static const maxHeight = 256;

  // the output of the picture, and the geometry that its raw picture has
  final FieldProducer _video;
  int _fbWidth = 320;
  int _fbHeight = 224;

  // the scan of the picture under way: row k of it is at
  // _outBase + k * _outStride of _out, and _scanNext is the row that comes
  bool _scanOpen = false, _scanInterlaced = false;
  int _scanParity = 0, _scanNext = 0;
  // The picture of the double density stays the picture when the density
  // switches to the single-density interlace: the rows of the next complete
  // field from the first one are drawn aside and take its place when the
  // field is done. A state of an earlier version has such a picture for the
  // single density too. The rule is the same in a run and after a restore of
  // the state that it makes, so that both go on alike. [_handoff] is where
  // the rows are drawn, and [_handoffTop] tells that the field under way
  // began at its first row.
  bool _pendingHandoff = false, _handoffTop = false;

  /// whether the picture is the double-density one of the shape that the
  /// registers give to the single-density interlace: the same width, and
  /// twice the lines
  bool get _heldShape =>
      tvmd.shr6.mask2 == 1 &&
      _fbWidth == width &&
      _fbHeight == 2 * displayLines;
  Uint32List _handoff = _noPixels;
  Uint32List _out = _noPixels;
  int _outBase = 0, _outStride = 0;
  static final _noPixels = Uint32List(0);

  /// Gives the picture a new shape now, cleared, ending the scan under way.
  /// A change of the shape in the middle of a field, such as a switch of the
  /// density, clears the picture as any change does: the rows of the field
  /// go on from the line that comes.
  Uint32List _configureRaw(int w, int h) {
    _scanOpen = false;
    _fbWidth = w;
    _fbHeight = h;
    return _video.configureRaw(
        w, h, w >= 640 ? w ~/ 2 : w, h > maxHeight ? h >> 1 : h,
        clear: true);
  }

  void _beginScan(bool interlaced, int parity, int row) {
    if (_scanOpen) _video.abandonScan();
    final target = _video.beginScan(
        interlaced: interlaced, parity: parity, firstRow: row);
    _out = target.buffer;
    _outBase = target.offset;
    _outStride = target.stride;
    _scanOpen = true;
    _scanInterlaced = interlaced;
    _scanParity = parity;
  }

  ImageBuffer get imageBuffer {
    final picture = _video.picture!;
    return ImageBuffer(picture.width, picture.height, picture.buffer,
        displayWidth_: picture.displayWidth, displayHeight: displayLines);
  }

  /// Saves VRAM, CRAM, registers, timing flags and the current output.
  /// Decoded colors and cell caches are rebuilt on load.
  void saveState(StateWriter w) {
    w.section('vdp2');
    w.bytes(vram);
    w.bytes(cram);
    w.ints(regs);
    w.ints([line, frame, _fbWidth, _fbHeight]);
    for (final b in [vblank, hblank, oddField]) {
      w.boolean(b);
    }
    w.bytes(_video.picture!.bytes);
  }

  void loadState(StateReader s) {
    s.section('vdp2');
    s.bytesInto(vram);
    s.bytesInto(cram);
    s.intsInto(regs);
    final v = s.fields(4, 'vdp2');
    line = v[0];
    frame = v[1];
    final fbWidth = v[2], fbHeight = v[3];
    vblank = s.boolean();
    hblank = s.boolean();
    oddField = s.boolean();
    // The picture has the shape that it was saved with, whatever the
    // registers say now: they may already describe the next mode.
    final raw = _configureRaw(fbWidth, fbHeight);
    s.bytesInto(raw.buffer.asUint8List());
    // That picture stays until a complete field replaces it, as in a run.
    // The state has no rows drawn aside, so a field that was under way from
    // its first row does not replace it at its end: the picture is replaced
    // one field later than in the run that saved the state.
    _pendingHandoff = _heldShape;
    _handoffTop = false;
    _cramMask = cramMode == 1 ? 0x7ff : 0x3ff;
    _rebuildColors();
    _lastCellKey = -1;
  }

  void reset() {
    regs.fillRange(0, regs.length, 0);
    line = 0;
    vblank = false;
    hblank = false;
    frame = 0;
    oddField = false;
    _pendingHandoff = false;
    _configureRaw(320, 224);
  }

  // register accessors

  int reg(int addr) => regs[addr.shr1];

  int get tvmd => regs[0x00 >> 1];
  bool get displayOn => tvmd.bit15;

  int get width => switch (tvmd.mask3) {
        0 || 4 => 320,
        1 || 5 => 352,
        2 || 6 => 640,
        _ => 704,
      };

  /// number of display lines per field
  int get displayLines => switch (tvmd.shr4.mask2) {
        0 => 224,
        1 => 240,
        _ => 256,
      };

  /// Only the double-density mode shows other lines in the two fields, and has
  /// the rows of a field. The single-density interlace (LSMD 1) offsets the
  /// sync by half a line and shows the same lines: it is a progressive picture.
  bool get interlaced => doubleDensity;

  /// Double-density mode samples distinct logical rows in each field.
  bool get doubleDensity => tvmd.shr6.mask2 == 3;

  /// height of the output image
  int get height => interlaced ? displayLines * 2 : displayLines;

  int get cramMode => regs[0x0e >> 1].shr12.mask2;

  int readReg(int addr) {
    return switch (addr) {
      0x004 => (vblank ? 0x08 : 0) |
          (hblank ? 0x04 : 0) |
          (oddField ? 0x02 : 0), // TVSTAT (NTSC)
      0x006 => regs[0x06 >> 1] & 0x8000, // VRSIZE, version 0
      0x008 => 0, // HCNT
      0x00a => line.mask10, // VCNT
      _ => regs[addr.shr1],
    };
  }

  void writeReg(int addr, int data) {
    regs[addr.shr1] = data;
    // The held picture is taken or dropped at the write, so that a state
    // saved right after it goes on as the run does.
    if (addr == 0x000) {
      if (!_pendingHandoff && _heldShape) {
        // the rows of the fields that come go aside, from the line that comes
        _pendingHandoff = true;
        _handoffTop = false;
      } else if (_pendingHandoff && !_heldShape) {
        // The registers do not describe the held picture any more: the rows
        // that went aside are dropped, and the picture is made new, whatever
        // its size, as a change of the shape does, from the line that comes.
        _pendingHandoff = false;
        _handoffTop = false;
        _configureRaw(width, height);
      }
    }
    if (addr == 0x00e) {
      _cramMask = cramMode == 1 ? 0x7ff : 0x3ff;
      _rebuildColors();
    }
  }

  int readCram16(int addr) => cramData.getUint16BE(_cramAddr(addr) & 0xffe);

  void writeCram16(int addr, int data) {
    final a = _cramAddr(addr) & 0xffe;
    cramData.setUint16BE(a, data);
    _updateColor(a);
  }

  void writeCram8(int addr, int data) {
    final a = _cramAddr(addr);
    cram[a] = data;
    _updateColor(a & 0xffe);
  }

  // in mode 0, the second half of color ram mirrors the first half
  int _cramAddr(int addr) => cramMode == 0 ? addr.mask11 : addr.mask12;

  @pragma('vm:prefer-inline')
  static int _rgb555(int c) {
    final r = c.mask5, g = c.shr5.mask5, b = c.shr10.mask5;
    return (b.shl3 | b.shr2).shl16 | (g.shl3 | g.shr2).shl8 | (r.shl3 | r.shr2);
  }

  void _updateColor(int a) {
    if (cramMode == 2) {
      final i = a.shr2;
      final c = cramData.getUint32BE(i.shl2);
      // bits 23-16: B, 15-8: G, 7-0: R
      _colors[i.mask10] = c.mask24;
    } else {
      _colors[a.shr1.mask11] = _rgb555(cramData.getUint16BE(a));
    }
  }

  void _rebuildColors() {
    if (cramMode == 2) {
      for (int i = 0; i < 1024; i++) {
        _colors[i] = cramData.getUint32BE(i.shl2).mask24;
      }
    } else {
      for (int i = 0; i < 2048; i++) {
        _colors[i] = _rgb555(cramData.getUint16BE(i.shl1));
      }
    }
  }

  int _cramMask = 0x3ff;

  @pragma('vm:prefer-inline')
  int _color(int index) => _colors[index & _cramMask];

  // line buffers: bits 23-0 color, 24-26 priority, 27 color calculation enabled
  static const _layerSprite = 0;
  static const _layerRbg0 = 1;
  static const _layerNbg0 = 2;

  final _lines = List.generate(6, (_) => Int32List(maxWidth));
  final _spriteRatio = Uint8List(maxWidth);

  static const _ccBit = 1 << 27;

  /// render one display line
  void renderLine(int y) {
    final w = width;
    final h = height;

    // the rows of a field go aside while the picture is held (see [writeReg])
    if (_pendingHandoff) {
      _renderAside(y);
      return;
    }

    if (w != _fbWidth || h != _fbHeight) _configureRaw(w, h);

    if (y >= h) {
      return;
    }

    // a double-density picture is scanned as fields of the rows of one
    // parity; the others are one field of all the rows
    final fields = interlaced;
    final row = fields ? y >> 1 : y, parity = fields ? y.mask1 : 0;
    if (!_scanOpen ||
        row != _scanNext ||
        parity != _scanParity ||
        fields != _scanInterlaced) {
      _beginScan(fields, parity, row);
    }
    final out = _outBase + row * _outStride;
    if (!displayOn) {
      _out.fillRange(out, out + w, 0xff000000);
    } else {
      _renderOn(y, w, out);
    }

    _scanNext = row + 1;
    _video.scanRows(row + 1);
    if (row == displayLines - 1) {
      // the last visible line ends the field
      _scanOpen = false;
      _video.endScan();
    }
  }

  // The line [y] of the single-density picture, drawn aside while the picture
  // of the state stays: a complete field from the first line replaces it.
  void _renderAside(int y) {
    final w = width, h = height;
    if (y >= h) return;
    if (y == 0) _handoffTop = true;
    if (_handoff.length != w * h) _handoff = Uint32List(w * h);
    _out = _handoff;
    final out = y * w;
    if (!displayOn) {
      _out.fillRange(out, out + w, 0xff000000);
    } else {
      _renderOn(y, w, out);
    }
    if (y == h - 1) {
      final top = _handoffTop;
      _handoffTop = false;
      if (top) _handOff();
    }
  }

  // the field drawn aside is the picture: the output takes the shape of the
  // display mode and the rows are scanned into it as one complete field
  void _handOff() {
    _pendingHandoff = false;
    final w = width, h = height;
    final rows = _handoff;
    _configureRaw(w, h);
    _beginScan(false, 0, 0);
    for (var k = 0; k < h; k++) {
      _out.setRange(_outBase + k * _outStride, _outBase + k * _outStride + w,
          rows, k * w);
    }
    _video.scanRows(h);
    _scanOpen = false;
    _video.endScan();
  }

  // renders the layers of the logical line [y] to [out] of the scan
  void _renderOn(int y, int w, int out) {
    final bgon = reg(0x20);
    _activeCount = 0;

    // front to back: sprite, RBG0, NBG0-3 (tie-break order of equal priority)
    if (_renderSprite(y, w, _lines[_layerSprite])) {
      _applyWindow(reg(0xd4) >> 8, y, w, _lines[_layerSprite]);
      _active[_activeCount++] = _layerSprite;
    }

    if (bgon.bit4 && reg(0xfc).mask3 != 0) {
      final buf = _lines[_layerRbg0];
      if (_renderRbg0(y, w, buf)) {
        _applyWindow(reg(0xd4), y, w, buf);
        _active[_activeCount++] = _layerRbg0;
      }
    }

    for (int n = 0; n < 4; n++) {
      if (bgon & (1 << n) != 0 && !(n == 0 && bgon.bit5)) {
        final buf = _lines[_layerNbg0 + n];
        if (_renderNbg(n, y, w, buf)) {
          _applyWindow(reg(0xd0 + (n >> 1) * 2) >> ((n.mask1) * 8), y, w, buf);
          _active[_activeCount++] = _layerNbg0 + n;
        }
      }
    }

    _compose(y, w, out);
  }

  /// clears the dots of a layer outside of its window area (WCTL byte `ctl`)
  @pragma('vm:unsafe:no-bounds-checks')
  void _applyWindow(int ctl, int y, int w, Int32List buf) {
    final w0 = ctl.bit1, w1 = ctl.bit3;
    if (!w0 && !w1) {
      return;
    }

    final and = ctl.bit7;
    // window area: true when the dots inside of the window are displayed
    final a0 = ctl.bit0, a1 = ctl.bit2;
    final in0 = w0 && _windowLine(0, y, w);
    final s0 = _winStart, e0 = _winEnd;
    final in1 = w1 && _windowLine(1, y, w);
    final s1 = _winStart, e1 = _winEnd;

    if (w0 != w1) {
      final inW = w0 ? in0 : in1;
      final area = w0 ? a0 : a1;
      if (!inW) {
        if (area) buf.fillRange(0, w, 0);
        return;
      }
      final s = w0 ? s0 : s1, e = w0 ? e0 : e1;
      final lo = s < 0 ? 0 : (s > w ? w : s);
      final hi = e + 1 < 0 ? 0 : (e + 1 > w ? w : e + 1);
      if (area) {
        if (lo > 0) buf.fillRange(0, lo, 0);
        if (hi < w) buf.fillRange(hi, w, 0);
      } else if (lo < hi) {
        buf.fillRange(lo, hi, 0);
      }
      return;
    }

    for (int x = 0; x < w; x++) {
      final f0 = (in0 && x >= s0 && x <= e0) == a0;
      final f1 = (in1 && x >= s1 && x <= e1) == a1;
      final show = and ? f0 && f1 : f0 || f1;
      if (!show) {
        buf[x] = 0;
      }
    }
  }

  int _winStart = 0, _winEnd = 0;

  /// the horizontal range of window `n` at line `y`, false when the line is out of it
  bool _windowLine(int n, int y, int w) {
    final base = 0xc0 + n * 8;
    if (y < reg(base + 2).mask10 || y > reg(base + 6).mask10) {
      return false;
    }

    // x coordinates are in 2-dot units except in the high resolution modes
    final xs = w >= 640 ? 0 : 1;
    final lwta = reg(0xd8 + n * 4);
    if (lwta.bit15) {
      // line window table: a start and an end x for each line
      final a = ((lwta.mask3.shl16 | reg(0xda + n * 4) & 0xfffe).shl1 + y * 4) &
          0x7fffc;
      _winStart = vramData.getUint16BE(a).mask10 >> xs;
      _winEnd = vramData.getUint16BE(a + 2).mask10 >> xs;
    } else {
      _winStart = reg(base).mask10 >> xs;
      _winEnd = reg(base + 4).mask10 >> xs;
    }
    return true;
  }

  final _active = Int32List(6);
  final _activeBufs = List<Int32List>.filled(6, Int32List(0));
  int _activeCount = 0;

  // ---- NBG ----

  final _cfg = _MapCfg();
  final _rotA = _RotParam();
  final _rotB = _RotParam();

  void _setupNbg(int n, _MapCfg cfg) {
    final chctla = reg(0x28);
    final chctlb = reg(0x2a);

    switch (n) {
      case 0:
        cfg.colorMode = chctla.shr4.mask3;
        cfg.bitmap = chctla.bit1;
        cfg.char16 = chctla.bit0;
        _setBitmapSize(cfg, chctla.shr2.mask2);
        cfg.bitmapPalette = reg(0x2c).mask3;
      case 1:
        cfg.colorMode = chctla.shr12.mask2;
        cfg.bitmap = chctla.bit9;
        cfg.char16 = chctla.bit8;
        _setBitmapSize(cfg, chctla.shr10.mask2);
        cfg.bitmapPalette = reg(0x2c).shr8.mask3;
      case 2:
        cfg.colorMode = chctlb.bit1 ? 1 : 0;
        cfg.bitmap = false;
        cfg.char16 = chctlb.bit0;
      default:
        cfg.colorMode = chctlb.bit5 ? 1 : 0;
        cfg.bitmap = false;
        cfg.char16 = chctlb.bit4;
    }

    cfg.pncn = reg(0x30 + n * 2);
    cfg.pnSize = cfg.pncn.bit15 ? 2 : 4;

    final plsz = (reg(0x3a) >> (n * 2)).mask2;
    cfg.planeW = plsz == 0 ? 1 : 2;
    cfg.planeH = plsz == 3 ? 2 : 1;
    cfg.mapW = 2;

    final mapOffset = (reg(0x3c) >> (n * 4)).mask3.shl6;
    final ab = reg(0x40 + n * 4);
    final cd = reg(0x42 + n * 4);
    cfg.planeAddr[0] = cfg.planeAddrOf(mapOffset | ab.mask6);
    cfg.planeAddr[1] = cfg.planeAddrOf(mapOffset | ab.shr8.mask6);
    cfg.planeAddr[2] = cfg.planeAddrOf(mapOffset | cd.mask6);
    cfg.planeAddr[3] = cfg.planeAddrOf(mapOffset | cd.shr8.mask6);

    cfg.bitmapAddr = (mapOffset >> 6) * 0x20000;
    cfg.craOffset = (reg(0xe4) >> (n * 4)).mask3.shl8;
    cfg.transparentEnabled = reg(0x20) & (0x100 << n) == 0;
    cfg.priority = n < 2
        ? (reg(0xf8) >> (n * 8)).mask3
        : (reg(0xfa) >> ((n - 2) * 8)).mask3;
    cfg.ccEnabled = reg(0xec) & (1 << n) != 0;
    cfg.sfprMode = (reg(0xea) >> (n * 2)).mask2;
  }

  static void _setBitmapSize(_MapCfg cfg, int size) {
    cfg.bitmapW = size.bit1 ? 1024 : 512;
    cfg.bitmapH = size.bit0 ? 512 : 256;
  }

  /// The scroll position and the horizontal step of NBG [n] on line [y], in
  /// 16.8 fixed point.
  (int, int, int) _nbgScroll(int n, int y) {
    int sx, sy, dx;
    if (n < 2) {
      final base = 0x70 + n * 0x10;
      sx = reg(base).mask11.shl8 | reg(base + 2).shr8;
      sy = reg(base + 4).mask11.shl8 | reg(base + 6).shr8;
      dx = reg(base + 8).mask3.shl8 | reg(base + 10).shr8;
      int dy = reg(base + 12).mask3.shl8 | reg(base + 14).shr8;
      // zoom registers are 0 after reset: treat as 1.0
      if (dx == 0) dx = 0x100;
      if (dy == 0) dy = 0x100;
      sy += y * dy;

      // line scroll
      final scrctl = reg(0x9a) >> (n * 8);
      if (scrctl & 0x0e != 0) {
        final interval = 1 << scrctl.shr4.mask2;
        final tableAddr =
            (reg(0xa0 + n * 4).mask3.shl16 | reg(0xa2 + n * 4) & 0xfffe).shl1;
        final entrySize = (scrctl.bit1 ? 4 : 0) +
            (scrctl.bit2 ? 4 : 0) +
            (scrctl.bit3 ? 4 : 0);
        int addr = tableAddr + (y ~/ interval) * entrySize;
        if (scrctl.bit1) {
          sx += vramData.getUint32BE(addr & 0x7fffc).shr8 & 0x7ffff;
          addr += 4;
        }
        if (scrctl.bit2) {
          sy = reg(base + 4).mask11.shl8 | reg(base + 6).shr8;
          sy += vramData.getUint32BE(addr & 0x7fffc).shr8 & 0x7ffff;
          addr += 4;
        }
        if (scrctl.bit3) {
          dx = vramData.getUint32BE(addr & 0x7fffc).shr8.mask11;
        }
      }
    } else {
      final base = 0x90 + (n - 2) * 4;
      sx = reg(base).mask11.shl8;
      sy = (reg(base + 2).mask11 + y).shl8;
      dx = 0x100;
    }
    return (sx, sy, dx);
  }

  @pragma('vm:unsafe:no-bounds-checks')
  bool _renderNbg(int n, int y, int w, Int32List buf) {
    final cfg = _cfg;
    _setupNbg(n, cfg);

    if (cfg.priority == 0 && cfg.sfprMode != 1) {
      return false;
    }

    final (sx, sy, dx) = _nbgScroll(n, y);
    final py = sy.shr8;

    if (cfg.bitmap) {
      for (int x = 0; x < w; x++) {
        // the scroll position is an 11-bit signed value
        final bx = (((sx + x * dx).shr8 + 0x400).mask11) - 0x400;
        buf[x] = _bitmapDot(cfg, bx, py);
      }
      return true;
    }

    // same as _cellDot for each dot, with the per-line values hoisted
    final maskW = cfg.mapDotsW - 1;
    final cy = py & (cfg.mapDotsH - 1);
    final rowKey = cy.shr3.shl16;
    final colorMode = cfg.colorMode;
    final craOffset = cfg.craOffset;
    final transparent = cfg.transparentEnabled;
    final ccBit = cfg.ccEnabled ? _ccBit : 0;
    final colors = _colors, cramMask = _cramMask;
    final vr = vram;
    int lastKey = -1;
    int cellDy = 0;
    int cellPri = 0, cellAddr = 0, cellPal = 0, priBits = 0, rowBase = 0, palBase = 0;
    bool cellHf = false;
    final unzoomed = dx == 0x100;
    if (unzoomed && colorMode <= 1) {
      int ux = sx.shr8;
      int x = 0;
      while (x < w) {
        final cx = ux & maskW;
        final sub = cx.mask3;
        final rem = w - x;
        final run = 8 - sub < rem ? 8 - sub : rem;
        final key = rowKey | cx.shr3;
        if (key != lastKey) {
          lastKey = key;
          _setupCell(cfg, cx, cy);
          cellPri = _cellPri;
          cellAddr = _cellAddr;
          cellPal = _cellPalette;
          cellHf = _cellHf;
          cellDy = _cellVf ? 7 - cy.mask3 : cy.mask3;
          priBits = cellPri.shl24 | ccBit;
          if (colorMode == 0) {
            rowBase = cellAddr + (cellDy << 2);
            palBase = craOffset + (cellPal << 4);
          } else {
            rowBase = cellAddr + (cellDy << 3);
            palBase = craOffset + ((cellPal & 0x70) << 4);
          }
        }
        final end = x + run;
        if (cellPri == 0) {
          buf.fillRange(x, end, 0);
        } else if (colorMode == 0) {
          int cdx = cellHf ? 7 - sub : sub;
          final step = cellHf ? -1 : 1;
          for (int i = x; i < end; i++) {
            final b = vr[(rowBase + (cdx >> 1)) & 0x7ffff];
            final d = cdx.bit0 ? b.mask4 : b >> 4;
            buf[i] = d == 0 && transparent
                ? 0
                : priBits | colors[(palBase + d) & cramMask];
            cdx += step;
          }
        } else {
          int cdx = cellHf ? 7 - sub : sub;
          final step = cellHf ? -1 : 1;
          for (int i = x; i < end; i++) {
            final d = vr[(rowBase + cdx) & 0x7ffff];
            buf[i] = d == 0 && transparent
                ? 0
                : priBits | colors[(palBase + d) & cramMask];
            cdx += step;
          }
        }
        ux += run;
        x = end;
      }
      _lastCellKey = lastKey;
      return true;
    }
    int ux = sx.shr8;
    for (int x = 0; x < w; x++) {
      final cx = (unzoomed ? ux++ : (sx + x * dx).shr8) & maskW;
      final key = rowKey | cx.shr3;
      if (key != lastKey) {
        lastKey = key;
        _setupCell(cfg, cx, cy);
        cellPri = _cellPri;
        cellAddr = _cellAddr;
        cellPal = _cellPalette;
        cellHf = _cellHf;
        cellDy = _cellVf ? 7 - cy.mask3 : cy.mask3;
        priBits = cellPri.shl24 | ccBit;
        if (colorMode == 0) {
          rowBase = cellAddr + (cellDy << 2);
          palBase = craOffset + (cellPal << 4);
        } else if (colorMode == 1) {
          rowBase = cellAddr + (cellDy << 3);
          palBase = craOffset + ((cellPal & 0x70) << 4);
        }
      }
      if (cellPri == 0) {
        buf[x] = 0;
        continue;
      }
      final cellDx = cellHf ? 7 - cx.mask3 : cx.mask3;
      if (colorMode == 0) {
        final b = vr[(rowBase + (cellDx >> 1)) & 0x7ffff];
        final d = cellDx.bit0 ? b.mask4 : b >> 4;
        buf[x] = d == 0 && transparent
            ? 0
            : priBits | colors[(palBase + d) & cramMask];
      } else if (colorMode == 1) {
        final d = vr[(rowBase + cellDx) & 0x7ffff];
        buf[x] = d == 0 && transparent
            ? 0
            : priBits | colors[(palBase + d) & cramMask];
      } else {
        buf[x] = _dot(cfg, cellAddr, cellDx, cellDy, 8, cellPal, cellPri);
      }
    }
    _lastCellKey = lastKey;
    return true;
  }

  // ---- dot fetching ----

  // decoded state of the last 8x8 cell
  int _lastCellKey = -1;
  int _cellAddr = 0;
  int _cellPalette = 0;
  int _cellPri = 0;
  bool _cellHf = false, _cellVf = false;

  // pattern name decode results
  int _pnCharAddr = 0;
  int _pnPalette = 0;
  bool _pnHf = false, _pnVf = false;
  bool _pnSpr = false;

  @pragma('vm:unsafe:no-bounds-checks')
  void _decodePattern(_MapCfg cfg, int addr) {
    final pncn = cfg.pncn;
    int charNum;
    if (cfg.pnSize == 4) {
      final w0 = vramData.getUint16BE(addr & 0x7fffc);
      final w1 = vramData.getUint16BE((addr & 0x7fffc) + 2);
      charNum = w1.mask15;
      _pnHf = w0.bit14;
      _pnVf = w0.bit15;
      _pnSpr = w0.bit13;
      _pnPalette = cfg.colorMode == 0 ? w0.mask7 : w0 & 0x70;
    } else {
      final d = vramData.getUint16BE(addr & 0x7fffe);
      _pnSpr = pncn.bit9;
      _pnPalette = cfg.colorMode == 0
          ? d.shr12.mask4 | (pncn & 0xe0).shr1
          : d.shr8 & 0x70;

      if (!pncn.bit14) {
        _pnHf = d.bit10;
        _pnVf = d.bit11;
        charNum = cfg.char16
            ? d.mask10.shl2 | pncn.mask2 | (pncn & 0x1c).shl10
            : d.mask10 | pncn.mask5.shl10;
      } else {
        _pnHf = false;
        _pnVf = false;
        charNum = cfg.char16
            ? d.mask12.shl2 | pncn.mask2 | (pncn & 0x10).shl10
            : d.mask12 | (pncn & 0x1c).shl10;
      }
    }

    _pnCharAddr = charNum.mask14.shl5;
  }

  static const _cellBytes = [32, 64, 128, 128, 256, 256, 256, 256];

  @pragma('vm:prefer-inline')
  int _cellDot(_MapCfg cfg, int x, int y) {
    x &= cfg.mapDotsW - 1;
    y &= cfg.mapDotsH - 1;

    final key = y.shr3.shl16 | x.shr3;
    if (key != _lastCellKey) {
      _lastCellKey = key;
      _setupCell(cfg, x, y);
    }

    if (_cellPri == 0) {
      return 0;
    }

    final dx = _cellHf ? 7 - x.mask3 : x.mask3;
    final dy = _cellVf ? 7 - y.mask3 : y.mask3;
    return _dot(cfg, _cellAddr, dx, dy, 8, _cellPalette, _cellPri);
  }

  @pragma('vm:unsafe:no-bounds-checks')
  void _setupCell(_MapCfg cfg, int x, int y) {
    final planeW = cfg.planeDotsW;
    final planeH = cfg.planeDotsH;
    // a plane is 1 or 2 pages of 512 dots on each axis, so the divisions
    // are shifts of the non-negative coordinates
    final plane = (y >> (8 + cfg.planeH)) * cfg.mapW + (x >> (8 + cfg.planeW));
    final px = x & (planeW - 1);
    final py = y & (planeH - 1);
    final page = py.shr9 * cfg.planeW + px.shr9;
    final cx = px.mask9;
    final cy = py.mask9;

    final patternIndex =
        cfg.char16 ? cy.shr4 * 32 + cx.shr4 : cy.shr3 * 64 + cx.shr3;
    final patternAddr =
        cfg.planeAddr[plane] + page * cfg.pageBytes + patternIndex * cfg.pnSize;

    _decodePattern(cfg, patternAddr);

    int addr = _pnCharAddr;
    if (cfg.char16) {
      // select one of 2x2 cells, flips apply to the whole 16x16 character
      int subX = cx.shr3.mask1;
      int subY = cy.shr3.mask1;
      if (_pnHf) subX ^= 1;
      if (_pnVf) subY ^= 1;
      addr += (subY * 2 + subX) * _cellBytes[cfg.colorMode];
    }

    int pri = cfg.priority;
    if (cfg.sfprMode == 1) {
      pri = _pnSpr ? pri | 1 : pri & ~1;
    }

    _cellAddr = addr;
    _cellPalette = _pnPalette;
    _cellPri = pri;
    _cellHf = _pnHf;
    _cellVf = _pnVf;
  }

  @pragma('vm:prefer-inline')
  int _bitmapDot(_MapCfg cfg, int x, int y) {
    // x is not wrapped: the dot address is linear, so a line scrolled past the right edge
    // continues in the next row (games pack a narrow picture and re-align it by line scroll)
    y &= cfg.bitmapH - 1;
    return _dot(cfg, cfg.bitmapAddr, x, y, cfg.bitmapW, cfg.bitmapPalette.shl4,
        cfg.priority);
  }

  /// fetches a dot from character / bitmap data at (x, y), returns packed pixel
  @pragma('vm:prefer-inline')
  int _dot(
      _MapCfg cfg, int base, int x, int y, int stride, int palette, int pri) {
    int color;
    switch (cfg.colorMode) {
      case 0:
        final b = vram[(base + (y * stride + x).shr1) & 0x7ffff];
        final d = x.bit0 ? b.mask4 : b.shr4;
        if (d == 0 && cfg.transparentEnabled) return 0;
        color = _color(cfg.craOffset + palette * 16 + d);
      case 1:
        final d = vram[(base + y * stride + x) & 0x7ffff];
        if (d == 0 && cfg.transparentEnabled) return 0;
        color = _color(cfg.craOffset + (palette & 0x70) * 16 + d);
      case 2:
        final d =
            vramData.getUint16BE((base + (y * stride + x) * 2) & 0x7fffe).mask11;
        if (d == 0 && cfg.transparentEnabled) return 0;
        color = _color(cfg.craOffset + d);
      case 3:
        final d = vramData.getUint16BE((base + (y * stride + x) * 2) & 0x7fffe);
        if (!d.bit15 && cfg.transparentEnabled) return 0;
        color = _rgb555(d);
      default:
        final d = vramData.getUint32BE((base + (y * stride + x) * 4) & 0x7fffc);
        if (!d.bit31 && cfg.transparentEnabled) return 0;
        color = d.mask24;
    }

    return pri.shl24 | (cfg.ccEnabled ? _ccBit : 0) | color;
  }

  // ---- sprite ----

  final _sprPri = Int32List(8);
  final _sprRatio = Int32List(8);

  /// renders the sprite layer, returns false when nothing can be displayed
  bool _renderSprite(int y, int w, Int32List buf) {
    final spctl = reg(0xe0);
    final type = spctl.mask4;
    final rgbMixed = spctl.bit5;
    final ccCond = spctl.shr12.mask2;
    final ccNum = spctl.shr8.mask3;
    final ccEnabled = reg(0xec).bit6;
    final craOffset = reg(0xe6).shr4.mask3.shl8;

    int anyPri = 0;
    for (int i = 0; i < 8; i++) {
      _sprPri[i] = (reg(0xf0 + i.shr1 * 2) >> (i.bit0 ? 8 : 0)).mask3;
      _sprRatio[i] = (reg(0x100 + i.shr1 * 2) >> (i.bit0 ? 8 : 0)).mask5;
      anyPri |= _sprPri[i];
    }
    if (anyPri == 0) {
      return false;
    }

    final fb = vdp1.displayFb;
    const fbWidth = Vdp1.fbWidth;
    final hiRes = w >= 640;

    // the frame buffer holds one field in double-density interlace
    if (doubleDensity) {
      y >>= 1;
    }

    if (y >= Vdp1.fbHeight) {
      buf.fillRange(0, w, 0);
      return true;
    }

    final rowBase = y * fbWidth;
    final rgbPri = _sprPri[0];
    final rgbCc = ccEnabled && _spriteCc(ccCond, ccNum, rgbPri, true);

    final eightBit = vdp1.eightBit;
    for (int x = 0; x < w; x++) {
      final int d;
      if (eightBit) {
        // one 8-bit pixel of the frame buffer to each dot, also in hi-res
        final word = fb[rowBase + (x.shr1 & (fbWidth - 1))];
        d = x.bit0 ? word.mask8 : word.shr8;
      } else {
        final fx = hiRes ? x.shr1 : x;
        d = fb[rowBase + (fx & (fbWidth - 1))];
      }

      if (d == 0) {
        buf[x] = 0;
        continue;
      }

      if (rgbMixed && d.bit15) {
        // RGB direct color
        _spriteRatio[x] = _sprRatio[0];
        buf[x] =
            rgbPri == 0 ? 0 : rgbPri.shl24 | (rgbCc ? _ccBit : 0) | _rgb555(d);
        continue;
      }

      int prIndex = 0, ccIndex = 0, dc = 0;
      switch (type) {
        case 0:
          prIndex = d.shr14.mask2;
          ccIndex = d.shr11.mask3;
          dc = d.mask11;
        case 1:
          prIndex = d.shr13.mask3;
          ccIndex = d.shr11.mask2;
          dc = d.mask11;
        case 2:
          prIndex = d.shr14.mask1;
          ccIndex = d.shr11.mask3;
          dc = d.mask11;
        case 3:
          prIndex = d.shr13.mask2;
          ccIndex = d.shr11.mask2;
          dc = d.mask11;
        case 4:
          prIndex = d.shr13.mask2;
          ccIndex = d.shr10.mask3;
          dc = d.mask10;
        case 5:
          prIndex = d.shr12.mask3;
          ccIndex = d.shr11.mask1;
          dc = d.mask11;
        case 6:
          prIndex = d.shr12.mask3;
          ccIndex = d.shr10.mask2;
          dc = d.mask10;
        case 7:
          prIndex = d.shr12.mask3;
          ccIndex = d.shr9.mask3;
          dc = d.mask9;
        case 8:
          prIndex = d.shr7.mask1;
          dc = d.mask7;
        case 9:
          prIndex = d.shr7.mask1;
          ccIndex = d.shr6.mask1;
          dc = d.mask6;
        case 10:
          prIndex = d.shr6.mask2;
          dc = d.mask6;
        case 11:
          ccIndex = d.shr6.mask2;
          dc = d.mask6;
        case 12:
          prIndex = d.shr7.mask1;
          dc = d.mask8;
        case 13:
          prIndex = d.shr7.mask1;
          ccIndex = d.shr6.mask1;
          dc = d.mask8;
        case 14:
          prIndex = d.shr6.mask2;
          dc = d.mask8;
        default:
          ccIndex = d.shr6.mask2;
          dc = d.mask8;
      }

      if (type >= 8 && d.mask8 == 0) {
        buf[x] = 0;
        continue;
      }

      final pri = _sprPri[prIndex];
      if (pri == 0) {
        buf[x] = 0;
        continue;
      }

      final cc = ccEnabled && _spriteCc(ccCond, ccNum, pri, d.bit15);
      _spriteRatio[x] = _sprRatio[ccIndex];
      buf[x] = pri.shl24 | (cc ? _ccBit : 0) | _color(craOffset + dc);
    }
    return true;
  }

  static bool _spriteCc(int cond, int num, int pri, bool msb) => switch (cond) {
        0 => pri <= num,
        1 => pri == num,
        2 => pri >= num,
        _ => msb,
      };

  // ---- composition ----

  int _backColor(int y) {
    final bktau = reg(0xac);
    int addr = (bktau.mask3.shl16 | reg(0xae)).shl1;
    if (bktau.bit15) {
      addr += y * 2;
    }
    return _rgb555(vramData.getUint16BE(addr & 0x7fffe));
  }

  static const _layerOffsetBits = [0x40, 0x10, 0x01, 0x02, 0x04, 0x08];
  static const _layerRatioRegs = [0, 0x10c, 0x108, 0x108, 0x10a, 0x10a];
  static const _layerRatioShift = [0, 0, 0, 8, 0, 8];

  // color offset per layer (index 6: back screen), 0x7fffffff: disabled
  final _offR = Int32List(7), _offG = Int32List(7), _offB = Int32List(7);
  final _offOn = List<bool>.filled(7, false);
  final _ratios = Int32List(6);

  bool _anyOffset = false;

  void _setupOffsets() {
    final en = reg(0x110);
    final sel = reg(0x112);
    var any = false;
    for (int l = 0; l < 7; l++) {
      final bit = l == 6 ? 0x20 : _layerOffsetBits[l];
      final on = en & bit != 0;
      _offOn[l] = on;
      if (on) {
        any = true;
        final base = sel & bit != 0 ? 0x11a : 0x114;
        _offR[l] = reg(base).rel9;
        _offG[l] = reg(base + 2).rel9;
        _offB[l] = reg(base + 4).rel9;
      }
    }
    _anyOffset = any;
    for (int l = 1; l < 6; l++) {
      _ratios[l] = (reg(_layerRatioRegs[l]) >> _layerRatioShift[l]).mask5;
    }
  }

  @pragma('vm:prefer-inline')
  int _offset(int l, int c) {
    if (!_offOn[l]) return c;
    int r = c.mask8 + _offR[l];
    int g = c.shr8.mask8 + _offG[l];
    int b = c.shr16.mask8 + _offB[l];
    r = r < 0 ? 0 : (r > 255 ? 255 : r);
    g = g < 0 ? 0 : (g > 255 ? 255 : g);
    b = b < 0 ? 0 : (b > 255 ? 255 : b);
    return b.shl16 | g.shl8 | r;
  }

  @pragma('vm:unsafe:no-bounds-checks')
  void _compose(int y, int w, int out) {
    _setupOffsets();
    final hasOff = _anyOffset;
    final back = hasOff ? _offset(6, _backColor(y)) : _backColor(y);
    final additive = reg(0xec).bit8;
    final fbuf = _out;
    final n = _activeCount;

    if (n == 0) {
      fbuf.fillRange(out, out + w, 0xff000000 | back);
      return;
    }

    final active = _active;
    final bufs = _activeBufs;
    for (int i = 0; i < n; i++) {
      bufs[i] = _lines[active[i]];
    }
    final sprRatio = _spriteRatio, ratios = _ratios;

    if (n <= 5 && !hasOff) {
      final b0 = bufs[0], l0 = active[0];
      final b1 = n > 1 ? bufs[1] : null, l1 = n > 1 ? active[1] : -1;
      final b2 = n > 2 ? bufs[2] : null, l2 = n > 2 ? active[2] : -1;
      final b3 = n > 3 ? bufs[3] : null, l3 = n > 3 ? active[3] : -1;
      final b4 = n > 4 ? bufs[4] : null, l4 = n > 4 ? active[4] : -1;
      for (int x = 0; x < w; x++) {
        int top = -1, topPri = 0, topPixel = 0;
        int second = -1, secondPri = 0, secondPixel = 0;

        final p0 = b0[x];
        if (p0 != 0) {
          top = l0;
          topPri = (p0 >> 24).mask3;
          topPixel = p0;
        }
        if (b1 != null) {
          final p1 = b1[x];
          if (p1 != 0) {
            final pri = (p1 >> 24).mask3;
            if (pri > topPri) {
              second = top;
              secondPri = topPri;
              secondPixel = topPixel;
              top = l1;
              topPri = pri;
              topPixel = p1;
            } else if (pri > secondPri) {
              second = l1;
              secondPri = pri;
              secondPixel = p1;
            }
          }
          if (b2 != null) {
            final p2 = b2[x];
            if (p2 != 0) {
              final pri = (p2 >> 24).mask3;
              if (pri > topPri) {
                second = top;
                secondPri = topPri;
                secondPixel = topPixel;
                top = l2;
                topPri = pri;
                topPixel = p2;
              } else if (pri > secondPri) {
                second = l2;
                secondPri = pri;
                secondPixel = p2;
              }
            }
            if (b3 != null) {
              final p3 = b3[x];
              if (p3 != 0) {
                final pri = (p3 >> 24).mask3;
                if (pri > topPri) {
                  second = top;
                  secondPri = topPri;
                  secondPixel = topPixel;
                  top = l3;
                  topPri = pri;
                  topPixel = p3;
                } else if (pri > secondPri) {
                  second = l3;
                  secondPri = pri;
                  secondPixel = p3;
                }
              }
              if (b4 != null) {
                final p4 = b4[x];
                if (p4 != 0) {
                  final pri = (p4 >> 24).mask3;
                  if (pri > topPri) {
                    second = top;
                    secondPri = topPri;
                    secondPixel = topPixel;
                    top = l4;
                    topPri = pri;
                    topPixel = p4;
                  } else if (pri > secondPri) {
                    second = l4;
                    secondPri = pri;
                    secondPixel = p4;
                  }
                }
              }
            }
          }
        }

        int color;
        if (top < 0) {
          color = back;
        } else {
          color = topPixel.mask24;
          if (topPixel & _ccBit != 0) {
            final under = second < 0 ? back : (secondPixel.mask24);
            color = additive
                ? _add(color, under)
                : _blend(
                    color, under, top == _layerSprite ? sprRatio[x] : ratios[top]);
          }
        }
        fbuf[out + x] = 0xff000000 | color;
      }
      return;
    }

    for (int x = 0; x < w; x++) {
      int top = -1, topPri = 0, topPixel = 0;
      int second = -1, secondPri = 0, secondPixel = 0;

      for (int i = 0; i < n; i++) {
        final p = bufs[i][x];
        if (p == 0) continue;
        final pri = (p >> 24).mask3;
        if (pri > topPri) {
          second = top;
          secondPri = topPri;
          secondPixel = topPixel;
          top = active[i];
          topPri = pri;
          topPixel = p;
        } else if (pri > secondPri) {
          second = active[i];
          secondPri = pri;
          secondPixel = p;
        }
      }

      int color;
      if (top < 0) {
        color = back;
      } else {
        color = hasOff ? _offset(top, topPixel.mask24) : (topPixel.mask24);

        if (topPixel & _ccBit != 0) {
          final under = second < 0
              ? back
              : (hasOff
                  ? _offset(second, secondPixel.mask24)
                  : (secondPixel.mask24));
          color = additive
              ? _add(color, under)
              : _blend(color, under,
                  top == _layerSprite ? sprRatio[x] : ratios[top]);
        }
      }

      fbuf[out + x] = 0xff000000 | color;
    }
  }

  static int _add(int a, int b) {
    int r = a.mask8 + b.mask8;
    int g = a.shr8.mask8 + b.shr8.mask8;
    int bl = a.shr16.mask8 + b.shr16.mask8;
    if (r > 255) r = 255;
    if (g > 255) g = 255;
    if (bl > 255) bl = 255;
    return bl.shl16 | g.shl8 | r;
  }

  // ratio 0: top only, 31: almost bottom only
  static int _blend(int a, int b, int ratio) {
    final ta = 32 - ratio;
    final tb = ratio;
    final r = (a.mask8 * ta + b.mask8 * tb).shr5;
    final g = (a.shr8.mask8 * ta + b.shr8.mask8 * tb).shr5;
    final bl = (a.shr16.mask8 * ta + b.shr16.mask8 * tb).shr5;
    return bl.shl16 | g.shl8 | r;
  }

  String dump() {
    final r = List.generate(
        8, (i) => regs.sublist(i * 16, i * 16 + 16).map((e) => e.x4).join(" "));
    return "vdp2: line:$line ${width}x$height\n${r.join("\n")}";
  }
}
