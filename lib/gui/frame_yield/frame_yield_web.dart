import 'dart:async';
import 'dart:collection';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

final _pending = ListQueue<Completer<void>>();
final _channel = () {
  final channel = web.MessageChannel();
  channel.port1.onmessage = ((web.MessageEvent _) {
    _pending.removeFirst().complete();
  }).toJS;
  return channel;
}();

/// Posts a macrotask without the minimum delay of nested browser timers.
Future<void> Function()? get frameYield => _yieldEventLoop;

Future<void> _yieldEventLoop() {
  final done = Completer<void>();
  _pending.addLast(done);
  _channel.port2.postMessage(null);
  return done.future;
}
