import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

/// Builds the Odin sources with the `odin` of the path.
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
        .resolve(code.targetOS.dylibFileName('fnesemu_core_odin'));
    final result = await Process.run('odin', [
      'build',
      sources.toFilePath(),
      '-build-mode:shared',
      // the bounds checks stay on to find mistakes, as speed is not the aim
      '-o:speed',
      '-out:${library.toFilePath()}',
    ]);
    if (result.exitCode != 0) {
      throw StateError('odin failed:\n${result.stdout}${result.stderr}');
    }
    output.dependencies
        .addAll(Directory.fromUri(sources).listSync().map((f) => f.uri));
    output.assets.code.add(CodeAsset(
      package: input.packageName,
      name: 'fnesemu_core_odin.dart',
      linkMode: DynamicLoadingBundled(),
      file: library,
    ));
  });
}
