import 'dart:typed_data';

import 'package:mp_compute/mp_compute.dart';
import 'package:test/test.dart';

const _wgsl = '''
struct Params { add: u32, pad0: u32, pad1: u32, pad2: u32 }
@group(0) @binding(0) var<storage, read_write> values: array<u32>;
@group(0) @binding(1) var<storage, read> source: array<u32>;
@group(0) @binding(2) var<uniform> P: Params;

@compute @workgroup_size(64)
fn add(@builtin(global_invocation_id) id: vec3u) {
  values[id.x] += source[id.x] + P.add;
}

@compute @workgroup_size(64)
fn twice(@builtin(global_invocation_id) id: vec3u) {
  values[id.x] *= 2u;
}
''';

void main() {
  String? reason;
  final device = ComputeDevice.open(onError: (r) => reason = r);

  test('identical programs reuse pipelines with independent zeroed buffers', () {
    final source = '$_wgsl\n// pipeline reuse test';
    ComputeProgram make([int bytes = 1024]) => device!.program(
      source, ['add', 'twice'], [
        ComputeBinding(ComputeBindingKind.storage, bytes),
        const ComputeBinding(ComputeBindingKind.readOnlyStorage, 1024),
        const ComputeBinding(ComputeBindingKind.params, 16),
      ], maxDispatches: 4);
    final before = device!.pipelineCompilations;
    final first = make();
    expect(device.pipelineCompilations, before + 2);
    first.write(0, 0, Uint32List.fromList([7]));
    first.dispose();
    final second = make();
    expect(device.pipelineCompilations, before + 2);
    final words = Uint32List(1);
    second.read(0, 0, words);
    expect(words.single, 0);
    second.dispose();
    final different = make(2048);
    expect(device.pipelineCompilations, before + 4);
    different.dispose();
  }, skip: device == null ? 'no compute device: $reason' : false);

  test('runs dispatches in order with their own parameters', () {
    final program = device!.program(
      _wgsl,
      ['add', 'twice'],
      const [
        ComputeBinding(ComputeBindingKind.storage, 1024),
        ComputeBinding(ComputeBindingKind.readOnlyStorage, 1024),
        ComputeBinding(ComputeBindingKind.params, 16),
      ],
      maxDispatches: 4,
    );
    final source = Uint32List.fromList(List.generate(256, (i) => i));
    program.write(0, 0, Uint32List(256));
    program.write(1, 0, source);
    final params = Uint32List(4 * 64)
      ..[0] = 1
      ..[2 * 64] = 100;
    // add (+i+1), twice, add (+i+100) over the 256 values
    final dispatches = Uint32List.fromList([
      0,
      4,
      1,
      1,
      1,
      4,
      1,
      1,
      0,
      4,
      1,
      1,
    ]);
    program.run(dispatches, 3, params);
    final out = Uint32List(256);
    program.read(0, 0, out);
    for (var i = 0; i < 256; i++) {
      expect(out[i], (i + 1) * 2 + i + 100, reason: 'value $i');
    }
    // a partial write and read
    program.write(0, 16, Uint32List.fromList([7, 8, 9]), 1, 3);
    final part = Uint32List(3);
    program.read(0, 12, part);
    expect(part, [out[3], 8, 9]);
    program.dispose();
  }, skip: device == null ? 'no compute device: $reason' : false);

  ComputeProgram addProgram() => device!.program(
        _wgsl,
        ['add', 'twice'],
        const [
          ComputeBinding(ComputeBindingKind.storage, 1024),
          ComputeBinding(ComputeBindingKind.readOnlyStorage, 1024),
          ComputeBinding(ComputeBindingKind.params, 16),
        ],
        maxDispatches: 4,
      );

  final skip = device == null ? 'no compute device: $reason' : false;

  test('frame counters include a prefetched copy only once', () {
    final gpu = device!;
    final enabled = gpu.metricsEnabled;
    gpu.metricsEnabled = true;
    final program = addProgram();
    try {
      gpu.takeMetrics();
      program.write(0, 0, Uint32List(256));
      program.run(Uint32List.fromList([1, 4, 1, 1, 1, 2, 1, 1]),
          2, Uint32List(128), wait: false);
      program.prefetch(0, 0, 32);
      program.read(0, 0, Uint32List(8));
      final metrics = gpu.takeMetrics();
      expect(metrics['runs.twice'], 1);
      expect(metrics['dispatches.twice'], 2);
      expect(metrics['workgroups.twice'], 6);
      expect(metrics['submits'], 2);
      expect(metrics['upload.0.bytes'], 1024);
      expect(metrics['upload.2.bytes'], 512);
      expect(metrics['readback.0.calls'], 1);
      expect(metrics['readback.0.bytes'], 32);
      expect(gpu.takeMetrics(), isEmpty);
    } finally {
      program.dispose();
      gpu.metricsEnabled = enabled;
    }
  }, skip: skip);

  test('runs submitted without waiting keep the order of the calls', () {
    final program = addProgram();
    final source = Uint32List(256);
    final params = Uint32List(4 * 64);
    final steps = Uint32List.fromList([0, 4, 1, 1]);
    program.write(0, 0, Uint32List(256));
    // each round writes the source, runs and changes the buffers that the
    // call took, as the caller of a queue may
    var expected = 0;
    for (var round = 1; round <= 50; round++) {
      source.fillRange(0, 256, round);
      params[0] = round;
      program.write(1, 0, source);
      program.run(steps, 1, params, wait: false);
      source.fillRange(0, 256, 0xdead);
      params[0] = 0xbeef;
      expected += round + round;
    }
    final out = Uint32List(256);
    program.read(0, 0, out);
    expect(out.every((v) => v == expected), isTrue, reason: '${out[0]}');
    program.dispose();
  }, skip: skip);

  test('a write after a run that did not wait takes effect after it', () {
    final program = addProgram();
    final steps = Uint32List.fromList([1, 4, 1, 1]);
    program.write(0, 0, Uint32List.fromList(List.filled(256, 3)));
    program.run(steps, 1, Uint32List(4 * 64), wait: false);
    program.write(0, 0, Uint32List.fromList([5]));
    program.run(steps, 1, Uint32List(4 * 64), wait: false);
    final out = Uint32List(2);
    program.read(0, 0, out);
    expect(out, [10, 12]);
    program.dispose();
  }, skip: skip);

  test('a prefetch holds the work before it, and a read takes it', () {
    final program = addProgram();
    final steps = Uint32List.fromList([1, 4, 1, 1]);
    program.write(0, 0, Uint32List.fromList(List.filled(256, 1)));
    for (var i = 0; i < 5; i++) {
      program.run(steps, 1, Uint32List(4 * 64), wait: false);
    }
    program.prefetch(0, 0, 64);
    // work after the prefetch is not in it
    program.run(steps, 1, Uint32List(4 * 64), wait: false);
    final early = Uint32List(16);
    program.read(0, 0, early);
    expect(early.every((v) => v == 32), isTrue);
    final late = Uint32List(16);
    program.read(0, 0, late);
    expect(late.every((v) => v == 64), isTrue);
    // a prefetch that a read of another range passes
    program.prefetch(0, 0, 64);
    final other = Uint32List(8);
    program.read(0, 64, other);
    expect(other.every((v) => v == 64), isTrue);
    program.dispose();
  }, skip: skip);

  test('many submits in a row and a dispose with work queued', () {
    final program = addProgram();
    final steps = Uint32List.fromList([0, 4, 1, 1, 1, 4, 1, 1]);
    program.write(0, 0, Uint32List(256));
    program.write(1, 0, Uint32List(256));
    for (var i = 0; i < 500; i++) {
      program.run(steps, 2, Uint32List(4 * 64), wait: false);
      if (i % 100 == 0) program.prefetch(0, 0, 1024);
    }
    program.dispose();
    // another program on the device works after that
    final next = addProgram();
    next.write(0, 0, Uint32List.fromList([4]));
    final out = Uint32List(1);
    next.read(0, 0, out);
    expect(out[0], 4);
    next.dispose();
  }, skip: skip);

  test('an error of a queued call comes with a later call', () {
    // a device of its own, which the error ends
    final own = ComputeDevice.open();
    final program = own!.program(
      _wgsl,
      ['add', 'twice'],
      const [
        ComputeBinding(ComputeBindingKind.storage, 1024),
        ComputeBinding(ComputeBindingKind.readOnlyStorage, 1024),
        ComputeBinding(ComputeBindingKind.params, 16),
      ],
      maxDispatches: 4,
    );
    program.write(0, 0, Uint32List(256));
    expect(() => program.write(0, 1024, Uint32List(4)),
        throwsA(isA<ComputeException>()));
    // the error stays: the device does not take more calls
    expect(() => program.read(0, 0, Uint32List(1)),
        throwsA(isA<ComputeException>()));
    program.dispose();
    own.close();
  }, skip: skip);

  test('two devices poll and map at once', () {
    final other = ComputeDevice.open();
    final programs = [addProgram(), other!.program(
      _wgsl,
      ['add', 'twice'],
      const [
        ComputeBinding(ComputeBindingKind.storage, 1024),
        ComputeBinding(ComputeBindingKind.readOnlyStorage, 1024),
        ComputeBinding(ComputeBindingKind.params, 16),
      ],
      maxDispatches: 4,
    )];
    final steps = Uint32List.fromList([1, 4, 1, 1]);
    for (final p in programs) {
      p.write(0, 0, Uint32List.fromList(List.filled(256, 1)));
    }
    // the workers of both devices run and map prefetches while the caller
    // goes on
    for (var i = 0; i < 200; i++) {
      for (final p in programs) {
        p.run(steps, 1, Uint32List(4 * 64), wait: false);
        p.prefetch(0, 0, 1024);
        if (i % 7 == 0) p.read(0, 0, Uint32List(16));
      }
    }
    for (final p in programs) {
      p.read(0, 0, Uint32List(256));
      p.dispose();
    }
    other.close();
  }, skip: skip);

  test('queued prefetches stay bounded and a failed device makes no program',
      () {
    final own = ComputeDevice.open()!;
    final program = own.program(
      _wgsl,
      ['add', 'twice'],
      const [
        ComputeBinding(ComputeBindingKind.storage, 1024),
        ComputeBinding(ComputeBindingKind.readOnlyStorage, 1024),
        ComputeBinding(ComputeBindingKind.params, 16),
      ],
      maxDispatches: 4,
    );
    program.write(0, 0, Uint32List(256));
    for (var i = 0; i < 3000; i++) {
      program.prefetch(0, 0, 64);
    }
    program.read(0, 0, Uint32List(16));
    expect(() => program.write(0, 1024, Uint32List(4)),
        throwsA(isA<ComputeException>()));
    expect(
        () => own.program(_wgsl, ['add'], const [
              ComputeBinding(ComputeBindingKind.storage, 1024),
              ComputeBinding(ComputeBindingKind.readOnlyStorage, 1024),
              ComputeBinding(ComputeBindingKind.params, 16),
            ]),
        throwsA(isA<ComputeException>()));
    program.dispose();
    own.close();
  }, skip: skip);

  test('a read of a prefetch does not take the work queued after it', () {
    final program = addProgram();
    final steps = Uint32List.fromList([1, 4, 1, 1]);
    program.write(0, 0, Uint32List.fromList(List.filled(256, 1)));
    for (var i = 0; i < 3; i++) {
      program.run(steps, 1, Uint32List(4 * 64), wait: false);
    }
    program.prefetch(0, 0, 1024);
    // a long queue after the prefetch, and a write that follows it
    for (var round = 0; round < 40; round++) {
      program.run(steps, 1, Uint32List(4 * 64), wait: false);
    }
    program.write(0, 0, Uint32List.fromList([9]));
    final early = Uint32List(256);
    program.read(0, 0, early);
    expect(early.every((v) => v == 8), isTrue, reason: '${early.first}');
    // the later work still runs, in order
    final late = Uint32List(2);
    program.read(0, 0, late);
    // 40 doublings of the 8 that each of the words held wrap to zero, and
    // the write came after them
    expect(late, [9, 0]);
    program.dispose();
  }, skip: skip);

  test('prefetches and reads of two programs keep their own ranges', () {
    final a = addProgram(), b = addProgram();
    final steps = Uint32List.fromList([1, 4, 1, 1]);
    a.write(0, 0, Uint32List.fromList(List.filled(256, 1)));
    b.write(0, 0, Uint32List.fromList(List.filled(256, 3)));
    for (var i = 0; i < 20; i++) {
      a.run(steps, 1, Uint32List(4 * 64), wait: false);
      a.prefetch(0, 0, 64);
      b.run(steps, 1, Uint32List(4 * 64), wait: false);
      b.prefetch(0, 64, 64);
      final x = Uint32List(16), y = Uint32List(16);
      a.read(0, 0, x);
      b.read(0, 64, y);
      expect(x.every((v) => v == 2 << i), isTrue, reason: 'a $i');
      expect(y.every((v) => v == 6 << i), isTrue, reason: 'b $i');
    }
    a.dispose();
    b.dispose();
  }, skip: skip);

  test('lists the adapters that a device chooses from', () {
    final listed = ComputeDevice.adapterList();
    expect(listed, [
      for (final l in device!.adapters.split('\n'))
        if (l.isNotEmpty) l.substring(2),
    ]);
    expect(device.name, listed.first);
    final other = ComputeDevice.open(adapter: listed.last);
    expect(other!.name, listed.last);
    other.close();
  }, skip: device == null ? 'no compute device: $reason' : false);
}
