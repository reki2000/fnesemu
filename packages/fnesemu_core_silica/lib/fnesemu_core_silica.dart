/// The cores written in Silica, as modules of fnesemu_core.
library;

import 'dart:typed_data';

import 'package:fnesemu_core/core_provider.dart';

import 'src/bindings.dart';
import 'src/silica_core.dart';

final _specs = {
  'ps2': SilicaCoreSpec(
      core: SilicaCoreId.ps2,
      system: 'ps2',
      clockHz: 294912000,
      scanlines: 262,
      clocksInScanline: 18740,
      sampleRate: 48000,
      stateVersion: 5,
      oldestState: 4,
      controls: Ps2Pad().controls,
      axes: Ps2Pad.axes,
      biosSize: 0x400000,
      sram: 'memcard1'),
};

/// Has the app create the cores of this package instead of those of
/// fnesemu_core for the same systems.
void registerSilicaCores() => registerCoreModules([
      for (final module in installedCoreModules)
        module.systems.any((s) => _specs.containsKey(s.id))
            ? _SilicaModule(module)
            : module
    ]);

/// A module of fnesemu_core whose cores come from this package.
class _SilicaModule extends CoreModule {
  _SilicaModule(this._base);

  final CoreModule _base;

  @override
  List<CoreSystem> get systems => _base.systems;
  @override
  int get order => _base.order;
  @override
  int get discPriority => _base.discPriority;
  @override
  List<BiosSetup> get biosSetups => _base.biosSetups;
  @override
  CoreSystem? identifyRom(String name, Uint8List body) =>
      _base.identifyRom(name, body);
  @override
  Future<CoreSystem?> identifyDisc(CdromDrive drive) =>
      _base.identifyDisc(drive);

  @override
  Core create(String id) {
    final spec = _specs[id];
    return spec == null ? _base.create(id) : SilicaCore(spec);
  }
}
