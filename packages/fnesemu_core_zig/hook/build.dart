import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

/// Builds the Zig sources with the `zig` of the path.
void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    // Another target gets no native code, and the package reports its core as
    // unavailable.
    final code = input.config.code;
    if (code.targetArchitecture != Architecture.x64 ||
        code.targetOS != OS.linux) {
      return;
    }
    final sources = input.packageRoot.resolve('src/');
    final library = input.outputDirectory
        .resolve(code.targetOS.dylibFileName('fnesemu_core_zig'));
    final result = await Process.run('zig', [
      'build-lib',
      '-dynamic',
      // the checks of ReleaseSafe find mistakes, and speed is not the aim
      '-O',
      'ReleaseSafe',
      '-lc',
      sources.resolve('ffi.zig').toFilePath(),
      '--cache-dir',
      input.outputDirectoryShared.resolve('zig-cache').toFilePath(),
      '-femit-bin=${library.toFilePath()}',
    ]);
    if (result.exitCode != 0) {
      throw StateError('zig failed:\n${result.stderr}');
    }
    output.dependencies
        .addAll(Directory.fromUri(sources).listSync().map((f) => f.uri));
    output.assets.code.add(CodeAsset(
      package: input.packageName,
      name: 'fnesemu_core_zig.dart',
      linkMode: DynamicLoadingBundled(),
      file: library,
    ));
  });
}
