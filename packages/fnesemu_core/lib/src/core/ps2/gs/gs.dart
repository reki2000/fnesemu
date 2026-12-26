import 'dart:ffi' show Pointer;
import 'dart:typed_data';

import 'package:mp_ps2_silica/mp_ps2_silica.dart' show NativeGs;

import '../../../compute_sink.dart';
import '../../../field_output.dart' show FieldProducer, createFieldOutput;
import '../../../types.dart';
import '../../../util/debug.dart';
import '../../../util/int.dart';
import '../silica_machine.dart';
import '../state.dart';
import 'gs_compute.dart';
import 'gs_memory.dart';
import 'gs_raster.dart';
import 'gs_silica.dart';

void Function(int operation, int register, int value)? gsCommandRecorder;

/// the registers that select the picture of the read circuits
typedef _Display = ({
  int pmode,
  int smode2,
  int dispfb1,
  int display1,
  int dispfb2,
  int display2,
});

/// Takes the work of a Gs in order while attached as [Gs.residentSink]: the
/// primitives, the transfers and the CLUT loads. The Gs keeps its registers,
/// and the sink brings [Gs.mem] up to date at each vblank and before a local
/// to host transfer.
abstract interface class GsResidentSink {
  void beginUpload(int psm, int base, int bufferWidth, int x, int y,
      int width, int height);

  /// Returns true after the last word of the transfer.
  bool uploadWord(int word);

  /// Takes [words] words of image data from [src] at [start] as [uploadWord]
  /// does for each. Returns true when the transfer is complete.
  bool uploadWords(Uint32List src, int start, int words);

  /// Loads the [count] entries of [table], 16 or 256, from entry [start] on,
  /// wrapping at 512. [start] is a multiple of 16.
  void loadClutBlock(int start, int count, GsClutTable table);

  /// Copies the rectangle of a local to local transfer, with the fields of
  /// BITBLTBUF, TRXPOS and TRXREG, in the order of DIR of TRXPOS.
  void copyLocal(int bitbltbuf, int trxpos, int trxreg);

  /// Brings the rectangle of a local to host transfer up to date in
  /// [Gs.mem], from which the core then reads it.
  void beginDownload(int psm, int base, int bufferWidth, int x, int y,
      int width, int height);

  /// Called at the start of each vertical blank with the field that ends.
  void vblank(int field);

  /// Takes a primitive instead of the raster. [type] is a Gs.prim* value,
  /// [attrs] the PRIM attribute bits in effect, and [vertices] one for a
  /// point, two for a line or a sprite and three for a triangle.
  void primitive(int type, int attrs, List<GsVertex> vertices);
}

/// Where the [count] entries of a CLUT, 16 or 256, come from in the local
/// memory: the unit of each entry in the format [psm], the pages that hold
/// them, and the runs of 16 entries as the resident sink takes them.
final class GsClutTable {
  /// what tells the table from others: no two sources share a key
  final int key;
  final int psm, count;
  final index = Int32List(256);
  final pages = Uint16List(256);
  int pageCount = 0;

  /// Two words for each run of 16 entries, from which the compute GS finds
  /// the units: 1 << 31 | [csm2] << 26 | psm << 20 | pages in a row << 14 |
  /// block, then the first entry, or for CSM2 its pixel as x | y << 16.
  final Uint32List runs;

  /// the CLUT version that the resident sink made of the table last, and the
  /// state of the other entries then
  int version = 0, versionRest = -1;

  /// A CLUT at block [bp] in a buffer of [pagesInRow] pages a row. It is the
  /// 16x16 or 8x2 image at the origin (CSM1), or with [csm2] the row from
  /// pixel ([cou], [cov]) on.
  GsClutTable(this.key, GsLayout layout, this.psm, int bp, int pagesInRow,
      {required this.count, bool csm2 = false, int cou = 0, int cov = 0})
      : runs = Uint32List(count >> 3) {
    final shift = layout.unitShift + 11;
    final seen = Uint32List(16);
    for (var i = 0; i < count; i++) {
      // CSM1 swaps bits 3 and 4 in the 16x16 image, which gives the 8x2
      // image for the first 16 entries.
      final x = csm2 ? cou + i : (i.mask3) | (i & 0x10) >> 1;
      final y = csm2 ? cov : (i & 0xe0) >> 4 | (i >> 3).mask1;
      final unit = layout.index(bp, pagesInRow, x, y);
      index[i] = unit;
      final page = (unit >> shift).mask9;
      if (seen[page >> 5] & (1 << (page.mask5)) == 0) {
        seen[page >> 5] |= 1 << (page.mask5);
        pages[pageCount++] = page;
      }
    }
    for (var i = 0; i < count; i += 16) {
      runs[i >> 3] = 1 << 31 |
          (csm2 ? 1 << 26 : 0) |
          psm << 20 |
          pagesInRow << 14 |
          bp;
      runs[(i >> 3) + 1] = csm2 ? cou + i | cov << 16 : i;
    }
  }
}

final _log = DebugLog('ps2 gs');

/// What the picture of the display reads from the local memory: its size,
/// the frame buffer (format, base, buffer width, origin), the vertical
/// magnification, and how the rows of an interlaced picture are read.
typedef GsScan = ({
  int width,
  int height,
  int psm,
  int bp,
  int bw,
  int x,
  int y,
  int magv,
  bool interlaced,
  bool consecutive,
});

/// A vertex of the primitive being assembled.
class GsVertex {
  /// position in 12.4 fixed point before the offset is applied
  int x = 0, y = 0;
  int z = 0;
  int r = 0, g = 0, b = 0, a = 0;
  int f = 0;
  int sBits = 0, tBits = 0, qBits = 0x3f800000;

  double get s => Gs.floatFromBits(sBits);
  double get t => Gs.floatFromBits(tBits);
  double get q => Gs.floatFromBits(qBits);

  /// texel coordinates in 12.4 fixed point
  int u = 0, v = 0;

  void copyFrom(GsVertex o) {
    x = o.x;
    y = o.y;
    z = o.z;
    r = o.r;
    g = o.g;
    b = o.b;
    a = o.a;
    f = o.f;
    sBits = o.sBits;
    tBits = o.tBits;
    qBits = o.qBits;
    u = o.u;
    v = o.v;
  }

  void saveState(StateWriter w) {
    w.ints([x, y, z, r, g, b, a, f, u, v]);
    w.floats([s, t, q]);
  }

  void loadState(StateReader st) {
    final i = st.fields(10, 'gs vertex');
    x = i[0];
    y = i[1];
    z = i[2];
    r = i[3];
    g = i[4];
    b = i[5];
    a = i[6];
    f = i[7];
    u = i[8];
    v = i[9];
    final d = st.floats();
    sBits = Gs.bitsFromFloat(d[0]);
    tBits = Gs.bitsFromFloat(d[1]);
    qBits = Gs.bitsFromFloat(d[2]);
  }
}

/// The registers that exist once per drawing context.
class GsContext {
  int tex0 = 0, tex1 = 0, clamp = 0, xyoffset = 0, scissor = 0;
  int alpha = 0, test = 0, fba = 0, frame = 0, zbuf = 0;
  int miptbp1 = 0, miptbp2 = 0;

  void saveState(StateWriter w) => w.ints([
        tex0, tex1, clamp, xyoffset, scissor, alpha, test, fba, frame, zbuf, //
        miptbp1, miptbp2,
      ]);

  void loadState(StateReader s) {
    final v = s.fields(12, 'gs context');
    miptbp1 = v[10];
    miptbp2 = v[11];
    tex0 = v[0];
    tex1 = v[1];
    clamp = v[2];
    xyoffset = v[3];
    scissor = v[4];
    alpha = v[5];
    test = v[6];
    fba = v[7];
    frame = v[8];
    zbuf = v[9];
  }
}

/// The Graphics Synthesizer: registers, transfers between host and local
/// memory, the vertex queue, and the output image. Drawing is done by
/// [GsRaster].
class Gs {
  /// [output] is the output of the fields that the GS shares with the GS that
  /// it replaces, or a new one.
  Gs({FieldProducer? output})
      : _fields = output ?? createFieldOutput().producer,
        _silica = useSilica ? GsSilica() : null;

  /// Whether a new Gs runs its general registers, transfers and raster in the
  /// native code of mp_ps2_silica.
  static bool useSilica = false;

  /// the native part, which then holds the general registers, the vertices
  /// and the CLUT; the fields here follow it in [saveState] only
  final GsSilica? _silica;

  static const primPoint = 0, primLine = 1, primLineStrip = 2;
  static const primTriangle = 3, primTriangleStrip = 4, primTriangleFan = 5;
  static const primSprite = 6;

  static const csrSignal = 1, csrFinish = 2, csrHsint = 4, csrVsint = 8;
  static const csrEdwint = 16;

  /// the TEX0 fields that TEX2 replaces: PSM and the CLUT fields
  static const _tex2Mask = 0xffffffe003f00000;

  late final _mem = GsMemory(_silica?.words);
  late final GsRaster raster = GsRaster(this);

  /// the sink that takes the work of the Gs; null draws in [raster]
  GsResidentSink? residentSink;

  /// The recorder of the native part for the compute GS, or null without a
  /// native part.
  GsRecorder? nativeRecorder() => _silica?.createRecorder();

  /// the CLUT buffer
  Uint32List get clut => _silica?.clut ?? raster.residentClut;
  set clut(Uint32List entries) {
    if (_silica case final silica?) {
      silica.clut = entries;
    } else {
      raster.residentClut = entries;
    }
  }

  /// Brings the source of the local to host transfer of the native part up to
  /// date.
  void downloadNative() {
    _silica!.pull(this);
    residentSink?.beginDownload(_spsm, _sbp, _sbw, trxpos.mask11,
        (trxpos >> 16).mask11, _rrw, _rrh);
  }

  /// the GS on the GPU of [_computeSink], attached while the app gives one
  GsCompute? _compute;
  ComputeSink? _computeSink;

  /// the GS on the GPU while it is attached, for tools
  GsCompute? get compute => _compute;

  /// Set when a local to host transfer waits for the memory from a GPU
  /// that does not wait: the core stops after the current instruction,
  /// awaits [computeWait] and calls [syncCompute] before it runs on.
  bool syncRequested = false;

  /// On a sink that does not wait, returns the future of the previous
  /// vblank's display prefetch if it has not settled yet.
  Future<void>? vblankWait() => _compute?.vblankWait();

  /// Asks the GPU for the memory that the Gs needs at the next vblank, a
  /// transfer or a saved state, on a sink that does not wait. Returns the
  /// future that completes when it has come; null when it is there.
  Future<void>? computeWait() {
    if (!syncRequested) {
      if (_compute?.vblankWait() case final wait?) return wait;
    }
    return _compute?.requestSync();
  }

  /// Brings [mem] up to date for the transfer of [syncRequested], after
  /// [computeWait] has completed.
  void syncCompute() {
    syncRequested = false;
    _compute?.sync();
  }

  GsMemory get mem => _mem;

  /// Moves the work of the Gs to [sink], or back to [raster] when null.
  set computeSink(ComputeSink? sink) {
    if (identical(sink, _computeSink)) return;
    _compute?.detach();
    syncRequested = false;
    _compute = null;
    _frozen = false;
    _computeSink = sink;
    if (sink == null) return;
    try {
      _compute = GsCompute(this, sink)..attach();
      _log.info('drawing on ${sink.name}');
    } catch (e) {
      // without the program, the Gs draws by itself
      _log.warn('no compute GS on ${sink.name}: $e');
    }
  }

  /// raised when an unmasked event sets a CSR flag
  void Function()? onInterrupt;

  // privileged registers
  int pmode = 0, smode1 = 0, smode2 = 0, srfsh = 0;
  int synch1 = 0, synch2 = 0, syncv = 0;
  int dispfb1 = 0, display1 = 0, dispfb2 = 0, display2 = 0;
  int extbuf = 0, extdata = 0, extwrite = 0, bgcolor = 0;
  int csr = 0, imr = 0xff00, busdir = 0, siglblid = 0;
  int _field = 0;

  /// Whether the vblank starts before a read of CSR ends, as for
  /// the I_STAT read of the INTC. A VSync wait that polls I_STAT sees the vblank this
  /// early and then reads FIELD to choose the field it draws next, so the
  /// read sees the field after the vblank too.
  bool Function() vblankUpcoming = _never;

  static bool _never() => false;

  final FieldProducer _fields;

  /// Counts the changes of SMODE2 INT and FFMD, so that a field that the GPU
  /// finishes after one is told from the fields of the new scanout.
  int _scanGeneration = 0;
  int _pendingGeneration = 0;

  // The picture of the last vblank while the GPU draws it: the display
  // registers and the field then. [_frozen] says that the progressive picture
  // of the field output is the one that [showPicture] made from it, and not
  // a read of the memory as it is.
  _Display? _pending;
  int _pendingParity = 0;
  bool _frozen = false;

  int _pendingInterrupts = 0;

  // general registers
  int prim = 0, prmode = 0, prmodecont = 1;
  int texclut = 0, scanmsk = 0, texa = 0, fogcol = 0;
  int dimx = 0, dthe = 0, colclamp = 1, pabe = 0;
  int bitbltbuf = 0, trxpos = 0, trxreg = 0, trxdir = 3;
  final contexts = [GsContext(), GsContext()];

  // vertex state
  int _r = 0, _g = 0, _b = 0, _a = 0;
  int _qBits = 0x3f800000, _sBits = 0, _tBits = 0;
  int _u = 0, _v = 0, _fog = 0;
  final vertices = [GsVertex(), GsVertex(), GsVertex()];
  GsVertex _incoming = GsVertex();
  int _vertexCount = 0;

  /// Counts the writes of the registers that [GsCompute] takes as the state
  /// of a primitive (contexts, TEXA, FOGCOL, PABE, COLCLAMP, DTHE, DIMX), so
  /// that it can tell an unchanged state without comparing the registers.
  int stateGeneration = 0;

  /// The attributes of the next vertex and the state of the transfer, in the
  /// order in which [GsSilica] copies them.
  List<int> get nativeFields => [
        _r, _g, _b, _a, _fog, _sBits, _tBits, _qBits, _u, _v, //
        _vertexCount, _trxX, _trxY, _trxLeft, _accBits, _acc,
      ];

  set nativeFields(List<int> v) {
    _r = v[0];
    _g = v[1];
    _b = v[2];
    _a = v[3];
    _fog = v[4];
    _sBits = v[5];
    _tBits = v[6];
    _qBits = v[7];
    _u = v[8];
    _v = v[9];
    _vertexCount = v[10];
    _trxX = v[11];
    _trxY = v[12];
    _trxLeft = v[13];
    _accBits = v[14];
    _acc = v[15];
  }

  // host <-> local transfer
  int _trxX = 0, _trxY = 0, _trxLeft = 0;
  int _acc = 0, _accBits = 0;

  void saveState(StateWriter w) {
    // the native part takes the memory and the CLUT before it is copied here
    if (_silica != null) _compute?.sync();
    _silica?.pull(this);
    w.section('gs');
    w.ints([
      pmode, smode1, smode2, srfsh, synch1, synch2, syncv, dispfb1, //
      display1, dispfb2, display2, extbuf, extdata, extwrite, bgcolor, csr,
      imr, busdir, siglblid, _field, _pendingInterrupts, prim, prmode,
      prmodecont, texclut, scanmsk, texa, fogcol, dimx, dthe, colclamp, pabe,
      bitbltbuf, trxpos, trxreg, trxdir, _r, _g, _b, _a, _u, _v,
      _fog, _vertexCount, _trxX, _trxY, _trxLeft, _acc, _accBits,
    ]);
    w.floats([floatFromBits(_qBits), floatFromBits(_sBits), floatFromBits(_tBits)]);
    for (final c in contexts) {
      c.saveState(w);
    }
    for (final v in [...vertices, _incoming]) {
      v.saveState(w);
    }
    _compute?.sync();
    w.typed(mem.bytes);
    raster.saveState(w);
    _fields.saveState(w);
    w.ints(_serializedHeld());
  }

  /// The held writes after the Q value of the paths. The runs go out as the
  /// single writes that they stand for, so saved states keep one layout.
  List<int> _serializedHeld() {
    final held = _held, end = _heldEnd;
    final out = <int>[_heldQ];
    final img = _heldImage;
    void add(int kind, int a, int b) => out
      ..add(kind)
      ..add(a)
      ..add(b);
    // the Q value at each write, which a held RGBAQ carries
    var q = _qBits;
    for (var k = _heldNext; k < end; k += 3) {
      final kind = held[k], a = held[k + 1], b = held[k + 2];
      switch (kind) {
        case _heldImageRun:
          for (var i = a, endImg = a + b; i < endImg; i += 4) {
            add(_heldHostQuad, img[i] | (img[i + 1] << 32),
                img[i + 2] | (img[i + 3] << 32));
          }
        case _heldPackedRun:
          q = _expandRun(
              img,
              a + 4,
              b,
              img[a] | (img[a + 1] << 32),
              img[a + 2],
              img[a + 3],
              q,
              (reg, data) => add(_heldRegister, reg, data),
              (bits) => add(_heldSetQ, 0, bits));
        default:
          if (kind == _heldRegister && a == 1) q = b >>> 32;
          if (kind == _heldSetQ) q = b.mask32;
          add(kind, a, b);
      }
    }
    return out;
  }

  void loadState(StateReader s) {
    s.section('gs');
    stateGeneration++;
    final v = s.fields(49, 'gs');
    var k = 0;
    pmode = v[k++];
    smode1 = v[k++];
    smode2 = v[k++];
    srfsh = v[k++];
    synch1 = v[k++];
    synch2 = v[k++];
    syncv = v[k++];
    dispfb1 = v[k++];
    display1 = v[k++];
    dispfb2 = v[k++];
    display2 = v[k++];
    extbuf = v[k++];
    extdata = v[k++];
    extwrite = v[k++];
    bgcolor = v[k++];
    csr = v[k++];
    imr = v[k++];
    busdir = v[k++];
    siglblid = v[k++];
    _field = v[k++];
    _pendingInterrupts = v[k++];
    prim = v[k++];
    prmode = v[k++];
    prmodecont = v[k++];
    texclut = v[k++];
    scanmsk = v[k++];
    texa = v[k++];
    fogcol = v[k++];
    dimx = v[k++];
    dthe = v[k++];
    colclamp = v[k++];
    pabe = v[k++];
    bitbltbuf = v[k++];
    trxpos = v[k++];
    trxreg = v[k++];
    trxdir = v[k++];
    _r = v[k++];
    _g = v[k++];
    _b = v[k++];
    _a = v[k++];
    _u = v[k++];
    _v = v[k++];
    _fog = v[k++];
    _vertexCount = v[k++];
    _trxX = v[k++];
    _trxY = v[k++];
    _trxLeft = v[k++];
    _acc = v[k++];
    _accBits = v[k++];
    final d = s.floats();
    _qBits = bitsFromFloat(d[0]);
    _sBits = bitsFromFloat(d[1]);
    _tBits = bitsFromFloat(d[2]);
    for (final c in contexts) {
      c.loadState(s);
    }
    for (final v in [...vertices, _incoming]) {
      v.loadState(s);
    }
    s.typed(mem.bytes);
    raster.loadState(s);
    _fields.loadState(s);
    final held = s.ints();
    _silica?.push(this);
    _heldQ = held[0];
    _heldNext = _heldEnd = 0;
    _heldImageEnd = 0;
    for (var k = 1; k + 2 < held.length; k += 3) {
      _hold(held[k], held[k + 1], held[k + 2]);
    }
    _pending = null;
    _frozen = false;
    // the GPU takes the loaded memory
    _compute?.attach();
  }

  void reset() {
    stateGeneration++;
    _field = 0;
    _fields.reset();
    _pending = null;
    _frozen = false;
    csr = 0;
    imr = 0xff00;
    _pendingInterrupts = 0;
    _vertexCount = 0;
    _trxLeft = 0;
    trxdir = 3;
    _silica?.reset();
    _heldNext = _heldEnd = 0;
    _heldImageEnd = 0;
  }

  // ---- privileged registers ----

  int readPrivileged(int address) {
    switch (address.mask13) {
      case 0x0000:
        return pmode;
      case 0x0010:
        return smode1;
      case 0x0020:
        return smode2;
      case 0x0030:
        return srfsh;
      case 0x0040:
        return synch1;
      case 0x0050:
        return synch2;
      case 0x0060:
        return syncv;
      case 0x0070:
        return dispfb1;
      case 0x0080:
        return display1;
      case 0x0090:
        return dispfb2;
      case 0x00a0:
        return display2;
      case 0x00b0:
        return extbuf;
      case 0x00c0:
        return extdata;
      case 0x00d0:
        return extwrite;
      case 0x00e0:
        return bgcolor;
      case 0x1000:
        final field = vblankUpcoming() ? _field ^ 1 : _field;
        return csr | (field << 13) | (0x55 << 24) | (0x1b << 16);
      case 0x1010:
        return imr;
      case 0x1040:
        return busdir;
      case 0x1080:
        return siglblid;
    }
    return 0;
  }

  void writePrivileged(int address, int value) {
    gsCommandRecorder?.call(1, address, value);
    final reg = address.mask13;
    switch (reg) {
      case 0x0000:
        pmode = value;
      case 0x0010:
        smode1 = value;
      case 0x0020:
        if ((smode2 ^ value) & 3 != 0) {
          // the fields before the change are of no use; the progressive
          // picture that is shown stays until the next vblank
          _fields.dropFields();
          _scanGeneration++;
        }
        smode2 = value;
      case 0x0030:
        srfsh = value;
      case 0x0040:
        synch1 = value;
      case 0x0050:
        synch2 = value;
      case 0x0060:
        syncv = value;
      case 0x0070:
        dispfb1 = value;
      case 0x0080:
        display1 = value;
      case 0x0090:
        dispfb2 = value;
      case 0x00a0:
        display2 = value;
      case 0x00b0:
        extbuf = value;
      case 0x00c0:
        extdata = value;
      case 0x00d0:
        extwrite = value;
      case 0x00e0:
        bgcolor = value;
      case 0x1000:
        if (value.bit9) reset();
        csr &= ~(value.mask5);
        _pendingInterrupts &= ~(value.mask5);
        if (_stopped && csr & csrSignal == 0) _resume();
      case 0x1010:
        imr = value;
        _signalInterrupt();
      case 0x1040:
        busdir = value;
      case 0x1080:
        siglblid = value;
    }
  }

  /// Sets a CSR event flag and raises the interrupt when it is not masked.
  void _event(int flag) {
    csr |= flag;
    _signalInterrupt();
  }

  void _signalInterrupt() {
    final active = csr.mask5 & ~((imr >> 8).mask5);
    if (active & ~_pendingInterrupts != 0) onInterrupt?.call();
    _pendingInterrupts = active;
  }

  /// The frame buffer area that the picture of the current display reads:
  /// its format, base, buffer width and rectangle. Null when it shows none.
  ({int psm, int bp, int bw, int x, int y, int w, int h})? get displayArea {
    if (pmode & 3 == 0) return null;
    final useCircuit2 = pmode.bit1;
    final fb = useCircuit2 ? dispfb2 : dispfb1;
    final disp = useCircuit2 ? display2 : display1;
    final magh = (disp >> 23).mask4;
    final width = (((disp >> 32).mask12) + 1) ~/ (magh + 1);
    // every mode reads rows below dby + the lines + 1 (see [_readImage])
    final lines = ((disp >> 44).mask11) + 2;
    final psm = (fb >> 15).mask5;
    if (width <= 0 || width > 2048 || !GsPsm.isValid(psm)) return null;
    return (
      psm: psm,
      bp: (fb.mask9) * 32,
      bw: (fb >> 9).mask6,
      x: (fb >> 32).mask11,
      y: (fb >> 43).mask11,
      w: width,
      h: lines < 2048 ? lines : 2048,
    );
  }

  _Display get _display => (
        pmode: pmode,
        smode2: smode2,
        dispfb1: dispfb1,
        display1: display1,
        dispfb2: dispfb2,
        display2: display2,
      );

  /// called at the start of the vertical blank
  void vblank() {
    _showField();
    _field ^= 1;
    _event(csrVsint);
  }

  // ---- as the display of a SilicaMachine ----

  Pointer<NativeGs> get nativePart => _silica!.native;

  /// Has the compute GS submit what the native part queued.
  void drainNative() => _silica!.drain();

  int _nativeScanChanges = 0, _nativeResets = 0;

  /// The vertical blank of [machine], which flips the field itself.
  void nativeVblank(SilicaMachine machine) {
    _pullPrivileged(machine);
    _showField();
  }

  void _pullPrivileged(SilicaMachine machine) {
    final changes = machine[MachineField.scanChanges];
    if (changes != _nativeScanChanges) {
      _nativeScanChanges = changes;
      _fields.dropFields();
      _scanGeneration++;
    }
    final resets = machine[MachineField.resets];
    if (resets != _nativeResets) {
      _nativeResets = resets;
      _fields.reset();
      _pending = null;
      _frozen = false;
    }
    _field = machine[MachineField.field];
    final v = machine.privileged;
    pmode = v[0];
    smode1 = v[1];
    smode2 = v[2];
    srfsh = v[3];
    synch1 = v[4];
    synch2 = v[5];
    syncv = v[6];
    dispfb1 = v[7];
    display1 = v[8];
    dispfb2 = v[9];
    display2 = v[10];
    extbuf = v[11];
    extdata = v[12];
    extwrite = v[13];
    bgcolor = v[14];
    csr = v[15];
    imr = v[16];
    busdir = v[17];
    siglblid = v[18];
  }

  /// Saves the state with the registers that [machine] holds.
  void saveNativeState(SilicaMachine machine, StateWriter w) {
    _pullPrivileged(machine);
    _pendingInterrupts = machine[MachineField.interrupts];
    _heldNext = _heldEnd = 0;
    final held = machine.held;
    for (var k = 0; k + 2 < held.length; k += 3) {
      _hold(held[k], held[k + 1], held[k + 2]);
    }
    _heldQ = machine[MachineField.heldQ];
    saveState(w);
  }

  void loadNativeState(SilicaMachine machine, StateReader s) {
    loadState(s);
    machine.setGs([
      pmode, smode1, smode2, srfsh, synch1, synch2, syncv, dispfb1, //
      display1, dispfb2, display2, extbuf, extdata, extwrite, bgcolor, csr,
      imr, busdir, siglblid,
    ], _field, _pendingInterrupts, _heldQ,
        Int64List.sublistView(_held, _heldNext, _heldEnd));
    _nativeScanChanges = machine[MachineField.scanChanges];
    _nativeResets = machine[MachineField.resets];
  }

  void _showField() {
    gsCommandRecorder?.call(4, 0, 0);
    final compute = _compute;
    if (compute != null &&
        identical(residentSink, compute) &&
        compute.defersPicture) {
      // The picture of this vblank is made at the next one, when the GPU
      // has drawn it, so the core does not wait for the GPU here.
      showPicture();
      final display = _display;
      final scan = _scan(display);
      compute.scan = scan;
      compute.vblank(_field);
      _pending = display;
      _pendingParity = _field;
      _pendingGeneration = _scanGeneration;
    } else {
      residentSink?.vblank(_field);
      if (smode2.bit0) _readImage(_field, _display, null, true);
    }
  }

  // ---- general registers ----

  GsContext _ctx(int n) => contexts[n];

  static double floatFromBits(int bits) {
    _convertBits[0] = bits;
    return _convertFloat[0];
  }

  static int bitsFromFloat(double value) {
    _convertFloat[0] = value;
    return _convertBits[0];
  }

  static final _convertBits = Uint32List(1);
  static final _convertFloat = Float32List.view(_convertBits.buffer);

  /// the current Q as register bits, for the packed RGBAQ format
  int get qBits => _stopped ? _heldQ : (_silica?.q ?? _qBits);

  // The packed formats of the paths set the registers directly. While the
  // writes are held or recorded they take the general route.

  /// Whether every register of a PACKED tag with the descriptors [regs] is
  /// one that [packedRun] takes: RGBAQ, ST, UV, the vertices and NOP.
  static bool takesRun(int regs, int nreg) {
    for (var i = 0; i < nreg; i++) {
      final desc = (regs >> (i * 4)).mask4;
      if (desc == 0 || desc > 5 && desc != 12 && desc != 13 && desc != 15) {
        return false;
      }
    }
    return true;
  }

  /// Takes [quads] quadwords of a PACKED tag from [src] at word [start] at
  /// once. [regs] holds the [nreg] descriptors of the tag, for which
  /// [takesRun] holds, and [index] is that of the first quadword.
  void packedRun(
      Uint32List src, int start, int quads, int regs, int nreg, int index) {
    if (gsCommandRecorder != null) {
      _expandRun(src, start, quads, regs, nreg, index, qBits, writeRegister,
          setQ);
    } else if (_stopped) {
      _holdRun(src, start, quads, regs, nreg, index);
    } else {
      _applyRun(src, start, quads, regs, nreg, index);
    }
  }

  void _applyRun(
      Uint32List src, int start, int quads, int regs, int nreg, int index) {
    if (_silica case final silica?) {
      silica.packedRun(src, start, quads, regs, nreg, index);
      return;
    }
    for (var w = start, end = start + quads * 4; w < end; w += 4) {
      final desc = (regs >> (index * 4)).mask4;
      if (++index == nreg) index = 0;
      switch (desc) {
        case 1:
          _r = src[w].mask8;
          _g = src[w + 1].mask8;
          _b = src[w + 2].mask8;
          _a = src[w + 3].mask8;
        case 2:
          _sBits = src[w];
          _tBits = src[w + 1];
          _qBits = src[w + 2];
        case 3:
          _u = src[w].mask14;
          _v = src[w + 1].mask14;
        case 15:
          break;
        default:
          final fog = desc == 4 || desc == 12;
          _vertex(_packedXyz(src, w, fog), fog, desc < 6 && !src[w + 3].bit15);
      }
    }
  }

  /// the XYZF2 or XYZ2 value of a packed vertex at word [w]
  static int _packedXyz(Uint32List src, int w, bool fog) => fog
      ? (src[w].mask16) |
          ((src[w + 1].mask16) << 16) |
          (((src[w + 2] >> 4).mask24) << 32) |
          (((src[w + 3] >> 4).mask8) << 56)
      : (src[w].mask16) | ((src[w + 1].mask16) << 16) | (src[w + 2] << 32);

  /// Gives the quadwords of a run as single writes to [write] and [writeQ].
  /// [q] is the Q value before the run. Returns the one after it.
  static int _expandRun(
      Uint32List src,
      int start,
      int quads,
      int regs,
      int nreg,
      int index,
      int q,
      void Function(int reg, int data) write,
      void Function(int bits) writeQ) {
    for (var w = start, end = start + quads * 4; w < end; w += 4) {
      final desc = (regs >> (index * 4)).mask4;
      if (++index == nreg) index = 0;
      switch (desc) {
        case 1:
          write(
              1,
              (src[w].mask8) |
                  ((src[w + 1].mask8) << 8) |
                  ((src[w + 2].mask8) << 16) |
                  ((src[w + 3].mask8) << 24) |
                  (q << 32));
        case 2:
          write(2, src[w] | (src[w + 1] << 32));
          q = src[w + 2];
          writeQ(q | (src[w + 3] << 32));
        case 3:
          write(3, (src[w].mask14) | ((src[w + 1].mask14) << 16));
        case 15:
          break;
        default:
          // the registers of the vertices without a kick are 8 above
          final fog = desc == 4 || desc == 12;
          final kick = desc < 6 && !src[w + 3].bit15;
          write((fog ? 4 : 5) + (kick ? 0 : 8), _packedXyz(src, w, fog));
      }
    }
    return q;
  }

  void setQ(int bits) {
    if (_stopped) {
      _hold(_heldSetQ, 0, bits);
      _heldQ = bits.mask32;
      return;
    }
    _setQ(bits);
  }

  void _setQ(int bits) {
    gsCommandRecorder?.call(5, 0, bits);
    _qBits = bits.mask32;
    _silica?.q = _qBits;
  }

  // ---- the stop at SIGNAL ----

  /// A second SIGNAL while CSR.SIGNAL is set stops GS execution until the CPU
  /// clears it. Writes from [_heldNext] are held as triples containing the
  /// kind, register and data, then replayed in order. Hardware instead stops
  /// taking path data, so the transfer timing differs.
  var _held = Int64List(3 * 256);
  int _heldNext = 0, _heldEnd = 0;
  var _heldImage = Uint32List(1024);
  int _heldImageEnd = 0;
  final _resumeWords = Uint32List(1024);

  bool get _stopped => _heldNext < _heldEnd;

  /// the Q value for the packed RGBAQ of the paths while writes are held
  int _heldQ = 0;

  static const _heldRegister = 0, _heldSetQ = 1, _heldHostQuad = 2;
  static const _heldImageRun = 3;

  /// a run of [packedRun]: its first word in [_heldImage], where 4 words with
  /// the descriptors, their number and the first index come before the data,
  /// and its quadwords
  static const _heldPackedRun = 4;

  void _hold(int kind, int a, int b) {
    var held = _held;
    if (_heldEnd + 3 > held.length) {
      _held = held = Int64List(held.length * 2)..setAll(0, held);
    }
    held[_heldEnd] = kind;
    held[_heldEnd + 1] = a;
    held[_heldEnd + 2] = b;
    _heldEnd += 3;
  }

  /// Makes room for [words] more words in [_heldImage] and returns the first.
  int _heldRoom(int words) {
    final at = _heldImageEnd, end = at + words;
    final img = _heldImage;
    if (end > img.length) {
      var length = img.length;
      while (length < end) {
        length *= 2;
      }
      _heldImage = Uint32List(length)..setRange(0, at, img);
    }
    _heldImageEnd = end;
    return at;
  }

  void _holdRun(
      Uint32List src, int start, int quads, int regs, int nreg, int index) {
    final at = _heldRoom(4 + quads * 4);
    _heldImage
      ..[at] = regs
      ..[at + 1] = regs >>> 32
      ..[at + 2] = nreg
      ..[at + 3] = index
      ..setRange(at + 4, at + 4 + quads * 4, src, start);
    _hold(_heldPackedRun, at, quads);
    // the Q value after the run is that of its last ST
    for (var k = quads - 1; k >= 0 && k >= quads - nreg; k--) {
      if ((regs >> ((index + k) % nreg * 4)).mask4 == 2) {
        _heldQ = src[start + k * 4 + 2];
        break;
      }
    }
  }

  /// applies the held writes up to the next stop
  void _resume() {
    final held = _held, end = _heldEnd;
    var k = _heldNext;
    while (k < end) {
      final kind = held[k], a = held[k + 1], b = held[k + 2];
      if (kind == _heldRegister && a != 0x60 && a != 0x54) {
        // the common write: no stop, and no image data to stage
        _writeRegister(a, b);
        k += 3;
        continue;
      }
      if (kind == _heldRegister && a == 0x60 && csr & csrSignal != 0) break;
      if (kind == _heldPackedRun) {
        final img = _heldImage;
        final regs = img[a] | (img[a + 1] << 32);
        if (gsCommandRecorder != null) {
          _expandRun(img, a + 4, b, regs, img[a + 2], img[a + 3], _qBits,
              _writeRegister, _setQ);
        } else {
          _applyRun(img, a + 4, b, regs, img[a + 2], img[a + 3]);
        }
        k += 3;
        continue;
      }
      final resident = residentSink;
      if (kind == _heldImageRun) {
        if (_silica case final silica?) {
          silica.hostWords(_heldImage, a, b);
          k += 3;
          continue;
        }
        if (resident != null &&
            gsCommandRecorder == null &&
            trxdir == 0 &&
            _trxLeft > 0) {
          if (resident.uploadWords(_heldImage, a, b)) _trxLeft = 0;
        } else {
          final img = _heldImage;
          for (var i = a, endImg = a + b; i < endImg; i += 4) {
            _hostQuad(
                img[i] | (img[i + 1] << 32), img[i + 2] | (img[i + 3] << 32));
          }
        }
        k += 3;
        continue;
      }
      if (resident != null && _silica == null &&
          gsCommandRecorder == null &&
          trxdir == 0 && _trxLeft > 0 &&
          (kind == _heldHostQuad || kind == _heldRegister && a == 0x54)) {
        // Registers between transfers remain barriers. Only consecutive
        // image data is staged, in the same word order as the scalar path.
        final words = _resumeWords;
        var n = 0;
        do {
          final kind = held[k], a = held[k + 1], b = held[k + 2];
          if (kind == _heldHostQuad) {
            words[n] = a;
            words[n + 1] = a >>> 32;
            words[n + 2] = b;
            words[n + 3] = b >>> 32;
            n += 4;
          } else if (kind == _heldRegister && a == 0x54) {
            words[n] = b;
            words[n + 1] = b >>> 32;
            n += 2;
          } else {
            break;
          }
          k += 3;
        } while (k < end && n + 4 <= words.length);
        if (resident.uploadWords(words, 0, n)) _trxLeft = 0;
        continue;
      }
      switch (kind) {
        case _heldRegister:
          _writeRegister(a, b);
        case _heldSetQ:
          _setQ(b);
        default:
          _hostQuad(a, b);
      }
      k += 3;
    }
    _heldNext = k;
    if (k == _heldEnd) {
      _heldNext = _heldEnd = 0;
      _heldImageEnd = 0;
    }
  }

  void writeRegister(int reg, int data) {
    if (_stopped || reg == 0x60 && csr & csrSignal != 0) {
      if (!_stopped) _heldQ = qBits;
      _hold(_heldRegister, reg, data);
      if (reg == 0x01) _heldQ = data >>> 32;
      return;
    }
    _writeRegister(reg, data);
  }

  void _writeRegister(int reg, int data) {
    if (reg != 0x54) gsCommandRecorder?.call(0, reg, data);
    final silica = _silica;
    if (silica != null && reg < 0x60) {
      silica.writeRegister(reg, data);
      return;
    }
    if (reg >= 0x14 && reg < 0x50 && reg != 0x1a && reg != 0x1b ||
        reg >= 0x06 && reg <= 0x09) {
      stateGeneration++;
    }
    switch (reg) {
      case 0x00:
        prim = data.mask11;
        _vertexCount = 0;
      case 0x01:
        _r = data.mask8;
        _g = (data >> 8).mask8;
        _b = (data >> 16).mask8;
        _a = (data >> 24).mask8;
        _qBits = (data >> 32).mask32;
      case 0x02:
        _sBits = data.mask32;
        _tBits = (data >> 32).mask32;
      case 0x03:
        _u = data.mask14;
        _v = (data >> 16).mask14;
      case 0x04:
        _vertex(data, true, true);
      case 0x05:
        _vertex(data, false, true);
      case 0x06 || 0x07:
        _ctx(reg - 0x06).tex0 = data;
        raster.loadClut(data);
      case 0x08:
        _ctx(0).clamp = data;
      case 0x09:
        _ctx(1).clamp = data;
      case 0x0a:
        _fog = (data >> 56).mask8;
      case 0x0c:
        _vertex(data, true, false);
      case 0x0d:
        _vertex(data, false, false);
      case 0x14:
        _ctx(0).tex1 = data;
      case 0x15:
        _ctx(1).tex1 = data;
      case 0x16 || 0x17:
        final c = _ctx(reg - 0x16);
        c.tex0 = (c.tex0 & ~_tex2Mask) | (data & _tex2Mask);
        raster.loadClut(c.tex0);
      case 0x18:
        _ctx(0).xyoffset = data;
      case 0x19:
        _ctx(1).xyoffset = data;
      case 0x1a:
        prmodecont = data.mask1;
      case 0x1b:
        prmode = data.mask11;
      case 0x1c:
        texclut = data;
      case 0x22:
        scanmsk = data;
      case 0x34 || 0x35:
        _ctx(reg - 0x34).miptbp1 = data;
      case 0x36 || 0x37:
        _ctx(reg - 0x36).miptbp2 = data;
      case 0x3b:
        texa = data;
      case 0x3d:
        fogcol = data;
      case 0x3f:
        break;
      case 0x40:
        _ctx(0).scissor = data;
      case 0x41:
        _ctx(1).scissor = data;
      case 0x42:
        _ctx(0).alpha = data;
      case 0x43:
        _ctx(1).alpha = data;
      case 0x44:
        dimx = data;
      case 0x45:
        dthe = data.mask1;
      case 0x46:
        colclamp = data.mask1;
      case 0x47:
        _ctx(0).test = data;
      case 0x48:
        _ctx(1).test = data;
      case 0x49:
        pabe = data.mask1;
      case 0x4a:
        _ctx(0).fba = data.mask1;
      case 0x4b:
        _ctx(1).fba = data.mask1;
      case 0x4c:
        _ctx(0).frame = data;
      case 0x4d:
        _ctx(1).frame = data;
      case 0x4e:
        _ctx(0).zbuf = data;
      case 0x4f:
        _ctx(1).zbuf = data;
      case 0x50:
        bitbltbuf = data;
      case 0x51:
        trxpos = data;
      case 0x52:
        trxreg = data;
      case 0x53:
        _startTransfer(data.mask2);
      case 0x54:
        hostWord(data);
        hostWord(data >> 32);
      case 0x60:
        siglblid = (siglblid & ~((data >> 32).mask32)) |
            ((data & (data >> 32)).mask32);
        _event(csrSignal);
      case 0x61:
        _event(csrFinish);
      case 0x62: // LABEL: the masked bits of LBLID, in the upper half
        final mask = data >>> 32;
        final id = (siglblid >>> 32 & ~mask) | (data & mask);
        siglblid = (siglblid.mask32) | (id.mask32) << 32;
    }
  }

  void _vertex(int data, bool withFog, bool drawing) {
    _pushVertex(_incoming.copyFromState(this, data, withFog), drawing);
  }

  void _pushVertex(GsVertex incoming, bool drawing) {
    final type = prim.mask3;
    // The vertices move by reference: the oldest object that drops out of
    // the queue becomes the next incoming vertex.
    final vs = vertices;
    if (type == primTriangleFan && _vertexCount >= 3) {
      // the first vertex of a fan stays; the newest replaces the second
      _incoming = vs[1];
      vs[1] = vs[2];
      vs[2] = incoming;
      _vertexCount = 3;
    } else {
      _incoming = vs[0];
      vs[0] = vs[1];
      vs[1] = vs[2];
      vs[2] = incoming;
      if (_vertexCount < 3) _vertexCount++;
    }
    if (!drawing) {
      // a vertex without the drawing kick still completes the vertices of
      // a primitive of a list, so the next vertex starts a new primitive
      switch (type) {
        case primPoint:
          _vertexCount = 0;
        case primLine || primSprite:
          if (_vertexCount >= 2) _vertexCount = 0;
        case primTriangle:
          if (_vertexCount >= 3) _vertexCount = 0;
      }
      return;
    }
    final attrs = prmodecont != 0 ? prim : prmode;
    switch (type) {
      case primPoint:
        raster.draw(this, type, attrs, vertices[2], vertices[2], vertices[2]);
        _vertexCount = 0;
      case primLine:
        if (_vertexCount >= 2) {
          raster.draw(this, type, attrs, vertices[1], vertices[2], vertices[2]);
          _vertexCount = 0;
        }
      case primLineStrip:
        if (_vertexCount >= 2) {
          raster.draw(
              this, primLine, attrs, vertices[1], vertices[2], vertices[2]);
        }
      case primTriangle:
        if (_vertexCount >= 3) {
          raster.draw(this, type, attrs, vertices[0], vertices[1], vertices[2]);
          _vertexCount = 0;
        }
      case primTriangleStrip:
        if (_vertexCount >= 3) {
          raster.draw(
              this, primTriangle, attrs, vertices[0], vertices[1], vertices[2]);
          _vertexCount = 2;
        }
      case primTriangleFan:
        if (_vertexCount >= 3) {
          raster.draw(
              this, primTriangle, attrs, vertices[0], vertices[1], vertices[2]);
        }
      case primSprite:
        if (_vertexCount >= 2) {
          raster.draw(this, type, attrs, vertices[1], vertices[2], vertices[2]);
          _vertexCount = 0;
        }
    }
  }

  // ---- transfers ----

  int get _dbp => (bitbltbuf >> 32).mask14;
  int get _dbw => (bitbltbuf >> 48).mask6;
  int get _dpsm => (bitbltbuf >> 56).mask6;
  int get _sbp => bitbltbuf.mask14;
  int get _sbw => (bitbltbuf >> 16).mask6;
  int get _spsm => (bitbltbuf >> 24).mask6;

  int get _rrw => trxreg.mask12;
  int get _rrh => (trxreg >> 32).mask12;

  void _startTransfer(int direction) {
    trxdir = direction;
    _trxX = 0;
    _trxY = 0;
    _acc = 0;
    _accBits = 0;
    final w = _rrw, h = _rrh;
    _trxLeft = w * h;
    final resident = residentSink;
    if (resident != null) {
      if (direction == 0) {
        resident.beginUpload(_dpsm, _dbp, _dbw, (trxpos >> 32).mask11,
            (trxpos >> 48).mask11, w, h);
        return;
      }
      if (direction == 2) {
        resident.copyLocal(bitbltbuf, trxpos, trxreg);
        _trxLeft = 0;
        return;
      }
      if (direction == 1) {
        resident.beginDownload(_spsm, _sbp, _sbw, trxpos.mask11,
            (trxpos >> 16).mask11, w, h);
      }
    }
    if (direction == 2) {
      _localToLocal();
      _trxLeft = 0;
    } else if (direction == 3) {
      _trxLeft = 0;
    }
  }

  /// Copies the rectangle in the order of DIR of TRXPOS, which matters when
  /// the source and the destination overlap.
  void _localToLocal() {
    final mem = this.mem;
    final sx = trxpos.mask11, sy = (trxpos >> 16).mask11;
    final dx = (trxpos >> 32).mask11, dy = (trxpos >> 48).mask11;
    final dir = (trxpos >> 59).mask2;
    final w = _rrw, h = _rrh;
    for (var j = 0; j < h; j++) {
      final y = dir.bit0 ? h - 1 - j : j;
      for (var i = 0; i < w; i++) {
        final x = dir.bit1 ? w - 1 - i : i;
        final v =
            mem.read(_spsm, _sbp, _sbw, (sx + x).mask11, (sy + y).mask11);
        mem.write(_dpsm, _dbp, _dbw, (dx + x).mask11, (dy + y).mask11, v);
      }
    }
  }

  /// receives 32 bits of image data for a host to local transfer
  void hostWord(int word) {
    if (_silica case final silica?) {
      silica.hostWord(word.mask32);
      return;
    }
    if (trxdir != 0 || _trxLeft <= 0) return;
    gsCommandRecorder?.call(2, 0, word.mask32);
    final resident = residentSink;
    if (resident != null) {
      if (resident.uploadWord(word.mask32)) _trxLeft = 0;
      return;
    }
    final mem = this.mem;
    final psm = _dpsm;
    final bits = GsPsm.pixelBits(psm);
    _acc |= (word.mask32) << _accBits;
    _accBits += 32;
    final dx = (trxpos >> 32).mask11, dy = (trxpos >> 48).mask11;
    final w = _rrw;
    final mask = (1 << bits) - 1;
    while (_accBits >= bits && _trxLeft > 0) {
      mem.write(psm, _dbp, _dbw, (dx + _trxX).mask11, (dy + _trxY).mask11,
          _acc & mask);
      _acc >>>= bits;
      _accBits -= bits;
      _trxLeft--;
      if (++_trxX >= w) {
        _trxX = 0;
        _trxY++;
      }
    }
    if (_trxLeft == 0) {
      _acc = 0;
      _accBits = 0;
    }
  }

  /// Takes [quads] quadwords of image data of a host to local transfer at
  /// once from [src] (32-bit words) at word [start]. Returns false, taking
  /// nothing, when the words must go through [hostQuad] one by one.
  bool hostQuads(Uint32List src, int start, int quads) {
    if (_stopped) {
      if (quads <= 0) return true;
      final words = quads * 4;
      final imgStart = _heldRoom(words);
      _heldImage.setRange(imgStart, imgStart + words, src, start);
      if (_heldEnd > _heldNext &&
          _held[_heldEnd - 3] == _heldImageRun &&
          _held[_heldEnd - 2] + _held[_heldEnd - 1] == imgStart) {
        _held[_heldEnd - 1] += words;
      } else {
        _hold(_heldImageRun, imgStart, words);
      }
      return true;
    }
    if (_silica case final silica? when gsCommandRecorder == null) {
      silica.hostWords(src, start, quads * 4);
      return true;
    }
    if (trxdir != 0 || _trxLeft <= 0 || gsCommandRecorder != null) {
      return false;
    }
    final resident = residentSink;
    if (resident == null) return false;
    if (resident.uploadWords(src, start, quads * 4)) _trxLeft = 0;
    return true;
  }

  void hostQuad(int low, int high) {
    if (_stopped) {
      _hold(_heldHostQuad, low, high);
      return;
    }
    _hostQuad(low, high);
  }

  void _hostQuad(int low, int high) {
    hostWord(low);
    hostWord(low >>> 32);
    hostWord(high);
    hostWord(high >>> 32);
  }

  /// supplies 128 bits of a local to host transfer
  void readQuad(Int64List out) {
    gsCommandRecorder?.call(3, 0, 0);
    out[0] = _readWords() | (_readWords() << 32);
    out[1] = _readWords() | (_readWords() << 32);
  }

  int _readWords() {
    if (_silica case final silica?) return silica.readWord();
    if (trxdir != 1) return 0;
    final mem = this.mem;
    final psm = _spsm;
    final bits = GsPsm.pixelBits(psm);
    final sx = trxpos.mask11, sy = (trxpos >> 16).mask11;
    final w = _rrw;
    while (_accBits < 32 && _trxLeft > 0) {
      final v =
          mem.read(psm, _sbp, _sbw, (sx + _trxX).mask11, (sy + _trxY).mask11);
      _acc |= v << _accBits;
      _accBits += bits;
      _trxLeft--;
      if (++_trxX >= w) {
        _trxX = 0;
        _trxY++;
      }
    }
    final word = _acc.mask32;
    _acc >>>= 32;
    _accBits = _accBits > 32 ? _accBits - 32 : 0;
    return word;
  }

  // ---- output ----

  static const _visibleLines = 240;

  /// The picture the CRT would show: the read circuit that is enabled (2
  /// before 1) at the size of its display rectangle. Completed interlaced
  /// fields retain the other parity; merge circuits remain unimplemented.
  ImageBuffer image() {
    final shown = _fields.picture;
    if (shown != null) {
      // the picture that [showPicture] made of a progressive scan, or the
      // fields that completed
      if (_frozen || (smode2.bit0 && _fields.hasFields)) return shown;
    }
    _readImage(_field, _display);
    return _fields.picture!;
  }

  /// Makes the picture of the vblank that the GPU has drawn since, from the
  /// local memory then. Called before the memory is read for another use.
  void showPicture() {
    final display = _pending;
    if (display == null) return;
    _pending = null;
    _compute?.takeMemory();
    // the picture is read straight into the plane or the surface that the
    // field output gives for it
    final interlaced = display.smode2.bit0;
    Uint32List? into;
    final scan = _scan(display);
    if (scan != null && GsPsm.isValid(scan.psm)) {
      into = interlaced
          ? _fields.beginField(scan.width, scan.height, 320, scan.height)
          : _fields.beginPicture(scan.width, scan.height, 320, scan.height);
    }
    final taken = _compute?.takeDisplay(into);
    _readImage(_pendingParity, display, taken,
        _pendingGeneration == _scanGeneration);
    _frozen = !interlaced;
  }

  /// What the picture of [display] reads, or null when it is empty.
  GsScan? _scan(_Display display) {
    final (:pmode, :smode2, :dispfb1, :display1, :dispfb2, :display2) =
        display;
    final interlaced = smode2.bit0;
    final useCircuit2 = pmode.bit1;
    if (pmode & 3 == 0) return null;
    final fb = useCircuit2 ? dispfb2 : dispfb1;
    final disp = useCircuit2 ? display2 : display1;
    final magh = (disp >> 23).mask4, magv = (disp >> 27).mask2;
    final width = (((disp >> 32).mask12) + 1) ~/ (magh + 1);
    // the CRT shows at most the visible lines of an NTSC frame, so a taller
    // display rectangle is cut (the video timing here is NTSC only)
    final visible = interlaced ? _visibleLines * 2 : _visibleLines;
    final lines = ((disp >> 44).mask11) + 1;
    final displayLines = lines < visible ? lines : visible;
    final height = interlaced
        ? (displayLines + 1) ~/ 2
        : displayLines ~/ (magv + 1);
    if (width <= 0 || height <= 0 || width > 2048 || height > 2048) {
      return null;
    }
    return (
      width: width,
      height: height,
      psm: (fb >> 15).mask5,
      bp: (fb.mask9) * 32,
      bw: (fb >> 9).mask6,
      x: (fb >> 32).mask11,
      y: (fb >> 43).mask11,
      magv: magv,
      interlaced: interlaced,
      consecutive: smode2.bit1,
    );
  }

  static final _blank = ImageBuffer.empty();

  /// Makes the picture of [display] in the field output: an interlaced one is
  /// a field, any other is the progressive picture. [pixels] are the
  /// converted pixels of the picture when the GPU made them into the target
  /// that the output gave, [width] * [height] of them; without them the
  /// memory is read into that target here.
  void _readImage(int parity, _Display display,
      [Uint32List? pixels, bool completed = false]) {
    final scan = _scan(display);
    if (scan == null) {
      _fields.publishPicture(_blank);
      return;
    }
    final (
      :width,
      :height,
      :psm,
      :bp,
      :bw,
      x: dbx,
      y: dby,
      :magv,
      :interlaced,
      :consecutive,
    ) = scan;
    if (!GsPsm.isValid(psm)) {
      _fields.beginPicture(width, height, width, height)
          .fillRange(0, width * height, 0);
      _fields.commitPicture();
      return;
    }
    final size = width * height;
    final converted = pixels != null && pixels.length == size;
    final out = interlaced
        ? _fields.beginField(width, height, 320, height)
        : _fields.beginPicture(width, height, 320, height);
    if (converted && !identical(pixels, out)) out.setRange(0, size, pixels);
    // FFMD=0 reads alternating source rows; FFMD=1 reads consecutive rows.
    final mem = this.mem;
    // the layout is looked up per row: a row of a page takes its units from
    // one row of the page table
    final layout = mem.layout(psm);
    final table = layout.table;
    final xBits = layout.xBits, yBits = layout.yBits;
    final xMask = (1 << xBits) - 1, yMask = (1 << yBits) - 1;
    final pages = layout.pagesInRow(bw), unitShift = layout.unitShift;
    final words = mem.words;
    final is16 = psm == GsPsm.ct16 || psm == GsPsm.ct16s;
    final is32 = psm == GsPsm.ct32 || psm == GsPsm.ct24;
    for (var y = 0; y < (converted ? 0 : height); y++) {
      final sourceY = interlaced && !consecutive ? y * 2 + parity : y;
      final sy = dby + (interlaced ? sourceY ~/ (magv + 1) : sourceY);
      final row = (sy & yMask) << xBits;
      final rowBase = bp * 64 + (sy >> yBits) * pages * 2048;
      final o = y * width - dbx;
      // a page of the row takes its units from one row of the page table,
      // so the address of the page is taken once for its pixels
      final lastX = dbx + width - 1;
      for (var pg = dbx >> xBits; pg <= lastX >> xBits; pg++) {
        final base = (rowBase + pg * 2048) << unitShift;
        final from = pg << xBits > dbx ? pg << xBits : dbx;
        final to = (pg + 1) << xBits <= lastX ? (pg + 1) << xBits : lastX + 1;
        if (is32) {
          for (var px = from; px < to; px++) {
            out[o + px] = 0xff000000 |
                (words[(base + table[row | (px & xMask)]) & 0xfffff].mask24);
          }
        } else if (is16) {
          for (var px = from; px < to; px++) {
            final i = base + table[row | (px & xMask)];
            final h = words[(i >> 1) & 0xfffff] >>> ((i.mask1) << 4);
            out[o + px] = 0xff000000 |
                (((h >> 10).mask5) << 19) |
                (((h >> 5).mask5) << 11) |
                ((h.mask5) << 3);
          }
        } else {
          for (var px = from; px < to; px++) {
            out[o + px] = _displayColor(
                psm, mem.readAt(psm, base + table[row | (px & xMask)]));
          }
        }
      }
    }
    if (!interlaced) {
      _fields.commitPicture();
    } else if (completed) {
      _fields.commitField(parity);
    } else {
      _fields.publishRawField(parity);
    }
  }

  static int _displayColor(int psm, int raw) {
    if (psm == GsPsm.ct16 || psm == GsPsm.ct16s) {
      final r = (raw.mask5) << 3, g = ((raw >> 5).mask5) << 3;
      final b = ((raw >> 10).mask5) << 3;
      return 0xff000000 | (b << 16) | (g << 8) | r;
    }
    return 0xff000000 | (raw.mask24);
  }
}

extension on GsVertex {
  /// fills the vertex from the current attribute state and a position write
  GsVertex copyFromState(Gs gs, int data, bool withFog) {
    x = data.mask16;
    y = (data >> 16).mask16;
    if (withFog) {
      z = (data >> 32).mask24;
      f = (data >> 56).mask8;
    } else {
      z = (data >> 32).mask32;
      f = gs._fog;
    }
    r = gs._r;
    g = gs._g;
    b = gs._b;
    a = gs._a;
    sBits = gs._sBits;
    tBits = gs._tBits;
    qBits = gs._qBits;
    u = gs._u;
    v = gs._v;
    return this;
  }
}
