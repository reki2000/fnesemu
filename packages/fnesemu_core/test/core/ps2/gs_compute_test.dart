import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/app_api.dart';
import 'package:fnesemu_core/src/core/ps2/bus.dart';
import 'package:fnesemu_core/src/core/ps2/ee_io.dart';
import 'package:fnesemu_core/src/core/ps2/gif.dart';
import 'package:fnesemu_core/src/core/ps2/gs/gs.dart';
import 'package:fnesemu_core/src/core/ps2/gs/gs_compute.dart' show primWords;
import 'package:fnesemu_core/src/core/ps2/gs/gs_memory.dart';
import 'package:fnesemu_core/src/field_output.dart' show FieldOutput;
import 'package:fnesemu_core/src/util/int.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

final _mem = GsMemory();

/// The entries of the CLUT version whose runs are at [at] in [data], as the
/// shader reads them: 1 << 31 | format << 24 | unit, or 0 for an entry of the
/// base version.
Uint32List _clutUnits(Uint32List data, int at) {
  final units = Uint32List(512);
  for (var e = 0; e < 512; e++) {
    final d = data[at + (e >> 4) * 2], first = data[at + (e >> 4) * 2 + 1];
    if (d == 0) continue;
    final i = first + e % 16;
    final csm2 = d >> 26 & 1 != 0;
    final x = csm2 ? (first & 0xffff) + e % 16 : i & 7 | (i & 16) >> 1;
    final y = csm2 ? first >> 16 : (i & 0xe0) >> 4 | i >> 3 & 1;
    final psm = d >> 20 & 63;
    units[e] = 0x80000000 |
        psm << 24 |
        _mem.layout(psm).index(d & 0x3fff, d >> 14 & 63, x, y);
  }
  return units;
}

/// a CLUT of 256 entries of 32 bits at block [bp]
GsClutTable _clutAt(int bp, {int count = 256}) =>
    GsClutTable(bp | count << 20, _mem.layout(0), 0, bp, 1, count: count);

/// a program that keeps its buffers on the host and, instead of drawing,
/// writes [marker] to word 0 of the local memory at each raster step
class _Program implements ComputeProgram {
  _Program(this.bindings, {required this.waits});

  static const marker = 0x0badcafe;

  final List<ComputeBinding> bindings;
  final bool waits;
  final buffers = <int, Uint32List>{};
  final entries = <int>[];
  final clutVersions = <Uint32List>[];

  /// the kinds of the operations of each step before a batch
  final preOps = <List<int>>[];
  final scans = <Uint32List>[];

  /// the batch tables of the bin steps, as lists of 8-word entries, and the
  /// bins offset that each raster step got
  final binTables = <List<Uint32List>>[];
  final rasterBins = <int>[];
  bool disposed = false;

  /// When set, gets the CLUT that each rastered primitive reads: for each
  /// entry its descriptor, and the primitives rastered before the group that
  /// loaded it, in the bits from 32 on.
  List<Int64List>? cluts;
  final _clutSlots = <int, Int64List>{};
  int _rastered = 0;

  void _loadCluts(Uint32List data, int op) {
    final loaded = [
      for (var v = 0; v < data[op + 3]; v++)
        Int64List.fromList([
          for (final (e, unit) in _clutUnits(data, data[op + 4] + v * 64).indexed)
            unit != 0
                ? unit | _rastered << 32
                : _clutSlots[data[op + 5]]?[e] ?? 0,
        ]),
    ];
    for (final (v, clut) in loaded.indexed) {
      _clutSlots[(data[op + 2] + v) & 2047] = clut;
    }
  }

  /// the prefetches on a sink that does not wait, until they come
  Completer<void>? arriving;
  final fetched = <int>{};

  Uint32List _buffer(int binding) =>
      buffers[binding] ??= Uint32List(bindings[binding].bytes ~/ 4);

  @override
  void write(int binding, int byteOffset, Uint32List words,
      [int start = 0, int? end]) {
    _buffer(binding).setRange(byteOffset ~/ 4,
        byteOffset ~/ 4 + (end ?? words.length) - start, words, start);
  }

  @override
  void run(Uint32List dispatches, int count, Uint32List params,
      {bool wait = true}) {
    for (var k = 0; k < count; k++) {
      // the raster step of plain batches counts as the other one
      final entry = dispatches[k * 4] == 6 ? 1 : dispatches[k * 4];
      if (dispatches[k * 4 + 1] == 0) continue;
      entries.add(entry);
      if (entry == 1) {
        _buffer(0)[0] = marker;
        rasterBins.add(params[k * 64 + 14]);
        final first = params[k * 64], prims = params[k * 64 + 1];
        cluts?.addAll([
          for (var n = first; n < first + prims; n++)
            _clutSlots[_buffer(2)[n * primWords + 2]] ?? Int64List(512),
        ]);
        _rastered += prims;
      }
      if (entry == 4) {
        final at = params[k * 64], batches = params[k * 64 + 1];
        binTables.add([
          for (var n = 0; n < batches; n++)
            Uint32List.fromList(
                _buffer(4).sublist(at + n * 8, at + n * 8 + 8)),
        ]);
      }
      if (entry == 5) {
        // the pixels of the displayed frame buffer, in the snapshot
        final p = params.sublist(k * 64, k * 64 + 9);
        scans.add(p);
        for (var n = 0; n < p[4] * p[5]; n++) {
          _buffer(1)[n] = 0xff000000 | n;
        }
      }
      if (entry == 2) {
        // the operations of the step: the kinds, and the descriptors of the
        // versions of each CLUT group
        final table = params[k * 64], ops = params[k * 64 + 1];
        final data = _buffer(4);
        preOps.add([for (var n = 0; n < ops; n++) data[table + n * 10 + 1]]);
        for (var n = 0; n < ops; n++) {
          final op = table + n * 10;
          if (data[op + 1] != 1) continue;
          if (cluts != null) _loadCluts(data, op);
          final at = data[op + 4], versions = data[op + 3];
          clutVersions.addAll([
            for (var v = 0; v < versions; v++)
              _clutUnits(data, at + v * 64),
          ]);
        }
      }
    }
  }

  @override
  void prefetch(int binding, int byteOffset, int bytes) {
    if (waits) return;
    if (arriving == null || arriving!.isCompleted) arriving = Completer();
    fetched.add(binding);
  }

  @override
  Future<void>? get fetching =>
      arriving?.isCompleted == false ? arriving!.future : null;

  @override
  void read(int binding, int byteOffset, Uint32List target) {
    if (!waits && (fetching != null || !fetched.remove(binding))) {
      throw StateError('read of binding $binding before it came');
    }
    target.setRange(0, target.length, _buffer(binding), byteOffset ~/ 4);
  }

  @override
  void dispose() => disposed = true;
}

class _Sink implements ComputeSink {
  _Sink({this.fails = false, this.waits = true});

  final bool fails;
  _Program? made;

  @override
  String get name => 'test GPU';

  @override
  final bool waits;

  @override
  ComputeProgram program(
      String wgsl, List<String> entryPoints, List<ComputeBinding> bindings,
      {required int paramStride, required int maxDispatches}) {
    if (fails) throw StateError('no program');
    expect(entryPoints, contains('raster'));
    return made = _Program(bindings, waits: waits);
  }
}

/// a resident sink that keeps the last block of a CLUT load
class _ClutSink implements GsResidentSink {
  GsClutTable? table;
  int count = 0;

  @override
  void loadClutBlock(int start, int count, GsClutTable table) {
    this.table = table;
    this.count = count;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// A resident transfer sink that records the words taken by each transfer.
class _UploadSink implements GsResidentSink {
  final transfers = <List<int>>[];
  int remaining = 0, scalarCalls = 0, bulkCalls = 0;

  @override
  void beginUpload(int psm, int base, int bufferWidth, int x, int y,
      int width, int height) {
    remaining = (width * height * GsPsm.pixelBits(psm) + 31) >> 5;
    transfers.add([]);
  }

  @override
  bool uploadWord(int word) {
    scalarCalls++;
    if (remaining > 0) {
      transfers.last.add(word & 0xffffffff);
      remaining--;
    }
    return remaining == 0;
  }

  @override
  bool uploadWords(Uint32List src, int start, int words) {
    bulkCalls++;
    final n = words < remaining ? words : remaining;
    transfers.last.addAll(src.sublist(start, start + n));
    remaining -= n;
    return remaining == 0;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

Gs _gs([FieldOutput? output]) => Gs(output: output)
  ..writePrivileged(0, 1)
  ..writeRegister(0x4c, 1 << 16)
  ..writeRegister(0x4e, 1 << 32)
  ..writeRegister(0x40, 63 << 16 | 95 << 48)
  ..writeRegister(0x00, Gs.primSprite);

/// the raster steps of both kinds
int _rasters(Gs gs) {
  final counts = gs.compute!.stepCounts;
  return (counts['raster'] ?? 0) + (counts['raster_plain'] ?? 0);
}

void _sprite(Gs gs) {
  gs.writeRegister(0x01, 0x00554433);
  gs.writeRegister(0x05, 0);
  gs.writeRegister(0x05, 16 * 16 | 16 * 16 << 16);
}

void main() {
  test(
      'a compute sink takes the memory and the draws, and gives the memory '
      'of a vblank back at the next one', () {
    final sink = _Sink();
    final gs = _gs();
    gs.mem.words[5] = 0x1234;
    gs.computeSink = sink;
    gs.compute!.gpuDisplay = false;
    final program = sink.made!;
    expect(gs.compute, isNotNull);
    expect(program.buffers[0]![5], 0x1234);

    _sprite(gs);
    // the core does not draw the sprite itself
    expect(gs.mem.read(GsPsm.ct32, 0, 1, 1, 1), 0);
    gs.vblank();
    expect(program.entries, contains(1));
    // the core goes on while the GPU draws
    expect(gs.mem.words[0], 0);
    gs.vblank();
    expect(gs.mem.words[0], _Program.marker);
    expect(gs.mem.words[5], 0x1234);

    gs.computeSink = null;
    expect(gs.compute, isNull);
    expect(gs.residentSink, isNull);
    expect(program.disposed, isTrue);
    _sprite(gs);
    expect(gs.mem.read(GsPsm.ct32, 0, 1, 1, 1), 0x00554433);
  });

  group('a progressive picture that the vblank made', () {
    // a 64 x 32 display of a GPU that gives its picture at the next vblank,
    // shown at two vblanks; pixel 5 holds 5
    Gs shown() {
      final gs = _gs();
      gs.mem.write(GsPsm.ct32, 0, 1, 5, 0, 5);
      gs.computeSink = _Sink();
      gs.compute!.gpuDisplay = false;
      gs.writePrivileged(0x12000000, 1); // PMODE EN1
      gs.writePrivileged(0x12000070, 1 << 9); // DISPFB1: FBW 1
      gs.writePrivileged(0x12000080, (63 << 32) | (31 << 44)); // 64x32
      gs.vblank();
      gs.vblank();
      expect(gs.image().buffer[5], 0xff000005);
      return gs;
    }

    for (final (name, value) in [
      ('the frame mode of the field', 2),
      ('an interlace on', 1),
      ('an interlace on with the frame mode', 3),
    ]) {
      test('$name changes the fields and keeps it until the next vblank', () {
        final gs = shown();
        // a read of the memory would show this
        gs.mem.write(GsPsm.ct32, 0, 1, 5, 0, 0x123456);
        gs.writePrivileged(0x12000020, value);
        final image = gs.image();
        expect(image.buffer[5], 0xff000005);
        expect((image.width, image.height), (64, 32));
        expect(identical(gs.image(), image), isTrue);
      });
    }

    test('an interlace that goes off again keeps it', () {
      final gs = shown();
      gs.mem.write(GsPsm.ct32, 0, 1, 5, 0, 0x123456);
      gs.writePrivileged(0x12000020, 1);
      gs.writePrivileged(0x12000020, 0);
      expect(gs.image().buffer[5], 0xff000005);
    });

    test('the next vblank makes the picture of the new mode', () {
      final gs = shown();
      gs.mem.write(GsPsm.ct32, 0, 1, 5, 0, 0x123456);
      gs.writePrivileged(0x12000020, 1);
      expect(gs.image().buffer[5], 0xff000005);
      gs.vblank();
      gs.vblank();
      // the pictures of the fields of the new mode read the memory
      final image = gs.image();
      expect(image.height, 32);
      expect(image.buffer[5], 0xff123456);
    });
  });

  group('on a sink that does not wait', () {
    test('vblank prefetches display asynchronously and shows it on the next vblank',
        () async {
      final sink = _Sink(waits: false);
      final gs = _gs()..computeSink = sink;
      gs.compute!.gpuDisplay = false;
      final program = sink.made!;
      _sprite(gs);
      gs.vblank();
      expect(program.entries, contains(1));
      expect(program.fetched, {0});
      final wait = gs.vblankWait()!;
      program.arriving!.complete();
      await wait;
      expect(gs.vblankWait(), isNull);
      gs.vblank();
      expect(gs.mem.words[0], _Program.marker);
      expect(gs.compute!.unsupported, isEmpty);
    });

    test('work after the fetch asks for the memory again', () async {
      final sink = _Sink(waits: false);
      final gs = _gs()..computeSink = sink;
      final program = sink.made!;
      gs.computeWait();
      program.arriving!.complete();
      _sprite(gs);
      expect(gs.computeWait(), isNotNull);
    });

    test('a local to host transfer asks the core to stop for the memory',
        () async {
      final sink = _Sink(waits: false);
      final gs = _gs()..computeSink = sink;
      final program = sink.made!;
      _sprite(gs);
      gs
        ..writeRegister(0x50, 0)
        ..writeRegister(0x51, 0)
        ..writeRegister(0x52, 16 | 16 << 32)
        ..writeRegister(0x53, 1);
      expect(gs.syncRequested, isTrue);
      final wait = gs.computeWait()!;
      program.arriving!.complete();
      await wait;
      gs.syncCompute();
      expect(gs.syncRequested, isFalse);
      expect(gs.mem.words[0], _Program.marker);
    });
  });

  test('a vblank copies back only the written pages of the display', () {
    final sink = _Sink();
    // the display shows a frame buffer at page 100, away from the draw
    final gs = _gs()..writePrivileged(0x70, 100);
    gs.computeSink = sink;
    gs.compute!.gpuDisplay = false;
    final program = sink.made!;
    program.buffers[0]![100 * 2048] = 0x77;
    _sprite(gs);
    gs.vblank();
    gs.vblank();
    // the draw wrote page 0, which is not shown; page 100 was not written
    expect(gs.mem.words[0], 0);
    expect(gs.mem.words[100 * 2048], 0);
    // a state takes the written pages
    gs.compute!.sync();
    expect(gs.mem.words[0], _Program.marker);
    expect(gs.mem.words[100 * 2048], 0);
  });

  test('the Gs draws by itself when the program cannot be made', () {
    final gs = _gs()..computeSink = _Sink(fails: true);
    expect(gs.compute, isNull);
    _sprite(gs);
    expect(gs.mem.read(GsPsm.ct32, 0, 1, 1, 1), 0x00554433);
  });

  group('bulk image data', () {
    // a host to local transfer of [w] x [h] 32-bit pixels at the origin
    Gs upload(_Sink sink, int w, int h) {
      final gs = _gs()..computeSink = sink;
      gs.writeRegister(0x50, 1 << 48);
      gs.writeRegister(0x51, 0);
      gs.writeRegister(0x52, w | h << 32);
      gs.writeRegister(0x53, 0);
      return gs;
    }

    for (final (w, h, quads) in [(16, 4, 16), (10, 1, 3), (5, 5, 7)]) {
      test('a bulk transfer of ${w}x$h is the same as word by word', () {
        final words = Uint32List.fromList([
          for (var i = 0; i < quads * 4; i++) 0x01020304 * (i + 1) + i,
        ]);
        final a = _Sink(), b = _Sink();
        final one = upload(a, w, h), many = upload(b, w, h);
        for (var q = 0; q < quads; q++) {
          one.hostQuad(words[q * 4] | words[q * 4 + 1] << 32,
              words[q * 4 + 2] | words[q * 4 + 3] << 32);
        }
        expect(many.hostQuads(words, 0, quads), isTrue);
        one.vblank();
        many.vblank();
        expect(b.made!.entries, a.made!.entries);
        final n = (w * h) < quads * 4 ? w * h : quads * 4;
        expect(b.made!.buffers[4]!.sublist(0, n),
            a.made!.buffers[4]!.sublist(0, n));
        // the transfer is over: more data is not taken
        expect(many.hostQuads(words, 0, 1), isFalse);
      });
    }

    test('the Gs without a compute sink takes no bulk data', () {
      final gs = _gs();
      gs.writeRegister(0x50, 1 << 48);
      gs.writeRegister(0x52, 4 | 1 << 32);
      gs.writeRegister(0x53, 0);
      expect(gs.hostQuads(Uint32List(4), 0, 1), isFalse);
    });
  });

  group('held image data', () {
    void stop(Gs gs) {
      gs.writeRegister(0x60, 0);
      gs.writeRegister(0x60, 0);
    }

    void transfer(Gs gs, int psm, int pixels) {
      gs.writeRegister(0x50, 1 << 48 | psm << 56);
      gs.writeRegister(0x51, 0);
      gs.writeRegister(0x52, pixels | 1 << 32);
      gs.writeRegister(0x53, 0);
    }

    for (final psm in [GsPsm.ct32, GsPsm.ct24, GsPsm.t8, GsPsm.t4]) {
      test('bulk held data preserves partial transfers and barriers ($psm)', () {
        final sink = _UploadSink();
        final gs = _gs()..residentSink = sink;
        stop(gs);
        const pixels = 1539;
        final count = (pixels * GsPsm.pixelBits(psm) + 31) >> 5;
        final words = Uint32List.fromList([
          for (var i = 0; i < (count + 7) & ~3; i++) 0x815293a7 ^ (i * 739),
        ]);
        transfer(gs, psm, pixels);
        gs.writeRegister(0x54, words[0] | words[1] << 32);
        expect(gs.hostQuads(words, 2, (words.length - 4) ~/ 4), isTrue);
        gs.hostQuad(words[words.length - 2] | words.last << 32, -1);
        gs.setQ(0x40000000);
        gs.writeRegister(0x60, 0); // holds the next transfer until another clear
        transfer(gs, GsPsm.ct32, 1);
        gs.hostQuad(0x12345678, 0);
        expect(sink.transfers, isEmpty);
        gs.writePrivileged(0x12001000, Gs.csrSignal);
        expect(sink.transfers, [words.sublist(0, count)]);
        expect(gs.qBits, 0x40000000);
        expect(sink.scalarCalls, 0);
        expect(sink.bulkCalls, lessThanOrEqualTo(3));
        gs.writePrivileged(0x12001000, Gs.csrSignal);
        expect(sink.transfers, [words.sublist(0, count), [0x12345678]]);
      });
    }

    test('held bulk and scalar data retain the same save-state layout', () {
      final words = Uint32List.fromList([
        for (var i = 0; i < 1200; i++) 0xf1932507 ^ (i * 997),
      ]);
      final scalar = _gs(), bulk = _gs();
      for (final gs in [scalar, bulk]) {
        stop(gs);
        transfer(gs, GsPsm.ct32, 1197);
      }
      for (var q = 0; q < words.length; q += 4) {
        scalar.hostQuad(words[q] | words[q + 1] << 32,
            words[q + 2] | words[q + 3] << 32);
      }
      expect(bulk.hostQuads(words, 0, words.length ~/ 4), isTrue);
      Uint8List saved(Gs gs) {
        final w = StateWriter('t', 1, 0);
        gs.saveState(w);
        return w.take();
      }
      expect(saved(bulk), saved(scalar));
      final restored = _gs()..loadState(StateReader(saved(bulk), 't', 1, 0));
      for (final gs in [scalar, bulk, restored]) {
        gs.writePrivileged(0x12001000, Gs.csrSignal);
      }
      expect(saved(bulk), saved(scalar));
      expect(saved(restored), saved(scalar));
    });

    test('recording keeps held data on the scalar path', () {
      final gs = _gs()..residentSink = _UploadSink();
      final records = <int>[];
      gsCommandRecorder = (op, reg, value) { if (op == 2) records.add(value); };
      addTearDown(() => gsCommandRecorder = null);
      stop(gs);
      transfer(gs, GsPsm.ct32, 3);
      expect(gs.hostQuads(Uint32List.fromList([1, 2, 3, 4]), 0, 1), isTrue);
      gs.writePrivileged(0x12001000, Gs.csrSignal);
      expect(records, [1, 2, 3]);
    });
  });

  test('a PATH1 kick makes the same picture as quadwords through put', () {
    // a sprite from two packed vertices: ST, UV, RGBAQ, XYZF2 per vertex
    final data = Uint32List(64 * 4);
    void quad(int i, List<int> w) => data.setRange(i * 4, i * 4 + 4, w);
    final tag = 1 << 15 | 2 | 4 << 60;
    final regs = 2 | 3 << 4 | 1 << 8 | 4 << 12;
    quad(0, [tag & 0xffffffff, tag >> 32, regs, 0]);
    for (var v = 0; v < 2; v++) {
      final xy = (8 + v * 24) * 16;
      quad(1 + v * 4, [0x3f800000, 0x3f000000, 0x3f800000, 0]);
      quad(2 + v * 4, [v * 3, v * 5, 0, 0]);
      quad(3 + v * 4, [0x80 + v, 0x20 * v, 0x40, 0x7f]);
      quad(4 + v * 4,
          [xy, xy + 16 * 4, 0x1234 << 4, v == 0 ? 0 : 0x8000 << 16]);
    }
    Gs make() => _gs()..writeRegister(0x00, Gs.primSprite);
    final a = make(), b = make();
    final one = GifPath(a), bulk = GifPath(b);
    for (var q = 0; q < 64; q++) {
      one.put(data[q * 4] | data[q * 4 + 1] << 32,
          data[q * 4 + 2] | data[q * 4 + 3] << 32);
      if (!one.busy && one.lastEop) break;
    }
    bulk.kick(data, 0, 64);
    expect(b.mem.words, a.mem.words);
    expect(b.qBits, a.qBits);
    expect(b.vertices[2].x, a.vertices[2].x);
    expect(a.mem.words.any((w) => w != 0), isTrue);
  });

  test('a packed run gives the state of the register writes', () {
    final a = _gs(), b = _gs();
    const d = [0x3f800000, 0xc0490fdb, 0x40000000, 0x12345678];
    a.writeRegister(2, d[0] | d[1] << 32);
    a.setQ(d[2] | d[3] << 32);
    a.writeRegister(3, (d[3] & 0x3fff) | (d[0] & 0x3fff) << 16);
    a.writeRegister(
        1, 0x11 | 0x22 << 8 | 0x33 << 16 | 0x44 << 24 | a.qBits << 32);
    b.packedRun(
        Uint32List.fromList(
            [...d, d[3], d[0], 0, 0, 0x11, 0x22, 0x33, 0x44]),
        0,
        3,
        0x132,
        3,
        0);
    expect(b.qBits, a.qBits);
    expect(b.qBits, d[2]);
    List<int> saved(Gs g) {
      final w = StateWriter('t', 1, 0);
      g.saveState(w);
      return w.take();
    }

    expect(saved(b), saved(a));
  });

  test('primitives with the same footprint and state share a batch and a state',
      () {
    final sink = _Sink();
    final gs = _gs()..computeSink = sink;
    for (var i = 0; i < 4; i++) {
      _sprite(gs);
    }
    // a register write of the same value keeps the state, another changes it
    gs.writeRegister(0x42, 0);
    _sprite(gs);
    gs.writeRegister(0x42, 0x44);
    _sprite(gs);
    // another frame buffer starts a new batch
    gs.writeRegister(0x4c, 2 << 16 | 4);
    _sprite(gs);
    gs.vblank();
    final prims = sink.made!.buffers[2]!;
    final states = [for (var i = 0; i < 7; i++) prims[i * primWords + 1]];
    expect(states.sublist(0, 6).toSet().length, 2);
    expect(states[4], states[0]);
    expect(states[5], isNot(states[0]));
    expect(states[6], isNot(states[5]));
    expect(_rasters(gs), 2);
  });

  test('a state that comes back in a run is not recorded again', () {
    final sink = _Sink();
    final gs = _gs()..computeSink = sink;
    final prims = <int>[];
    for (var run = 0; run < 2; run++) {
      for (var i = 0; i < 300; i++) {
        // three states in turn, and then a hundred others
        gs.writeRegister(0x42, i < 100 ? i % 3 : i % 100 + 3);
        _sprite(gs);
      }
      gs.vblank();
      final words = sink.made!.buffers[2]!, data = sink.made!.buffers[4]!;
      prims
        ..clear()
        ..addAll([for (var i = 0; i < 300; i++) words[i * primWords + 1]]);
      expect(prims.sublist(0, 100).toSet().length, 3);
      // whatever shares a slot, each primitive has its own ALPHA
      for (var i = 0; i < 300; i++) {
        expect(data[prims[i] + 18], i < 100 ? i % 3 : i % 100 + 3);
      }
    }
  });

  test('the batches of a submit share one bin step with a table', () {
    final sink = _Sink();
    final gs = _gs()..computeSink = sink;
    // alternating frame buffers make a batch of each sprite
    for (var i = 0; i < 5; i++) {
      gs.writeRegister(0x4c, (i.isEven ? 2 : 3) | 1 << 16);
      _sprite(gs);
      _sprite(gs);
    }
    gs.vblank();
    final program = sink.made!;
    expect(_rasters(gs), 5);
    expect(gs.compute!.stepCounts['bin'], 1);
    // the bin step comes before the first raster step
    expect(program.entries.indexOf(4), lessThan(program.entries.indexOf(1)));
    final table = program.binTables.single;
    expect(table.length, 5);
    var prims = 0;
    for (final (n, e) in table.indexed) {
      expect(e[0], prims);
      expect(e[2], 2);
      expect(e[6], 1);
      // each batch has its own bins
      expect(e[7], program.rasterBins[n]);
      if (n > 0) expect(e[7], greaterThan(table[n - 1][7]));
      prims += e[2];
    }
  });

  test('a block of every format is one rectangle of the cell size', () {
    final gs = _gs();
    for (final psm in [0, 1, 2, 10, 0x13, 0x14, 0x1b, 0x24, 0x2c, 0x30, 0x31,
        0x32, 0x3a]) {
      final layout = gs.mem.layout(psm);
      final s = layout.unitShift;
      final w = s == 3 ? 32 : s == 0 ? 8 : 16, h = s < 2 ? 8 : 16;
      final blocks = <int, int>{};
      for (var y = 0; y < 1 << layout.yBits; y++) {
        for (var x = 0; x < 1 << layout.xBits; x++) {
          final block = (layout.table[y << layout.xBits | x] >> s) >> 6;
          final cell = (y ~/ h) << 8 | x ~/ w;
          expect(blocks.putIfAbsent(block, () => cell), cell,
              reason: 'psm $psm');
        }
      }
      expect(blocks.length, 32, reason: 'psm $psm');
    }
  });

  group('the operations before a batch share a step', () {
    // an upload of 8 x 4 CT32 pixels to the page of block [bp]
    void upload(Gs gs, int bp) {
      gs
        ..writeRegister(0x50, bp << 32 | 1 << 48)
        ..writeRegister(0x51, 0)
        ..writeRegister(0x52, 8 | 4 << 32)
        ..writeRegister(0x53, 0);
      gs.hostQuads(Uint32List.fromList(List.generate(32, (i) => i + bp)), 0, 8);
    }

    // a copy of 8 x 4 pixels from the page of block [from] to that of [to]
    void copy(Gs gs, int from, int to) {
      gs
        ..writeRegister(0x50, from | 1 << 16 | to << 32 | 1 << 48)
        ..writeRegister(0x51, 0)
        ..writeRegister(0x52, 8 | 4 << 32)
        ..writeRegister(0x53, 2);
    }

    test('uploads to different pages run in one step', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      upload(gs, 0);
      upload(gs, 64);
      upload(gs, 128);
      _sprite(gs);
      gs.vblank();
      expect(sink.made!.preOps, [
        [0, 0, 0]
      ]);
      expect(gs.compute!.stepCounts['pre'], 1);
      expect(gs.compute!.opCounts['upload'], 3);
    });

    // an upload of 8 x 4 CT32 pixels whose packet ends [short] words early
    void shortUpload(Gs gs, int bp, int short) {
      gs
        ..writeRegister(0x50, bp << 32 | 1 << 48)
        ..writeRegister(0x51, 0)
        ..writeRegister(0x52, 8 | 4 << 32)
        ..writeRegister(0x53, 0);
      gs.hostQuads(
          Uint32List.fromList(List.generate(32 - short, (i) => i + bp)),
          0,
          (32 - short) ~/ 4);
    }

    test('an upload that stops short is queued before the next draw', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      shortUpload(gs, 0, 4);
      _sprite(gs);
      gs.vblank();
      expect(gs.compute!.opCounts['upload'], 1);
      expect(sink.made!.preOps, [
        [0]
      ]);
    });

    test('the words after a queued part queue the rectangle again', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      shortUpload(gs, 0, 4);
      _sprite(gs);
      gs.hostQuads(Uint32List.fromList([28, 29, 30, 31]), 0, 1);
      gs.vblank();
      expect(gs.compute!.opCounts['upload'], 2);
    });

    test('a complete upload is queued once however many draws follow', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      upload(gs, 0);
      _sprite(gs);
      _sprite(gs);
      gs.vblank();
      expect(gs.compute!.opCounts['upload'], 1);
    });

    test('uploads to the same page run in steps in order', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      upload(gs, 0);
      upload(gs, 0);
      upload(gs, 64);
      gs.vblank();
      expect(sink.made!.preOps, [
        [0],
        [0, 0]
      ]);
    });

    test('uploads to different blocks of a page run in one step', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      upload(gs, 0);
      upload(gs, 1);
      upload(gs, 31);
      upload(gs, 1);
      gs.vblank();
      expect(sink.made!.preOps, [
        [0, 0, 0],
        [0]
      ]);
    });

    test('an upload that takes several blocks keeps its order with one of them', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      // 8 x 4 pixels at block 0, and a 16 x 8 CT32 area at block 1 that
      // takes blocks 1 and 2 of a row of two blocks
      upload(gs, 0);
      gs
        ..writeRegister(0x50, 1 << 32 | 1 << 48)
        ..writeRegister(0x51, 0)
        ..writeRegister(0x52, 16 | 8 << 32)
        ..writeRegister(0x53, 0);
      gs.hostQuads(Uint32List.fromList(List.generate(128, (i) => i)), 0, 32);
      upload(gs, 2);
      gs.vblank();
      expect(sink.made!.preOps, [
        [0, 0],
        [0]
      ]);
    });

    test('a read of a page that an upload wrote waits for the next step', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      upload(gs, 0);
      copy(gs, 0, 64);
      gs.vblank();
      expect(sink.made!.preOps, [
        [0],
        [2]
      ]);
      // another source page does not wait
      final other = _Sink();
      final gs2 = _gs()..computeSink = other;
      upload(gs2, 128);
      copy(gs2, 0, 64);
      gs2.vblank();
      expect(other.made!.preOps, [
        [0, 2]
      ]);
    });

    test('an upload to a page that a snapshot reads waits too', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      copy(gs, 0, 64);
      upload(gs, 0);
      gs.vblank();
      expect(sink.made!.preOps, [
        [2],
        [0]
      ]);
    });

    test('two groups of CLUT versions are in steps of their own', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      int tex0(int cbp, int csa) =>
          1 << 14 | 0x14 << 20 | 6 << 26 | 6 << 30 | cbp << 37 | csa << 56 |
              1 << 61;
      // a draw of the target page of the first load closes its group
      gs.writeRegister(0x06, tex0(64, 0));
      _sprite(gs);
      gs.writeRegister(0x4c, 3 | 1 << 16);
      gs.writeRegister(0x06, tex0(96, 1));
      _sprite(gs);
      gs.vblank();
      expect(sink.made!.clutVersions.length, 2);
      for (final ops in sink.made!.preOps) {
        expect(ops.where((k) => k == 1).length, lessThanOrEqualTo(1));
      }
    });
  });

  test('a group of bins ends when the bins are full', () {
    final sink = _Sink();
    final gs = _gs()..computeSink = sink;
    gs.writeRegister(0x40, 639 << 16 | 447 << 48);
    // a batch that covers the screen takes 4480 tiles of 2 words
    for (var i = 0; i < 600; i++) {
      gs.writeRegister(0x4c, (i.isEven ? 200 : 400) | 10 << 16);
      gs.writeRegister(0x01, 0x00554433);
      gs.writeRegister(0x05, 0);
      gs.writeRegister(0x05, 639 * 16 | 447 * 16 << 16);
    }
    gs.vblank();
    final program = sink.made!;
    expect(_rasters(gs), 600);
    final groups = program.binTables;
    expect(groups.length, greaterThan(1));
    expect(groups.fold<int>(0, (n, g) => n + g.length), 600);
    for (final group in groups) {
      final last = group.last;
      expect(last[7] + 4480 * 2, lessThanOrEqualTo(4 * 1024 * 1024));
      expect(group.first[7], 0);
    }
  });

  test('changing texture PSM splits the batch when the footprint reaches the target',
      () {
    final sink = _Sink();
    // draw into page 1 (fbp=1, fbw=1, CT32) while sampling a 64x64 texture at
    // tbp=0, tbw=1: CT16 covers page 0 only, CT32 covers pages 0 and 1
    final gs = _gs()..computeSink = sink;
    gs
      ..writeRegister(0x4c, 1 | 1 << 16) // FRAME_1: fbp=1, fbw=1, CT32
      ..writeRegister(0x00, Gs.primSprite | 0x10); // textured sprite (STQ)
    // first draw: CT16 (psm=2) at tbp=0, tbw=1, 64x64 (tw=6, th=6)
    gs.writeRegister(0x06, 1 << 14 | 2 << 20 | 6 << 26 | 6 << 30);
    gs
      ..writeRegister(0x05, 0)
      ..writeRegister(0x05, 16 * 16 | (16 * 16) << 16);
    // second draw: only PSM changes to CT32 (psm=0), now overlapping page 1
    gs.writeRegister(0x06, 1 << 14 | 0 << 20 | 6 << 26 | 6 << 30);
    gs
      ..writeRegister(0x05, 0)
      ..writeRegister(0x05, 16 * 16 | (16 * 16) << 16);
    gs.vblank();
    // must split into 2 raster batches and snapshot page 1 before the second
    expect(_rasters(gs), 2);
    expect(gs.compute!.opCounts['snapshot'], 1);
  });

  test('a PATH1 kick suppresses drawing when ADC bit 15 is set in XYZF2', () {
    final data = Uint32List(64 * 4);
    void quad(int i, List<int> w) => data.setRange(i * 4, i * 4 + 4, w);
    final tag = 1 << 15 | 2 | 2 << 60;
    final regs = 1 | 4 << 4; // RGBAQ, XYZF2
    quad(0, [tag & 0xffffffff, tag >> 32, regs, 0]);
    for (var v = 0; v < 2; v++) {
      final xy = (8 + v * 24) * 16;
      quad(1 + v * 2, [0x80, 0x40, 0x20, 0x7f]);
      quad(2 + v * 2, [xy, xy, 0, v == 1 ? 0x8000 : 0]);
    }
    Gs make() => _gs()..writeRegister(0x00, Gs.primSprite);
    final a = make(), b = make();
    final one = GifPath(a), bulk = GifPath(b);
    for (var q = 0; q < 64; q++) {
      one.put(data[q * 4] | data[q * 4 + 1] << 32,
          data[q * 4 + 2] | data[q * 4 + 3] << 32);
      if (!one.busy && one.lastEop) break;
    }
    bulk.kick(data, 0, 64);
    expect(a.mem.words.any((w) => w != 0), isFalse);
    expect(b.mem.words, a.mem.words);
  });

  test('the GIF DMA gives the image data of PATH3 to the sink in bulk', () {
    final bus = Ps2Bus();
    final io = EeIo(bus);
    bus.io = io;
    final sink = _Sink();
    final gs = io.gs
      ..writeRegister(0x50, 1 << 48)
      ..writeRegister(0x51, 0)
      ..writeRegister(0x52, 8 | 4 << 32)
      ..computeSink = sink;
    gs.writeRegister(0x53, 0);
    // the tag of an image packet of 8 quadwords, then the pixels
    bus.write64(0x1000, 8 | 1 << 15 | 2 << 58);
    bus.write64(0x1008, 0);
    for (var i = 0; i < 32; i++) {
      bus.write32(0x1010 + i * 4, 0x11111111 * (i + 1) ^ i);
    }
    bus.write32(0x1000e000, 1); // D_CTRL
    bus.write32(0x1000a010, 0x1000); // MADR
    bus.write32(0x1000a020, 9); // QWC
    bus.write32(0x1000a000, 0x100); // STR, normal mode
    gs.vblank();
    final data = sink.made!.buffers[4]!;
    for (var i = 0; i < 32; i++) {
      expect(data[i], (0x11111111 * (i + 1) ^ i) & 0xffffffff, reason: '$i');
    }
    expect(sink.made!.entries, contains(2));
    expect(sink.made!.preOps.single, [0]);
    expect(bus.read32(0x1000a020), 0);
  });

  group('the texture footprint of ST coordinates', () {
    int bits(double f) => (ByteData(4)..setFloat32(0, f)).getUint32(0);

    // a sprite at (x, y) of 16 x 16 that reads the texel rectangle from
    // (u, v) of a 256 x 256 texture at page 0 as ST coordinates
    void textured(Gs gs, int x, int y, double u, double v, double q) {
      for (final k in [0, 1]) {
        gs.writeRegister(0x01, 0x00ffffff | bits(q) << 32);
        gs.writeRegister(
            0x02,
            bits((u + 10 * k) / 256 * q) |
                bits((v + 10 * k) / 256 * q) << 32);
        gs.writeRegister(0x05, (x + 16 * k) * 16 | (y + 16 * k) * 16 << 16);
      }
    }

    // the raster steps after a sprite that writes page 0, then a textured one
    int rasterSteps(double u, double v, {double q = 1}) {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      // 32-bit texture of 256 x 256 at page 0, four pages in a row
      gs.writeRegister(0x06, 4 << 14 | 8 << 26 | 8 << 30 | 1 << 35);
      _sprite(gs);
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4);
      textured(gs, 8, 8, u, v, q);
      gs.vblank();
      return _rasters(gs);
    }

    test('a range of the texture away from the pages just drawn does not '
        'split the batch', () {
      expect(rasterSteps(200, 100), 1);
    });

    test('a range of the texture on the pages just drawn splits it', () {
      expect(rasterSteps(8, 4), 2);
    });

    test('a Q that is not positive takes the whole texture', () {
      expect(rasterSteps(200, 100, q: -1), 2);
    });
  });

  group('a draw that converts a buffer in place through an 8-bit view', () {
    // The frame buffer is a page of 32-bit pixels. A sprite of 8 x 2 pixels
    // writes one column of 64 bytes, and reads the texels of the same column
    // through an 8-bit texture at the same base: 16 x 4 of them, in the
    // rows from 4 * column. [read] is the column that the sprite reads.
    int steps({
      required List<(int, int)> draws,
      bool repeat = false,
    }) {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      final tbw = repeat ? 16 : 1, tw = repeat ? 10 : 7, th = repeat ? 10 : 6;
      gs.writeRegister(
          0x06, tbw << 14 | 0x13 << 20 | tw << 26 | th << 30 | 1 << 35);
      if (repeat) gs.writeRegister(0x08, 3 | 0x3f7 << 4 | 8 << 14);
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8);
      final u = repeat ? 8 : 0;
      for (final (write, read) in draws) {
        gs.writeRegister(0x03, u * 16 | 4 * read * 16 << 16);
        gs.writeRegister(0x05, 2 * write * 16 << 16);
        gs.writeRegister(0x03, (u + 8) * 16 | (4 * read + 2) * 16 << 16);
        gs.writeRegister(0x05, 8 * 16 | (2 * write + 2) * 16 << 16);
      }
      gs.vblank();
      return _rasters(gs);
    }

    test('sprites that read their own columns share a batch', () {
      expect(steps(draws: [(0, 0), (1, 1), (2, 2), (3, 3)]), 1);
    });

    test('a texture that repeats a region takes the texels it reads', () {
      expect(
          steps(draws: [(0, 0), (1, 1), (2, 2), (3, 3)], repeat: true), 1);
    });

    test('a sprite that reads the column of an earlier one splits the batch',
        () {
      expect(steps(draws: [(0, 0), (1, 0)]), 2);
      expect(steps(draws: [(0, 0), (1, 1), (2, 0)], repeat: true), 2);
    });

    test('a sprite that reads a column that a later one writes does not', () {
      expect(steps(draws: [(1, 2), (2, 3)]), 1);
    });

    test('the pages of the primitives that are too large take all columns',
        () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      gs.writeRegister(0x06, 1 << 14 | 0x13 << 20 | 7 << 26 | 6 << 30 | 1 << 35);
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8);
      // a sprite of the whole page, then one that reads a column of it
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, 0);
      gs.writeRegister(0x03, 8 * 16 | 2 * 16 << 16);
      gs.writeRegister(0x05, 64 * 16 | 32 * 16 << 16);
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, 0);
      gs.writeRegister(0x03, 8 * 16 | 2 * 16 << 16);
      gs.writeRegister(0x05, 8 * 16 | 2 * 16 << 16);
      gs.vblank();
      expect(_rasters(gs), 2);
    });
  });

  test('a column of every format lies in 16 words of its page', () {
    final mem = Gs().mem;
    for (final (psm, shift, cw, ch) in [
      (GsPsm.ct32, 0, 3, 1),
      (GsPsm.ct24, 0, 3, 1),
      (GsPsm.z32, 0, 3, 1),
      (GsPsm.z24, 0, 3, 1),
      (GsPsm.t8h, 0, 3, 1),
      (GsPsm.t4hl, 0, 3, 1),
      (GsPsm.t4hh, 0, 3, 1),
      (GsPsm.ct16, 1, 4, 1),
      (GsPsm.ct16s, 1, 4, 1),
      (GsPsm.z16, 1, 4, 1),
      (GsPsm.z16s, 1, 4, 1),
      (GsPsm.t8, 2, 4, 2),
      (GsPsm.t4, 3, 5, 2),
    ]) {
      final layout = mem.layout(psm);
      expect(layout.unitShift, shift, reason: 'psm $psm');
      final columns = <int>{};
      for (var y = 0; y < 1 << layout.yBits; y += 1 << ch) {
        for (var x = 0; x < 1 << layout.xBits; x += 1 << cw) {
          final column = layout.table[y << layout.xBits | x] >> shift >> 4;
          columns.add(column);
          for (var j = 0; j < 1 << ch; j++) {
            for (var i = 0; i < 1 << cw; i++) {
              final w = layout.table[(y + j) << layout.xBits | x + i] >> shift;
              expect(w >> 4, column, reason: 'psm $psm at $x,$y');
            }
          }
        }
      }
      expect(columns.length, 128, reason: 'psm $psm');
    }
  });

  group('draws that read and write the same pages without the same columns',
      () {
    int bits(double f) => (ByteData(4)..setFloat32(0, f)).getUint32(0);

    // a CT32 texture of 64 x 32 texels at page 0, the page of the frame
    Gs setup({int clamp = 0}) {
      final gs = _gs()..computeSink = _Sink();
      gs.writeRegister(0x06, 1 << 14 | 6 << 26 | 5 << 30 | 1 << 35);
      if (clamp != 0) gs.writeRegister(0x08, clamp);
      return gs;
    }

    // a sprite of 1 x 1 pixels at (x, y), without a texture
    void solid(Gs gs, int x, int y) {
      gs.writeRegister(0x00, Gs.primSprite);
      gs.writeRegister(0x01, 0x000000ff);
      gs.writeRegister(0x05, x * 16 | y * 16 << 16);
      gs.writeRegister(0x05, (x + 1) * 16 | (y + 1) * 16 << 16);
    }

    // a sprite of 1 x 1 pixels at (x, y) with the texel (u, v) in 1/16
    void fst(Gs gs, int x, int y, int u, int v) {
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8);
      for (final k in [0, 1]) {
        gs.writeRegister(0x03, u | v << 16);
        gs.writeRegister(0x05, (x + k) * 16 | (y + k) * 16 << 16);
      }
    }

    int rasters(Gs gs) {
      gs.vblank();
      return _rasters(gs);
    }

    // A writes a column of page 0. B reads another one of it and writes
    // page 1. C reads the column of A.
    void abc(Gs gs, {bool repeatB = false}) {
      solid(gs, 0, 0);
      fst(gs, 0, 32, 8 * 16, 0);
      if (repeatB) fst(gs, 0, 32, 8 * 16, 0);
    }

    test('a draw that reads what an earlier draw wrote splits the batch', () {
      final gs = setup();
      abc(gs);
      fst(gs, 0, 0, 0, 0);
      expect(rasters(gs), 2);
    });

    test('and so does one after a draw that repeats the one before', () {
      final gs = setup();
      abc(gs, repeatB: true);
      fst(gs, 0, 0, 0, 0);
      expect(rasters(gs), 2);
    });

    test('a draw that writes what an earlier one reads live splits it', () {
      final gs = setup();
      abc(gs);
      solid(gs, 8, 0);
      expect(rasters(gs), 2);
    });

    test('a texture coordinate beyond 32768 wraps from 32768', () {
      // S = 512.5 of a texture of 64 texels is the texel 32800
      final gs = setup(clamp: 3 | 1 << 2 | 63 << 4);
      solid(gs, 0, 0);
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4);
      for (final k in [0, 1]) {
        gs.writeRegister(0x01, 0x00ffffff | bits(1) << 32);
        gs.writeRegister(0x02, bits(512.5) | 0);
        gs.writeRegister(0x05, (16 + k) * 16 | k * 16 << 16);
      }
      expect(rasters(gs), 2);
    });

    test('a texture coordinate that is NaN reads texel 0', () {
      // the renderers take a NaN coordinate as 0, the texel that A wrote
      final gs = setup(clamp: 1 | 1 << 2);
      solid(gs, 0, 0);
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4);
      for (final k in [0, 1]) {
        gs.writeRegister(0x01, 0x00ffffff | bits(1) << 32);
        gs.writeRegister(0x02, 0x7fc00000);
        gs.writeRegister(0x05, (16 + k) * 16 | k * 16 << 16);
      }
      expect(rasters(gs), 2);
    });

    test('an inverted region clamp takes the maximum above the minimum', () {
      for (final (min, u) in [(8, 8), (64, 64)]) {
        final gs = setup(clamp: 2 | 1 << 2 | min << 4);
        solid(gs, 0, 0);
        fst(gs, 16, 0, u * 16, 0);
        expect(rasters(gs), 2, reason: 'MINU $min');
      }
    });

    test('and the rows of an inverted region clamp too', () {
      final gs = setup(clamp: 1 | 2 << 2 | 8 << 24);
      solid(gs, 0, 0);
      fst(gs, 16, 0, 0, 8 * 16);
      expect(rasters(gs), 2);
    });
  });

  group('a texture that no draw wrote is taken whole', () {
    int raster(int u0, int u1) {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      // 128 x 32 texels of 32 bits: the pages 0 and 1, side by side; the
      // frame buffer is 64 pixels wide, so its page 0 holds the rows 0 to 31
      gs.writeRegister(0x06, 2 << 14 | 7 << 26 | 5 << 30);
      void sprite(int u0, int u1, int y1) {
        gs.writeRegister(0x03, (u0 * 16) | 0);
        gs.writeRegister(0x05, 0);
        gs.writeRegister(0x03, (u1 * 16) | (16 * 16) << 16);
        gs.writeRegister(0x05, (16 * 16) | (y1 * 16) << 16);
      }

      // a draw into the page 0 of the frame, then the textured one
      gs.writeRegister(0x00, Gs.primSprite);
      gs.writeRegister(0x01, 0x00554433);
      gs.writeRegister(0x05, 0);
      gs.writeRegister(0x05, 16 * 16 | 16 * 16 << 16);
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8);
      sprite(u0, u1, 10);
      gs.vblank();
      return _rasters(gs);
    }

    test('the texels of a page that was not drawn do not split the batch', () {
      expect(raster(70, 100), 1);
    });

    test('the texels of a page that was drawn do', () {
      expect(raster(0, 30), 2);
    });

    test('a texture drawn in an earlier closed batch joins without snapshot',
        () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      // 128 x 32 texture spanning pages 0 and 1.
      gs.writeRegister(0x06, 2 << 14 | 7 << 26 | 5 << 30);
      // Batch 1: draw into page 0 (FRAME fbp=0, fbw=1).
      gs.writeRegister(0x00, Gs.primSprite);
      gs.writeRegister(0x01, 0x00554433);
      gs.writeRegister(0x05, 0);
      gs.writeRegister(0x05, 16 * 16 | 16 * 16 << 16);
      // Switch FRAME to page 2 (fbp=2, fbw=1) and read page 0 in two sprites.
      gs.writeRegister(0x4c, 2 | 1 << 16);
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8);
      for (final x in [0, 16]) {
        gs.writeRegister(0x03, 0);
        gs.writeRegister(0x05, (x * 16) | 0);
        gs.writeRegister(0x03, (30 * 16) | (16 * 16) << 16);
        gs.writeRegister(0x05, ((x + 16) * 16) | (16 * 16) << 16);
      }
      gs.vblank();
      // Two batches total (page 0 draw, then page 2 textured draws) and no snap.
      expect(_rasters(gs), 2);
      final prims = sink.made!.buffers[2]!;
      for (var i = 0; i < 3; i++) {
        expect(prims[i * primWords] >> 24 & 1, 0, reason: 'prim $i');
      }
    });

    test('whole-texture overlap with current target retries exact ranges', () {
      int snapFlag(int u0, int u1) {
        final sink = _Sink();
        final gs = _gs()..computeSink = sink;
        // 128 x 32 texture spanning pages 0 and 1; target is page 0 (first draw).
        gs.writeRegister(0x06, 2 << 14 | 7 << 26 | 5 << 30);
        gs.writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8);
        gs.writeRegister(0x03, (u0 * 16) | 0);
        gs.writeRegister(0x05, 0);
        gs.writeRegister(0x03, (u1 * 16) | (16 * 16) << 16);
        gs.writeRegister(0x05, (16 * 16) | (16 * 16) << 16);
        gs.vblank();
        return sink.made!.buffers[2]![0] >> 24 & 1;
      }

      // Sampling page 1 while targeting page 0: no snapshot.
      expect(snapFlag(70, 100), 0);
      // Sampling page 0 while targeting page 0: snapshot required.
      expect(snapFlag(0, 30), 1);
    });

    test('host upload to an unread page in whole texture closes open batch',
        () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      // 128 x 32 texture spanning pages 0 and 1; draw into page 2 reading page 0.
      gs.writeRegister(0x4c, 2 | 1 << 16);
      gs.writeRegister(0x06, 2 << 14 | 7 << 26 | 5 << 30);
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8);
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, 0);
      gs.writeRegister(0x03, (30 * 16) | (16 * 16) << 16);
      gs.writeRegister(0x05, (16 * 16) | (16 * 16) << 16);
      // Upload to page 1 (dbp=32 blocks = page 1, dbw=1, dpsm=0).
      gs.writeRegister(0x50, 32 << 32 | 1 << 48);
      gs.writeRegister(0x51, 0);
      gs.writeRegister(0x52, 4 | 1 << 32);
      gs.writeRegister(0x53, 0);
      gs.hostQuads(Uint32List.fromList([0x11223344, 0x55667788, 0, 0]), 0, 1);
      // Draw again reading page 1: must be in a new batch after the upload.
      gs.writeRegister(0x03, (64 * 16) | 0);
      gs.writeRegister(0x05, (16 * 16) | 0);
      gs.writeRegister(0x03, (94 * 16) | (16 * 16) << 16);
      gs.writeRegister(0x05, (32 * 16) | (16 * 16) << 16);
      gs.vblank();
      expect(_rasters(gs), 2);
      // the texture is decoded before and after the upload
      expect(sink.made!.preOps, [
        [3],
        [0],
        [3]
      ]);
    });

    test('inverted region clamp disables whole-texture shortcut', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      // 128 x 32 texture spanning pages 0 and 1, REGION_CLAMP with MINU=96, MAXU=31.
      gs.writeRegister(0x06, 2 << 14 | 7 << 26 | 5 << 30);
      gs.writeRegister(0x08, 2 | (96 << 4) | (31 << 14));
      // Draw into page 1 (fbp=1, fbw=1) and sample U=0 (clamped to 96 -> page 1).
      gs.writeRegister(0x4c, 1 | 1 << 16);
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8);
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, 0);
      gs.writeRegister(0x03, (8 * 16) | (16 * 16) << 16);
      gs.writeRegister(0x05, (16 * 16) | (16 * 16) << 16);
      gs.vblank();
      // Exact range clamps to u=96 (page 1), which overlaps target page 1 -> snap.
      expect(sink.made!.buffers[2]![0] >> 24 & 1, 1);
    });

    test('fast covered path updates pixel bounds and handles UV/STQ variation',
        () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      // 128 x 32 texture spanning pages 0 and 1; draw into page 2 (fbp=2, fbw=1).
      gs.writeRegister(0x4c, 2 | 1 << 16);
      gs.writeRegister(0x06, 2 << 14 | 7 << 26 | 5 << 30);
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8);
      // First sprite in page 2: (4, 4)-(12, 12), UV (0, 0)-(16, 16).
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, (4 * 16) | (4 * 16) << 16);
      gs.writeRegister(0x03, (16 * 16) | (16 * 16) << 16);
      gs.writeRegister(0x05, (12 * 16) | (12 * 16) << 16);
      // Second sprite in same page 2 with larger pixel bounds (0, 0)-(60, 30)
      // and different UV (64, 0)-(120, 16) -> must hit fast covered path AND
      // expand batch pixel bounds to (0, 0)-(60, 30).
      gs.writeRegister(0x03, (64 * 16) | 0);
      gs.writeRegister(0x05, 0);
      gs.writeRegister(0x03, (120 * 16) | (16 * 16) << 16);
      gs.writeRegister(0x05, (60 * 16) | (30 * 16) << 16);
      gs.vblank();
      expect(_rasters(gs), 1);
      final bin = sink.made!.binTables.single.single;
      // Batch count and tile bounds are packed in bin words 2..5.
      expect(bin[2], 2);
      expect(bin[3], 0);
      expect(bin[4], 0);
      expect(bin[5], 8 | 4 << 16);
    });

    test('fast covered path does not reuse exact-range texture when UV shifts '
        'onto written page', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      // 128 x 32 texture spanning pages 0 and 1; draw into page 0 first.
      gs.writeRegister(0x06, 2 << 14 | 7 << 26 | 5 << 30);
      gs.writeRegister(0x00, Gs.primSprite);
      gs.writeRegister(0x01, 0x00554433);
      gs.writeRegister(0x05, 0);
      gs.writeRegister(0x05, (16 * 16) | (16 * 16) << 16);
      // Textured sprite on page 0 sampling page 1 (exact range -> stays in batch 1).
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8);
      gs.writeRegister(0x03, (70 * 16) | 0);
      gs.writeRegister(0x05, 0);
      gs.writeRegister(0x03, (100 * 16) | (16 * 16) << 16);
      gs.writeRegister(0x05, (16 * 16) | (16 * 16) << 16);
      // Same GS state & same page 0, but UV now shifts onto page 0 -> MUST split!
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, (2 * 16) | (2 * 16) << 16);
      gs.writeRegister(0x03, (30 * 16) | (16 * 16) << 16);
      gs.writeRegister(0x05, (14 * 16) | (14 * 16) << 16);
      gs.vblank();
      expect(_rasters(gs), 2);
    });

    test('packed STQ bits survive vertex recording, SIGNAL hold, and state restore',
        () {
      const sBits = 0x3ec00000; // 0.375
      const tBits = 0xbf000000; // -0.5
      const qBits = 0x40000000; // 2.0
      const qBits2 = 0x3f000000; // 0.5

      // ST, RGBAQ and the two vertices of a sprite
      void packed(Gs gs, int q, int color) => gs.packedRun(
          Uint32List.fromList([
            sBits, tBits, q, 0, //
            color, color + 0x11, color + 0x22, color + 0x33, //
            0, 0, 0, 0, //
            16 * 16, 16 * 16, 0, 0,
          ]),
          0,
          4,
          0x5d12,
          4,
          0);

      void emitWithSignal(Gs gs, {required bool stopOnSecondSignal}) {
        gs.writeRegister(0x00, Gs.primSprite | 1 << 4);
        packed(gs, qBits, 0x11);
        if (stopOnSecondSignal) {
          // Two SIGNAL writes stop the GS; subsequent ST -> RGBAQ -> vertex
          // writes are held with a different Q until CSR.SIGNAL is cleared.
          gs.writeRegister(0x60, 1);
          gs.writeRegister(0x60, 2);
        }
        packed(gs, qBits2, 0x55);
      }

      // Reference: continuous execution without SIGNAL stop.
      final refSink = _Sink();
      final ref = _gs()..computeSink = refSink;
      emitWithSignal(ref, stopOnSecondSignal: false);
      ref.vblank();

      // Held execution: stop on 2nd SIGNAL, flush 1st sprite, save/restore mid-hold, then resume.
      final heldSink = _Sink();
      final held = _gs()..computeSink = heldSink;
      emitWithSignal(held, stopOnSecondSignal: true);
      expect(held.qBits, qBits2);
      held.vblank();
      final writer = StateWriter('t', 1, 0);
      held.saveState(writer);
      final resSink = _Sink();
      final restored = _gs()
        ..loadState(StateReader(writer.take(), 't', 1, 0))
        ..computeSink = resSink;
      expect(restored.qBits, qBits2);
      restored.writePrivileged(0x12001000, Gs.csrSignal);
      restored.vblank();

      final refPrims = refSink.made!.buffers[2]!;
      final heldPrims = heldSink.made!.buffers[2]!;
      final resPrims = resSink.made!.buffers[2]!;
      // First primitive (before SIGNAL) uses qBits.
      expect(refPrims[3 + 5], sBits);
      expect(refPrims[3 + 6], tBits);
      expect(refPrims[3 + 7], qBits);
      expect(heldPrims[3 + 5], sBits);
      expect(heldPrims[3 + 6], tBits);
      expect(heldPrims[3 + 7], qBits);
      // Second primitive (held across SIGNAL + save/restore) uses qBits2.
      final o2 = primWords + 3;
      expect(refPrims[o2 + 5], sBits);
      expect(refPrims[o2 + 6], tBits);
      expect(refPrims[o2 + 7], qBits2);
      expect(resPrims[3 + 5], sBits);
      expect(resPrims[3 + 6], tBits);
      expect(resPrims[3 + 7], qBits2);
      expect(restored.qBits, qBits2);
    });
  });

  group('decoded textures', () {
    /// a 64 x 32 texture of 32 bits in page 2, drawn to page 0
    (Gs, _Program) scene({int tex1 = 0, int psm = 0}) {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      gs.writeRegister(0x06, 64 | 1 << 14 | psm << 20 | 6 << 26 | 5 << 30);
      gs.writeRegister(0x14, tex1);
      gs.writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8);
      return (gs, sink.made!);
    }

    void draw(Gs gs, [int size = 32]) {
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, 0);
      gs.writeRegister(0x03, size * 16 | size * 16 << 16);
      gs.writeRegister(0x05, size * 16 | size * 16 << 16);
    }

    int place(_Program p, int n) => p.buffers[2]![n * primWords + 2] >> 11;

    test('a texture is decoded once until its memory is written', () {
      final (gs, program) = scene();
      draw(gs);
      draw(gs);
      gs.vblank();
      expect(gs.compute!.opCounts['decode'], 1);
      expect(place(program, 0), isNot(0));
      expect(place(program, 1), place(program, 0));
      expect(gs.compute!.stepCounts['raster_plain'], 1);
      draw(gs);
      gs.vblank();
      expect(gs.compute!.opCounts['decode'], 1);
      // a pixel of the texture
      gs.writeRegister(0x50, 64 << 32 | 1 << 48);
      gs.writeRegister(0x51, 0);
      gs.writeRegister(0x52, 2 | 1 << 32);
      gs.writeRegister(0x53, 0);
      gs.hostQuads(Uint32List(4), 0, 1);
      draw(gs);
      gs.vblank();
      expect(gs.compute!.opCounts['decode'], 2);
      expect(gs.compute!.stepCounts['raster'], isNull);
    });

    test('a texture of few pixels is not decoded again', () {
      final (gs, program) = scene();
      draw(gs, 4);
      gs.vblank();
      expect(gs.compute!.opCounts['decode'], 1);
      gs.writeRegister(0x50, 64 << 32 | 1 << 48);
      gs.writeRegister(0x51, 0);
      gs.writeRegister(0x52, 2 | 1 << 32);
      gs.writeRegister(0x53, 0);
      gs.hostQuads(Uint32List(4), 0, 1);
      draw(gs, 4);
      gs.vblank();
      expect(gs.compute!.opCounts['decode'], 1);
      expect(place(program, 0), 0);
      expect(gs.compute!.stepCounts['raster'], 1);
    });

    test('a mipmapped texture is read from the local memory', () {
      // MXL 1 and MMIN 2
      final (gs, program) = scene(tex1: 1 << 2 | 2 << 6);
      draw(gs);
      gs.vblank();
      expect(gs.compute!.opCounts['decode'], isNull);
      expect(place(program, 0), 0);
      expect(gs.compute!.stepCounts['raster_plain'], isNull);
    });

    test('an indexed texture is decoded again for other CLUT entries', () {
      final (gs, _) = scene(psm: 0x13);
      final tex0 = 64 | 1 << 14 | 0x13 << 20 | 6 << 26 | 5 << 30;
      void load(int cbp) => gs.writeRegister(0x06, tex0 | cbp << 37 | 1 << 61);
      load(3 * 32);
      draw(gs);
      load(4 * 32);
      draw(gs);
      load(3 * 32);
      draw(gs);
      gs.vblank();
      expect(gs.compute!.opCounts['decode'], greaterThan(1));
      final decodes = gs.compute!.opCounts['decode']!;
      // the same entries as those of the last draw
      load(3 * 32);
      draw(gs);
      gs.vblank();
      expect(gs.compute!.opCounts['decode'], decodes);
    });
  });

  test('primitives inside the pages of the batch join it', () {
    final sink = _Sink();
    final gs = _gs()..computeSink = sink;
    void sprite(int x0, int y0, int x1, int y1) {
      gs.writeRegister(0x01, 0x00554433);
      gs.writeRegister(0x05, (x0 * 16) | (y0 * 16) << 16);
      gs.writeRegister(0x05, (x1 * 16) | (y1 * 16) << 16);
    }

    // one page of 64 x 32 pixels, drawn by sprites of different extents
    sprite(0, 0, 16, 16);
    sprite(16, 0, 32, 16);
    sprite(0, 16, 40, 31);
    sprite(3, 5, 9, 11);
    sprite(1, 1, 60, 30);
    gs.vblank();
    expect(_rasters(gs), 1);
    expect(sink.made!.rasterBins.length, 1);
    // a textured sprite that reads the page that the batch wrote splits it
    sprite(0, 0, 8, 8);
    gs.writeRegister(0x06, 1 << 14 | 6 << 26 | 6 << 30);
    gs.writeRegister(0x00, Gs.primSprite | 1 << 4);
    gs.writeRegister(0x03, 0);
    gs.writeRegister(0x03, 0);
    sprite(0, 0, 8, 8);
    gs.vblank();
    expect(_rasters(gs), greaterThan(1));
  });

  test('a load of the CLUT that repeats the last one makes no version', () {
    final sink = _Sink();
    final gs = _gs()..computeSink = sink;
    int tex0(int cbp) =>
        1 << 14 | 0x13 << 20 | 6 << 26 | 6 << 30 | cbp << 37 | 1 << 61;
    gs.writeRegister(0x06, tex0(64));
    _sprite(gs);
    gs.writeRegister(0x06, tex0(64));
    _sprite(gs);
    gs.writeRegister(0x06, tex0(96));
    _sprite(gs);
    gs.writeRegister(0x06, tex0(96));
    _sprite(gs);
    gs.vblank();
    expect(sink.made!.clutVersions.length, 2);
  });

  test('the CLUT versions of a group hold the entries loaded in it', () {
    final sink = _Sink();
    final gs = _gs()..computeSink = sink;
    int tex0(int psm, int cbp, int csa) =>
        1 << 14 | psm << 20 | 6 << 26 | 6 << 30 | cbp << 37 | csa << 56 |
            1 << 61;
    // 256 entries, then 16 entries from entry 16
    gs.writeRegister(0x06, tex0(0x13, 64, 0));
    _sprite(gs);
    gs.writeRegister(0x06, tex0(0x14, 96, 1));
    _sprite(gs);
    gs.vblank();
    final v = sink.made!.clutVersions;
    expect(v.length, 2);
    expect(v[0].sublist(0, 256).every((d) => d >> 31 == 1), isTrue);
    expect(v[0].sublist(256).every((d) => d == 0), isTrue);
    expect(v[1].sublist(0, 16), v[0].sublist(0, 16));
    expect(v[1].sublist(16, 32), isNot(v[0].sublist(16, 32)));
    expect(v[1].sublist(16, 32).every((d) => d >> 31 == 1), isTrue);
    expect(v[1].sublist(32), v[0].sublist(32));
  });

  group('a CLUT load takes the units of the entries', () {
    int tex0(int psm, int cbp, int csm2) =>
        1 << 14 | psm << 20 | 6 << 26 | 6 << 30 | cbp << 37 | csm2 << 55 |
            1 << 61;

    // the descriptors that a load of 32-bit entries must give
    List<int> expected(Gs gs, int psm, int cbp, int csm2) {
      final layout = gs.mem.layout(0);
      final eight = psm == 0x13;
      final cou = (gs.texclut >> 6 & 0x3f) * 16, cov = gs.texclut >> 12 & 0x3ff;
      final pages = layout.pagesInRow(csm2 == 1 ? gs.texclut & 0x3f : 1);
      return [
        for (var i = 0; i < (eight ? 256 : 16); i++)
          0x80000000 |
              layout.index(
                  cbp,
                  pages,
                  csm2 == 1
                      ? cou + i
                      : eight
                          ? (i & 7) | (i & 0x10) >> 1
                          : i & 7,
                  csm2 == 1
                      ? cov
                      : eight
                          ? (i & 0xe0) >> 4 | (i & 8) >> 3
                          : i >> 3)
      ];
    }

    for (final (name, psm, cbp, csm2, texclut) in [
      ('CSM1 of 8 bits', 0x13, 64, 0, 0),
      ('CSM1 of 4 bits', 0x14, 96, 0, 0),
      ('CSM2 of 8 bits', 0x13, 64, 1, 1 | 2 << 6 | 3 << 12),
    ]) {
      test(name, () {
        final sink = _Sink();
        final gs = _gs()..computeSink = sink;
        gs.writeRegister(0x1c, texclut);
        gs.writeRegister(0x06, tex0(psm, cbp, csm2));
        _sprite(gs);
        // the same load again reads the table of the first
        gs.writeRegister(0x06, tex0(psm, cbp, csm2));
        _sprite(gs);
        gs.vblank();
        final want = expected(gs, psm, cbp, csm2);
        final v = sink.made!.clutVersions;
        expect(v, isNotEmpty);
        expect(v.last.sublist(0, want.length), want);
      });
    }

    test('loads that differ only in the CSM2 fields do not share a table', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      final want = <List<int>>[];
      // cbw 33 reaches bits that a row start (cou) must not overlap
      for (final texclut in [33 | 2 << 6, 33 | 3 << 6, 33 | 2 << 6 | 5 << 12]) {
        gs.writeRegister(0x1c, texclut);
        gs.writeRegister(0x06, tex0(0x13, 64, 1));
        want.add(expected(gs, 0x13, 64, 1));
        _sprite(gs);
        gs.vblank();
      }
      final v = sink.made!.clutVersions;
      expect(v.length, 3);
      for (var i = 0; i < 3; i++) {
        expect(v[i].sublist(0, 256), want[i]);
      }
    });

    test('a 4-bit load takes only the pages of its 16 entries', () {
      final sink = _ClutSink();
      final gs = _gs()..residentSink = sink;
      // CSM2 from x = 48 on a page of 64 pixels: entry 16 and on would be
      // on the next page (3), but a 4-bit CLUT reads 16 entries on page 2
      gs.writeRegister(0x1c, 1 | 3 << 6);
      gs.writeRegister(0x06, tex0(0x14, 64, 1));
      expect(sink.count, 16);
      expect(sink.table!.pageCount, 1);
      expect(sink.table!.pages[0], 2);
      gs.writeRegister(0x06, tex0(0x13, 64, 1));
      expect(sink.count, 256);
      expect(sink.table!.pageCount, greaterThan(1));
    });

    test('a load of pages that the open batch draws to closes the batch', () {
      final sink = _Sink();
      final gs = _gs()..computeSink = sink;
      _sprite(gs);
      // the frame buffer is at page 0, where the CLUT is
      gs.writeRegister(0x06, tex0(0x14, 0, 0));
      _sprite(gs);
      gs.vblank();
      expect(_rasters(gs), 2);
    });
  });

  test('a load that meets the open batch keeps the loads before it', () {
    // a load is pending when one whose last page is the frame buffer comes;
    // the sprite after it takes both
    final sink = _Sink();
    final gs = _gs()..computeSink = sink;
    _sprite(gs);
    final table = _clutAt(0x3fff);
    expect(table.pages.sublist(0, table.pageCount), [511, 0]);
    gs.compute!
      ..loadClutBlock(288, 16, _clutAt(7 * 32, count: 16))
      ..loadClutBlock(0, 256, table);
    _sprite(gs);
    gs.vblank();
    final program = sink.made!;
    expect(program.entries.where((e) => e == 1).length, 2);
    final version = program.clutVersions.single;
    expect(version.sublist(0, 256), [
      for (final unit in table.index) 0x80000000 | unit,
    ]);
    expect(version[288], 0x80000000 | 7 * 2048);
    expect(version[304], 0);
  });

  test('each primitive reads the CLUT of the loads before it', () {
    final random = Random(7);
    final sink = _Sink();
    final gs = _gs()..computeSink = sink;
    final program = sink.made!..cluts = [];
    // the source of table 0 is the frame buffer page, which each sprite
    // writes, and those of the others are the pages 4 and on
    final tables = [
      for (var t = 0; t < 12; t++)
        _clutAt(t == 0 ? 0 : (3 + t) * 32),
    ];
    final small = [
      for (var t = 0; t < 12; t++)
        _clutAt(t == 0 ? 0 : (3 + t) * 32, count: 16),
    ];
    final compute = gs.compute!;
    final now = Int64List(512), expected = <Int64List>[];
    void loaded(int entry, int index) =>
        now[entry] = 0x80000000 | index | expected.length << 32;
    for (var step = 0; step < 20000; step++) {
      // without the table that meets the batch, one group fills the ring
      final alone = step < 12000;
      final t = alone
          ? 1 + random.nextInt(tables.length - 1)
          : random.nextInt(tables.length);
      final table = tables[t];
      switch (random.nextInt(40)) {
        case < 20:
          _sprite(gs);
          expected.add(Int64List.fromList(now));
        case < 37:
          compute.loadClutBlock(0, 256, table);
          for (var i = 0; i < 256; i++) {
            loaded(i, table.index[i]);
          }
        case 37 || 38:
          final start = random.nextInt(32) * 16;
          compute.loadClutBlock(start, 16, small[t]);
          for (var i = 0; i < 16; i++) {
            loaded(start + i, small[t].index[i]);
          }
        default:
          if (!alone && random.nextInt(8) == 0) gs.vblank();
      }
    }
    gs.vblank();
    final versions = program.clutVersions.length;
    expect(program.cluts!.length, expected.length);
    int seen(int entry) =>
        // only the frame buffer page changes, so only its loads need a time
        entry.mask32 & 0xffffff < 2048 ? entry : entry.mask32;
    for (var k = 0; k < expected.length; k++) {
      expect(program.cluts![k].map(seen).toList(),
          expected[k].map(seen).toList(),
          reason: 'primitive $k');
    }
    // the ring wrapped, and loads took versions that were there
    expect(versions, greaterThan(2048));
    expect(versions, lessThan(expected.length * 0.7));
  });

  test('a new sink takes no CLUT version of the last one', () {
    // an 8-bit texture with the CLUT at block 64
    const tex0 = 1 << 14 | 0x13 << 20 | 6 << 26 | 6 << 30 | 64 << 37 | 1 << 61;
    final gs = _gs()..computeSink = _Sink();
    gs.writeRegister(0x06, tex0);
    _sprite(gs);
    final sink = _Sink();
    gs.computeSink = sink;
    gs.writeRegister(0x06, tex0);
    _sprite(gs);
    gs.vblank();
    expect(sink.made!.clutVersions.length, 1);
  });

  test('a CLUT loaded after a group is closed starts the next group', () {
    final sink = _Sink();
    final gs = _gs()..computeSink = sink;
    int tex0(int cbp, int csa) =>
        1 << 14 | 0x14 << 20 | 6 << 26 | 6 << 30 | cbp << 37 | csa << 56 |
            1 << 61;
    gs.writeRegister(0x06, tex0(64, 0));
    _sprite(gs);
    gs.vblank();
    gs.writeRegister(0x06, tex0(96, 2));
    _sprite(gs);
    gs.vblank();
    final v = sink.made!.clutVersions;
    expect(v.length, 2);
    // the entries of the first group are not in the second
    expect(v[0].sublist(0, 16).every((d) => d >> 31 == 1), isTrue);
    expect(v[1].sublist(0, 32).every((d) => d == 0), isTrue);
    expect(v[1].sublist(32, 48).every((d) => d >> 31 == 1), isTrue);
  });

  group('the display on the GPU', () {
    // a display of 64 x 32 pixels of a 32-bit frame buffer
    Gs shown({int smode2 = 0, FieldOutput? output}) => _gs(output)
      ..writePrivileged(0, 1)
      ..writePrivileged(0x20, smode2)
      ..writePrivileged(0x70, 1 << 9 | 3)
      ..writePrivileged(0x80, 63 << 32 | 31 << 44);

    test('the picture comes from the pixels of the GPU, not the frame buffer '
        'pages', () {
      final sink = _Sink();
      final gs = shown()..computeSink = sink;
      final program = sink.made!;
      _sprite(gs);
      gs.vblank();
      expect(program.scans.length, 1);
      // psm, bp, pages, origin, size, flags, parity, magnification
      expect(program.scans.single.toList(), [0, 96, 1, 0, 64, 32, 0, 0, 1]);
      gs.vblank();
      final image = gs.image();
      expect((image.width, image.height), (64, 32));
      expect(image.buffer[5], 0xff000005);
      expect(image.buffer[64 * 32 - 1], 0xff000000 | 64 * 32 - 1);
      // the pages of the frame buffer were not copied for it
      expect(gs.mem.words[0], 0);
      // but a state takes them
      gs.compute!.sync();
      expect(gs.mem.words[0], _Program.marker);
    });

    test('an interlaced picture reads the rows of its field', () {
      final sink = _Sink();
      final gs = shown(smode2: 1)..computeSink = sink;
      gs.vblank();
      gs.vblank();
      final flags = [
        for (final p in sink.made!.scans) p.sublist(6, 8).toList(),
      ];
      // alternating rows from the parity of each field
      expect(flags, [
        [3, 0],
        [3, 1],
      ]);
    });

    test('a field that finishes after INT changed does not filter', () {
      final sink = _Sink();
      final gs = shown(
          smode2: 1, output: FieldOutput()..mode = Deinterlace.bob)
        ..computeSink = sink;
      gs.vblank();
      // progressive and interlaced again before the GPU's field arrives
      gs.writePrivileged(0x20, 0);
      gs.writePrivileged(0x20, 1);
      gs.vblank();
      // the stale field is in the raw picture, and the picture is raw
      var image = gs.image();
      expect(image.buffer[5], 0xff000005);
      expect(image.buffer[64 + 5], 0xff000000);
      // the field of the new scanout is filtered
      gs.vblank();
      image = gs.image();
      expect(image.buffer[64 + 5], isNot(0xff000000));
    });

    test('a frame buffer of 8-bit indices is converted by the host', () {
      final sink = _Sink();
      final gs = shown()..computeSink = sink;
      gs.writePrivileged(0x70, 1 << 9 | 0x13 << 15);
      gs.vblank();
      expect(sink.made!.scans, isEmpty);
    });

    test('a sink that does not wait delivers the pixels with the fetch',
        () async {
      final sink = _Sink(waits: false);
      final gs = shown()..computeSink = sink;
      final program = sink.made!;
      gs.vblank();
      expect(program.fetched, {1});
      final wait = gs.vblankWait()!;
      program.arriving!.complete();
      await wait;
      gs.vblank();
      expect(gs.image().buffer[7], 0xff000007);
    });
  });
}
