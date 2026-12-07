@TestOn('browser')
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fnesemu/gui/frame_yield/frame_yield.dart';

void main() {
  test('Web frame yields run in FIFO tasks without creating timers', () async {
    expect(frameYield, isNotNull);
    final events = <String>[];
    await runZoned(() async {
      final first = frameYield!().then((_) => events.add('first'));
      final second = frameYield!().then((_) => events.add('second'));
      events.add('caller');
      scheduleMicrotask(() => events.add('microtask'));
      await Future.wait([first, second]);
    }, zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
      throw StateError('a cooperative yield must not create a timer');
    }));
    expect(events, ['caller', 'microtask', 'first', 'second']);
  });

  test('Web frame yields remain usable across consecutive frames', () async {
    for (var frame = 0; frame < 20; frame++) {
      var completed = false;
      final future = frameYield!().then((_) => completed = true);
      // A completed future or a microtask cannot yield to browser events.
      await Future<void>.value();
      expect(completed, isFalse);
      await future;
      expect(completed, isTrue);
    }
  });
}
