import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fnesemu_core/app_api.dart';
import 'package:fnesemu_core/src/benchmark_metrics.dart';
import 'package:fnesemu_core/src/core/ps2/gs/gs.dart';
import 'package:fnesemu_core/src/core/ps2/ps2.dart';

import 'bench.dart';
import 'benchmark_lock.dart';
import 'gpu_sink.dart';
import 'options.dart';
import 'session.dart' show parseDeinterlace;

const sceneUsage = """
scene DIR [NAME...] [options]: times the scenes of DIR/bench.json (all when no
  NAME is given) as the Benchmark of the app does: the same files, the same
  loading, CoreController.benchmark with the warmup, the measured frames and
  the input of the scene, on the compute GPU. DIR holds bench.json and the
  files it names, as the benchmark archive unpacked. One JSON line per scene.
  --soft             draws in the cores instead of on the compute GPU
  --silica           ps2: run the GS in the native code of mp_ps2_silica
  --silica-core      ps2: run the whole machine but the display there
  --gpu-metrics      report per-frame compute, render and host wait diagnostics
  --checksum         also print the fnv-1a hash of the measured images
  --motion           also print how much the picture moves (see bench)
  --deinterlace M    weave (default), bob or adaptive, as run
  --lock FILE        hold flock(1) on FILE while each scene is timed, as bench
                     does; ab holds the lock itself""";

class _DirFiles implements BenchFiles {
  final String dir;
  @override
  final List<String> names;

  _DirFiles(this.dir)
      : names = [
          for (final f in Directory(dir).listSync(recursive: true))
            if (f is File)
              f.path.substring(dir.length + 1).replaceAll(r'\', '/')
        ];

  @override
  Future<Uint8List> read(String name) => File('$dir/$name').readAsBytes();
}

Future<void> scene(List<String> args) async {
  final o = Options.parse(args,
      valued: {"--lock", "--deinterlace"}, flags: {"--soft", "--silica", "--silica-core", "--checksum", "--motion", "--gpu-metrics"});
  if (o.positional.isEmpty) throw UsageError("scene takes a directory");
  final files = _DirFiles(Directory(o.positional.first).absolute.path);
  final all =
      BenchScene.parse(await File('${files.dir}/bench.json').readAsString());
  final names = o.positional.sublist(1);
  for (final name in names) {
    if (!all.any((s) => s.name == name)) throw UsageError("no scene $name");
  }
  final scenes = [
    for (final s in all)
      if (names.isEmpty || names.contains(s.name)) s
  ];

  Ps2.useSilica = o.flag('--silica-core');
  Gs.useSilica = Ps2.useSilica || o.flag('--silica');
  final sink = o.flag("--soft")
      ? null
      : WgpuComputeSink.open(
              adapter: Platform.environment["FNESEMU_GPU_ADAPTER"] ?? "") ??
          (throw UsageError("no compute GPU; --soft draws in the cores"));
  final measured = gpuMetricsEnabled || o.flag('--gpu-metrics');
  sink?.metricsEnabled = measured;
  final motion = o.flag("--motion") ? Motion() : null;
  final checksum = o.flag("--checksum");
  var skip = 0, imageHash = fnvBasis;
  final controller = CoreController((_) {}, (_) {}, (image) {
    // the images of the warmup are not measured
    if (skip > 0) {
      skip--;
      return;
    }
    motion?.add(image.buffer);
    if (checksum) imageHash = fnv(imageHash, hashImage(image));
  }, Sram())
    ..computeSink = sink
    ..deinterlace = parseDeinterlace(o["--deinterlace"]);

  for (final scene in scenes) {
    if (CoreFactory.systemOrNull(scene.core) == null) {
      throw StateError("${scene.name}: unknown core ${scene.core}");
    }
    final media = await BenchSceneMedia.read(scene, files);
    if (media.missingDisc != null) {
      throw StateError("${scene.name}: ${media.missingDisc} is not in DIR");
    }
    await controller.init(scene.core,
        rom: media.rom, bios: media.bios, drive: media.drive);
    await controller.loadState(media.state);
    skip = scene.warmup;
    imageHash = fnvBasis;
    motion?.clear();
    final lock = await acquireBenchmarkLock(o["--lock"]);
    final BenchmarkTiming timing;
    try {
      timing = await controller.benchmark(
          collectMetrics: measured, warmup: scene.warmup, measure: scene.measure, input: scene.input);
    } finally {
      await releaseBenchmarkLock(lock);
    }
    stdout.writeln(jsonEncode({
      "core": scene.core,
      "scene": scene.name,
      "gpu": sink?.name,
      "jitEnabled": controller.debugger.state.jitEnabled,
      "frames": timing.frames,
      if (timing.metrics case final metrics?) "gpuMetrics": metrics,
      "us": timing.wallUs,
      "msPerFrame":
          timing.frames == 0 ? 0 : timing.wallUs / timing.frames / 1000,
      "fps": timing.fps,
      "coreFps": timing.coreFps,
      "target": scene.target,
      if (checksum) "imageHash": imageHash.toRadixString(16),
      if (motion != null) ...motion.report(),
    }));
  }
  controller.computeSink = null;
  sink?.close();
}
