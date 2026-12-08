# Tools

Command-line tools of the cores. Run them with `dart run tool/<name>.dart` in `packages/fnesemu_core`, or build standalone bundles with `dart build cli`. Each prints its usage when it is run without arguments.

| Tool | What it does |
|---|---|
| `core_headless.dart` | Runs a core with its media and input: `run` writes the screen and the audio, `serve` gives stepwise control over HTTP, `bench` times frames, `scene` times the scenes of an unpacked benchmark archive as the Benchmark of the app does, `ab` compares two builds of the runner on one scene, `trace` records the instructions through the tracer of the debugger, `buttons` and `check-input` print the button names and the presses of an input |
| `cpu_test.dart` | Runs the instruction tests of a CPU (`nestest`, `z80`, `v30`, `m68k`, `r3000`, `huc6280`), used by `make test-cpu` |
| `disasm.dart` | Disassembles one 68000 or Z80 instruction |
| `microbench.dart` | Synthetic benchmarks that need no ROM (`vr4300`, `video-debug`) |
| `bench.dart` | Synthetic benchmarks of the PS, N64, PS2, DC and GBA cores that need no media, one harness for every core: `bench <core|all> [workload|all] [rounds]` |
| `ps2_iop_dma_bench.dart` | Measures idle and waiting IOP DMA retry scans without media |
| `ps2_jit_mmio_bench.dart` | Synthetic PS2 EE JIT benchmark with repeated device reads, without media |
| `ps_jit_bench.dart` | Compares the R3000 interpreter with the recompiler on a synthetic loop, run in slices of clocks |
| `n64_jit_bench.dart` | Compares the N64 interpreter with the recompiler on fixed integer loops (AOT; does not predict game FPS) |
| `n64_jit_compare.dart` | Compares N64 JIT variants on the media of a case file in alternating short batches in one AOT process |
| `jit_compile_bench.dart` | Times IR construction and native installation of fixed N64 code blocks separately |
| `sh2_jit_bench.dart` | Compares the SS SH-2 interpreter with the recompiler on a synthetic loop, or JIT quanta with `--slices` |
| `sh2_slice_compare.dart` | Compares SS and 32X CPU quanta and interpreter/JIT variants on shared media and input, with output checks; `ss_slice_compare.dart` is a compatibility entry point |
| `controller_bench.dart` | Measures the controller loop with a PS disc or an N64 ROM, including its yields, without Flutter rendering |
| `gs_trace_record.dart` | Records the GS command stream of one PS2 frame from a state for the checks in `tool/gs_compute` of the repository |
| `dc_probe.dart` | Runs DC boot assets with diagnostic options and disassembly; not an FPS benchmark |
| `dc_disc_probe.dart` | Reads one Mode 1 sector of a disc image (LBA 16 by default) through the DC core, as a sector-read diagnostic |
| `generate_core_registry.dart` | Writes the registry of the core modules |

`lib/src/input_sequence.dart` holds the syntax of the button presses, which `core_headless`, its server, `scripts/e2e.py` and the benchmark of the app share. `cdrom_drive.dart`, `local_disc.dart`, `dc_bootstrap.dart`, `ps_io.dart` and `logging.dart` are libraries of the tools and the tests, not tools.

The standalone bundle includes the JIT memory helper as a native asset. Keep `bundle/lib` alongside `bundle/bin`; `dart compile exe` alone does not package this dependency. The e2e runner caches complete bundles and invalidates them when local runtime or native-helper sources change.

## Benchmarks

`core_headless bench` drives a core through the same frames and input as `core_headless run`, so a case of `e2e.toml` can be timed with the same media and input.

```sh
dart build cli -t tool/core_headless.dart -o /tmp/core-headless
/tmp/core-headless/bundle/bin/core_headless bench snes <rom> --input ":12 @300 Start" --warmup 1800 --measure 300 --repetitions 3 \
    --lock "${TMPDIR:-/tmp}/fnesemu-bench.lock"
/tmp/core-headless/bundle/bin/core_headless bench ps <bios> <disc> --fast-boot --warmup 2000 --measure 600 --checksum
```

- `--lock FILE` holds `flock` on the shared benchmark lock during each timed block and releases it after the block, also on errors. The comparison tools and `sh2_jit_bench.dart` always take the lock: `FNESEMU_BENCH_LOCK`, or `fnesemu-bench.lock` in the system temporary directory (`$TMPDIR` or `/tmp`), which is also the default `BENCH_LOCK` of `make regress-full`. Do not wrap the command in another `flock` on the same file. Keep each block within a few tens of seconds.
- The repetitions are consecutive frame blocks after one warmup, not resets of the same block. Compare the same `fromFrame`/`toFrame` blocks across builds and report their median.
- `us`, `msPerFrame` and `fps` are the elapsed time of the core execution and one `imageBuffer()` call per frame. Waiting for the disc, the input, the hashes and the files are outside of it. `cpuUs`, `cpuMsPerFrame` and `cpuFps` are the process CPU time of the whole block from `/proc/self/stat` and `getconf CLK_TCK`, so scheduling delays can be told from emulator work.
- `--checksum` adds the hashes of the frame images and the audio, and `--hashes FILE` writes the hash of every frame, to check that an optimization does not change the output. `--sync DIR` times two builds side by side: each writes `DIR/ready.<pid>` and waits for `DIR/go`.
- `--profile-compile --jit on` reports translation/publication time, published payload bytes, host driver cache lookups, fallback-cache hits, guard failures, invalidations and clears in `compilationProfiles`, in CPU descriptor order. Collection starts after warmup without flushing code and resets at each timed block. Payload bytes are cumulative, rather than resident memory; repeated installations are tracked only at retained bounded sites. Host driver lookups exclude linked native block transitions. Combining with `--profile-blocks` also records that diagnostic's explicit cache clear. Timing is perturbed; use separate runs for throughput. See the [shared telemetry contract](../../mp_jit_recompiler/README.md).
- `--profile-cpu --jit on|off` enables bounded CPU dispatch, idle-clock and CPU-side bus-request statistics for each available JIT CPU, in descriptor order. A compiled backend must be available even with `--jit off`; that mode suspends compilation and uses the interpreter on shared buffers. Collection starts after warmup and resets for each timed block. The JSON `cpuProfiles` includes dispatch sites, guest clocks and fetch/read/write requests by region and width. Dispatches can service interrupts instead of executing the selected opcode. Bus requests include synchronous nested accesses; mapped native loads/stores are outside this scope. Capacity overflow preserves totals and reports omitted sites. Region labels describe observations and do not establish access permissions. Profiling perturbs timing.
- `--profile-blocks` records positive executed block-cycle spans in a separate diagnostic; `--profile-exits` profiles actual native returns after warmup. Both perturb timing. See the [canonical metrics and diagnostic contracts](../../mp_jit_recompiler/docs/diagnostics.md#interval-metrics), including standard interval coverage, entry count and mean return cycles.
- `--jit on|off` selects native compilation or CPU interpretation for `ps`, `n64`, `ss`, `32x`, `dc` and `psp` in the same executable. The DC core compiles SH-4 code by default when the host supports it. `--warmup-jit on|off` runs the warmup in the other mode on the same core instance, for example the faster mode for a long intro; the timed blocks then use `--jit`. The core keeps its compiled backend and `jitSuspended` switches it off, so a timed interpreter runs on the JIT-shared register and memory buffers. Bench JSON reports `jitEnabled` and the measured `jitClocks` / `cpuClocks` deltas. These counters describe guest clocks, not host CPU time.
- `--jit-cop1 off|transfers|native|helpers` selects N64 COP1 coverage (default `native`) and requires `n64 --jit on`. `transfers` includes register/control transfers, aligned ordinary-memory accesses and branches. `native` adds ADD/SUB/MUL, finite C.EQ/C.LT/C.LE comparisons in both precisions, ROUND.W/TRUNC.W/CVT.W, CVT.S from double and CVT.D from single. Nonfinite operands, out-of-range word conversions, CVT.W outside round-to-nearest and other COP1 operations fall back to the CPU. `helpers` uses Dart arithmetic callbacks inside blocks.
- `--jit-stats` requires `n64 --jit on` and emits `n64Stats` per measured interval: skipped idle clocks, CPU fallback selections by raw opcode, and runtime exits by reason and raw opcode. A selection at the current PC can service an interrupt before that opcode executes; these counts are not an instruction trace. Runtime exits include cache misses, budgets and native continuation dispatch, so they do not all imply CPU interpretation. Keep these diagnostics separate from throughput measurements.
- `--ss-slice-clocks N` selects an experimental SS CPU quantum and requires `ss --jit on|off`. The core default is 64. Changing the quantum changes CPU/device interleaving; other values remain comparison variants. `ss_slice_compare.dart --case FILE --warmup 2800 --frames 90` compares 32/64/128 in one native AOT process and reports state/output differences. See [the SH-2 adapter guide](../../mp_jit_recompiler/docs/cores.md#sh-2-ss-and-32x).
- `--32x-slice-clocks N` selects the 32x CPU quantum and requires `32x --jit on|off`. The default is 64; 1 reproduces legacy instruction alternation and one-instruction compilation. Both are clipped to the main CPU deadline. Native JIT is enabled by default.
- `sh2_slice_compare.dart --case FILE --warmup N --frames 90 [--out DIR]` compares SS JIT quanta 32/64/128 or 32x interpretation/JIT at 1/32 and JIT at 64 in one AOT process. The fixture is a local JSON array of media/input arguments without JIT or quantum options. It rotates timed batches under the shared lock and reports state/image/audio differences without treating state equality as the sole acceptance gate. `--out` saves periodic PNGs and a continuous WAV; PCM collection and hashing run inside the timed audio callback. `ss_slice_compare.dart` remains a compatibility entry point.
- N64 and SH-2 comparison tools share `headless/comparison.dart` for absolute frame intervals, warmup, rotated/reversed batches and the measurement lock. Warmup runs before acquiring the lock; batch checks and final output run while it is held. Each tool retains its timer boundaries and comparison policy: N64 times a whole frame batch and requires exact state/output equality, while SH-2 times execution plus image retrieval per frame and reports differences. `core_headless bench` uses the same lock and external-start handshake helpers.
- For `run`, `--save-state FILE` writes state after the last completed frame and `--load-state FILE` restores it before frame execution. `--frames N` is the absolute final frame number (default 600), not a count of additional frames: loading frame 900 and passing `--frames 1200` runs through frame 1200. The input sequence also continues from the restored frame, which the state keeps in its header (`StateHeader.frame`, from `Core.elapsedFrames`). The files are the states of the app: a state saved by the app, or one of a benchmark archive, loads here as well, and one saved here loads in the app. A state written before the header held the frame starts at frame 0. Every core implements `Core.saveState`, including MD CD, so every core supports these flags; an MD CD state identifies the BIOS and the disc TOC. For `bench`, the same flags save after warmup or resume from the saved frame; compiled code starts cold after loading. SS and PS2 states identify the BIOS and disc TOC and omit the drive sector cache, so restoration may change initial audio or execution timing. Interpreter/JIT instances can exchange 32X checkpoints with the same CPU quantum. The state codec uses 64-bit integer storage and is not supported by dart2js.
- `--frame-runner` (`-r`) runs whole frames inside the core, as the GUI does without the debugger; without it, the core runs by `exec()`.
- `--gpu` gives the core the compute GPU of `mp_compute`, as the app does, so that the PS2, DC, PSP and N64 video chips run their compute programs; `FNESEMU_GPU_ADAPTER` selects the adapter by a part of its description. It works for `run`, `serve` (and `scripts/e2e.py session start --gpu`) and `bench`. `mp_compute` is a dependency of the package for this option only; the core library does not import it.
- `--motion` adds `motionPercent`, the mean percentage of pixels that change from frame to frame in the timed block, and `firstLastPercent`, the percentage that differ between its first and last frame. A scene whose picture stands still times little of the video work, so check a new scene with it.
- `scene DIR [NAME...]` reads `DIR/bench.json` and the files it names, the benchmark archive of the app unpacked, through `BenchSceneMedia` and times each scene with `CoreController.benchmark`, the code of the Benchmark of the app, on the compute GPU (`--soft` draws in the cores). It takes `--checksum`, `--motion` and `--lock` as `bench` does. Use it to time the scenes that the app times; `bench` remains for the cases of `e2e.toml` and the profiling options.
- `ab A B [--rounds N] -- scene|bench <arguments>` runs `A scene|bench ...` and `B scene|bench ...` in the order A, B, B, A for each round while it holds the benchmark lock, and prints each result, then a summary line with the mean fps of each build, the change from A to B and, with `--checksum`, whether the image hashes are equal. Build A and B from two worktrees with `dart build cli -t tool/core_headless.dart -o DIR`. Do not hold the lock around it; `--no-lock` is for a caller that holds it.
- `--media-decoder` gives the core the decoders of `mp_media_decoder`, so that PSP movies show their pictures (GStreamer for H.264 on Linux, and an LGPL libavcodec for ATRAC3plus). The compiled runner does not bundle the libavcodec, because `mp_media_decoder` is a dev dependency here: set `MP_MEDIA_DECODER_LIBAV_DIR` to a directory with a build of `tool/build_libav_atrac.sh` or a downloaded `mmd_libav` of the `libav-atrac` release.

### Frame diagnostics

Pass `--gpu-metrics` to `scene` or `bench` to include the optional `gpuMetrics` JSON object.
For GPU case measurements use `bench --gpu --frame-runner --gpu-metrics`.
The URL-driven app benchmark (`?bench=`) includes the same object when the address also has `metrics`, as in `?bench=FILE&metrics=1`. It is off by default because the timers of the stages slow the cores that time them, most of all DC on Wasm.
A build with `--dart-define=GPU_METRICS=true` also enables it for the interactive app benchmark.

Each element of `frames` covers one measured frame after warmup, in order.
`scene` includes presentation, compute suspension and the event-loop yield in its frame time.
`bench` follows its existing timer around execution and image retrieval.
`stopUs` measures suspension of the core at a compute dependency; yields have separate counts and durations.
Percentiles use nearest ranks over all measured frames, including zero-stop frames.
`overBudgetFraction` is the fraction exceeding 1/60 second.

`runs.<entry>` counts runs containing that entry, with dispatches and workgroups counted separately.
Uploads include uniform parameters; readbacks count buffer copies, including prefetches, once.
Backend work completed across a frame boundary is sampled in the interval where it is observed, without draining the GPU.
Native worker queue residence sums per-item latency and can exceed wall time.
Caller queue stalls, native mapping waits, Web prefetch-to-map latency and mapped CPU copy times are diagnostic intervals and can overlap.

Renderer host stages use exclusive times during synchronous core calls.
`readResultUs` includes any blocking backend read and its mapped copy; the backend counters describe work inside that interval.
`presentedFields` and `repeatedFields` count scanout fields.
Startup times are separate from measured frame totals.
`firstDispatchUs` runs from the first submission to its observed queue-completion callback, including callback delivery latency.

## JIT configuration

The current JIT defaults of each core, their build options and the adapter policies are in the [core adapter guide](../../mp_jit_recompiler/docs/cores.md). The diagnostics behind `--profile-*` are in the [diagnostics guide](../../mp_jit_recompiler/docs/diagnostics.md), and the workflow and acceptance protocol in the [performance guide](../../mp_jit_recompiler/docs/performance.md). See also [CPU profiling](cpu_profile_notes.md) and the [Dart AOT performance notes](dart_aot_tips.md).
