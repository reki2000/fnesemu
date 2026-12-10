import 'dart:typed_data';

import '../../cdrom.dart';
import '../../core.dart';
import '../../core_module.dart';
import 'disc.dart';
import 'gc.dart';

CoreModule createModule() => GcModule();

class GcModule extends CoreModule {
  static const system =
      CoreSystem('gc', 'gc', disc: 'gc', extensions: ['dol']);
  @override
  List<CoreSystem> get systems => [system];
  @override
  int get order => 13;
  @override
  Core create(String id) => Gc();
  @override
  CoreSystem? identifyRom(String name, Uint8List body) =>
      system.extensions.contains(mediaExtension(name)) ? system : null;

  /// A disc of this core has the GameCube magic in its header.
  @override
  Future<CoreSystem?> identifyDisc(CdromDrive drive) async =>
      await GcDisc.open(drive) == null ? null : system;
}
