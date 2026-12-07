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
    final delays = <Duration>[];
    var yields = 0, frames = 0;
    late CoreController controller;
    controller = CoreController((_) {}, (_) {}, (_) {
      if (++frames == 4) unawaited(controller.stop());
    }, Sram(), yieldEventLoop: () async {
      yields++;
    });
    await controller.init('test');
    // init renders once; stop after three execution frames.
    await runZoned(controller.run, zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
      delays.add(duration);
      return parent.createTimer(zone, duration, callback);
    }));
    expect(yields, 0);
    expect(delays.any((d) => d > const Duration(milliseconds: 2)), isTrue);
    expect(core.frames, 3);
  });

  test('late frames use the host yield without an artificial timer delay',
      () async {
    core.clockHz = 1000000;
    final delays = <Duration>[];
    var yields = 0;
    late CoreController controller;
    controller = CoreController((_) {}, (_) {}, (_) {}, Sram(),
        yieldEventLoop: () async {
      if (++yields == 3) unawaited(controller.stop());
    });
    await controller.init('test');
    await runZoned(controller.run, zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
      delays.add(duration);
      return parent.createTimer(zone, duration, callback);
    }));
    // Startup may wait 1ms while ahead of real time; late frames need no timer.
    expect(delays.every((d) => d <= const Duration(milliseconds: 1)), isTrue);
    expect(yields, 3);
    expect(core.frames, 3);
  });

  test('the default yield keeps the native frame delay', () async {
    core.clockHz = 1000000;
    final delays = <Duration>[];
    var frames = 0;
    late CoreController controller;
    controller = CoreController((_) {}, (_) {}, (_) {
      if (++frames == 4) unawaited(controller.stop());
    }, Sram());
    await controller.init('test');
    await runZoned(controller.run, zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
      delays.add(duration);
      return parent.createTimer(zone, duration, callback);
    }));
    const yieldDelay = Duration(
        milliseconds: (CoreController.frameYieldUs + 999) ~/ 1000);
    expect(delays.where((d) => d == yieldDelay).length, 3);
    expect(core.frames, 3);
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

  @override
  int get systemClockHz => clockHz;
  @override
  int get scanlinesInFrame => 1;
  @override
  int get clocksInScanline => 1;

  @override
  ExecResult runFrame(int scanlines) => ExecResult(++frames, false, true);

  @override
  void reset() => frames = 0;
}
