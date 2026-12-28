# fnesemu_core_silica

The emulation cores written in Silica, behind the core API of `fnesemu_core`.
All of a frame runs in the native code, also the recompiler and the work on the GPU.
The Dart code creates a core, passes the core API to it, and nothing else.
Debug functions are not there yet, so the debugger views of the app are empty.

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
The sources are in Silica v0.7. The compiler must be commit `b47f072` of Silica or later, because older ones give a thread wrong arguments.

A core is one compilation unit with the shared directories that it imports.
The shared parts must not export functions, because each core has its own copy of them.
A core passes its functions to the recompiler as pointers (`jit.Host`).

The shader of the PS2 GS comes from `gs_compute_shader.dart` of `fnesemu_core`.
The script writes it to `silica/ps2/gs_shader.slc`, which is not in Git.

## Building

The build hook compiles the C files and links wgpu-native for x86-64, with GCC or Clang.
It does nothing for Windows yet, as the C code needs Clang there, and for other CPUs.
`registerSilicaCores()` returns false in such a build, and the cores of `fnesemu_core` run.

## In the app

`flutter run --dart-define=SILICA=true` uses the cores of this package.
Without the define, the app uses those of `fnesemu_core`.

## Limits

- The recompiler has a backend for x86-64 only. On another CPU the interpreters run.
- Vectors need SSE4.2. The code for a CPU with AVX2 and FMA uses them, and the code for another one gives the same results without them. Below SSE4.2 the VUs, COP1 arithmetic and COP2 of the PS2 are interpreted.

## Testing

`FSC_CPU=sse dart test` tests the code for a CPU without AVX. `FSC_CPU=scalar` hides SSE4.2 too.

## Running

`tool/core_headless.dart` is the runner of `fnesemu_core` with the cores of this package.
Its options are in `packages/fnesemu_core/tool/README.md`.
