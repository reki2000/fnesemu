// Builds the compute shim and links it with the pinned wgpu-native release.
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:mp_compute/wgpu_native.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    // other targets get no shim, and the package reports compute as
    // unavailable
    final wgpu = await WgpuNative.of(input);
    if (wgpu == null) return;
    await CBuilder.library(
      name: 'mp_compute',
      assetName: 'src/native.dart',
      sources: ['src/mp_compute.c'],
      includes: wgpu.includes,
      libraries: wgpu.libraries,
      libraryDirectories: wgpu.libraryDirectories,
      frameworks: wgpu.frameworks,
      flags: switch (input.config.code.targetOS) {
        // the release links the C runtime as a DLL
        OS.windows => ['/MD'],
        // export only the shim, not the symbols of the release
        OS.macOS || OS.iOS => ['-Wl,-exported_symbols_list,${_exports(input)}'],
        _ => ['-Wl,--exclude-libs,ALL'],
      },
    ).run(input: input, output: output);
  });
}

/// A linker file that lists the exported shim functions.
String _exports(BuildInput input) {
  final source = File.fromUri(
    input.packageRoot.resolve('src/mp_compute.c'),
  ).readAsStringSync();
  final names = RegExp(
    r'^EXPORT [^(]*?\b(mpc_\w+)\(',
    multiLine: true,
  ).allMatches(source).map((m) => '_${m[1]}');
  final file = File.fromUri(input.outputDirectory.resolve('exports.txt'))
    ..writeAsStringSync('${names.join('\n')}\n');
  return file.path;
}
