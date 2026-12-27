import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:mp_compute/wgpu_native.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

/// Compiles the C files that tool/generate.sh makes of the Silica sources, and
/// links them with wgpu-native.
void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    final wgpu = await WgpuNative.of(input);
    if (wgpu == null) throw UnsupportedError('no wgpu-native for this target');
    final windows = input.config.code.targetOS == OS.windows;
    await CBuilder.library(
      name: 'fnesemu_core_silica',
      assetName: 'src/bindings.dart',
      sources: ['src/host.c', 'src/jit_host.c', 'src/gpu_host.c', 'src/ps2.c'],
      includes: wgpu.includes,
      libraries: wgpu.libraries,
      libraryDirectories: wgpu.libraryDirectories,
      frameworks: wgpu.frameworks,
      defines: {'FSC_GPU': null},
      // the memories are read by other types than those of their storage
      flags: windows
          ? ['/MD', '-O2']
          : [
              '-O2',
              '-fno-strict-aliasing',
              if (input.config.code.targetOS != OS.macOS &&
                  input.config.code.targetOS != OS.iOS)
                '-Wl,--exclude-libs,ALL',
            ],
    ).run(input: input, output: output);
  });
}
