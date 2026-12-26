import 'dart:ffi';
import 'dart:typed_data';

import 'package:mp_ps2_silica/mp_ps2_silica.dart';

import '../../../util/int.dart';
import 'gs.dart';
import 'gs_memory.dart';

/// The part of a [Gs] that runs in the native code of mp_ps2_silica: the
/// general registers, the vertex queue, the transfers, the CLUT and the raster.
final class GsSilica implements Finalizable {
  GsSilica() : _gs = gsCreate() {
    _finalizer.attach(this, _gs.cast(), detach: this);
  }

  static final _finalizer = NativeFinalizer(
      Native.addressOf<NativeFunction<Void Function(Pointer<NativeGs>)>>(
              gsDestroy)
          .cast());

  final Pointer<NativeGs> _gs;

  /// the local memory of the GS
  late final Uint32List words =
      gsMemory(_gs).asTypedList(GsMemory.size ~/ 4);

  // the head of the native struct Gs, by 32-bit words
  late final _head = _gs.cast<Uint32>().asTypedList(_accAt + 2);
  static const _clutAt = 128 * 2, _cbpAt = _clutAt + 512;
  static const _curAt = _cbpAt + 2, _vertexWords = 13;
  static const _vertAt = _curAt + _vertexWords;
  static const _orderAt = _vertAt + 4 * _vertexWords;
  static const _countAt = _orderAt + 4;
  static const _accAt = (_countAt + 5 + 1) & ~1;

  int get q => gsGetQ(_gs);
  set q(int bits) => gsSetQ(_gs, bits);

  GsRecorder? _recorder;

  /// Makes a recorder that takes the work of this GS once it is attached.
  GsRecorder createRecorder() => _recorder = GsRecorder._(this);

  Pointer<NativeGs> get native => _gs;

  /// Has the host submit what the recorder queued.
  void drain() => _drain();

  @pragma('vm:prefer-inline')
  void _drain() {
    final recorder = _recorder;
    if (recorder != null && recorder.pending) recorder._onPending!();
  }

  Uint32List get clut =>
      Uint32List.fromList(Uint32List.sublistView(_head, _clutAt, _cbpAt));
  set clut(Uint32List entries) {
    _head.setAll(_clutAt, entries);
    gsStateLoaded(_gs);
  }

  void writeRegister(int reg, int data) {
    gsWriteRegister(_gs, reg, data);
    _drain();
  }

  void packedRun(Uint32List src, int start, int quads, int regs, int nreg,
          int index) {
    gsPackedRun(_gs, src.address, start, quads, regs, nreg, index);
    _drain();
  }

  void hostWords(Uint32List src, int start, int count) {
    gsHostWords(_gs, src.address, start, count);
    _drain();
  }

  void hostWord(int word) {
    gsHostWord(_gs, word);
    _drain();
  }

  int readWord() => gsReadWord(_gs);

  int _reg(int r) => _head[r * 2] | _head[r * 2 + 1] << 32;

  void _setReg(int r, int v) {
    _head[r * 2] = v;
    _head[r * 2 + 1] = v >>> 32;
  }

  /// what a reset of the GS clears
  void reset() {
    _head[_countAt] = 0;
    _head[_countAt + 3] = 0;
    _setReg(0x53, 3);
  }

  /// Copies the state into the fields of [gs].
  void pull(Gs gs) {
    gs
      ..prim = _reg(0)
      ..prmodecont = _reg(0x1a)
      ..prmode = _reg(0x1b)
      ..texclut = _reg(0x1c)
      ..scanmsk = _reg(0x22)
      ..texa = _reg(0x3b)
      ..fogcol = _reg(0x3d)
      ..dimx = _reg(0x44)
      ..dthe = _reg(0x45)
      ..colclamp = _reg(0x46)
      ..pabe = _reg(0x49)
      ..bitbltbuf = _reg(0x50)
      ..trxpos = _reg(0x51)
      ..trxreg = _reg(0x52)
      ..trxdir = _reg(0x53);
    for (var n = 0; n < 2; n++) {
      gs.contexts[n]
        ..tex0 = _reg(0x06 + n)
        ..clamp = _reg(0x08 + n)
        ..tex1 = _reg(0x14 + n)
        ..xyoffset = _reg(0x18 + n)
        ..miptbp1 = _reg(0x34 + n)
        ..miptbp2 = _reg(0x36 + n)
        ..scissor = _reg(0x40 + n)
        ..alpha = _reg(0x42 + n)
        ..test = _reg(0x47 + n)
        ..fba = _reg(0x4a + n)
        ..frame = _reg(0x4c + n)
        ..zbuf = _reg(0x4e + n);
    }
    gs.raster.residentClut = Uint32List.sublistView(_head, _clutAt, _cbpAt);
    gs.raster.clutBases = (_head[_cbpAt], _head[_cbpAt + 1]);
    final h = _head;
    const c = _curAt, n = _countAt;
    gs.nativeFields = [
      h[c + 3], h[c + 4], h[c + 5], h[c + 6], h[c + 7], //
      h[c + 8], h[c + 9], h[c + 10], h[c + 11], h[c + 12],
      h[n], h[n + 1], h[n + 2], h[n + 3], h[n + 4], h[_accAt] | h[_accAt + 1] << 32,
    ];
    for (var i = 0; i < 3; i++) {
      final at = _vertAt + h[_orderAt + i] * _vertexWords;
      gs.vertices[i]
        ..x = h[at]
        ..y = h[at + 1]
        ..z = h[at + 2]
        ..r = h[at + 3]
        ..g = h[at + 4]
        ..b = h[at + 5]
        ..a = h[at + 6]
        ..f = h[at + 7]
        ..sBits = h[at + 8]
        ..tBits = h[at + 9]
        ..qBits = h[at + 10]
        ..u = h[at + 11]
        ..v = h[at + 12];
    }
  }

  /// Takes the state from the fields of [gs].
  void push(Gs gs) {
    _setReg(0, gs.prim);
    _setReg(0x1a, gs.prmodecont);
    _setReg(0x1b, gs.prmode);
    _setReg(0x1c, gs.texclut);
    _setReg(0x22, gs.scanmsk);
    _setReg(0x3b, gs.texa);
    _setReg(0x3d, gs.fogcol);
    _setReg(0x44, gs.dimx);
    _setReg(0x45, gs.dthe);
    _setReg(0x46, gs.colclamp);
    _setReg(0x49, gs.pabe);
    _setReg(0x50, gs.bitbltbuf);
    _setReg(0x51, gs.trxpos);
    _setReg(0x52, gs.trxreg);
    _setReg(0x53, gs.trxdir);
    for (var n = 0; n < 2; n++) {
      final c = gs.contexts[n];
      _setReg(0x06 + n, c.tex0);
      _setReg(0x08 + n, c.clamp);
      _setReg(0x14 + n, c.tex1);
      _setReg(0x18 + n, c.xyoffset);
      _setReg(0x34 + n, c.miptbp1);
      _setReg(0x36 + n, c.miptbp2);
      _setReg(0x40 + n, c.scissor);
      _setReg(0x42 + n, c.alpha);
      _setReg(0x47 + n, c.test);
      _setReg(0x4a + n, c.fba);
      _setReg(0x4c + n, c.frame);
      _setReg(0x4e + n, c.zbuf);
    }
    final h = _head;
    h.setAll(_clutAt, gs.raster.residentClut);
    final (cbp0, cbp1) = gs.raster.clutBases;
    h[_cbpAt] = cbp0;
    h[_cbpAt + 1] = cbp1;
    final f = gs.nativeFields;
    h.setRange(_curAt + 3, _curAt + _vertexWords, f);
    h.setRange(_countAt, _countAt + 5, f, 10);
    h[_accAt] = f[15].mask32;
    h[_accAt + 1] = f[15] >>> 32;
    for (var i = 0; i < 4; i++) {
      h[_orderAt + i] = i;
    }
    for (var i = 0; i < 3; i++) {
      final v = gs.vertices[i];
      h.setAll(_vertAt + i * _vertexWords, [
        v.x, v.y, v.z, v.r, v.g, v.b, v.a, v.f, v.sBits, v.tBits, v.qBits, //
        v.u, v.v,
      ]);
    }
    gsStateLoaded(_gs);
  }
}

/// The recorder of src/ps2/record.slc, which makes the runs of the compute GS
/// from the work of a [GsSilica]. The host submits them after the native call
/// that queued them, as the module calls no GPU function.
final class GsRecorder {
  GsRecorder._(this._owner) : _rec = recCreate(_owner._gs) {
    if (_rec == nullptr) throw StateError('out of native memory');
  }

  final GsSilica _owner;
  final Pointer<NativeRecorder> _rec;
  void Function()? _onPending;

  // the head of the native struct Rec, by 32-bit words
  static const _dirtyAt = 8, _runsAt = 24, _runWords = 6, _maxRuns = 64;
  late final _head =
      _rec.cast<Uint32>().asTypedList(_runsAt + _maxRuns * _runWords);

  // the buffers hold twice the room of a run, as in record.slc
  late final _prims = recBuffer(_rec, 0).asTypedList(2 * 262144 * 28);
  late final _data = recBuffer(_rec, 1).asTypedList(2 * 16 * 1024 * 1024);
  late final _steps = recBuffer(_rec, 2).asTypedList(2 * 65536 * 4);
  late final _params = recBuffer(_rec, 3).asTypedList(2 * 65536 * 64);

  bool get pending => _head[0] | _head[1] != 0;
  int get runCount => _head[0];
  set runCount(int n) => _head[0] = n;
  bool get download => _head[1] != 0;
  set download(bool value) => _head[1] = value ? 1 : 0;
  int get failed => _head[2];

  /// the CLUT version that the next primitive takes
  int get version => _head[4];

  /// the pages written since they were fetched, as a bit set
  late final Uint32List dirty =
      Uint32List.sublistView(_head, _dirtyAt, _dirtyAt + 16);

  /// Takes the work of the GS from now on. [onPending] is called when runs or
  /// a transfer to the host wait.
  void attach(void Function() onPending) {
    _onPending = onPending;
    gsSetRecorder(_owner._gs, _rec);
  }

  /// Gives the work back to the raster and releases the recorder.
  void dispose() {
    gsSetRecorder(_owner._gs, nullptr);
    if (identical(_owner._recorder, this)) _owner._recorder = null;
    recDestroy(_rec);
  }

  void close() => recClose(_rec);
  void submit() => recSubmit(_rec);

  void step(int kind, int threads, List<int> params) {
    final words = Uint32List.fromList(params);
    recStep(_rec, kind, threads, words.address, words.length);
  }

  /// The primitives, the data, the steps with their number, and the
  /// parameters of run [k].
  (Uint32List, Uint32List, Uint32List, int, Uint32List) run(int k) {
    final h = _head, at = _runsAt + k * _runWords;
    final prim = h[at] * 28, data = h[at + 2], step = h[at + 4];
    final steps = h[at + 5];
    return (
      Uint32List.sublistView(_prims, prim, prim + h[at + 1] * 28),
      Uint32List.sublistView(_data, data, data + h[at + 3]),
      Uint32List.sublistView(_steps, step * 4, (step + steps) * 4),
      steps,
      Uint32List.sublistView(_params, step * 64, (step + steps) * 64),
    );
  }
}
