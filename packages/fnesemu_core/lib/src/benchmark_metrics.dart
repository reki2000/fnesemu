import 'compute_sink.dart';

const gpuMetricsEnabled = bool.fromEnvironment('GPU_METRICS');

/// Exclusive host times. The active scope lasts for a synchronous core call.
class RenderMetrics {
  static RenderMetrics? active;
  final _clock = Stopwatch()..start();
  final _ticks = <String, int>{};
  final _counts = <String, int>{};
  String? _stage;
  int _since = 0;

  void count(String key, [int n = 1]) =>
      _counts[key] = (_counts[key] ?? 0) + n;

  String? _switch(String? next) {
    final now = _clock.elapsedTicks;
    final old = _stage;
    if (old != null) _ticks[old] = (_ticks[old] ?? 0) + now - _since;
    _since = now;
    _stage = next;
    return old;
  }

  T measure<T>(String stage, T Function() body) {
    final previous = _switch(stage);
    try {
      return body();
    } finally {
      _switch(previous);
    }
  }

  Map<String, int> take() {
    final result = {
      ..._counts,
      for (final e in _ticks.entries)
        '${e.key}Us': e.value * 1000000 ~/ Stopwatch.frequency,
    };
    _counts.clear();
    _ticks.clear();
    return result;
  }
}

/// A measured interval. Backend events are sampled at frame boundaries
/// without waiting for work still in flight.
class BenchmarkMetrics {
  final ComputeMetricsSource? source;
  final RenderMetrics? render;
  final _frames = <Map<String, Object>>[];
  final _frameUs = <int>[], _stopUs = <int>[];
  final _totals = <String, int>{};
  final _waits = <String, int>{};
  int _stopped = 0;

  BenchmarkMetrics(ComputeSink? sink, {required bool renderMetrics})
      : source = sink is ComputeMetricsSource ? sink as ComputeMetricsSource : null,
        render = renderMetrics ? RenderMetrics() : null {
    source?.takeMetrics();
  }

  T run<T>(T Function() body) {
    final previous = RenderMetrics.active;
    RenderMetrics.active = render;
    try {
      return body();
    } finally {
      RenderMetrics.active = previous;
    }
  }

  void wait(String reason, int us, {bool yieldOnly = false}) {
    _waits['$reason.count'] = (_waits['$reason.count'] ?? 0) + 1;
    _waits['$reason.us'] = (_waits['$reason.us'] ?? 0) + us;
    if (!yieldOnly) _stopped += us;
  }

  void frame(int us) {
    _frameUs.add(us);
    _stopUs.add(_stopped);
    final counters = <String, int>{
      ...?source?.takeMetrics(),
      ...?render?.take(),
      ..._waits,
    };
    _frames.add({'frameUs': us, 'stopUs': _stopped, ...counters});
    for (final e in counters.entries) {
      _totals[e.key] = (_totals[e.key] ?? 0) + e.value;
    }
    _waits.clear();
    _stopped = 0;
  }

  Map<String, Object> report(Map<String, int> coreStartup) {
    final frames = _frameUs.toList()..sort();
    final stops = _stopUs.toList()..sort();
    int percentile(List<int> data, int p) =>
        data.isEmpty ? 0 : data[(data.length * p + 99) ~/ 100 - 1];
    final startup = {...?source?.startupMetrics, ...coreStartup};
    return {
      'frameUsP50': percentile(frames, 50),
      'frameUsP95': percentile(frames, 95),
      'stopUsP50': percentile(stops, 50),
      'stopUsP95': percentile(stops, 95),
      'overBudgetFraction': frames.isEmpty
          ? 0.0
          : frames.where((us) => us * 60 > 1000000).length / frames.length,
      'totals': _totals,
      'frames': _frames,
      if (startup.isNotEmpty) 'startup': startup,
    };
  }
}
