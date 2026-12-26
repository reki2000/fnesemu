import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fnesemu_core/src/benchmark_metrics.dart';
import 'package:fnesemu_core/src/core/n64/n64.dart';
import 'package:fnesemu_core/src/core/ps2/gs/gs.dart';
import 'package:fnesemu_core/src/core/ps2/ps2.dart';
import 'package:fnesemu_core/src/types.dart';
import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import 'benchmark_lock.dart';
import 'jit_metrics.dart';
import 'options.dart';
import 'session.dart';

const benchUsage = """
bench <core> <media...> [options]: times the frames after a warmup
  --warmup N         frames to run before timing (default: 0)
  --save-state FILE  save the core state after the warmup to FILE
  --save-disc FILE   save a sparse disc image (TOC + accessed sectors) to FILE
  --load-state FILE  start from a state saved by --save-state; frames up to
                     its frame count as warmup already run
  --warmup-jit on|off
                     run the warmup with or without the JIT, independently of
                     --jit for the timed blocks; both share one core instance,
                     whose interpreter then runs on the JIT-shared buffers
  --measure N        frames in a timed block (default: 600)
  --micro-tasks N    n64 software only: time graphics and audio tasks and
                     read each requested picture N times (1 for normal work)
  --repetitions N    timed blocks one after another (default: 1)
  --lock FILE        hold flock(1) on FILE during each timed block (a shared lock,
                     e.g. \$TMPDIR/fnesemu-bench.lock)
  --sync DIR         instead of --lock: write DIR/ready.<pid> before the first
                     block and wait for DIR/go (a runner times two builds side by side)
  --profile-blocks   diagnostic executed-block cycle histogram; timing is perturbed
  --profile-compile  translation/publication time, code bytes and cache events;
                     requires --jit on; timing is perturbed
  --profile-cpu      CPU dispatch, idle clocks and CPU-side bus requests;
                     requires --jit on|off and an available compiled backend
  --profile-exits    diagnostic return reasons, budgets and hot PCs; timing is perturbed
  --jit-map FILE     write the CPU, pc, tag, native address and code of each
                     block that is compiled, one JSON object per line, for a
                     sampling profiler of the host; includes the warmup
  --gpu-metrics      report per-frame compute, render and host wait diagnostics
  --silica           ps2: run the GS in the native code of mp_ps2_silica
  --silica-core      ps2: run the whole machine but the display there
  --checksum         also print fnv-1a hashes of the frame images and the audio
  --motion           also print how much the picture moves in each timed block:
                     the mean percentage of pixels that change from frame to
                     frame, and the percentage that differ between its first
                     and last frame (a static picture times little work)
  --image-every N    read imageBuffer() on the 1st, (N+1)th, ... measured frame
                     only, 0 for none (default 1, the gui reads it on every
                     frame). --checksum, --hashes and --out read it on the
                     frames they need whatever N is; "imageReads" in the
                     result counts the reads of the measured frames
  --hashes FILE      write the image hash of every frame to FILE
  -o, --out DIR      write frame_NNNNN.png every --every frames, audio.wav and
                     state.txt
  -e, --every N      the png interval for --out (default: 300)
  JSON includes jitCyclePercent and meanNativeExitCycles for each timed block.
  The timed part of a frame is the core
  execution and one imageBuffer() call, as in the gui; waiting for the disc,
  the input, the hashes and the files are outside of it. With --checksum the
  audio is hashed while the core runs. Warmup frames skip imageBuffer() unless
  their image is hashed or saved.""";

Future<void> bench(List<String> args) async {
  final o = Options.parse(args, valued: {
    ...mediaValued,
    "--warmup",
    "--warmup-jit",
    "--save-state",
    "--save-disc",
    "--load-state",
    "--measure",
    "--micro-tasks",
    "--repetitions",
    "--lock",
    "--sync",
    "--hashes",
    "--jit-map",
    "--out",
    "--every",
    "--image-every",
  }, flags: {
    ...mediaFlags,
    "--checksum",
    "--motion",
    "--gpu-metrics",
    "--profile-blocks",
    "--profile-exits",
    "--profile-cpu",
    "--profile-compile",
    "--silica",
    "--silica-core"
  }, aliases: {
    ...mediaAliases,
    "-o": "--out",
    "-e": "--every"
  });
  final (name, files) = coreAndFiles(o);
  final warmup = o.integer("--warmup", 0);
  final measure = o.integer("--measure", 600);
  final reads = o.integer("--micro-tasks", 1);
  final micro = o["--micro-tasks"] != null;
  if (micro && (name != 'n64' || o.flag('--gpu') || reads < 1)) {
    throw UsageError('--micro-tasks requires n64 software and a positive count');
  }
  final repetitions = o.integer("--repetitions", 1);
  final every = o.integer("--every", 300);
  final imageEvery = o.integer("--image-every", 1);
  final outDir = o["--out"];
  final checksum = o.flag("--checksum");
  final motion = o.flag("--motion") ? Motion() : null;
  final hashes = o["--hashes"] == null ? null : StringBuffer();
  if (imageEvery < 0) throw UsageError("--image-every takes 0 or more");
  if (measure <= 0 || repetitions <= 0 || warmup < 0) {
    throw UsageError("--measure and --repetitions take positive numbers");
  }
  final warmupJit = o["--warmup-jit"];
  if (warmupJit != null &&
      (!const ["on", "off"].contains(warmupJit) || o["--jit"] == null)) {
    throw UsageError("--warmup-jit takes on or off and requires --jit");
  }

  final measured = gpuMetricsEnabled || o.flag('--gpu-metrics');
  Ps2.useSilica = o.flag('--silica-core');
  Gs.useSilica = Ps2.useSilica || o.flag('--silica');
  final s = await Session.open(name, files, o,
      recordAudio: outDir != null, computeMetrics: measured);
  final core = s.core;
  if (warmupJit != null) core.jitSuspended = warmupJit == "off";
  final loadState = o["--load-state"], saveState = o["--save-state"];
  if (o["--jit-map"] case final path?) {
    if (jitRuntimes(core).isEmpty) {
      throw UsageError("--jit-map requires native JIT");
    }
    // unbuffered, as the profiler may end the process
    final map = File(path).openSync(mode: FileMode.write);
    final runtimes = [
      ...jitRuntimes(core),
      if (core is Ps2) ...[core.vu0Jit?.rt, core.vuJit?.rt].nonNulls,
    ];
    for (final (cpu, rt) in runtimes.indexed) {
      rt.onNativeInstall = (block, address, code) =>
          map.writeStringSync("${jsonEncode({
                "cpu": cpu,
                "pc": block.pc,
                "tag": block.tag,
                "cost": block.cost,
                "address": address,
                "code": base64Encode(code),
                "ir": [
                  for (final (n, i) in block.insts.indexed)
                    "$n ${i.op.name}.${i.type.name} ${i.a} ${i.b} ${i.c} "
                        "imm=${i.imm} aux=${i.aux} exit=${i.exit}",
                  "${block.term.runtimeType}",
                ],
              })}\n");
    }
  }
  final saveDisc = o["--save-disc"];
  final initSectors = s.drive?.accessedSectors ?? const <int>{};
  final initSubcodes = s.drive?.accessedSubcodes ?? const <int>{};
  if (loadState != null) {
    s.loadState(loadState);
    if (s.frame > warmup) {
      throw UsageError("the state is after frame ${s.frame}, past --warmup");
    }
    stderr.writeln("loaded the state of frame ${s.frame}");
  }
  final runtimes =
      o.flag("--profile-blocks") ? jitRuntimes(core).toList() : <JitRuntime>[];
  if (o.flag("--profile-blocks") && (!core.jitEnabled || runtimes.isEmpty)) {
    throw UsageError("--profile-blocks requires native JIT");
  }
  final compilationStats = <JitCompilationStats>[];
  if (o.flag('--profile-compile') &&
      (o['--jit'] != 'on' || !core.jitEnabled || core.jitDiagnostics.isEmpty)) {
    throw UsageError('--profile-compile requires --jit on and an available compiled backend');
  }
  final cpuStats = <JitExecutionStats>[];
  if (o.flag('--profile-cpu') && core.jitDiagnostics.isEmpty) {
    throw UsageError('--profile-cpu requires an available compiled backend');
  }
  final exitStats = <NativeExitStats>[];
  if (o.flag('--profile-exits') &&
      (!core.jitEnabled || jitRuntimes(core).isEmpty)) {
    throw UsageError('--profile-exits requires native JIT');
  }
  if (outDir != null) Directory(outDir).createSync(recursive: true);
  var imageHash = fnvBasis, audioHash = fnvBasis, imageReads = 0;
  if (checksum) {
    core.onAudio((buf) {
      if (outDir != null) s.record(buf);
      for (final v in buf.buffer) {
        audioHash = fnv(audioHash, (v.clamp(-1.0, 1.0) * 32767).round());
      }
    });
  }

  final ticksPerSecond = _ticksPerSecond();
  final timer = Stopwatch();
  BenchmarkMetrics? metrics;
  final end = warmup + measure * repetitions;
  Process? lock;
  _TaskTimes? tasks;
  var cpuStart = 0, jitStart = 0;
  late JitCounters countersStart;
  try {
    while (s.frame < end) {
      final blockStart = s.frame >= warmup && (s.frame - warmup) % measure == 0;
      if (blockStart) {
        if (warmupJit != null && s.frame == warmup) {
          core.jitSuspended = o["--jit"] == "off";
        }
        if (saveState != null && s.frame == warmup) s.saveState(saveState);
        if (saveDisc != null && loadState == null && s.frame == warmup) {
          s.drive?.clearAccessed();
        }
        if (o.flag('--profile-compile') && compilationStats.isEmpty) {
          for (final diagnostics in core.jitDiagnostics) {
            compilationStats.add(diagnostics.enableCompilationStats());
          }
        }
        for (final stats in compilationStats) {
          stats.clear();
        }
        if (o.flag('--profile-cpu') && cpuStats.isEmpty) {
          for (final diagnostics in core.jitDiagnostics) {
            cpuStats.add(diagnostics.enableExecutionStats());
          }
        }
        for (final stats in cpuStats) {
          stats.clear();
        }
        if (o.flag('--profile-exits') && exitStats.isEmpty) {
          for (final diagnostics in core.jitDiagnostics) {
            exitStats.add(NativeExitStats(diagnostics));
          }
        }
        for (final stats in exitStats) {
          stats.clear();
        }
        for (final rt in runtimes) {
          if (s.frame == warmup) {
            rt.clear();
            rt.enableBlockProfiling();
          }
          rt.executedBlockCycles.clear();
        }
        lock =
            await acquireBenchmarkLock(o["--lock"],
                syncDir: s.frame == warmup ? o["--sync"] : null);
        if (measured) {
          metrics = BenchmarkMetrics(s.computeSink, renderMetrics: name == 'dc');
        }
        timer.reset();
        if (micro) {
          tasks ??= _TaskTimes(core as N64);
          tasks.reset();
        }
        cpuStart = _cpuTicks();
        if (core is N64 && core.jit != null) {
          final jit = core.jit!;
          jit.cpuFallbackOps?.clear();
          jit.runtimeExits?.clear();
          jit.idleClocks = 0;
        }
        countersStart = JitCounters(core);
        jitStart = core.jitClocks;
        motion?.clear();
      }
      final timed = s.frame >= warmup;
      if (timed) timer.start();
      final start = metrics == null ? 0 : timer.elapsedMicroseconds;
      var running = metrics == null ? s.execFrame() : metrics.run(s.execFrame);
      while (running && s.frameLeft) {
        // the wait for the disc or the GPU is not timed
        timer.stop();
        await core.computeWait();
        if (timed) timer.start();
        running = metrics == null ? s.execFrame() : metrics.run(s.execFrame);
      }
      // Warmup frames convert the image only when it is hashed or saved;
      // the conversion does not change the emulated state.
      final save = outDir != null && (s.frame + 1) % every == 0;
      final shown = imageEvery > 0 && (s.frame - warmup) % imageEvery == 0;
      final read = timed && shown || checksum || hashes != null || save;
      if (tasks != null && read) {
        tasks.image.start();
        for (var i = 1; i < reads; i++) {
          core.imageBuffer();
        }
      }
      final image = read
          ? (metrics == null ? core.imageBuffer() : metrics.run(core.imageBuffer))
          : null;
      if (timed && image != null) {
        tasks?.image.stop();
        imageReads += reads;
      }
      timer.stop();
      metrics?.frame(timer.elapsedMicroseconds - start);
      if (!running) throw StateError("stopped at frame ${s.frame}");
      await s.endFrame();

      if (timed && image != null) motion?.add(image.buffer);
      if (image != null && (checksum || hashes != null)) {
        final h = hashImage(image);
        imageHash = fnv(imageHash, h);
        hashes?.writeln("${s.frame} ${h.toRadixString(16)}");
      }
      if (image != null && outDir != null && s.frame % every == 0) {
        savePng(image, framePath(outDir, s.frame));
      }
      if (s.frame <= warmup && s.frame % 600 == 0) {
        stderr.writeln("warmup ${s.frame}/$warmup");
      }
      if (timed && (s.frame - warmup) % measure == 0) {
        final cpuUs = (_cpuTicks() - cpuStart) * 1000000 ~/ ticksPerSecond;
        await releaseBenchmarkLock(lock);
        lock = null;
        final us = timer.elapsedMicroseconds;
        final counters = JitCounters(core).since(countersStart);
        if (exitStats.isNotEmpty) {
          final entries = exitStats.fold(0, (n, s) => n + s.total.count);
          final cycles = exitStats.fold(0, (n, s) => n + s.total.cycles);
          if (entries != counters['nativeEntries'] ||
              cycles != counters['jitClocks']) {
            throw StateError(
                'Native return profile disagrees with interval counters');
          }
        }
        stdout.writeln(jsonEncode({
          "core": name,
          "frameRunner": s.frameRunner,
          "jitEnabled": core.jitEnabled && !core.jitSuspended,
          if (tasks != null) "microTasks": tasks.report(us),
          "profiled": micro || runtimes.isNotEmpty ||
              exitStats.isNotEmpty ||
              cpuStats.isNotEmpty || compilationStats.isNotEmpty,
          if (compilationStats.isNotEmpty)
            'compilationProfiles': [for (final stats in compilationStats) stats.report()],
          if (cpuStats.isNotEmpty)
            'cpuProfiles': [for (final stats in cpuStats) stats.report()],
          if (exitStats.isNotEmpty)
            'nativeExits': [for (final stats in exitStats) stats.report()],
          if (core is N64 && core.jit?.cpuFallbackOps != null)
            "n64Stats": {
              "idleClocks": core.jit!.idleClocks,
              "cpuFallbackOps": {
                for (final e in core.jit!.cpuFallbackOps!.entries)
                  '${e.key}': e.value
              },
              "runtimeExits": [
                for (final e in core.jit!.runtimeExits!.entries)
                  {'reason': e.key.$1, 'op': e.key.$2, 'count': e.value}
              ],
            },
          if (runtimes.isNotEmpty)
            "executedBlocks": _blockStats(runtimes, core.jitClocks - jitStart),
          ...counters,
          "rep": (s.frame - warmup) ~/ measure - 1,
          "fromFrame": s.frame - measure + 1,
          "toFrame": s.frame,
          "frames": measure,
          if (metrics != null) "gpuMetrics": metrics.report(core.computeStartupMetrics),
          "us": us,
          "imageReads": imageReads,
          "msPerFrame": us / measure / 1000,
          "fps": us > 0 ? measure * 1000000 / us : null,
          "cpuUs": cpuUs,
          "cpuMsPerFrame": cpuUs / measure / 1000,
          "cpuFps": cpuUs > 0 ? measure * 1000000 / cpuUs : null,
          "pc": core.programCounter(0),
          if (checksum) "imageHash": imageHash.toRadixString(16),
          if (checksum) "audioHash": audioHash.toRadixString(16),
          if (motion != null) ...motion.report(),
        }));
        imageReads = 0;
      }
    }
  } finally {
    tasks?.detach();
    if (o.flag('--profile-compile')) {
      for (final diagnostics in core.jitDiagnostics) {
        diagnostics.disableCompilationStats();
      }
    }
    if (o.flag('--profile-cpu')) {
      for (final diagnostics in core.jitDiagnostics) {
        diagnostics.disableExecutionStats();
      }
    }
    // releases the lock also when the core stops or a file cannot be written
    await releaseBenchmarkLock(lock);
  }
  if (saveDisc != null && s.drive != null) {
    await s.drive!.settle();
    final disc = s.drive!.snapshotAccessed(
        extraSectors: initSectors, extraSubcodes: initSubcodes);
    File(saveDisc).writeAsBytesSync(disc.encode());
  }
  if (hashes != null) File(o["--hashes"]!).writeAsStringSync("$hashes");
  if (outDir != null) {
    if (s.pcm.length > 0) File("$outDir/audio.wav").writeAsBytesSync(s.wav());
    File("$outDir/state.txt").writeAsStringSync(core.dump());
  }
}

/// fnv-1a of 32-bit words: the image and audio hashes of bench and scene
const fnvBasis = 0x811c9dc5;

int fnv(int h, int v) => ((h ^ (v & 0xffffffff)) * 0x01000193) & 0xffffffff;

int hashImage(ImageBuffer image) {
  var h = fnvBasis;
  for (final p in image.buffer) {
    h = fnv(h, p);
  }
  return h;
}

int _ticksPerSecond() {
  try {
    return int.parse(
        (Process.runSync("getconf", ["CLK_TCK"]).stdout as String).trim());
  } catch (_) {
    return 100;
  }
}

/// the user + system cpu time of this process in clock ticks (linux), 0
/// when it is not available
int _cpuTicks() {
  try {
    final stat = File("/proc/self/stat").readAsStringSync();
    final f = stat.substring(stat.lastIndexOf(")") + 2).split(" ");
    return int.parse(f[11]) + int.parse(f[12]);
  } catch (_) {
    return 0;
  }
}

Map<String, Object?> _blockStats(List<JitRuntime> runtimes, int nativeCycles) {
  final histogram = <int, int>{};
  for (final rt in runtimes) {
    for (final e in rt.executedBlockCycles.entries) {
      histogram.update(e.key, (n) => n + e.value, ifAbsent: () => e.value);
    }
  }
  var count = 0, cycles = 0;
  for (final e in histogram.entries) {
    count += e.value;
    cycles += e.key * e.value;
  }
  if (cycles != nativeCycles) {
    throw StateError('Profile cycles $cycles != native cycles $nativeCycles');
  }
  var seen = 0;
  int? p90;
  for (final cost in histogram.keys.toList()..sort()) {
    seen += histogram[cost]!;
    if (p90 == null && seen >= (count * 9 + 9) ~/ 10) p90 = cost;
  }
  return {
    'count': count,
    'cycles': cycles,
    'meanCycles': count == 0 ? null : cycles / count,
    'p90Cycles': p90,
    'histogram': {for (final e in histogram.entries) '${e.key}': e.value}
  };
}

/// Time the synchronous entry points on the actual task stream. Replaying
/// a task in isolation would mutate shared memory and subsequent commands.
class _TaskTimes {
  final N64 core;
  final void Function() original;
  final graphics = Stopwatch(), audio = Stopwatch(), image = Stopwatch();
  int graphicsCalls = 0, audioCalls = 0;

  _TaskTimes(this.core) : original = core.bus.onTask! {
    core.bus.onTask = _run;
  }

  void _run() {
    final type = core.bus.spData.getUint32(0xfc0);
    if (type == 1) {
      graphicsCalls++;
      graphics.start();
      original();
      graphics.stop();
    } else if (type == 2) {
      audioCalls++;
      audio.start();
      original();
      audio.stop();
    } else {
      original();
    }
  }

  void reset() {
    graphicsCalls = audioCalls = 0;
    graphics.reset();
    audio.reset();
    image.reset();
  }

  void detach() => core.bus.onTask = original;

  Map<String, int> report(int us) => {
    'graphicsCalls': graphicsCalls,
    'graphicsUs': graphics.elapsedMicroseconds,
    'audioCalls': audioCalls,
    'audioUs': audio.elapsedMicroseconds,
    'imageUs': image.elapsedMicroseconds,
    'otherUs': us - graphics.elapsedMicroseconds -
        audio.elapsedMicroseconds - image.elapsedMicroseconds,
  };
}

/// the picture changes of a timed block, for --motion of bench and scene
class Motion {
  Uint32List? _first, _last;
  double _sum = 0;
  int _pairs = 0;

  void clear() {
    _first = _last = null;
    _sum = 0;
    _pairs = 0;
  }

  void add(Uint32List frame) {
    final copy = Uint32List.fromList(frame);
    final last = _last;
    if (last != null && last.length == copy.length) {
      _sum += _changed(last, copy);
      _pairs++;
    }
    _first ??= copy;
    _last = copy;
  }

  static double _changed(Uint32List a, Uint32List b) {
    var n = 0;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) n++;
    }
    return a.isEmpty ? 0 : n * 100 / a.length;
  }

  Map<String, double> report() {
    final first = _first, last = _last;
    return {
      "motionPercent": _pairs == 0 ? 0 : _sum / _pairs,
      "firstLastPercent": first != null && last != null && first.length == last.length
          ? _changed(first, last)
          : 100,
    };
  }
}
