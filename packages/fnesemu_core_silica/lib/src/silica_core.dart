import 'dart:convert';
import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/core_provider.dart';

import 'bindings.dart';

/// What the core API asks of a core without running it.
final class SilicaCoreSpec {
  const SilicaCoreSpec(
      {required this.core,
      required this.system,
      required this.clockHz,
      required this.scanlines,
      required this.clocksInScanline,
      required this.sampleRate,
      required this.stateVersion,
      required this.oldestState,
      required this.controls,
      required this.axes,
      this.biosSize = 0,
      this.sram});

  final SilicaCoreId core;
  final String system;
  final int clockHz, scanlines, clocksInScanline, sampleRate;
  final int stateVersion, oldestState;

  /// the native core takes the buttons and the axes by their place here
  final List<PadControl> controls;
  final List<PadAxis> axes;

  /// the bytes of the BIOS area, which the identity of the media covers
  final int biosSize;

  /// the name of the store of the SRAM
  final String? sram;
}

/// The core API on a core in native code. All of a frame runs there; this only
/// passes the input, the media and the results.
final class SilicaCore extends Core implements FieldOutputConfig {
  SilicaCore(this.spec, [CoreApi? api])
      : _api = api ?? coreApi(spec.core.index).ref {
    _sector = NativeCallable.isolateLocal(_readSector, exceptionalReturn: 0)
      ..keepIsolateAlive = false;
    _core = _api.create
        .asFunction<Pointer<Void> Function(Pointer<Void>)>()(
            _sector.nativeFunction.cast());
    if (_core == nullptr) throw StateError('out of native memory');
  }

  final SilicaCoreSpec spec;
  final CoreApi _api;
  late final NativeCallable<SectorFunction> _sector;
  late final Pointer<Void> _core;

  late final _run =
      _api.run.asFunction<int Function(Pointer<Void>, int)>();
  late final _buffer =
      _api.buffer.asFunction<Pointer<Void> Function(Pointer<Void>, int)>();
  late final _load =
      _api.load.asFunction<int Function(Pointer<Void>, int, int)>();
  late final _get = _api.get.asFunction<int Function(Pointer<Void>, int)>();
  late final _set =
      _api.set.asFunction<void Function(Pointer<Void>, int, int)>();
  late final _data =
      _api.data.asFunction<Pointer<Void> Function(Pointer<Void>, int)>();

  @override
  void dispose() {
    _api.destroy.asFunction<void Function(Pointer<Void>)>()(_core);
    _sector.close();
  }

  // ---- the timing ----

  @override
  int get systemClockHz => spec.clockHz;

  @override
  int get scanlinesInFrame => spec.scanlines;

  @override
  int get clocksInScanline => spec.clocksInScanline;

  // ---- the input and the output ----

  @override
  List<PadControl> get controls => spec.controls;

  @override
  List<PadAxis> get axes => spec.axes;

  void _passInput() {
    var held = 0, sticks = 0;
    for (final (i, control) in spec.controls.indexed) {
      if (padPort.isPressed(0, control.button)) held |= 1 << i;
    }
    for (final (i, axis) in spec.axes.indexed) {
      final v = (padPort.axis(0, axis).clamp(-1.0, 1.0) * 127).round();
      sticks |= v.toUnsigned(8) << (i * 8);
    }
    _set(_core, CoreSet.buttons, held);
    _set(_core, CoreSet.axes, sticks);
    _set(_core, CoreSet.unixSeconds,
        DateTime.now().millisecondsSinceEpoch ~/ 1000);
  }

  void Function(AudioBuffer) _onAudio = (_) {};

  @override
  void onAudio(void Function(AudioBuffer) onAudio) => _onAudio = onAudio;

  /// The buffers of the latest pictures, by turns: the memory of a new one costs
  /// more than the copy.
  final _pictures = List.filled(3, Uint32List(0));
  var _picture = 0;

  @override
  ImageBuffer imageBuffer() {
    final width = _get(_core, CoreGet.imageWidth);
    final height = _get(_core, CoreGet.imageHeight);
    if (width == 0 || height == 0) return ImageBuffer.empty();
    // a copy, as the core makes the next picture in the same memory
    final size = width * height;
    var pixels = _pictures[_picture];
    if (pixels.length != size) {
      _pictures[_picture] = pixels = Uint32List(size);
    }
    _picture = (_picture + 1) % _pictures.length;
    pixels.setRange(0, size,
        _data(_core, CoreData.image).cast<Uint32>().asTypedList(size));
    return ImageBuffer(width, height, pixels,
        displayWidth_: _get(_core, CoreGet.displayWidth),
        displayHeight: _get(_core, CoreGet.displayHeight));
  }

  @override
  List<FieldOutputConfig> get fieldOutputs => [this];

  @override
  set mode(Deinterlace value) =>
      _set(_core, CoreSet.deinterlace, value.index);

  // ---- the GPU ----

  ComputeSink? _sink;

  /// The core opens the adapter of [sink] itself and draws there.
  @override
  set computeSink(ComputeSink? sink) {
    if (identical(sink, _sink)) return;
    _sink = sink;
    if (sink == null) {
      _set(_core, CoreSet.noGpu, 0);
    } else if (!_pass(CoreLoad.gpu, utf8.encode(sink.name))) {
      final error = _gpuError();
      _set(_core, CoreSet.noGpu, 0);
      _sink = null;
      throw StateError(error);
    }
  }

  String _gpuError() {
    final text = _data(_core, CoreData.error).cast<Uint8>();
    if (text == nullptr) return 'the GPU failed';
    var n = 0;
    while (text[n] != 0) {
      n++;
    }
    return utf8.decode(text.asTypedList(n), allowMalformed: true);
  }

  // ---- the execution ----

  final _result = ExecResult(0, false, false);

  @override
  ExecResult runFrame(int scanlines) {
    if (scanlines <= 0) return ExecResult(0, false, false);
    _passInput();
    _passDisc();
    final before = _get(_core, CoreGet.clocks);
    final result = _run(_core, scanlines);
    if (result == runFailed) throw StateError(_gpuError());
    final stopped = result == runStopped;
    final sram = _sram;
    if (sram != null) {
      final to = _get(_core, CoreGet.sramTo);
      for (var a = _get(_core, CoreGet.sramFrom); a < to; a++) {
        sram.write8(a, _sramView[a]);
      }
    }
    final samples = _get(_core, CoreGet.audio);
    if (samples > 0) {
      _onAudio(AudioBuffer(
          spec.sampleRate,
          2,
          Float32List.fromList(_data(_core, CoreData.audio)
              .cast<Float>()
              .asTypedList(samples))));
    }
    return _result
      ..elapsedClocks = _get(_core, CoreGet.clocks) - before
      ..stopped = stopped
      ..scanlineRendered = !stopped;
  }

  @override
  ExecResult exec(bool step) => runFrame(1);

  @override
  void reset() =>
      _api.reset.asFunction<void Function(Pointer<Void>)>()(_core);

  // ---- the media ----

  bool _pass(int what, Uint8List bytes) {
    _buffer(_core, bytes.length)
        .cast<Uint8>()
        .asTypedList(bytes.length)
        .setAll(0, bytes);
    return _load(_core, what, bytes.length) == 0;
  }

  late int _biosHash = stateMediaHash(Uint8List(spec.biosSize));

  @override
  void setBiosFiles(List<Uint8List> files) {
    if (files.isEmpty) return;
    if (!_pass(CoreLoad.bios, files.first)) {
      throw const FormatException('not a BIOS of this core');
    }
    final area = Uint8List(spec.biosSize), bios = files.first;
    area.setRange(0, min(area.length, bios.length), bios);
    _biosHash = stateMediaHash(area);
  }

  @override
  void setRom(Uint8List body) {
    if (!_pass(CoreLoad.rom, body)) {
      throw const FormatException('not an executable of this core');
    }
  }

  Sram? _sram;
  late final _sramView = _data(_core, CoreData.sram)
      .cast<Uint8>()
      .asTypedList(_get(_core, CoreGet.sramSize));

  @override
  void setSram(Sram sram) {
    final name = spec.sram;
    if (name == null) return;
    final memory = _sramView;
    sram.init(StorageKey.of(spec.system, StorageKey.sram, name),
        Uint8List.fromList(memory));
    for (var a = 0; a < memory.length; a++) {
      memory[a] = sram.read8(a);
    }
    _sram = sram;
  }

  CdromDrive? _drive;
  int _discId = -1;
  bool _discReady = false;

  /// Completes when the core knows what the disc is.
  @override
  Future<void> setCdromDrive(CdromDrive drive) async {
    _drive = drive;
    _discId = -1;
    _discReady = false;
    _passDisc();
    while (_drive == drive && _get(_core, CoreGet.discPending) != 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  /// Tells the core about a disc that was inserted or removed.
  void _passDisc() {
    final drive = _drive;
    if (drive == null) return;
    final status = drive.status;
    final ready = status.isReady;
    if (ready == _discReady && status.discId == _discId) return;
    _discReady = ready;
    _discId = status.discId;
    drive.clearEvents();
    final first = drive.firstDataLba;
    _set(_core, CoreSet.discData, first ?? 0);
    _set(_core, CoreSet.discSectors, status.toc.totalSectors);
    _set(_core, CoreSet.discReady, ready && first != null ? 1 : 0);
  }

  int _readSector(int lba, Pointer<Uint8> to) {
    final raw = _drive?.read(lba);
    if (raw == null) return -1;
    final n = raw.length < 2352 ? raw.length : 2352;
    to.asTypedList(2352).setRange(0, n, raw);
    return raw.length;
  }

  // ---- the saved states ----

  @override
  int get stateMedia {
    final toc = _drive?.status.toc;
    return stateMediaHashAll(_biosHash, [
      if (toc != null) ...[
        for (final t in toc.tracks) ...[t.startLba, t.sectors],
        toc.totalSectors,
      ],
    ]);
  }

  @override
  Uint8List saveState() {
    final size = _api.save.asFunction<int Function(Pointer<Void>)>()(_core);
    if (size == 0) throw StateError('no room for the state');
    final w = StateWriter(spec.system, spec.stateVersion, stateMedia,
        frame: elapsedFrames)
      ..raw(_buffer(_core, 0).cast<Uint8>().asTypedList(size));
    return w.take();
  }

  @override
  void loadState(Uint8List state) {
    final s = StateReader(state, spec.system, spec.stateVersion, stateMedia,
        minimumVersion: spec.oldestState);
    _set(_core, CoreSet.stateVersion, s.version);
    if (!_pass(CoreLoad.state, s.rest)) {
      throw const StateMismatch('the layout of the native core');
    }
  }
}
