import 'dart:async';
import 'dart:typed_data';

import 'package:fnesemu_core/app_api.dart';
import 'package:fnesemu_core/src/core/dc/bus.dart';
import 'package:fnesemu_core/src/core/dc/dc.dart';
import 'package:fnesemu_core/src/core/dc/dc_compute.dart';
import 'package:fnesemu_core/src/field_output.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

import '../../../tool/headless/gpu_sink.dart';

/// A program that keeps its buffers on the host and, instead of shading,
/// fills the tile of each slot with [color], and numbers its packed pixels.
class _Program implements ComputeProgram {
  _Program(this.bindings, {required this.waits});

  static const color = 0xff123456;

  final List<ComputeBinding> bindings;
  final bool waits;
  final buffers = <int, Uint32List>{};
  var runs = 0, reads = 0, prefetches = 0;
  bool disposed = false;
  final writes = <(int, int)>[];

  /// the results of the last prefetch on a sink that does not wait
  Completer<void>? arriving;

  Uint32List _buffer(int binding) =>
      buffers[binding] ??= Uint32List(bindings[binding].bytes ~/ 4);

  @override
  void write(int binding, int byteOffset, Uint32List words,
      [int start = 0, int? end]) {
    writes.add((binding, (end ?? words.length) - start));
    _buffer(binding).setRange(byteOffset ~/ 4,
        byteOffset ~/ 4 + (end ?? words.length) - start, words, start);
  }

  @override
  void run(Uint32List dispatches, int count, Uint32List params,
      {bool wait = true}) {
    runs++;
    _buffer(4).fillRange(0, params[1] * 1024, color);
    if (count == 2) {
      for (var i = 0; i < params[1] * 512; i++) {
        _buffer(4)[params[66] + i] = (i * 2 + 1) << 16 | i * 2;
      }
    }
  }

  @override
  void prefetch(int binding, int byteOffset, int bytes) {
    prefetches++;
    if (!waits) arriving = Completer();
  }

  @override
  Future<void>? get fetching =>
      arriving?.isCompleted == false ? arriving!.future : null;

  @override
  void read(int binding, int byteOffset, Uint32List target) {
    reads++;
    if (fetching != null) throw StateError('read before the results came');
    target.setRange(0, target.length, _buffer(binding), byteOffset ~/ 4);
  }

  @override
  void dispose() => disposed = true;
}

class _Sink implements ComputeSink {
  _Sink({this.waits = true});

  @override
  final bool waits;
  _Program? made;
  int creations = 0;

  @override
  String get name => 'test GPU';

  @override
  ComputeProgram program(
          String wgsl, List<String> entryPoints, List<ComputeBinding> bindings,
          {required int paramStride, required int maxDispatches}) {
    creations++;
    return made = _Program(bindings, waits: waits);
  }
}

void main() {
  const reg = 0xa05f8000, frame = 0x400000;
  late DcBus bus;
  late _Sink sink;

  int bits(double value) {
    final bytes = ByteData(4)..setFloat32(0, value, Endian.little);
    return bytes.getUint32(0, Endian.little);
  }

  void put(int address, List<int> words) {
    for (final (i, word) in words.indexed) {
      bus.gpu.vram.setUint32LE(address + i * 4, word);
    }
  }

  /// Renders one tile of a flat background into a 32-bit framebuffer at
  /// [frame], and ticks the render to its end.
  void render(
      {int control = 6,
      int xClip = 31 << 16,
      int yClip = 31 << 16,
      List<int> colors = const [0xffffffff, 0xffffffff, 0xffffffff]}) {
    final words = [1 << 23, 0x20800000, 0]; // Gouraud shading
    for (var i = 0; i < 3; i++) {
      words.addAll([
        bits(i == 1 ? 32.0 : 0.0),
        bits(i == 2 ? 32.0 : 0.0),
        bits(1),
        colors[i]
      ]);
    }
    put(0x8000, words);
    bus.write32(reg + 0x8c, (1 << 24) | 0x10000);
    bus.write32(reg + 0x88, bits(0));
    put(0x9000, [0x80000000, ...List.filled(4, 0x80000000)]);
    for (final (offset, value) in [
      (0x2c, 0x9000),
      (0x48, control),
      (0x4c, 16),
      (0x60, frame),
      (0x68, xClip),
      (0x6c, yClip)
    ]) {
      bus.write32(reg + offset, value);
    }
    bus.write32(reg + 0x14, 1);
    bus.tickMasterClocks(2);
    expect(bus.gpu.render.busy, isFalse);
  }

  int stored(int x, int y) =>
      bus.gpu.vram.getUint32LE(frame + (y * 32 + x) * 4);

  setUp(() {
    bus = DcBus();
    bus.write32(reg + 8, 0);
    bus.write32(reg + 0x80, 0);
    sink = _Sink();
    bus.gpu.render.compute = DcCompute(sink, bus.gpu.render.memory);
  });

  test('empty renders clear entry errors without any GPU traffic', () {
    final compute = bus.gpu.render.compute!;
    compute.frame.entryCount = 2;
    compute.output[0] = 7;
    compute.output[1] = 9;
    compute.submit();
    compute.finish();
    final program = sink.made!;
    expect(compute.output.take(2), [0, 0]);
    expect(program.writes, isEmpty);
    expect(program.runs, 0);
    expect(program.reads, 0);
    expect(program.prefetches, 0);
    expect(compute.fetching, isNull);
    // Skipping the empty render must not mark VRAM as already uploaded.
    render();
    expect(program.writes.where((w) => w.$1 == 0).single.$2, 8 << 18);
    expect(program.runs, 1);
  });

  test('reattaching the same sink keeps its program across resets', () {
    final core = Dc(jit: false);
    addTearDown(core.dispose);
    final first = _Sink(), second = _Sink();
    core.prepareComputeSink(first);
    final compute = core.bus.gpu.render.compute;
    core.computeSink = first;
    core.reset();
    core.computeSink = first;
    expect(first.creations, 1);
    expect(core.bus.gpu.render.compute, same(compute));
    expect(first.made!.disposed, isFalse);
    core.computeSink = second;
    expect(first.made!.disposed, isTrue);
    expect(second.creations, 1);
    core.computeSink = null;
    expect(second.made!.disposed, isTrue);
  });

  test('the tiles of a render wait until the CPU reads them', () {
    render();
    expect(sink.made!.runs, 1);
    expect(bus.gpu.render.deferred, isTrue);
    expect(stored(0, 0), 0);
    expect(bus.read32(0xa5000000 + frame + 4), _Program.color);
    expect(bus.gpu.render.deferred, isFalse);
    expect(stored(31, 31), _Program.color);
  });

  test('a CPU write to a waiting tile comes after the tile', () {
    render();
    bus.write32(0xa5000000 + frame, 0x11223344);
    expect(stored(0, 0), 0x11223344);
    expect(stored(1, 0), _Program.color);
  });

  test('the next render and a saved state write the waiting tiles', () {
    render();
    expect(stored(0, 0), 0);
    render();
    expect(stored(0, 0), _Program.color);
    expect(bus.gpu.render.deferred, isTrue);
    bus.gpu.vram.setUint32LE(frame, 0);
    bus.gpu.saveState(StateWriter('dc', 0, 0));
    expect(bus.gpu.render.deferred, isFalse);
    expect(stored(0, 0), _Program.color);
  });

  test('tiles packed by the program keep the clip of the framebuffer', () {
    render(control: 1, xClip: 3 | 20 << 16, yClip: 2 | 30 << 16);
    bus.gpu.render.flushTiles();
    for (var y = 0; y < 32; y++) {
      for (var x = 0; x < 32; x++) {
        final inside = x >= 3 && x <= 20 && y >= 2 && y <= 30;
        expect(bus.gpu.vram.getUint16LE(frame + y * 128 + x * 2),
            inside ? y * 32 + x : 0);
      }
    }
  });

  test('the program packs colors as the CPU does', () {
    final device = WgpuComputeSink.open();
    if (device == null) {
      markTestSkipped('no GPU');
      return;
    }
    addTearDown(device.close);
    // The software adapter of Windows crashes in the shading program, which
    // is too large for it, after minutes.
    if (device.name.contains('Direct3D 12, CPU')) {
      markTestSkipped('${device.name} cannot run the program');
      return;
    }
    for (var mode = 0; mode < 4; mode++) {
      for (final option in [0, 8, 0x8000, 0x700008]) {
        final frames = <Uint8List>[];
        for (final defer in [true, false]) {
          bus = DcBus();
          bus.write32(reg + 8, 0);
          bus.write32(reg + 0x80, 0);
          final compute = DcCompute(device, bus.gpu.render.memory);
          bus.gpu.render
            ..compute = compute
            ..deferTiles = defer;
          render(
              control: mode | option,
              colors: const [0x00ff2010, 0xff08f0c0, 0x80307fff]);
          expect(compute.packed, defer);
          bus.gpu.render.flushTiles();
          frames.add(bus.gpu.vram.sublist(frame, frame + 4096));
          compute.dispose();
        }
        expect(frames[0].toSet().length, greaterThan(4));
        expect(frames[0], frames[1], reason: 'mode $mode option $option');
      }
    }
  });

  test('a write elsewhere in VRAM leaves the tiles waiting', () {
    render();
    bus.write32(0xa5000000 + 0x100000, 1);
    expect(bus.gpu.render.deferred, isTrue);
  });

  group('on a sink that does not wait', () {
    setUp(() {
      sink = _Sink(waits: false);
      bus.gpu.render.compute = DcCompute(sink, bus.gpu.render.memory);
    });

    test('the core stops for the results after the render', () async {
      render();
      final render0 = bus.gpu.render;
      expect(render0.waitsForCompute, isTrue);
      final wait = render0.computeWait!;
      sink.made!.arriving!.complete();
      await wait;
      expect(render0.computeWait, isNull);
      expect(bus.read32(0xa5000000 + frame), _Program.color);
    });

    test('a reader before the results gets the old bytes', () {
      render();
      expect(bus.read32(0xa5000000 + frame), 0);
      expect(bus.gpu.render.deferred, isTrue);
      sink.made!.arriving!.complete();
    });

    test('tiles written late follow a CPU write of their bytes', () async {
      render();
      bus.write32(0xa5000000 + frame, 0x11223344);
      expect(stored(0, 0), 0x11223344);
      final wait = bus.gpu.render.computeWait!;
      sink.made!.arriving!.complete();
      await wait;
      expect(bus.read32(0xa5000000 + frame + 4), _Program.color);
      expect(stored(0, 0), _Program.color);
    });

    test('the next render waits for the results of the one before', () async {
      render();
      expect(bus.gpu.waitsForCompute, isFalse);
      final program = sink.made!, runs = program.runs;
      bus.write32(reg + 0x14, 1);
      bus.write32(reg + 0x60, frame + 0x10000);
      bus.tickMasterClocks(100);
      expect(program.runs, runs);
      expect(bus.read32(reg + 0x60), frame);
      expect(bus.gpu.waitsForCompute, isTrue);
      expect(bus.gpu.render.holdsScanout, isTrue);
      final wait = bus.gpu.render.computeWait!;
      program.arriving!.complete();
      await wait;
      expect(bus.gpu.waitsForCompute, isFalse);
      bus.tickMasterClocks(100);
      expect(stored(0, 0), _Program.color);
      expect(program.runs, runs + 1);
      expect(bus.gpu.render.busy, isFalse);
      expect(bus.read32(reg + 0x60), frame + 0x10000);
    });
  });

  group('a scanout that skips rows while the render is in flight', () {
    const base = 0xa05f8000;

    /// the 1x2 interlaced scanout of the raster test: two rows of VRAM, and
    /// fields that end every few hundred clocks
    void interlaced() {
      bus.write32(base + 8, 0);
      bus.write32(base + 0x44, 0x80000d);
      bus.write32(base + 0x5c, (1 - 1) | ((2 - 1) << 10) | (1 << 20));
      bus.write32(base + 0xe8, 0);
      bus.write32(base + 0xec, 2);
      bus.write32(base + 0xf0, 0x00020002);
      bus.write32(base + 0xd8, 0x00050008);
      bus.write32(base + 0xd4, 0x00010008);
      bus.write32(base + 0xdc, 0x00000005);
      bus.write32(base + 0xd0, 0x110);
      bus.write32(0xa5000000, 0x00101010);
      bus.write32(0xa5000004, 0x00202020);
    }

    /// Runs the scanout of two fields of the rows 30 and 40 after fields of
    /// the rows 10 and 20, starts a render, and runs [clocks] more with the
    /// results not yet arrived: the scan of that time skips its rows.
    Future<void> skipping(int clocks, {Deinterlace? mode}) async {
      bus = DcBus(video: FieldOutput()..mode = mode ?? Deinterlace.weave);
      sink = _Sink(waits: false);
      bus.gpu.render.compute = DcCompute(sink, bus.gpu.render.memory);
      interlaced();
      bus.tickMasterClocks(1000);
      bus.write32(0xa5000000, 0x00303030);
      bus.write32(0xa5000004, 0x00404040);
      final fields = bus.gpu.spg.completedFields;
      while (bus.gpu.spg.completedFields < fields + 2) {
        bus.tickMasterClocks(10);
      }
      render();
      // the query starts the count of the fields that the render may skip
      expect(bus.gpu.waitsForCompute, isFalse);
      bus.tickMasterClocks(clocks);
      final wait = bus.gpu.render.computeWait;
      sink.made!.arriving!.complete();
      await wait;
    }

    test('waits at its last row once a render came too early', () async {
      await skipping(0);
      final render0 = bus.gpu.render..keepHolding();
      // the scan reads the bytes that the render writes
      bus.write32(base + 0x50, frame);
      bus.write32(base + 0x54, frame + 4);
      final fields = bus.gpu.spg.completedFields;
      while (bus.gpu.spg.completedFields < fields + 2) {
        bus.tickMasterClocks(10);
      }
      expect(bus.gpu.waitsForCompute, isFalse);
      render();
      expect(bus.gpu.waitsForCompute, isFalse);
      final field = bus.gpu.spg.completedFields;
      while (!bus.gpu.waitsForCompute) {
        bus.tickMasterClocks(10);
      }
      expect(render0.waitRequested, isFalse);
      expect(bus.gpu.spg.completedFields - field, lessThan(2));
      final wait = render0.computeWait!;
      sink.made!.arriving!.complete();
      await wait;
      expect(bus.gpu.waitsForCompute, isFalse);
      bus.tickMasterClocks(1000);
      expect(bus.gpu.presentedImage.buffer.toSet(), isNot(contains(0xff303030)));
    });

    /// the pending scan of the state: its size and pixels
    List<int>? pending(DcBus from) {
      final writer = StateWriter('t', 1, 0);
      from.gpu.saveState(writer);
      final reader = StateReader(writer.take(), 't', 1, 0);
      reader.section('dc.gpu');
      reader.bytes();
      reader.bytes();
      reader.ints();
      reader.ints();
      reader.ints();
      if (!reader.boolean()) return null;
      reader.ints();
      return reader.ints();
    }

    // The pending pixels that the states of the earlier versions hold: the
    // rows that the scan skipped keep the latest field, which is the rows 30
    // and 40 except where the scan did not get as far as them.
    test('keeps the latest field in the pending scan', () async {
      await skipping(600);
      expect(pending(bus), [0xff303030, 0xff000000]);
      await skipping(700);
      expect(pending(bus), [0xff303030, 0xff404040]);
    });

    test('a loaded pending scan ends as on a fresh GPU', () async {
      await skipping(600);
      final writer = StateWriter('t', 1, 0);
      bus.gpu.saveState(writer);
      final saved = writer.take();
      final fresh = DcBus()..gpu.loadState(StateReader(saved, 't', 1, 0));
      // this GPU skips its scan when the state comes
      await skipping(600);
      bus.gpu.loadState(StateReader(saved, 't', 1, 0));
      // the field that was pending ends: both commit its rows
      for (final b in [fresh, bus]) {
        final fields = b.gpu.spg.completedFields;
        while (b.gpu.spg.completedFields == fields) {
          b.tickMasterClocks(1);
        }
      }
      expect(bus.gpu.presentedImage.buffer, fresh.gpu.presentedImage.buffer);
      final a = StateWriter('t', 1, 0), b = StateWriter('t', 1, 0);
      bus.gpu.saveState(a);
      fresh.gpu.saveState(b);
      expect(a.take(), b.take());
    });

    test('an abandoned scan repeats the picture and keeps the history', () async {
      await skipping(600, mode: Deinterlace.adaptive);
      final shownBefore = Uint32List.fromList(bus.gpu.presentedImage.buffer);
      final fields = bus.gpu.spg.completedFields;
      while (bus.gpu.spg.completedFields == fields) {
        bus.tickMasterClocks(10);
      }
      // the skipped field did not commit: the picture is the one before it
      expect(bus.gpu.presentedImage.buffer, shownBefore);
    });
  });

  test('the tiles are written at once without a program', () {
    bus.gpu.render.compute = null;
    render();
    expect(bus.gpu.render.deferred, isFalse);
    expect(stored(0, 0), 0xffffffff);
  });
}
