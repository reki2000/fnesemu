// The compute GX on a sink that does not wait, as on the Web, with a fake
// program whose buffers a test writes in place of the GPU.
import 'dart:async';
import 'dart:typed_data';

import 'package:fnesemu_core/src/compute_sink.dart';
import 'package:fnesemu_core/src/core/gc/gx/efb.dart';
import 'package:fnesemu_core/src/core/gc/gx/gx_compute.dart';
import 'package:fnesemu_core/src/core/gc/gx/sink.dart';
import 'package:test/test.dart';

class _Sink implements ComputeSink {
  _Program? last;

  @override
  String get name => 'fake';

  @override
  bool get waits => false;

  @override
  ComputeProgram program(
          String wgsl, List<String> entryPoints, List<ComputeBinding> bindings,
          {required int paramStride, required int maxDispatches}) =>
      last = _Program(bindings);
}

class _Program implements ComputeProgram {
  _Program(List<ComputeBinding> bindings)
      : buffers = [for (final b in bindings) Uint32List(b.bytes >> 2)];

  final List<Uint32List> buffers;
  Completer<void>? _pending;

  void settle() {
    final c = _pending;
    _pending = null;
    c?.complete();
  }

  @override
  void write(int binding, int byteOffset, Uint32List words,
      [int start = 0, int? end]) {
    final to = end ?? words.length;
    buffers[binding].setRange(
        byteOffset >> 2, (byteOffset >> 2) + to - start, words, start);
  }

  @override
  void run(Uint32List dispatches, int count, Uint32List params,
      {bool wait = true}) {}

  @override
  void prefetch(int binding, int byteOffset, int bytes) =>
      _pending ??= Completer<void>();

  @override
  Future<void>? get fetching => _pending?.future;

  @override
  void read(int binding, int byteOffset, Uint32List target) {
    if (_pending != null) throw StateError('read before prefetch settled');
    target.setRange(0, target.length, buffers[binding], byteOffset >> 2);
  }

  @override
  void dispose() {}
}

/// An XFB copy of 16x2 pixels to 0x1000, 32 bytes a line.
const _copy = GxCopy(
    x: 0,
    y: 0,
    width: 16,
    height: 2,
    address: 0x1000,
    stride: 32,
    toXfb: true,
    yScale: 0,
    format: 0,
    intensity: false,
    half: false,
    control: 0);

void main() {
  late Uint8List ram;
  late _Program program;
  late GxComputeSink gpu;

  setUp(() {
    ram = Uint8List(0x1800000);
    final sink = _Sink();
    gpu = GxComputeSink(ram, Uint8List(0x80000), sink);
    program = sink.last!;
  });

  /// The GPU's result of [_copy]: the words of its 64 bytes.
  void gpuWrites(int value) =>
      program.buffers[1].fillRange(0x1000 >> 2, 0x1040 >> 2, value);

  test('a copy reaches the RAM when the VI scans after it has come', () {
    gpu.copy(_copy);
    gpuWrites(0x11223344);
    expect(gpu.computeWait, isNotNull);
    gpu.syncRam(0, 0x2000);
    expect(ram[0x1000], 0, reason: 'the copy has not come');
    program.settle();
    gpu.syncRam(0, 0x2000);
    expect(ram.sublist(0x1000, 0x1004), [0x44, 0x33, 0x22, 0x11]);
    expect(ram[0x103f], 0x11);
  });

  test('the sink reports copies on their way to the host', () {
    expect(gpu.waitsForCompute, isFalse);
    gpu.copy(_copy);
    gpuWrites(0x11223344);
    expect(gpu.waitsForCompute, isTrue);
    expect(gpu.computeWait, isNotNull);
    program.settle();
    gpu.syncRam(0, 0x2000);
    expect(gpu.waitsForCompute, isFalse);
  });

  test('a loaded state drops the copies that have not come', () {
    gpu.copy(_copy);
    gpuWrites(0x11223344);
    // the state: the RAM and the EFB are replaced before the copy comes
    ram.fillRange(0x1000, 0x1040, 0x5a);
    gpu.writeEfb(Uint32List(GcEfb.width * GcEfb.height),
        Uint32List(GcEfb.width * GcEfb.height));
    program.settle();
    gpu.syncRam(0, 0x2000);
    expect(ram.sublist(0x1000, 0x1040), List.filled(0x40, 0x5a));
  });
}
