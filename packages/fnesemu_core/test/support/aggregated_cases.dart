import 'dart:async';

import 'package:test/test.dart';

class _Skip implements Exception {
  const _Skip();
}

/// The cases of a test file, collected in a table and run by a few tests at
/// the end of main, because each test of the runner costs time. Every case
/// name stays visible in the file and is printed in the run output.
class AggregatedCases {
  AggregatedCases({this.after});

  final _cases = <(String, FutureOr<void> Function())>[];
  final _tearDowns = <void Function()>[];

  /// Runs before each case.
  FutureOr<void> Function()? setUp;

  /// Runs after each case and its tear-downs.
  final void Function()? after;

  void add(String name, FutureOr<void> Function() body) =>
      _cases.add((name, body));

  /// Runs [tearDown] after the running case.
  void addTearDown(void Function() tearDown) => _tearDowns.add(tearDown);

  /// Ends the running case as skipped.
  Never skip([String reason = '']) => throw const _Skip();

  /// Adds the cases of [body] unless [skip] is set.
  void group(String name, void Function() body, {Object? skip}) {
    if (skip == null || skip == false) body();
  }

  /// Runs the cases in [chunks] tests.
  void run({int chunks = 1, int minutes = 10}) {
    final size = (_cases.length + chunks - 1) ~/ chunks;
    for (var part = 0; part < chunks; part++) {
      final cases = _cases.skip(part * size).take(size).toList();
      if (cases.isEmpty) continue;
      test('aggregated cases ${part + 1} of $chunks', () async {
        for (final (name, body) in cases) {
          print('case: $name');
          await setUp?.call();
          try {
            await body();
          } on _Skip {
            print('skipped: $name');
          } finally {
            for (final tearDown in _tearDowns) {
              tearDown();
            }
            _tearDowns.clear();
            after?.call();
          }
        }
      }, timeout: Timeout(Duration(minutes: minutes)));
    }
  }
}
