import 'dart:async';
import 'dart:core';
import 'dart:math';
import 'dart:typed_data';

import 'core_factory.dart';
import 'debugger.dart';
import 'src/benchmark_metrics.dart';
import 'src/cdrom_drive.dart';
import 'src/compute_sink.dart';
import 'src/core.dart';
import 'src/field_output.dart' show Deinterlace, FieldOutputConfig;
import 'src/input_sequence.dart';
import 'src/internal/frame_counter.dart';
import 'src/internal/frame_pacer.dart';
import 'src/media_decoder.dart';
import 'src/pad_button.dart';
import 'src/pad_source.dart';
import 'src/sram.dart';
import 'src/types.dart';
import 'src/util/debug.dart';
import 'src/util/state.dart';

class CoreControllerState {
  bool _running = false;
  bool get running => _running;
  set running(bool running) {
    _running = running;
    _notifier(this);
  }

  final void Function(CoreControllerState) _notifier;
  CoreControllerState(void Function(CoreControllerState) notifier)
      : _notifier = notifier;
}

/// The timing of a [CoreController.benchmark] run.
class BenchmarkTiming {
  /// the measured frames
  final int frames;

  /// the real time of the measured frames, with the time given to the UI
  final int wallUs;

  /// the time spent in the core, with the picture handed to the UI
  final int coreUs;

  final Map<String, Object>? metrics;

  const BenchmarkTiming(this.frames, this.wallUs, this.coreUs, [this.metrics]);

  double get fps => wallUs == 0 ? 0 : frames * 1e6 / wallUs;
  double get coreFps => coreUs == 0 ? 0 : frames * 1e6 / coreUs;
}

/// A Controller of the emulator core.
/// The external GUI should kick `run`. then subscribe `controller.*stream`
class CoreController {
  final void Function(AudioBuffer) _onAudio;
  final void Function(ImageBuffer) _onImage;

  final CoreControllerState _state;
  final Sram _sram;

  /// [yieldEventLoop] yields once without a pacing delay.
  /// Hosts can supply a task queue instead of a timer.
  /// Without a hook, yields wait [frameYieldUs] microseconds rounded up to milliseconds.
  /// Frame deadlines and waits while ahead of real time still use timers.
  CoreController(onStateChange, this._onAudio, this._onImage, this._sram,
      {Future<void> Function()? yieldEventLoop})
      : _state = CoreControllerState(onStateChange),
        _yieldEventLoop = yieldEventLoop ?? _defaultYield,
        _minimumYieldUs = yieldEventLoop == null ? frameYieldUs : 0;

  final Future<void> Function() _yieldEventLoop;
  final int _minimumYieldUs;

  static Future<void> _defaultYield() => Future<void>.delayed(
      const Duration(milliseconds: (frameYieldUs + 999) ~/ 1000));

  Core _core = Core();
  late final Debugger debugger =
      Debugger(_core, onRun: _runExecution, onStop: _stopExecution);

  /// id of the running system (CoreSystem.id), empty if none
  String get system => _system;
  String _system = "";

  bool acceptsDisc(CoreSystem media) {
    final loaded = CoreFactory.systemOrNull(_system);
    return loaded != null && loaded.disc == media.id;
  }

  /// replaces the core with a new one of [system] (CoreSystem.id), loaded
  /// with [bios] and [rom]. without [rom], the core boots its BIOS.
  /// the emulation is stopped during the replacement, and stays stopped.
  /// If loading fails, no core is loaded and the previous sram is kept.
  Future<void> init(String system,
      {Uint8List? rom,
      List<Uint8List> bios = const [],
      CdromDrive? drive}) async {
    final metadata = CoreFactory.system(system);
    await stop();

    // Dispose before construction can retire runtimes and reuse their memory.
    // Graphics cleanup may still access the old runtime and guest buffers.
    _core.dispose();
    _core = Core();
    _system = "";
    debugger.setCore(_core);

    // setRom() switches the shared sram to the new rom
    final sramId = _sram.id;
    final sramData = Uint8List.fromList(_sram.data);

    Core? created;
    final Core core;
    try {
      core = created = CoreFactory.of(system);
      core.prepareComputeSink(_computeSink);
      // Load factory BIOS data before attaching persistent backup storage.
      // Saved contents must take precedence over bundled initial images.
      core
        ..setBiosFiles(bios)
        ..setSram(_sram)
        ..onAudio(_audio);

      if (rom != null) {
        core.setRom(rom);
      }
      if (drive != null) await core.setCdromDrive(drive);
    } catch (_) {
      created?.dispose();
      _restoreSram(sramId, sramData);
      rethrow;
    }

    _core = core
      ..input = _input
      ..computeSink = _computeSink
      ..fieldOutputs.forEach(_configure)
      ..mediaDecoder = _mediaDecoder;
    _system = system;
    debugger.setCore(_core,
        paletteCount: metadata.debugPaletteCount,
        vramBits: metadata.debugVramBits);

    await reset();
  }

  void _restoreSram(String id, Uint8List data) {
    if (_sram.id == id) {
      return;
    }

    if (id.isEmpty) {
      _sram.reset();
    } else {
      _sram.init(id, data);
    }
  }

  int _currentCpuClocks = 0;

  int _scanline = 0;

  bool _stopRequested = false;

  // Default timer yield within the core's frame period. Zero still lets the
  // event loop run once between frames, but a core behind real time does
  // not lose time to the timer.
  static const frameYieldUs =
      int.fromEnvironment('FRAME_YIELD_US', defaultValue: 0);

  /// The lag behind the real time that [run] catches up. It is shorter than
  /// the audio that the app buffers before it starts to play.
  static const catchUpUs = 50000;

  /// runs emulation continuously
  Future<void> run() {
    debugger.cancelExecution();
    return _runExecution();
  }

  Future<void> _runExecution() async {
    if (_system.isEmpty || _state.running) {
      return;
    }

    final fpsCounter =
        FrameCounter(duration: const Duration(milliseconds: 500));

    // the emulation proceeds by the real time elapsed. a lag of up to
    // [catchUpUs], as after a stall of the host, is caught up by running the
    // frames without waiting, so the audio stays continuous. when the core is
    // slower than that, the clocks behind are dropped instead: the emulation
    // slows down and the UI keeps running.
    final watch = Stopwatch()..start();
    int lastUs = 0;
    final framePacer = FramePacer(maxLagUs: catchUpUs);
    double targetClocks = _currentCpuClocks.toDouble();

    _state.running = true;
    debugger.executionStarted();
    _stopRequested = false;
    try {
      while (!_stopRequested) {
        final nowUs = watch.elapsedMicroseconds;
        final clocksPerUs = _core.systemClockHz / 1000000;
        targetClocks += (nowUs - lastUs) * clocksPerUs;
        lastUs = nowUs;

        if (_currentCpuClocks >= targetClocks) {
          // ahead of the real time
          await Future.delayed(const Duration(milliseconds: 1));
          continue;
        }

        if (_runFrame() case final wait?) {
          // the core stopped in the frame for the GPU; the rest of the frame
          // runs when the results have come
          await wait.catchError((Object _) {});
          continue;
        }
        fpsCounter.count();
        final fps = fpsCounter.fps(DateTime.now());
        if (fps != null) {
          _fps = fps;
          debugger.sampleJitUsage();
          _fpsStream.add(fps);
        }

        // Follow the core's frame period so audio keeps up with playback.
        // Read it again because software can change video timing.
        final clocksInFrame = _core.clocksPerFrame;
        final frameEndUs = watch.elapsedMicroseconds;
        final frameDeadlineUs = framePacer.advance(
            clocksPerFrame: clocksInFrame,
            clockHz: _core.systemClockHz,
            minimumDeadlineUs: frameEndUs + _minimumYieldUs);
        if (frameDeadlineUs > frameEndUs + _minimumYieldUs) {
          await Future.delayed(Duration(
              milliseconds: (frameDeadlineUs - frameEndUs + 999) ~/ 1000));
        } else {
          await _yieldEventLoop();
        }

        // keeps up to [catchUpUs], and at least 1 frame, behind
        final maxBehind =
            max(clocksInFrame, catchUpUs * clocksPerUs).toDouble();
        final behind = targetClocks - _currentCpuClocks;
        if (behind > maxBehind) {
          targetClocks = _currentCpuClocks + maxBehind;
        }
      }
    } finally {
      _stopRequested = false;
      _state.running = false;
      debugger.executionStopped();
    }
  }

  // true while a benchmark drops the audio
  bool _muted = false;

  void _audio(AudioBuffer buffer) {
    if (!_muted) _onAudio(buffer);
  }

  /// Runs [warmup] then up to [measure] frames as fast as the core can, showing
  /// the pictures and dropping the audio, until [limit] or [stop]. [input], in
  /// the syntax of `src/input_sequence.dart`, replaces the source on controller
  /// 0; its frame 0 is the first warmup frame.
  Future<BenchmarkTiming> benchmark(
      {required int warmup,
      required int measure,
      Duration limit = const Duration(seconds: 20),
      bool collectMetrics = gpuMetricsEnabled,
      String? input,
      void Function(int frames)? onProgress}) async {
    if (_system.isEmpty) {
      throw StateError('CoreController.benchmark: no core is loaded');
    }
    await stop();
    final script = input == null || input.isEmpty
        ? null
        : PadScript(input, _core.buttons, _core.axes);
    final source = _input;
    if (script != null) _core.input = script;
    final wall = Stopwatch(), inCore = Stopwatch();
    BenchmarkMetrics? metrics;
    final sink = _computeSink;
    final sourceMetrics = sink is ComputeMetricsSource ? sink as ComputeMetricsSource : null;
    final previousMetrics = sourceMetrics?.metricsEnabled;
    if (collectMetrics) sourceMetrics?.metricsEnabled = true;
    final fpsCounter =
        FrameCounter(duration: const Duration(milliseconds: 500));
    var frames = 0;
    _state.running = true;
    _stopRequested = false;
    _muted = true;
    try {
      for (var i = 0; i < warmup + measure && !_stopRequested; i++) {
        final measuring = i >= warmup;
        script?.step(i);
        if (i == warmup) {
          if (collectMetrics) {
            metrics = BenchmarkMetrics(_computeSink, renderMetrics: _system == 'dc');
          }
          wall.start();
        }
        final start = metrics == null ? 0 : wall.elapsedMicroseconds;
        if (measuring) inCore.start();
        var wait = metrics == null ? _runFrame() : metrics.run<Future<void>?>(_runFrame);
        while (wait != null) {
          // the time waiting for the GPU results is not in the core
          inCore.stop();
          final before = metrics == null ? 0 : wall.elapsedMicroseconds;
          final reason = metrics == null ? '' : _core.computeWaitReason;
          await wait.catchError((Object _) {});
          metrics?.wait(reason, wall.elapsedMicroseconds - before);
          if (measuring) inCore.start();
          wait = metrics == null ? _runFrame() : metrics.run<Future<void>?>(_runFrame);
        }
        inCore.stop();
        fpsCounter.count();
        final fps = fpsCounter.fps(DateTime.now());
        if (fps != null) {
          _fps = fps;
          debugger.sampleJitUsage();
          _fpsStream.add(fps);
        }
        if (measuring) {
          frames++;
          onProgress?.call(frames);
          if (wall.elapsed >= limit) {
            metrics?.frame(wall.elapsedMicroseconds - start);
            break;
          }
        }
        // yields the event loop as normal execution does without FPS pacing
        final beforeYield = metrics == null ? 0 : wall.elapsedMicroseconds;
        await _yieldEventLoop();
        if (metrics != null) {
          final now = wall.elapsedMicroseconds;
          metrics.wait('yield', now - beforeYield, yieldOnly: true);
          metrics.frame(now - start);
        }
      }
    } finally {
      wall.stop();
      if (collectMetrics && previousMetrics != null) sourceMetrics!.metricsEnabled = previousMetrics;
      _core.input = source;
      _muted = false;
      _stopRequested = false;
      _state.running = false;
    }
    return BenchmarkTiming(
        frames, wall.elapsedMicroseconds, inCore.elapsedMicroseconds,
        metrics?.report(_core.computeStartupMetrics));
  }

  /// the media identity of the loaded core ([Core.stateMedia]); the
  /// emulation is stopped while it is read, and resumed if it was running
  Future<int> stateMedia() async {
    if (_system.isEmpty) {
      throw StateError('CoreController.stateMedia: no core is loaded');
    }
    final wasRunning = _state.running;
    await stop();
    try {
      return _core.stateMedia;
    } finally {
      if (wasRunning) run();
    }
  }

  /// stop emulation
  Future<void> stop() {
    debugger.cancelExecution();
    return _stopExecution();
  }

  Future<void> _stopExecution() async {
    _stopRequested = true;

    while (_state.running) {
      await Future.delayed(const Duration());
    }

    return;
  }

  /// captures the state of the loaded core at a frame boundary.
  /// the emulation is stopped while the state is captured, and resumed if
  /// it was running. throws a StateError if no core is loaded, and whatever
  /// [Core.saveState] throws if the core cannot save.
  Future<Uint8List> saveState() async {
    if (_system.isEmpty) {
      throw StateError('CoreController.saveState: no core is loaded');
    }
    final wasRunning = _state.running;
    await stop();
    try {
      if (_core.computeWait() case final wait?) {
        await wait.catchError((Object _) {});
      }
      return _core.saveState();
    } finally {
      if (wasRunning) run();
    }
  }

  /// restores a state captured by [saveState] into the loaded core.
  /// the emulation is stopped while the state is restored, and resumed if
  /// it was running. an error of the core, such as a state of another media
  /// or format version, is passed to the caller and the core is left as it
  /// was before the call, apart from the frame position.
  Future<void> loadState(Uint8List state) async {
    if (_system.isEmpty) {
      throw StateError('CoreController.loadState: no core is loaded');
    }
    final wasRunning = _state.running;
    await stop();
    try {
      _core.loadState(state);
      _core.elapsedFrames = StateHeader.of(state).frame;
      _currentCpuClocks = _scanline = 0;
      _renderAll();
    } finally {
      if (wasRunning) run();
    }
  }

  /// reset emulation. keep run/stop state
  Future<void> reset() async {
    final wasRunning = _state.running;
    await stop();
    _fps = 0.0;
    _fpsStream.add(_fps);
    _currentCpuClocks = _scanline = 0;
    _core.reset();
    debugger.reset();
    _renderAll();
    if (wasRunning) run();
  }

  /// Executes one frame and shows its picture unless the emulation stops.
  /// Returns what to await before the rest of the frame when the core stops
  /// in it for the GPU.
  Future<void>? _runFrame() {
    final core = _core;
    if (!debugger.needsInstructionLoop) {
      // the core runs the rest of the frame by itself
      final result = core.runFrame(core.scanlinesInFrame - _scanline);
      _currentCpuClocks = result.elapsedClocks;
      if (result.stopped) {
        _scanline = 0;
        _stopRequested = true;
        return null;
      }
      if (result.linesLeft > 0) {
        _scanline = core.scanlinesInFrame - result.linesLeft;
        return core.computeWait() ?? Future.value();
      }
    } else {
      while (_scanline < core.scanlinesInFrame) {
        if (!_runScanLine()) {
          return null;
        }
      }
    }

    _scanline = 0;
    core.elapsedFrames++;

    if (debugger.stopAfterFrame) {
      _stopRequested = true;
    }

    _renderAll();
    return null;
  }

  /// for debugger: executes emulation during 1 scanline
  /// returns false if the emulation is stopped
  bool _runScanLine() {
    bool cpuExecuted = true;
    while (true) {
      if (cpuExecuted && debugger.logEnabled) {
        debugger.recordTrace();
        cpuExecuted = false;
      }

      final result = _core.exec(debugger.stepInstructions);
      debugger.completeTrace(result);
      _currentCpuClocks = result.elapsedClocks;
      if (result.stopped) {
        _stopRequested = true;
        return false;
      }
      cpuExecuted = result.executed(debugger.executionCpuNo);
      if (result.scanlineRendered) _scanline++;
      if (debugger.shouldPause(result, debugStatus.clock)) {
        if (_scanline >= _core.scanlinesInFrame) _scanline = 0;
        _renderAll();
        _stopRequested = true;
        return false;
      }
      if (result.scanlineRendered) break;
    }

    if (debugger.stopAfterLine) {
      if (_scanline >= _core.scanlinesInFrame) _scanline = 0;
      _renderAll();
      _stopRequested = true;
      return false;
    }
    return true;
  }

  void _renderAll() {
    _onImage(_core.imageBuffer());
    debugger.pushStream(frameRendered: true);
  }

  // calculated fps
  double _fps = 0.0;

  // screen/audio/fps
  final _fpsStream = StreamController<double>.broadcast();

  // provides fps value
  Stream<double> get fpsStream => _fpsStream.stream;

  PadSource _input = const NoPadSource();

  /// the cores read the controllers from this source
  PadSource get input => _input;
  set input(PadSource source) {
    _input = source;
    _core.input = source;
  }

  ComputeSink? _computeSink;

  /// the loaded core and the cores loaded later run their video chips on
  /// this GPU; null draws in the cores
  ComputeSink? get computeSink => _computeSink;
  set computeSink(ComputeSink? sink) {
    _computeSink = sink;
    _core.computeSink = sink;
  }

  Deinterlace _deinterlace = Deinterlace.weave;

  /// how interlaced pictures are filled in the loaded core and the cores
  /// loaded later
  Deinterlace get deinterlace => _deinterlace;
  set deinterlace(Deinterlace mode) {
    _deinterlace = mode;
    _core.fieldOutputs.forEach(_configure);
  }

  void _configure(FieldOutputConfig output) => output.mode = _deinterlace;

  MediaDecoder? _mediaDecoder;

  /// the loaded core and the cores loaded later decode the movies and the
  /// music of their media with this; null plays them without a picture or
  /// sound
  MediaDecoder? get mediaDecoder => _mediaDecoder;
  set mediaDecoder(MediaDecoder? decoder) {
    _mediaDecoder = decoder;
    _core.mediaDecoder = decoder;
  }

  // returns the core's buttons with their suggested positions
  List<PadControl> get controls => _core.controls;

  // returns a list of core's buttons
  List<PadButton> get buttons => _core.buttons;

  // returns a list of core's analog axes
  List<PadAxis> get axes => _core.axes;
}
