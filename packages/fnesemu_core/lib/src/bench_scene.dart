// The scenes of a benchmark, shared by the Benchmark of the app and the
// `scene` command of the headless runner, so that both read the same files
// and time the same frames.
import 'dart:convert';
import 'dart:typed_data';

import 'bench_disc.dart';
import 'cdrom_drive.dart';
import 'util/int.dart';
import 'util/state.dart';

/// one scene of `bench.json`
class BenchScene {
  final String name, core, state;
  final String? rom, disc;

  /// the button presses during the warmup and the measurement, in the syntax
  /// of the headless runner; frame 0 is the first frame after the state
  final String? input;
  final List<String> bios;
  final int warmup, measure, target;

  const BenchScene(
      {required this.name,
      required this.core,
      required this.state,
      this.rom,
      this.disc,
      this.input,
      this.bios = const [],
      this.warmup = 60,
      this.measure = 600,
      this.target = 60});

  factory BenchScene.fromJson(Map<String, dynamic> json) => BenchScene(
      name: json['name'] as String? ?? json['state'] as String,
      core: json['core'] as String,
      state: json['state'] as String,
      rom: json['rom'] as String?,
      disc: json['disc'] as String?,
      input: json['input'] as String?,
      bios: [for (final b in json['bios'] as List? ?? const []) b as String],
      warmup: json['warmup'] as int? ?? 60,
      measure: json['measure'] as int? ?? 600,
      target: json['target'] as int? ?? 60);

  /// The names under which the app keeps the [bios] files of the scene.
  /// The app passes the BIOS files to a core in the order of their names,
  /// so the base names get a number in front when that order differs from
  /// the order of the scene.
  List<String> get biosNames {
    final names = [for (final path in bios) path.split('/').last];
    final sorted = [...names]..sort();
    var same = names.toSet().length == names.length;
    for (var i = 0; same && i < names.length; i++) {
      same = names[i] == sorted[i];
    }
    if (same) return names;
    return [
      for (final (i, name) in names.indexed)
        '${(i + 1).d2z}-$name'
    ];
  }

  /// the scenes of the text of `bench.json`
  static List<BenchScene> parse(String text) {
    final json = jsonDecode(text) as Map<String, dynamic>;
    return [
      for (final s in json['scenes'] as List)
        BenchScene.fromJson(s as Map<String, dynamic>)
    ];
  }
}

/// the files of a benchmark: `bench.json` and the files its scenes name
abstract interface class BenchFiles {
  List<String> get names;
  Future<Uint8List> read(String name);
}

/// the media of a scene, read from its [BenchFiles]
class BenchSceneMedia {
  /// the state to load, and the media identity it was saved with
  final Uint8List state;
  final int media;
  final List<Uint8List> bios;

  /// the ROM file as stored, for a core without a disc
  final Uint8List? rom;

  /// the sparse disc of the files, or null when the scene has no disc or
  /// its disc is not among the files ([missingDisc])
  final CdromDrive? drive;
  final String? missingDisc;

  const BenchSceneMedia(this.state, this.media, this.bios,
      {this.rom, this.drive, this.missingDisc});

  /// reads the state, the BIOS files, the ROM and the disc of [scene]
  static Future<BenchSceneMedia> read(
      BenchScene scene, BenchFiles files) async {
    final state = await files.read(scene.state);
    final bios = [for (final b in scene.bios) await files.read(b)];
    final disc = scene.disc;
    final hasDisc = disc != null && files.names.contains(disc);
    return BenchSceneMedia(state, StateHeader.of(state).media, bios,
        rom: scene.rom == null ? null : await files.read(scene.rom!),
        drive: hasDisc
            ? BenchDisc.decode(await files.read(disc)).openDrive()
            : null,
        missingDisc: disc != null && !hasDisc ? disc : null);
  }
}
