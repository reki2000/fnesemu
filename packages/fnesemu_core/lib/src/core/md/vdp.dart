// import '../../util/debug.dart';
import 'dart:math';
import 'dart:typed_data';

import '../../field_output.dart' show FieldProducer, createFieldOutput;
import '../../types.dart';
import '../../util/int.dart';
import '../../util/state.dart';
import 'bus_m68.dart';
import 'bus_z80.dart';
import 'vdp_renderer.dart';

// final _log = DebugLog('md.vdp');

class Vdp {
  /// [video] is the output of the picture, or a new one.
  Vdp({FieldProducer? video})
      : _video = video ?? createFieldOutput(fill: 0).producer {
    _buffer = _video.configureRaw(256, 224, 320, 224, length: 320 * 224);
    scanBuffer = _buffer;
  }

  final FieldProducer _video;

  late BusM68 bus;
  late BusZ80 busZ80;

  final vram = Uint8List(0x10000);
  final cram = List<int>.filled(0x40, 0); // bbbgggrrr
  final vsram = List<int>.filled(0x40, 0);

  int ram = 0; // 0:vram, 1:cram, 2:vsram
  static const ramVram = 0;
  static const ramCram = 1;
  static const ramVsram = 2;

  int ramSize = 0;

  List<int> reg = List<int>.filled(32, 0);

  bool get enableHInt => reg[0].bit4;
  bool get enableDisplay => reg[1].bit6;
  bool get enableVInt => reg[1].bit5;
  bool get enableDma => reg[1].bit4;

  bool get vScr2Cell => reg[11].bit2;
  int get vScrMode => reg[11].mask2;

  int status = 0x200; // 0x02xx means fifo is always empty
  static const bitVblankInt = 0x80;
  static const bitSpriteOverflow = 0x40;
  static const bitSpriteCollision = 0x20;
  static const bitOddFrame = 0x10;
  static const bitVBlank = 0x08;
  static const bitHBlank = 0x04;
  static const bitDmaRunning = 0x02;

  set vBlank(bool value) => value ? status |= bitVBlank : status &= ~bitVBlank;
  bool get vBlank => status & bitVBlank != 0;

  set hBlank(bool value) => value ? status |= bitHBlank : status &= ~bitHBlank;
  bool get hBlank => status & bitHBlank != 0;

  set oddFrame(bool value) =>
      value ? status |= bitOddFrame : status &= ~bitOddFrame;
  bool get oddFrame => status & bitOddFrame != 0;

  set spriteOverflow(bool value) =>
      value ? status |= bitSpriteOverflow : status &= ~bitSpriteOverflow;
  bool get spriteOverflow => status & bitSpriteOverflow != 0;

  // rendering

  bool trackOpacity = false;
  Uint8List? _opaque;
  Uint8List get opaque => _opaque ??= Uint8List(320 * outputHeight);

  // The list of the raw picture, which is 320 pixels for each row of the
  // output whatever the width, so the pixels after the rows stay. The rows
  // are [width] apart.
  late Uint32List _buffer;
  // the geometry that the output was configured for
  int _rawWidth = 256, _rawHeight = 224;

  // the scan of the field under way, and where its rows go
  bool _scanOpen = false, _scanInterlaced = false;
  late Uint32List scanBuffer;
  int _outBase = 0, _outStride = 0;

  /// The linear picture, rows [width] apart, that the 32X expansion composes
  /// its own pixels with; its rows are written directly, never filtered.
  Uint32List get linearBuffer => _buffer;

  ImageBuffer get imageBuffer => _video.picture!;

  bool h32 = true;
  bool ntsc = true; // false: pal
  bool pal30 = false;
  int interlaceMode = 0;

  bool get isInterlaced => interlaceMode == 3;

  /// Only the double-density mode (3) shows other lines in the two fields and
  /// has the rows of a field. Mode 1 only offsets the sync by half a line: it
  /// scans as mode 0 does, as a progressive picture.
  bool get interlacedOutput => interlaceMode == 3;
  int get outputHeight => height * (interlacedOutput ? 2 : 1);

  // A state of an earlier version has the picture of the mode 1 at the double
  // height. It stays the picture, and the rows of the next complete field
  // from the first one are drawn aside and take its place when the field is
  // done. [_handoff] is where they are drawn; [_handoffTop] tells that the
  // field under way began at its first row.
  bool _pendingHandoff = false, _handoffTop = false;
  Uint32List _handoff = Uint32List(0);

  // the display has the geometry of the picture of the state: the mode 1 at
  // the width that it was saved, without the opacity of the 32X
  bool get _keepsHandoff =>
      interlaceMode == 1 && width == _rawWidth && !trackOpacity;

  /// Gives the output the geometry of the display mode, at once: a list of
  /// another length is a new one of zeros, and one of the same length keeps
  /// its pixels, as the rows of the new width.
  void resizeOutput({bool clear = false, bool force = false}) {
    if (_pendingHandoff) {
      // the picture of the state stays while the display keeps its geometry;
      // another mode or width ends it at once, so that a state never has the
      // registers of one geometry and the picture of the other
      if (!clear && !force && _keepsHandoff) return;
      _pendingHandoff = false;
      _handoffTop = false;
    }
    final h = outputHeight;
    if (!clear && !force && width == _rawWidth && h == _rawHeight) return;
    final length = 320 * h;
    if (_buffer.length != length) _opaque = null;
    _scanOpen = false;
    _rawWidth = width;
    _rawHeight = h;
    _buffer = _video.configureRaw(width, h, 320, height,
        clear: clear, length: length);
  }

  // Starts the scan of the field when no scan is under way, or when the
  // kind of it changes. The 32X expansion needs the rows where they are in
  // the linear picture, so its scan is a progressive one.
  void beginLineScan(int y) {
    if (_pendingHandoff) {
      if (y == 0) _handoffTop = true;
      if (_handoff.length != 320 * height) {
        _handoff = Uint32List(320 * height);
      }
      scanBuffer = _handoff;
      _outBase = 0;
      _outStride = width;
      _scanInterlaced = false;
      return;
    }
    final interlaced = interlacedOutput && !trackOpacity;
    if (_scanOpen && _scanInterlaced != interlaced) {
      _video.abandonScan();
      _scanOpen = false;
    }
    if (_scanOpen) return;
    final target = _video.beginScan(
        interlaced: interlaced, parity: oddFrame ? 1 : 0, firstRow: y);
    scanBuffer = target.buffer;
    _outBase = target.offset;
    _outStride = target.stride;
    _scanInterlaced = interlaced;
    _scanOpen = true;
  }

  // The field drawn aside is the picture: the output takes the shape of the
  // display mode and the rows are scanned into it as one complete field.
  void _handOff() {
    _pendingHandoff = false;
    resizeOutput(force: true);
    final target =
        _video.beginScan(interlaced: false, parity: oddFrame ? 1 : 0);
    for (var k = 0; k < height; k++) {
      target.buffer.setRange(target.offset + k * target.stride,
          target.offset + k * target.stride + width, _handoff, k * width);
    }
    _video.scanRows(height);
    _video.endScan();
  }

  // the row of the output that the line [y] is written to, as the index of
  // its first pixel
  int lineIndex(int y) => _pendingHandoff
      ? y * width
      : _scanInterlaced
      ? _outBase + y * _outStride
      : _outBase + (interlacedOutput ? y * 2 + (oddFrame ? 1 : 0) : y) * width;

  // the line [y] is written
  void endLineScan(int y) {
    if (_pendingHandoff) {
      if (y == height - 1) {
        final top = _handoffTop;
        _handoffTop = false;
        if (top) _handOff();
      }
      return;
    }
    _video.scanRows(y + 1);
    if (y == height - 1) {
      _scanOpen = false;
      _video.endScan();
    }
  }

  // work buffers of the line renderer
  final line = VdpLineState();

  int width = 256; // h32: 256, h40: 320
  static const height = 224; // ntsc 224, pal: 224, pal30: 240
  static const retrace = 38; // ntsc 38, pal: 98, pal30: 82

  int vCounter = 0;
  int hCounter = 0;

  int hIntCounter = 0;

  /// Saves memories, registers, access and DMA state, counters, the line
  /// renderer state and the current output, in place.
  void saveState(StateWriter w) {
    w.section('md-vdp');
    w.bytes(vram);
    w.ints(cram);
    w.ints(vsram);
    w.ints(reg);
    w.ints([
      ram, ramSize, status, interlaceMode, width, vCounter, hCounter, //
      hIntCounter, _ctrl, _addr, _dmaMode, _dmaSrc, _dmaLength, _dmaFillValue
    ]);
    for (final b in [h32, ntsc, pal30, _is1st, trackOpacity, _opaque != null]) {
      w.boolean(b);
    }
    // the picture, then the pixels after it in the allocation that it may not
    // reach (a filtered picture is exactly its rows)
    final shown = _video.picture!.buffer;
    if (shown.length == _buffer.length) {
      w.ints(shown);
    } else {
      w.ints(Uint32List.fromList(_buffer)..setRange(0, shown.length, shown));
    }
    if (_opaque case final opaque?) w.bytes(opaque);
    line.saveState(w);
  }

  void loadState(StateReader s) {
    s.section('md-vdp');
    s.bytesInto(vram);
    s.intsInto(cram);
    s.intsInto(vsram);
    s.intsInto(reg);
    final v = s.fields(14, 'md vdp');
    ram = v[0];
    ramSize = v[1];
    status = v[2];
    interlaceMode = v[3];
    width = v[4];
    vCounter = v[5];
    hCounter = v[6];
    hIntCounter = v[7];
    _ctrl = v[8];
    _addr = v[9];
    _dmaMode = v[10];
    _dmaSrc = v[11];
    _dmaLength = v[12];
    _dmaFillValue = v[13];
    h32 = s.boolean();
    ntsc = s.boolean();
    pal30 = s.boolean();
    _is1st = s.boolean();
    trackOpacity = s.boolean();
    final hasOpaque = s.boolean();
    // The picture is as long as it was saved: the rows are the length over
    // 320 (the 320 wide allocation, whatever the width). A state of the mode 1
    // from before it was progressive has twice the lines of its mode.
    final saved = s.ints();
    final rows = saved.length ~/ 320;
    final legacyTall = rows == height * 2 && interlaceMode == 1;
    if (saved.length != 320 * rows || (rows != outputHeight && !legacyTall)) {
      throw StateMismatch(
          'array of ${saved.length} values, expected ${320 * outputHeight}');
    }
    _pendingHandoff = false;
    _scanOpen = false;
    _rawWidth = width;
    _rawHeight = rows;
    _buffer = _video.configureRaw(width, rows, 320, height,
        clear: true, length: 320 * rows);
    _buffer.setAll(0, saved);
    if (hasOpaque) {
      final bytes = s.bytes();
      if (bytes.length != 320 * rows) {
        throw StateMismatch(
            'array of ${bytes.length} bytes, expected ${320 * rows}');
      }
      _opaque = Uint8List.fromList(bytes);
    } else {
      _opaque = null;
    }
    // the picture of the old shape stays until a complete field replaces it
    _pendingHandoff = legacyTall && !trackOpacity;
    _handoffTop = false;
    line.loadState(s);
  }

  // reset
  void reset() {
    final rand = Random();
    // vram.fillRange(0, vram.length, 0);
    vram.setRange(0, vram.length,
        Iterable.generate(0x10000, (i) => rand.nextInt(0x10000)));
    cram.setRange(
        0, cram.length, Iterable.generate(0x10000, (i) => rand.nextInt(0x200)));
    vsram.fillRange(0, vsram.length, 0);

    reg.fillRange(0, reg.length, 0);

    _is1st = true;
    _pendingHandoff = false;
    _ctrl = 0;
    _addr = 0;

    status = 0x200;

    h32 = true;
    width = 256;
    interlaceMode = 0;
    // the output is new and black
    resizeOutput(clear: true);
    _buffer.fillRange(0, _buffer.length, 0xff000000);

    vCounter = 0;
    trackOpacity = false;
    _opaque?.fillRange(0, _opaque!.length, 0);
    hCounter = 0;
    hIntCounter = 0;

    _dmaMode = _dmaModeNone;
    _dmaSrc = 0;
    _dmaLength = 0;
    _dmaFillValue = 0;
  }

  // i/o
  int read16(int addr) {
    final port = addr & 0x0c;
    if (port == 0x00) {
      return data;
    } else if (port == 0x04) {
      final val = status;
      status &= ~bitVblankInt;
      _is1st = true; // reading status cancels the pending 2nd control word
      return val;
    } else if (port == 0x08) {
      // _log.debugc(() =>
      //     "vdp hv couter read: ${vCounter.x4} ${hCounter.x4} pc:${bus.cpu.pc.x6}");
      return vCounter.shl8 | hCounter.shr1;
    }
    return 0;
  }

  void write16(int addr, int value) {
    final port = addr & 0x0c;
    if (port == 0x00) {
      if (enableDma && _dmaMode == _dmaModeFill) {
        _dmaFillValue = value;
        startDma();
      } else {
        data = value; // data
      }
    } else if (port == 0x04) {
      ctrl = value; // ctrl
    }
  }

  // ram access
  int _ctrl = 0;
  bool _is1st = true;
  int _addr = 0;

  // dma
  int _dmaMode = _dmaModeNone; // 0:none, 1:mem2vram, 2:fill, 3:vram2vram
  static const _dmaModeNone = 0;
  static const _dmaModeM2V = 1;
  static const _dmaModeFill = 2;
  static const _dmaModeV2V = 3;

  int _dmaSrc = 0;
  int _dmaLength = 0;
  int _dmaFillValue = 0;

  bool get isDmaRunning => _dmaLength > 0;

  void startDma() {
    _dmaLength = reg[0x13] | reg[0x14].shl8;

    if (_dmaLength == 0) {
      _dmaLength = 0x10000;
    }

    // _log.debugc(() =>
    //     "start dma: len:${_dmaLength.x6} src:${_dmaSrc.x6} mode:$_dmaMode pc:${bus.cpu.pc.x6}");
    status |= bitDmaRunning;
  }

  /// md cdrom Word RAM is read one word late by DMA: each transfer gets the
  /// word before the source address (software adds 2 to the source)
  int get _dmaReadAddress =>
      bus.cdrom != null && _dmaSrc >= 0x200000 && _dmaSrc < 0x240000
          ? _dmaSrc - 2
          : _dmaSrc;

  void execDma(int count) {
    while (count > 0 && _dmaLength > 0) {
      if (_dmaMode == _dmaModeV2V) {
        // vram copy is done byte by byte
        vram[postInc()] = vram[_dmaSrc];
        _dmaSrc = _dmaSrc.inc.mask16;
      } else {
        data = _dmaMode == _dmaModeM2V
            ? bus.read16(_dmaReadAddress)
            : _dmaFillValue;
        _dmaSrc += 2;
      }

      _dmaLength--;
      count--;
    }

    if (_dmaLength <= 0) {
      _dmaMode = _dmaModeNone;
      _dmaSrc = 0;
      _dmaFillValue = 0;
      _dmaLength = 0;
      status &= ~bitDmaRunning;
      // _log.debugc(() =>
      //     "end dma: len:${_dmaLength.x4} src:${_dmaSrc.x4} mode:$_dmaMode pc:${bus.cpu.pc.x6}");
    }
  }

  set ctrl(int value) {
    // _log.debugc(() =>
    //     "ctrl=${value.x4} ram:${ram == 0 ? "v" : ram == 1 ? "c" : "vs"} is1st:$_is1st");
    if (value & 0xe000 == 0x8000) {
      final regNo = value.shr8.mask5;
      reg[regNo] = value.mask8;

      switch (regNo) {
        case 12:
          h32 = value & 0x81 != 0x81;
          width = h32 ? 256 : 320;
          final wasInterlaced = isInterlaced;
          interlaceMode = value.shr1.mask2;
          // the double lines of mode 3 change what the lines show, whatever
          // the shape of the output: the field under way ends raw
          resizeOutput(force: wasInterlaced != isInterlaced);
        case 0x17:
          if (!reg[0x17].bit7) {
            _dmaMode = _dmaModeM2V;
          } else if (!reg[0x17].bit6) {
            _dmaMode = _dmaModeFill;
          } else {
            _dmaMode = _dmaModeV2V;
          }
        // case 0x0a:
        //   _log.debugc(() =>
        //       "vdp[0x0a]:${value.x2} ${bus.cpu.clocks} ${bus.cpu.pc.x6} vcounter:${vCounter.x4}"); // debug
      }

      _is1st = true;
      return;
    }

    if (_is1st) {
      _ctrl = value;
      _is1st = false;
      return;
    }

    _is1st = true;

    _addr = value.shl14 & 0xc000 | _ctrl.mask14;
    final cd = value.shr2 & 0x3c | _ctrl.shr14.mask2;

    switch (cd.mask4) {
      case 0x00:
      case 0x01:
        ram = ramVram;
        ramSize = vram.length;
      case 0x03:
      case 0x08:
        ram = ramCram;
        ramSize = 128;
        _addr &= 0x7f;
      case 0x05:
      case 0x04:
        ram = ramVsram;
        ramSize = 80;
        _addr &= 0x7f;
      // default:
      //   _log.debugc(() => "ignored access cd=${cd.x2} addr=${_addr.x4}");
    }

    if (enableDma && cd.bit5 && _dmaMode == _dmaModeM2V) {
      _dmaSrc = (reg[0x15] | reg[0x16].shl8 | reg[0x17].mask7.shl16).shl1;
      startDma();
      execDma(0x10000);
    } else if (enableDma && cd & 0x30 == 0x30 && _dmaMode == _dmaModeV2V) {
      _dmaSrc = reg[0x15] | reg[0x16].shl8; // byte address in vram
      startDma();
      //execDma(0x10000); // workaround
    }
  }

  // the CRAM and VSRAM addresses wrap at 64 words
  int get data => ram == ramVram
      ? vram[_addr].shl8 | vram[postInc(1)]
      : ram == ramCram
          ? encodeCram(cram[postInc().shr1 & 0x3f])
          : vsram[postInc().shr1 & 0x3f];

  set data(int value) {
    // _log.debugc(() =>
    //     "${ram == 0 ? "v" : ram == 1 ? "c" : "vs"}ram[${_addr.x4}] = ${value.x4} pc:${bus.cpu.pc.x6}");
    if (ram == ramVram) {
      // if (_addr == 0xc350) {
      //   _log.debugc(() =>
      //       "debug: v:${value.x4} ${dump()} pc:${bus.cpu.pc}"); // debug
      // }
      vram[_addr] = value.shr8;
      vram[postInc(1)] = value.mask8;
    } else if (ram == ramCram) {
      cram[postInc().shr1 & 0x3f] =
          value.shr3 & 0x1c0 | value.shr2 & 0x038 | value.shr1.mask3;
    } else {
      vsram[postInc().shr1 & 0x3f] = value;
    }
  }

  int encodeCram(int val) =>
      val.shl3 & 0xe00 | val.shl2 & 0x0e0 | val.shl1 & 0x00e;

  int postInc([int offset = 0]) {
    final ret = _addr + offset;
    _addr += reg[0x0f];
    if (_addr >= ramSize) {
      _addr -= ramSize;
    }
    return ret.mask16;
  }

  // debug

  String dump() {
    final regStr = [0, 4, 8, 12, 16, 20]
        .map((i) => reg.sublist(i, i + 4).map((e) => e.x2).join(" "))
        .join("  ");

    final bgSizeH = ["32", "64", "--", "128"][reg[16].mask2];
    final bgSizeV = ["32", "64", "--", "128"][reg[16].shr4.mask2];
    final nameA = reg[2].shl10 & 0xe000;
    final nameB = reg[4].shl13 & 0xe000;
    final win = reg[3].shl10 & 0xf800;
    final spr = reg[5].shl9 & 0xfc00;

    final hScrMode = ["f", "-", "8", "1"][reg[11].mask2];
    final vScrMode = reg[11].bit2 ? "16  " : vsram[0].x4;

    final dma =
        "dma:${enableDma ? "*" : "-"}${status & bitDmaRunning != 0 ? "r" : "-"} ${_dmaLength.x4}";

    final s =
        "${h32 ? "h32" : "h40"} ${bgSizeH}x$bgSizeV im:$interlaceMode a:${nameA.x4} b:${nameB.x4} w:${win.x4} s:${spr.x4} h:$hScrMode v:$vScrMode ${hIntCounter.x2}";

    return "vdp:$regStr\n  s:${status.x4} $s $dma";
  }
}
