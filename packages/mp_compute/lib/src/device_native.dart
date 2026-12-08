// The device on wgpu-native, through the C shim of src/mp_compute.c.
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'metrics.dart';
import 'native.dart';
import 'types.dart';

Pointer<Uint8> _cString(String s) {
  final b = utf8.encode(s);
  final p = malloc<Uint8>(b.length + 1);
  p.asTypedList(b.length + 1)
    ..setAll(0, b)
    ..[b.length] = 0;
  return p;
}

String _string(Pointer<Uint8> p) {
  var n = 0;
  while (p[n] != 0) {
    n++;
  }
  return utf8.decode(p.asTypedList(n));
}

/// [bytes] of native memory for a C string, or null when the platform has
/// no shim
Pointer<Uint8>? _infoBuffer(int bytes) {
  try {
    return malloc<Uint8>(bytes)..value = 0;
  } on ArgumentError {
    // the native asset is missing on this platform
    return null;
  }
}

class ComputeDevice {
  ComputeDevice._(this._device, this.adapters);

  final Pointer<MpcDevice> _device;
  bool _metricsEnabled = false;
  bool get metricsEnabled => _metricsEnabled;
  set metricsEnabled(bool value) {
    if (_metricsEnabled == value) return;
    mpc_set_metrics(_device, value ? 1 : 0);
    _metricsEnabled = value;
  }

  final _metrics = ComputeMetrics();
  Map<String, int> get startupMetrics => _metrics.startup;

  Map<String, int> takeMetrics() {
    final result = _metrics.take();
    if (!metricsEnabled) return result;
    // Layout of the counters returned by mpc_take_metrics.
    final values = malloc<Uint64>(42 * 8);
    try {
      mpc_take_metrics(_device, values);
      const names = ['submits', 'workerQueueUs', 'mappingWaitUs', 'mappedCopyUs'];
      for (var i = 0; i < names.length; i++) {
        if (values[i] != 0) result[names[i]] = values[i];
      }
      for (var b = 0; b < 16; b++) {
        if (values[4 + b] == 0) continue;
        result['readback.$b.calls'] = values[4 + b];
        result['readback.$b.bytes'] = values[20 + b];
      }
      if (values[40] != 0) result['callerQueueWaitUs'] = values[40];
      _metrics.startup.clear();
      if (values[41] != 0) _metrics.startup['firstDispatchUs'] = values[41];
      const stages = ['shaderModuleUs', 'buffersUs', 'pipelineUs', 'devicePollUs'];
      for (var i = 0; i < stages.length; i++) {
        if (values[36 + i] != 0) _metrics.startup[stages[i]] = values[36 + i];
      }
    } finally {
      free(values.cast());
    }
    return result;
  }

  /// the adapters that the device chose from, one per line, the chosen one
  /// marked with '*'
  final String adapters;

  /// the description of the chosen adapter
  String get name => adapters
      .split('\n')
      .firstWhere((l) => l.startsWith('* '), orElse: () => '* GPU')
      .substring(2);

  /// the WGPUInstanceBackend mask of Vulkan, Metal and Direct3D 12, the
  /// backends that the platforms run compute on
  static const nativeBackends = 1 << 0 | 1 << 2 | 1 << 3;

  /// Makes [open] and [adapterList] ready. Only the Web needs it.
  static Future<void> prepare({void Function(String reason)? onError}) async {}

  /// Whether [ComputeProgram.read] and a run with `wait` wait for the GPU.
  /// True here; on the Web they cannot.
  bool get waits => true;

  /// The descriptions of the adapters on [backends], such as
  /// "name (Vulkan, discrete)", without opening a device. Empty when the
  /// platform has no shim. [open] takes a description as its adapter.
  static List<String> adapterList({int backends = nativeBackends}) {
    final info = _infoBuffer(16384);
    if (info == null) return const [];
    try {
      mpc_adapters(backends, info, 16384);
      return [
        for (final l in _string(info).split('\n'))
          if (l.isNotEmpty) l,
      ];
    } finally {
      free(info.cast());
    }
  }

  /// Opens the first adapter whose description contains [adapter], or the
  /// first adapter when [adapter] is empty, on
  /// the backends of the WGPUInstanceBackend mask [backends] (0 for all).
  /// Returns null when the platform has no shim or no such adapter; [onError]
  /// receives the reason.
  static ComputeDevice? open({
    String adapter = '',
    int backends = nativeBackends,
    void Function(String reason)? onError,
  }) {
    final info = _infoBuffer(4096);
    if (info == null) {
      onError?.call('no compute shim on this platform');
      return null;
    }
    final name = _cString(adapter);
    final Pointer<MpcDevice> device;
    try {
      device = mpc_device_open(name, backends, info, 4096);
    } finally {
      free(name.cast());
    }
    final adapters = _string(info);
    free(info.cast());
    if (device == nullptr) {
      onError?.call('out of memory');
      return null;
    }
    final error = _string(mpc_error(device));
    if (error.isNotEmpty) {
      onError?.call('$error\n$adapters');
      mpc_device_close(device);
      return null;
    }
    return ComputeDevice._(device, adapters)..metricsEnabled = measureCompute;
  }

  /// Compiles the [entryPoints] of [wgsl] with [bindings]. A dispatch of a
  /// run sees block k of the parameters at [paramStride] bytes per block,
  /// for up to [maxDispatches] dispatches per run.
  ComputeProgram program(
    String wgsl,
    List<String> entryPoints,
    List<ComputeBinding> bindings, {
    int paramStride = 256,
    int maxDispatches = 1,
  }) {
    final source = _cString(wgsl);
    final names = [for (final e in entryPoints) _cString(e)];
    final entries = malloc<Pointer<Uint8>>(8 * names.length);
    for (var i = 0; i < names.length; i++) {
      entries[i] = names[i];
    }
    final kinds = malloc<Uint32>(4 * bindings.length);
    final sizes = malloc<Uint64>(8 * bindings.length);
    for (var i = 0; i < bindings.length; i++) {
      kinds[i] = bindings[i].kind.index;
      sizes[i] = bindings[i].bytes;
    }
    try {
      final p = mpc_program_create(
        _device,
        source,
        entries,
        names.length,
        kinds,
        sizes,
        bindings.length,
        paramStride,
        maxDispatches,
      );
      if (p == nullptr) throw ComputeException(_string(mpc_error(_device)));
      if (metricsEnabled) _metrics.startup.clear();
      return ComputeProgram._(this, p, paramStride, maxDispatches, entryPoints,
          bindings.indexWhere((b) => b.kind == ComputeBindingKind.params));
    } finally {
      for (final n in names) {
        free(n.cast());
      }
      for (final p in [source, entries, kinds, sizes]) {
        free(p.cast());
      }
    }
  }

  void _check(int status, String what) {
    if (status != 0) {
      throw ComputeException('$what: ${_string(mpc_error(_device))}');
    }
  }

  /// Number of pipelines compiled on this device, excluding cache hits.
  int get pipelineCompilations => mpc_pipeline_compilations(_device);

  void close() => mpc_device_close(_device);
}

class ComputeProgram {
  ComputeProgram._(
    this.device,
    this._program,
    this.paramStride,
    this.maxDispatches,
    this._entries,
    this._params,
  );

  final ComputeDevice device;
  final Pointer<MpcProgram> _program;
  final int paramStride, maxDispatches;
  final List<String> _entries;
  final int _params;

  /// Writes [words] from [start] to [end] at [byteOffset] of [binding], in
  /// queue order before the next run.
  void write(
    int binding,
    int byteOffset,
    Uint32List words, [
    int start = 0,
    int? end,
  ]) {
    final view = Uint32List.sublistView(words, start, end);
    device._check(
      mpc_write(
        _program,
        binding,
        byteOffset,
        view.address.cast(),
        view.lengthInBytes,
      ),
      'write',
    );
    if (device.metricsEnabled) device._metrics.transfer('upload', binding, view.lengthInBytes);
  }

  /// Runs [count] dispatches of 4 words in [dispatches] (entry point index
  /// and workgroup counts x, y and z) in order. Dispatch k sees the words of
  /// [params] from k * [paramStride] / 4. Unless [wait], the run is only
  /// submitted, and later writes still take effect after it.
  void run(
    Uint32List dispatches,
    int count,
    Uint32List params, {
    bool wait = true,
  }) {
    device._check(
      mpc_run(
        _program,
        dispatches.address,
        count,
        params.address.cast(),
        wait ? 1 : 0,
      ),
      'run',
    );
    if (device.metricsEnabled) {
      device._metrics.run(_entries, dispatches, count);
      if (_params >= 0) device._metrics.transfer('upload', _params, count * paramStride);
    }
  }

  /// Copies [bytes] at [byteOffset] of [binding] after the runs so far and
  /// starts to map them, without waiting. A following [read] of the same
  /// range only waits for them.
  void prefetch(int binding, int byteOffset, int bytes) {
    device._check(
      mpc_prefetch(_program, binding, byteOffset, bytes),
      'prefetch',
    );
  }

  /// The bytes of the last [prefetch] while they are not on the host. Always
  /// null here, as [read] waits for them.
  Future<void>? get fetching => null;

  /// Waits for the program and reads [target].length words at [byteOffset]
  /// of [binding].
  void read(int binding, int byteOffset, Uint32List target) {
    device._check(
      mpc_read(
        _program,
        binding,
        byteOffset,
        target.address.cast(),
        target.lengthInBytes,
      ),
      'read',
    );
  }

  void dispose() => mpc_program_destroy(_program);
}
