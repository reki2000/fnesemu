import 'dart:typed_data';

import '../../core.dart';
import '../../core_module.dart';
import 'ng.dart';
import 'rom.dart';

CoreModule createModule() => NgModule();

class NgModule extends CoreModule {
  static const system = CoreSystem(
    'ng',
    'ng',
    extensions: ['neo'],
    biosFiles: 4,
    biosRequired: true,
    debugPaletteCount: 256,
  );

  @override
  List<CoreSystem> get systems => [system];

  @override
  int get order => 15;

  @override
  List<BiosSetup> get biosSetups => [
        BiosSetup.group(
          'ng',
          [system],
          labels: ['bios'],
          prepare: (files, existing) {
            if (files.isEmpty) {
              throw ArgumentError(
                  'ng requires at least a 128 KiB 68000 system BIOS file');
            }
            // Validate that a 128 KiB main system BIOS is present.
            NgBios.fromFiles(
              files.map((f) => f.$2).toList(),
              names: files.map((f) => f.$1).toList(),
            );
            return {system.id: files};
          },
        ),
      ];

  @override
  Core create(String id) => Ng(arcadeMode: true);

  @override
  CoreSystem? identifyRom(String name, Uint8List body) {
    if (mediaExtension(name) == 'neo' && NgRom.isNeoContainer(body)) {
      return system;
    }
    return null;
  }
}
