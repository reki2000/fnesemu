import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

/// Compiles the C files that tool/generate.sh makes of the Silica sources.
void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    await CBuilder.library(
      name: 'fnesemu_core_silica',
      assetName: 'src/bindings.dart',
      sources: ['src/host.c', 'src/jit_host.c', 'src/ps2.c'],
      // the memories are read by other types than those of their storage
      flags: ['-O2', '-fno-strict-aliasing'],
    ).run(input: input, output: output);
  });
}
