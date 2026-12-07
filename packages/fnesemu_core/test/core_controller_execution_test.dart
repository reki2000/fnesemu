import 'dart:async';
import 'dart:typed_data';

import 'package:fnesemu_core/app_api.dart';
import 'package:fnesemu_core/src/core_module.dart';
import 'package:fnesemu_core/src/internal/core_registry.dart';
import 'package:test/test.dart';

void main() {
  late _TimingCore core;
  setUp(() {
    final installed = installedCoreModules.toList();
    addTearDown(() => registerCoreModules(installed));
    core = _TimingCore();
    registerCoreModules([_TimingModule(core)]);
  });

  test('a host yield does not replace the wait for the frame deadline', () async {
    // Force a future deadline even if the host pauses during the frame.
    // The timer is queued as a microtask, so this does not wait in real time.
    core.clockHz = 1;
    core.frameClocks = 1 << 30;
    final delays = <Duration>[];
    var yielded = false;
    final controller = CoreController((_) {}, (_) {}, (_) {}, Sram(),
        yieldEventLoop: () async {
      yielded = true;
    });
    await controller.init('test');
    await _runWithQueuedTimers(controller, delays);
    expect(yielded, isFalse);
    expect(delays.any((d) => d > const Duration(milliseconds: 2)), isTrue);
    expect(core.frames, 1);
  });

  test('late frames use the host yield without an artificial timer delay',
      () async {
    // The first frame period has zero whole microseconds.
    // Stopwatch resolution and frame execution time cannot change that.
    core.clockHz = 1000000000;
    final delays = <Duration>[];
    var yielded = false;
    final controller = CoreController((_) {}, (_) {}, (_) {}, Sram(),
        yieldEventLoop: () async {
      yielded = true;
    });
    await controller.init('test');
    await _runWithQueuedTimers(controller, delays);
    // Startup can request a real-time catch-up wait; the frame uses the hook.
    expect(delays.every((d) => d == const Duration(milliseconds: 1)), isTrue);
    expect(yielded, isTrue);
    expect(core.frames, 1);
  });

  test('the default yield keeps the native frame delay', () async {
    core.clockHz = 1000000000;
    final delays = <Duration>[];
    final controller = CoreController((_) {}, (_) {}, (_) {}, Sram());
    await controller.init('test');
    await _runWithQueuedTimers(controller, delays);
    const yieldDelay = Duration(
        milliseconds: (CoreController.frameYieldUs + 999) ~/ 1000);
    expect(delays, contains(yieldDelay));
    expect(core.frames, 1);
  });
}

class _TimingModule extends CoreModule {
  _TimingModule(this.core);
  final Core core;

  @override
  List<CoreSystem> get systems => const [CoreSystem('test', 'Test')];

  @override
  Core create(String id) => core;

  @override
  CoreSystem? identifyRom(String name, Uint8List body) => null;
}

class _TimingCore extends Core {
  int clockHz = 60;
  int frames = 0;
  int frameClocks = 1;

  @override
  int get systemClockHz => clockHz;
  @override
  int get scanlinesInFrame => 1;
  @override
  int get clocksInScanline => frameClocks;

  // Stop after one frame so task ordering cannot affect the frame count.
  @override
  ExecResult runFrame(int scanlines) => ExecResult(++frames, true, false);

  @override
  void reset() => frames = 0;
}

/// Records requested waits without relying on a host timer or its resolution.
Future<void> _runWithQueuedTimers(
    CoreController controller, List<Duration> delays) =>
    runZoned(controller.run, zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
      delays.add(duration);
      return _QueuedTimer(() => zone.runGuarded(callback));
    }));

/// A one-shot timer whose callback runs in a later microtask.
class _QueuedTimer implements Timer {
  bool _active = true;
  int _tick = 0;

  _QueuedTimer(void Function() callback) {
    scheduleMicrotask(() {
      if (!_active) return;
      _active = false;
      _tick = 1;
      callback();
    });
  }

  @override
  bool get isActive => _active;
  @override
  int get tick => _tick;
  @override
  void cancel() => _active = false;
}
