import 'dart:typed_data';

/// Default for callers that do not select diagnostics at runtime.
const measureCompute = bool.fromEnvironment('GPU_METRICS');

class ComputeMetrics {
  var startup = <String, int>{};
  var _frame = <String, int>{};

  void add(String key, [int value = 1]) {
    _frame[key] = (_frame[key] ?? 0) + value;
  }

  void transfer(String direction, int binding, int bytes) {
    if (bytes == 0) return;
    add('$direction.$binding.calls');
    add('$direction.$binding.bytes', bytes);
  }

  void run(List<String> names, Uint32List commands, int count) {
    add('runs');
    var seen = 0;
    for (var i = 0; i < count; i++) {
      final k = 4 * i;
      final entry = commands[k];
      if (entry >= names.length) continue;
      final groups = commands[k + 1] * commands[k + 2] * commands[k + 3];
      if (groups == 0) continue;
      final bit = 1 << entry;
      if (seen & bit == 0) add('runs.${names[entry]}');
      seen |= bit;
      add('dispatches.${names[entry]}');
      add('workgroups.${names[entry]}', groups);
    }
  }

  Map<String, int> take() {
    final result = _frame;
    _frame = {};
    return result;
  }
}
