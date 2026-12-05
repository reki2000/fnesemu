import 'dart:convert';
import 'dart:io';

import 'benchmark_lock.dart';
import 'options.dart';

const abUsage = """
<<<<<<< HEAD
ab A B [options] -- <command>: times two builds of this runner on one scene
  of `scene` or `bench`. It runs `A <command>` and `B <command>` in the order
  A B B A for each round, holding the benchmark lock for the whole comparison, and prints one
=======
ab A B [options] -- <bench arguments>: times two builds of this runner on one
  scene. It runs `A bench ...` and `B bench ...` in the order A B B A for each
  round, holding the benchmark lock for the whole comparison, and prints one
>>>>>>> origin/develop
  JSON line per run and a summary line with the mean fps of each build, the
  change from A to B and whether the image hashes (with --checksum) are equal.
  --rounds N         ABBA rounds (default: 1)
  --lock FILE        the lock to hold (default: \$FNESEMU_BENCH_LOCK or
                     fnesemu-bench.lock in the system temporary directory)
  --no-lock          run without the lock (the caller holds it)""";

Future<void> ab(List<String> args) async {
  final split = args.indexOf("--");
<<<<<<< HEAD
  if (split < 0) throw UsageError("ab needs -- before the command");
=======
  if (split < 0) throw UsageError("ab needs -- before the bench arguments");
>>>>>>> origin/develop
  final o = Options.parse(args.sublist(0, split),
      valued: {"--rounds", "--lock"}, flags: {"--no-lock"});
  if (o.positional.length != 2) throw UsageError("ab takes two runners");
  final rounds = o.integer("--rounds", 1);
  if (rounds <= 0) throw UsageError("--rounds takes a positive number");
  final runners = {"A": o.positional[0], "B": o.positional[1]};
<<<<<<< HEAD
  final benchArgs = args.sublist(split + 1);
  if (!const ["scene", "bench"].contains(benchArgs.firstOrNull)) {
    throw UsageError("ab times scene or bench");
  }
=======
  final benchArgs = ["bench", ...args.sublist(split + 1)];
>>>>>>> origin/develop

  final lock = o.flag("--no-lock")
      ? null
      : await acquireBenchmarkLock(o["--lock"] ?? defaultBenchmarkLock);
  final fps = {"A": <double>[], "B": <double>[]};
  final hashes = {"A": <String>{}, "B": <String>{}};
  try {
    for (var r = 0; r < rounds; r++) {
      for (final build in const ["A", "B", "B", "A"]) {
        final out = await Process.run(runners[build]!, benchArgs);
        final lines = (out.stdout as String)
            .split("\n")
            .where((l) => l.startsWith("{"))
            .toList();
        if (out.exitCode != 0 || lines.isEmpty) {
          stderr.write(out.stderr);
          throw StateError("$build failed with exit code ${out.exitCode}");
        }
        final result = jsonDecode(lines.last) as Map<String, dynamic>;
        fps[build]!.add((result["fps"] as num).toDouble());
<<<<<<< HEAD
        if (result["imageHash"] case final String hash) {
          hashes[build]!.add(hash);
        }
=======
        if (result["imageHash"] case final String hash)
          hashes[build]!.add(hash);
>>>>>>> origin/develop
        stdout.writeln(jsonEncode({"build": build, "round": r, ...result}));
      }
    }
  } finally {
    await releaseBenchmarkLock(lock);
  }
  double mean(List<double> v) => v.reduce((a, b) => a + b) / v.length;
  final a = mean(fps["A"]!), b = mean(fps["B"]!);
  final same = hashes["A"]!.isEmpty
      ? null
      : hashes["A"]!.length == 1 &&
          hashes["A"]!.single == hashes["B"]!.singleOrNull;
  stdout.writeln(jsonEncode({
    "summary": true,
    "fpsA": a,
    "fpsB": b,
    "changePercent": (b / a - 1) * 100,
    "runsA": fps["A"],
    "runsB": fps["B"],
    if (same != null) "sameImage": same,
  }));
}
