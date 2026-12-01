import 'dart:convert';
import 'dart:io';

/// The shared benchmark lock: `FNESEMU_BENCH_LOCK`, or `fnesemu-bench.lock` in the system temporary directory (`TMPDIR` or `/tmp` on Linux).
final String defaultBenchmarkLock =
    Platform.environment['FNESEMU_BENCH_LOCK'] ??
        '${Directory.systemTemp.path}/fnesemu-bench.lock';

/// Waits for the external start signal or holds flock until released.
Future<Process?> acquireBenchmarkLock(String? path, {String? syncDir}) async {
  if (syncDir != null) {
    File('$syncDir/ready.$pid').writeAsStringSync('');
    while (!File('$syncDir/go').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return null;
  }
  if (path == null) return null;
  final process = await Process.start(
      'flock', [path, 'sh', '-c', 'echo locked; read release']);
  try {
    final ready = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    if (ready != 'locked') throw StateError('The lock $path was not acquired');
    return process;
  } catch (_) {
    await releaseBenchmarkLock(process);
    rethrow;
  }
}

Future<void> releaseBenchmarkLock(Process? process) async {
  if (process == null) return;
  await process.stdin.close();
  await process.exitCode;
}
