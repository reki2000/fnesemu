/// The benchmark archive: a zip or 7z file with `bench.json`, the saved
/// states to time, and the ROMs, BIOS files and sparse disc images they need.
/// When a scene's `disc` is not in the archive, the app falls back to finding
/// it among the ROM directories by the media identity of the state.
///
/// `bench.json` lists the scenes in the order they run:
///
///     {"scenes": [{
///       "name": "ps2-scene",      // the name in the results
///       "core": "ps2",            // a CoreSystem id
///       "state": "ps2/a.state",   // a Core.saveState image in the archive
///       "rom": "nes/a.nes",       // optional: the ROM in the archive
///       "bios": ["ps2/bios.bin"], // optional: the BIOS files in order,
///                                 // kept by the app when it has none
///       "disc": "ps2/a.bdisc",    // optional: sparse disc in the archive, or
///                                 // a disc file name to find in ROM folders
///       "warmup": 60,             // frames run before the measurement
///       "measure": 600,           // frames measured
///       "input": "@0 right:660",  // optional: the button presses from the
///                                 // first frame after the state, in the
///                                 // syntax of the headless runner
///       "target": 60              // optional: the frame rate of the hardware
///     }]}
library;

import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:cdrom_image/cdrom_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:fnesemu_core/app_api.dart';
import 'package:mp_bigfile_picker/mp_bigfile_picker.dart';

import 'rom_archive.dart';
import 'seven_zip.dart';

/// the files of a benchmark archive
abstract class BenchArchive implements BenchFiles {
  Future<void> close();

  /// opens [file], a zip or a 7z archive
  static Future<BenchArchive> open(RandomReadFile file) async {
    final length = await file.length();
    if (isSevenZip(file.name)) {
      final zip = await SevenZip.open(length, file.read);
      return _SevenZipArchive(file, zip);
    }
    if (isZip(file.name)) {
      final bytes = await file.read(0, length);
      await file.close();
      return _ZipArchive(await compute(_decodeZipArchive, bytes));
    }
    await file.close();
    throw FormatException('not a zip or 7z archive: ${file.name}');
  }
}

class _SevenZipArchive implements BenchArchive {
  final RandomReadFile _file;
  final SevenZip _zip;
  final Map<String, SevenZipEntry> _entries;

  _SevenZipArchive(this._file, this._zip)
      : _entries = {
          for (final e in _zip.entries)
            if (!e.isDirectory) e.name: e
        };

  @override
  List<String> get names => _entries.keys.toList();

  @override
  Future<Uint8List> read(String name) {
    final entry = _entries[name];
    if (entry == null) throw FormatException('$name is not in the archive');
    return _zip.read(entry);
  }

  @override
  Future<void> close() => _file.close();
}

Map<String, Uint8List> _decodeZipArchive(Uint8List bytes) {
  final archive = ZipDecoder().decodeBytes(bytes, verify: true);
  return {
    for (final f in archive)
      if (f.isFile) f.name: Uint8List.fromList(f.content as List<int>),
  };
}

class _ZipArchive implements BenchArchive {
  final Map<String, Uint8List> _files;
  _ZipArchive(this._files);

  @override
  List<String> get names => _files.keys.toList();

  @override
  Future<Uint8List> read(String name) async {
    final content = _files[name];
    if (content == null) {
      throw FormatException('$name is not in the archive');
    }
    return content;
  }

  @override
  Future<void> close() async {}
}

/// the build of the app, from the `--dart-define` values of the release
/// build: APP_VERSION, GIT_COMMIT and BUILD_TIME. Local builds have none.
class AppBuild {
  final String version, commit, time;

  const AppBuild({this.version = '', this.commit = '', this.time = ''});

  static const current = AppBuild(
      version: String.fromEnvironment('APP_VERSION'),
      commit: String.fromEnvironment('GIT_COMMIT'),
      time: String.fromEnvironment('BUILD_TIME'));

  /// the commit, shortened as git does, or the version without one
  String get shortCommit => commit.isEmpty
      ? (version.isEmpty ? 'dev' : version)
      : commit.substring(0, commit.length < 8 ? commit.length : 8);

  Map<String, Object?> toJson() => {
        'version': version.isEmpty ? 'dev' : version,
        if (commit.isNotEmpty) 'gitCommit': commit,
        if (time.isNotEmpty) 'buildTime': time,
      };
}

/// the result of one scene: its timing, or why it did not run
class BenchResult {
  final BenchScene scene;
  final BenchmarkTiming? timing;
  final String? error;

  /// whether the core ran with the JIT, and the CPU clock in MHz right after
  /// the measurement, which shows thermal throttling
  final bool? jit;
  final int? cpuMHzEnd;

  /// milliseconds to read the files of the scene from the archive, and to
  /// load the scene up to the warmup
  final int? readMs, loadMs;

  /// milliseconds that the scene spent compiling compute GPU programs
  final int? compileMs;

  const BenchResult(this.scene,
      {this.timing,
      this.error,
      this.jit,
      this.cpuMHzEnd,
      this.readMs,
      this.loadMs,
      this.compileMs});

  double get fps => timing?.fps ?? 0;

  /// the read, load and compile times in seconds, or null without them
  String? get loadTimes {
    String s(int ms) => (ms / 1000).toStringAsFixed(1);
    final times = [
      if (readMs case final ms?) 'read ${s(ms)}s',
      if (loadMs case final ms?) 'load ${s(ms)}s',
      if (compileMs case final ms? when ms > 0) 'compile ${s(ms)}s',
    ];
    return times.isEmpty ? null : times.join('  ');
  }

  /// the line of the speed map results; [host] describes the machine: its
  /// OS, CPU and GPU
  Map<String, Object?> record(
          {required String machine,
          required AppBuild build,
          required DateTime date,
          Map<String, Object?> host = const {}}) =>
      {
        ...shared(machine: machine, build: build, date: date, host: host),
        ...ofScene,
      };

  /// the fields of [record] that all the results of a run share
  static Map<String, Object?> shared(
          {required String machine,
          required AppBuild build,
          required DateTime date,
          Map<String, Object?> host = const {}}) =>
      {
        'date': date.toIso8601String().substring(0, 10),
        'machine': machine,
        'commit': build.shortCommit,
        ...build.toJson(),
        'platform': benchPlatform,
        if (host.isNotEmpty) 'host': host,
      };

  /// the fields of [record] of this scene
  Map<String, Object?> get ofScene => {
        'core': scene.core,
        'case': scene.name,
        if (timing case final t?) ...{
          'fps': double.parse(t.fps.toStringAsFixed(1)),
          'msPerFrame': double.parse(
              (t.frames == 0 ? 0 : t.wallUs / 1000 / t.frames)
                  .toStringAsFixed(2)),
          'coreFps': double.parse(t.coreFps.toStringAsFixed(1)),
          'frames': t.frames,
          if (t.metrics case final metrics?) 'gpuMetrics': metrics,
        },
        if (error != null) 'error': error,
        'target': scene.target,
        if (jit != null) 'jit': jit,
        if (cpuMHzEnd != null) 'cpuMHzEnd': cpuMHzEnd,
        if (readMs != null) 'readMs': readMs,
        if (loadMs != null) 'loadMs': loadMs,
        if (compileMs != null) 'compileMs': compileMs,
      };

  /// The results as lines of JSON: the [shared] fields once, then the
  /// fields of each scene ([ofScene]). A reader adds the fields of a line
  /// without a `case` to the lines after it.
  static String lines(List<BenchResult> results,
          {required String machine,
          required AppBuild build,
          required DateTime date,
          Map<String, Object?> host = const {}}) =>
      [
        shared(machine: machine, build: build, date: date, host: host),
        for (final r in results) r.ofScene,
      ].map(jsonEncode).join('\n');
}

/// the platform in the results, such as android or web-ios
String get benchPlatform =>
    '${kIsWeb ? 'web-' : ''}${defaultTargetPlatform.name}';

/// how likely [path] is the disc [name]: 0 for the same file name, 1 for
/// the same name with another extension, 2 for another disc image, 3 for a
/// file that may be a disc image, and null for a file that is not a disc
int? discRank(String name, String path) {
  if (DiscFileKind.of(path) == DiscFileKind.notImage) return null;
  String base(String p) => p.split(RegExp(r'[/\\]')).last.toLowerCase();
  String stem(String p) {
    final b = base(p);
    final dot = b.lastIndexOf('.');
    return dot <= 0 ? b : b.substring(0, dot);
  }

  if (base(path) == base(name)) return 0;
  if (stem(path) == stem(name)) return 1;
  return DiscFileKind.of(path) == DiscFileKind.image ? 2 : 3;
}

/// the results of a benchmark run, with the device name for the speed map
/// and a button that copies the results as lines of JSON
class BenchResultsDialog extends StatefulWidget {
  final List<BenchResult> results;
  final String machine;
  final AppBuild build;
  final DateTime date;
  final Map<String, Object?> host;

  /// receives the device name when the dialog closes
  final void Function(String machine) onMachine;

  const BenchResultsDialog(
      {super.key,
      required this.results,
      required this.machine,
      this.build = AppBuild.current,
      required this.date,
      this.host = const {},
      required this.onMachine});

  @override
  State<BenchResultsDialog> createState() => _BenchResultsDialogState();
}

class _BenchResultsDialogState extends State<BenchResultsDialog> {
  late final _machine = TextEditingController(text: widget.machine);

  String get _lines => BenchResult.lines(widget.results,
      machine: _machine.text,
      build: widget.build,
      date: widget.date,
      host: widget.host);

  @override
  void dispose() {
    _machine.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Benchmark'),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                    key: const ValueKey('bench-machine'),
                    controller: _machine,
                    decoration: const InputDecoration(labelText: 'Device')),
                const SizedBox(height: 8),
                Text(
                    [
                      widget.host['cpu'] ?? widget.host['machine'],
                      if (widget.host['cpuMaxMHz'] case final mhz?) '$mhz MHz',
                      widget.host['gpu'],
                    ].nonNulls.join(' · '),
                    style: Theme.of(context).textTheme.bodySmall),
                Text(
                    [
                      widget.build.version.isEmpty
                          ? 'dev'
                          : widget.build.version,
                      if (widget.build.commit.isNotEmpty)
                        widget.build.shortCommit,
                      if (widget.build.time.isNotEmpty) widget.build.time,
                    ].join(' · '),
                    style: Theme.of(context).textTheme.bodySmall),
                const SizedBox(height: 12),
                for (final r in widget.results)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(children: [
                            Expanded(
                                child: Text('${r.scene.core}  ${r.scene.name}',
                                    overflow: TextOverflow.ellipsis)),
                            Text(r.timing == null
                                ? r.error ?? 'failed'
                                : '${r.fps.toStringAsFixed(1)} fps  '
                                    '${(100 * r.fps / r.scene.target).round()}%'),
                          ]),
                          if (r.loadTimes case final times?)
                            Text(times,
                                textAlign: TextAlign.end,
                                style: Theme.of(context).textTheme.bodySmall),
                        ]),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: _lines));
                if (context.mounted) {
                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      const SnackBar(content: Text('Copied the results')));
                }
              },
              child: const Text('Copy')),
          TextButton(
              onPressed: () {
                widget.onMachine(_machine.text);
                Navigator.of(context).pop();
              },
              child: const Text('Close')),
        ],
      );
}
