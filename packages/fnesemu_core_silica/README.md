# fnesemu_core_silica

The emulation cores written in Silica, behind the core API of `fnesemu_core`.
All of a frame runs in the native code, also the recompiler and the work on the GPU.
The Dart code creates a core, passes the core API to it, and nothing else.
Debug functions are not there yet.

| Directory | Content |
|---|---|
| `silica/common` | the interface to the host, saved states, the output of interlaced pictures, ISO 9660 |
| `silica/jit` | the recompiler: the intermediate code, the optimizer, the x86-64 backend and the block cache |
| `silica/gpu` | compute programs on wgpu-native, with a thread that encodes the runs |
| `silica/<core>` | a core, with its frontends for the recompiler |
| `src` | the generated C of each core, and C for what the language cannot do |
| `lib` | the core API on the native functions |

## Generating the C code

The generated C is in Git, so that a build does not need the Silica compiler.
After a change under `silica/`, run `SLC=<path of slc> sh tool/generate.sh`.

Silica has no imports between directories.
The script therefore puts the shared directories and the one of the core into one compilation unit per core.
The shared parts must not export functions, because each core has its own copy of them.

The shader of the PS2 GS comes from `gs_compute_shader.dart` of `fnesemu_core`.

## Building

The build hook compiles the C files and links wgpu-native.
On Windows the C code needs Clang.

## Limits

- The recompiler has a backend for x86-64 only. On another CPU the interpreters run.
- The VUs, COP1 arithmetic and COP2 of the PS2 are only compiled on a CPU with AVX2 and FMA.

## Running

`tool/core_headless.dart` is the runner of `fnesemu_core` with the cores of this package.
Its options are in `packages/fnesemu_core/tool/README.md`.
