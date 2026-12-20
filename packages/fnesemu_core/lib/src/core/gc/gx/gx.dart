import 'dart:typed_data';

import '../../../util/int.dart';
import '../../../util/state.dart';
import '../bus.dart';
import '../io/pi.dart';
import 'efb.dart';
import 'fifo.dart';
import 'fog.dart';
import 'pe.dart';
import 'raster.dart';
import 'setup.dart';
import 'sink.dart';
import 'tev.dart';
import 'texture.dart';
import 'vertex.dart';
import 'xf.dart';
import '../../../util/bytedata.dart';

/// The graphics processor of the Flipper: the command processor ([cp]),
/// the write-gather pipe ([pipeWrite]), the vertex loader, the transform
/// unit, the setup, the BP registers and the pixel engine ([pe]).
///
/// The front end (this class with [GcFifo], [GcVertexLoader], [GcXf] and
/// [GcSetup]) produces screen-space triangles and immutable
/// [GxDrawState]s and hands them, with the EFB copies, clears, peeks and
/// pokes, to a [GxRasterSink] in command order. [raster] is the CPU
/// renderer that is the sink by default.
class GcGx {
  final GcBus bus;
  final GcPi pi;

  /// Counts what is not implemented, by name, so the core keeps running.
  final unimplemented = <String, int>{};

  /// The command processor registers at 0x0c000000.
  final GcCp cp = GcCp();

  /// The pixel engine registers at 0x0c001000.
  final GcPe pe;

  final ByteData ramData;
  late final GcFifo fifo = GcFifo(this, bus, pi, cp);
  late final GcVertexLoader loader = GcVertexLoader(bus.ram, unimplemented);
  late final GcXf xf = GcXf(unimplemented);
  late final GcTextureRegs textures = GcTextureRegs(bus.ram);
  final tev = GcTevRegs();
  late final GcSetup setup = GcSetup(xf)..onFull = _flush;
  late final GcRaster raster =
      GcRaster(bus.ram, textures.tlutMemory, unimplemented);

  /// The renderer the draws, copies and EFB accesses go to.
  late GxRasterSink sink = raster;

  /// Makes the guest RAM bytes [from, to) hold what the EFB copies so far
  /// wrote there. A renderer may deliver an XFB copy late (see
  /// [GxComputeSink.deferXfb]); the VI calls this for the lines it scans,
  /// and a saved state for the whole RAM.
  void syncRam([int from = 0, int to = 0x1800000]) => sink.syncRam(from, to);

  /// The BP registers (24 bits each).
  final bp = Uint32List(256);
  int _bpMask = 0xffffff;

  GxDrawState? _state;
  int _stateId = 0, _xfGeneration = -1;

  final _raw = GcRawVertex();
  final _verts = Float64List(4 * GxVertex.stride);

  GcGx(this.bus, this.pi)
      : pe = GcPe(pi),
        ramData = bus.ram.buffer
            .asByteData(bus.ram.offsetInBytes, bus.ram.lengthInBytes) {
    reset();
  }

  void reset() {
    cp.reset();
    pe.reset();
    fifo.reset();
    loader.reset();
    xf.reset();
    textures.reset();
    tev.reset();
    raster.reset();
    if (!identical(sink, raster)) sink.reset();
    unimplemented.clear();
    bp.fillRange(0, 256, 0);
    _bpMask = 0xffffff;
    // defaults as the SDK sets them up: the scissor and its offset for a
    // 640x528 EFB, Z test LEQUAL with update, color and alpha update
    bp[0x20] = 342 << 12 | 342;
    bp[0x21] = (342 + 639) << 12 | (342 + 527);
    bp[0x59] = 171 << 10 | 171;
    bp[0x40] = 0x17;
    bp[0x41] = 0x18;
    bp[0xf3] = tev.alphaFunc;
    _state = null;
  }

  /// A CPU write of [size] bytes (1, 2 or 4) to the write-gather pipe at
  /// 0x0c008000; [value] holds the bytes big-endian.
  void pipeWrite(int size, int value) => fifo.write(size, value);

  void loadCp(int reg, int value) => loader.write(reg, value);

  /// Called after the values of a LOAD_XF_REG command are written.
  void xfWritten() {}

  /// An indexed XF load of the XF index unit [unit] (A..D): 16 bits of
  /// index, 4 bits of length - 1 and 12 bits of XF address, from the array
  /// CP 0xac + unit.
  void loadXfIndexed(int unit, int value) {
    final index = (value >> 16).mask16, n = ((value >> 12).mask4) + 1;
    final address = value.mask12;
    final source =
        loader.arrayBase[12 + unit] + index * loader.arrayStride[12 + unit];
    for (var i = 0; i < n; i++) {
      final s = source + i * 4;
      xf.write(address + i, s + 4 <= bus.ram.length ? ramData.getUint32BE(s) : 0);
    }
  }

  /// Saves the state of the GX: the registers of the command processor,
  /// the pixel engine, the vertex loader, the XF and the BP, the texture
  /// and TEV registers, the TLUT bank, the commands not complete yet, and
  /// the EFB, which [sink] reads. Commands run as they arrive, so no draw
  /// is in progress between two writes of the pipe.
  void save(StateWriter s) {
    syncRam();
    s.section('gc-gx');
    cp.save(s);
    pe.save(s);
    fifo.save(s);
    loader.saveState(s);
    xf.save(s);
    textures.save(s);
    tev.save(s);
    s.ints(bp);
    s.int32(_bpMask);
    final color = Uint32List(GcEfb.width * GcEfb.height);
    final depth = Uint32List(GcEfb.width * GcEfb.height);
    sink.readEfb(color, depth);
    s.bytes(Uint8List.view(color.buffer));
    s.bytes(Uint8List.view(depth.buffer));
  }

  void load(StateReader s) {
    s.section('gc-gx');
    cp.load(s);
    pe.load(s);
    fifo.load(s);
    loader.loadState(s);
    xf.load(s);
    textures.load(s);
    tev.load(s);
    s.intsInto(bp);
    _bpMask = s.int32();
    final color = Uint32List(GcEfb.width * GcEfb.height);
    final depth = Uint32List(GcEfb.width * GcEfb.height);
    s.bytesInto(Uint8List.view(color.buffer));
    s.bytesInto(Uint8List.view(depth.buffer));
    sink.writeEfb(color, depth);
    setup.count = 0;
    _state = _drawing = null;
  }

  /// A LOAD_BP_REG command: the register in bits 24-31, 24 bits of value.
  void loadBp(int value) {
    final reg = (value >> 24).mask8;
    var v = value.mask24;
    if (reg == 0xfe) {
      // SS_MASK: the bits the next BP write changes
      _bpMask = v;
      return;
    }
    if (_bpMask != 0xffffff) {
      v = bp[reg] & ~_bpMask | v & _bpMask;
      _bpMask = 0xffffff;
    }
    bp[reg] = v;
    switch (reg) {
      case 0x45:
        if (v.bit1) {
          _flush();
          pe.finish();
        }
        return;
      case 0x47:
        pe.token = v.mask16;
        return;
      case 0x48:
        _flush();
        pe.tokenInterrupt(v);
        return;
      case 0x52:
        _copy(v);
        return;
      case 0x65:
        _flush();
        textures.loadTlut(bp[0x64], v);
      case 0xf3:
        tev.alphaFunc = v;
      default:
        if (reg >= 0x80 && reg < 0xbc) {
          textures.writeBp(reg, v);
        } else if (reg >= 0xc0 && reg < 0xe0) {
          if (!reg.bit0) {
            tev.colorEnv[(reg - 0xc0) >> 1] = v;
          } else {
            tev.alphaEnv[(reg - 0xc0) >> 1] = v;
          }
        } else if (reg >= 0xe0 && reg < 0xe8) {
          tev.writeRegister(reg, v);
        } else if (reg >= 0xf6 && reg < 0xfe) {
          tev.ksel[reg - 0xf6] = v;
        } else if (reg >= 0x28 && reg < 0x30) {
          tev.tref[reg - 0x28] = v;
        }
    }
    _state = null;
  }

  /// The state of the next draw, built when a register changed.
  GxDrawState _drawState() {
    final current = _state;
    if (current != null && xf.generation == _xfGeneration) return current;
    _xfGeneration = xf.generation;
    final stages = Int32List(16 * GxStage.fields), swap = Int32List(16);
    tev.decode(stages, swap);
    final descriptors = Int32List(8 * GxTex.fields);
    textures.describe(descriptors);
    final gen = bp[0x00];
    final stageCount = ((gen >> 10).mask4) + 1;
    final xo = (bp[0x59].mask10) * 2, yo = ((bp[0x59] >> 10).mask10) * 2;
    final indirect = Int32List(GxIndirect.fields);
    for (var s = 0; s < 16; s++) {
      indirect[GxIndirect.command + s] = bp[0x10 + s];
    }
    for (var i = 0; i < 9; i++) {
      indirect[GxIndirect.matrix + i] = bp[0x06 + i];
    }
    indirect[GxIndirect.scale] = bp[0x25];
    indirect[GxIndirect.scale + 1] = bp[0x26];
    indirect[GxIndirect.reference] = bp[0x27];
    indirect[GxIndirect.stages] = (gen >> 16).mask3;
    for (var s = 0; s < stageCount; s++) {
      final m = (bp[0x10 + s] >> 9).mask4;
      if (m >= 4 && m != 8 && m < 12) _missing('indirect dynamic matrix');
    }
    final fog = Int32List(GxFog.fields);
    GxFog.decode(bp, xo, fog);
    for (var m = 0; m < 8; m++) {
      if (textures.mode0[m] >> 19 & 3 != 0) _missing('texture anisotropy');
    }
    final state = GxDrawState(
      id: ++_stateId,
      stages: stages,
      stageCount: stageCount,
      swap: swap,
      registers: Int32List.fromList(tev.initial),
      konst: Int32List.fromList(tev.konst),
      alphaFunc: tev.alphaFunc,
      textures: descriptors,
      tlutGeneration: textures.tlutGeneration,
      zMode: bp[0x40],
      colorMode: bp[0x41],
      alphaMode: bp[0x42],
      control: bp[0x43],
      scissorLeft: ((bp[0x20] >> 12).mask11) - xo,
      scissorTop: (bp[0x20].mask11) - yo,
      scissorRight: ((bp[0x21] >> 12).mask11) - xo,
      scissorBottom: (bp[0x21].mask11) - yo,
      colors: xf.colorCount,
      texCoords: xf.texCount,
      zEnv0: bp[0xf4],
      zEnv1: bp[0xf5],
      fog: fog,
      indirect: indirect,
    );
    _state = state;
    return state;
  }

  void _missing(String key) =>
      unimplemented[key] = (unimplemented[key] ?? 0) + 1;

  GxDrawState? _drawing;

  void _flush() {
    final state = _drawing;
    if (state != null && setup.count > 0) {
      sink.triangles(state, setup.batch, setup.count);
    }
    setup.count = 0;
  }

  /// A draw command: primitive [prim] (0 quads, 1 quads, 2 triangles,
  /// 3 strip, 4 fan, 5 lines, 6 line strip, 7 points) of [count] vertices
  /// of format [vat] at [p] of [data].
  ///
  /// Assumptions: the line width and point size of SU_LPSIZE (BP 0x22)
  /// are in 1/6 pixel; the texture coordinate offsets of lines and points
  /// are not applied.
  void draw(int prim, int vat, int count, ByteData data, int p) {
    final state = _drawState();
    if (!identical(state, _drawing)) {
      _flush();
      _drawing = state;
    }
    final lp = bp[0x22];
    setup.lineWidth = (lp.mask8) / 6;
    setup.pointSize = ((lp >> 8).mask8) / 6;
    setup.begin(
        (bp[0x00] >> 14).mask2,
        state.texCoords,
        ((bp[0x59].mask10) * 2).toDouble(),
        (((bp[0x59] >> 10).mask10) * 2).toDouble());
    final size = loader.vertexSize(vat), raw = _raw, verts = _verts;
    const s = GxVertex.stride;
    for (var i = 0; i < count; i++, p += size) {
      int slot;
      switch (prim) {
        case 0:
        case 1:
          slot = i.mask2;
        case 2:
        case 3:
          slot = i % 3;
        case 4:
          slot = i == 0 ? 0 : 1 + ((i - 1).mask1);
        case 5:
        case 6:
          slot = i.mask1;
        default:
          slot = 0;
      }
      loader.load(data, p, vat, raw);
      xf.transform(raw, verts, slot * s);
      switch (prim) {
        case 0:
        case 1:
          if (slot == 3) {
            setup.triangle(verts, 0, s, 2 * s);
            setup.triangle(verts, 0, 2 * s, 3 * s);
          }
        case 2:
          if (slot == 2) setup.triangle(verts, 0, s, 2 * s);
        case 3:
          if (i >= 2) {
            final k = i - 2;
            final a = (k % 3) * s, b = ((k + 1) % 3) * s, c = slot * s;
            if (!k.bit0) {
              setup.triangle(verts, a, b, c);
            } else {
              setup.triangle(verts, a, c, b);
            }
          }
        case 4:
          if (i >= 2) {
            setup.triangle(verts, 0, (1 + ((i - 2).mask1)) * s, slot * s);
          }
        case 5:
          if (slot == 1) setup.line(verts, 0, s);
        case 6:
          if (i >= 1) setup.line(verts, (1 - slot) * s, slot * s);
        default:
          setup.point(verts, 0);
      }
    }
    _flush();
  }

  /// The copy command (BP 0x52) with the source and destination of BP
  /// 0x49..0x4e and, when bit 11 asks, the clear of the source rectangle
  /// to the clear color (BP 0x4f/0x50) and depth (BP 0x51).
  void _copy(int v) {
    _flush();
    final x = bp[0x49].mask10, y = (bp[0x49] >> 10).mask10;
    final w = (bp[0x4a].mask10) + 1, h = ((bp[0x4a] >> 10).mask10) + 1;
    sink.copy(GxCopy(
      x: x,
      y: y,
      width: w,
      height: h,
      address: ((bp[0x4b] & 0xffffff) << 5).mask26,
      stride: (bp[0x4d].mask10) << 5,
      toXfb: v.bit14,
      yScale: v.bit10 ? bp[0x4e].mask9 : 0,
      format: ((v >> 4).mask3) | ((v >> 3).mask1) << 3,
      intensity: v.bit15,
      half: v.bit9,
      control: bp[0x43],
    ));
    if (v.bit11) {
      final ar = bp[0x4f], gb = bp[0x50];
      final color = (ar.mask8) |
          ((gb >> 8).mask8) << 8 |
          (gb.mask8) << 16 |
          ((ar >> 8).mask8) << 24;
      sink.clear(x, y, w, h, color, bp[0x51].mask24);
    }
  }

  /// A CPU read of the EFB at [offset] in the area at 0x08000000.
  ///
  /// Assumption: the address holds x in bits 2-11, y in bits 12-21 and
  /// selects the depth with bit 22; a color reads as 0xAARRGGBB.
  int efbRead(int offset) {
    _flush();
    final x = (offset >> 2).mask10, y = (offset >> 12).mask10;
    final z = offset.bit22;
    final v = sink.peek(x, y, z);
    if (z) return v;
    return ((v >> 24).mask8) << 24 |
        (v.mask8) << 16 |
        ((v >> 8).mask8) << 8 |
        ((v >> 16).mask8);
  }

  /// A CPU write of the EFB at [offset] in the area at 0x08000000.
  void efbWrite(int offset, int value) {
    _flush();
    final x = (offset >> 2).mask10, y = (offset >> 12).mask10;
    final z = offset.bit22;
    sink.poke(
        x,
        y,
        z,
        z
            ? value.mask24
            : ((value >> 16).mask8) |
                ((value >> 8).mask8) << 8 |
                (value.mask8) << 16 |
                ((value >> 24).mask8) << 24);
  }
}
