import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

/// Compiles src/ps2.c, which tool/generate.sh makes of the Silica sources.
void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    await CBuilder.library(
      name: 'mp_ps2_silica',
      assetName: 'mp_ps2_silica.dart',
      sources: ['src/ps2.c', 'src/host.c'],
      // the memories are read by other types than those of their storage
      flags: ['-O2', '-fno-strict-aliasing'],
    ).run(input: input, output: output);
  });
}
