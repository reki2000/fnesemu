import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:mp_compute/wgpu_native.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

/// Compiles the C files that tool/generate.sh makes of the Silica sources, and
/// links them with wgpu-native.
void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    // Another target gets no native code, and the package reports its cores as
    // unavailable. The recompiler has a backend for x86-64 only, and the C code
    // needs GCC or Clang, which the Windows toolchain is not.
    final code = input.config.code;
    if (code.targetArchitecture != Architecture.x64 ||
        code.targetOS == OS.windows) {
      return;
    }
    final wgpu = await WgpuNative.of(input);
    if (wgpu == null) return;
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
      flags: [
        '-O2',
        '-fno-strict-aliasing',
        if (code.targetOS != OS.macOS && code.targetOS != OS.iOS)
          '-Wl,--exclude-libs,ALL',
      ],
    ).run(input: input, output: output);
  });
}
