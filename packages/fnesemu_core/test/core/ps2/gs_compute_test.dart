import 'dart:async';
import 'dart:typed_data';

import 'package:fnesemu_core/app_api.dart';
import 'package:fnesemu_core/src/core/ps2/bus.dart';
import 'package:fnesemu_core/src/core/ps2/ee_io.dart';
import 'package:fnesemu_core/src/core/ps2/gif.dart';
import 'package:fnesemu_core/src/core/ps2/gs/gs.dart';
import 'package:fnesemu_core/src/core/ps2/gs/gs_compute.dart' show primWords;
import 'package:fnesemu_core/src/core/ps2/gs/gs_memory.dart';
import 'package:test/test.dart';

/// a program that keeps its buffers on the host and, instead of drawing,
/// writes [marker] to word 0 of the local memory at each raster step
class _Program implements ComputeProgram {
  _Program(this.bindings, {required this.waits});

  static const marker = 0x0badcafe;

  final List<ComputeBinding> bindings;
  final bool waits;
  final buffers = <int, Uint32List>{};
  final entries = <int>[];
  bool disposed = false;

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
      final entry = dispatches[k * 4];
      if (dispatches[k * 4 + 1] == 0) continue;
      entries.add(entry);
      if (entry == 1) _buffer(0)[0] = marker;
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

Gs _gs() => Gs()
  ..writePrivileged(0, 1)
  ..writeRegister(0x4c, 1 << 16)
  ..writeRegister(0x4e, 1 << 32)
  ..writeRegister(0x40, 63 << 16 | 95 << 48)
  ..writeRegister(0x00, Gs.primSprite);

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

  group('on a sink that does not wait', () {
    test('vblank prefetches display asynchronously and shows it on the next vblank',
        () async {
      final sink = _Sink(waits: false);
      final gs = _gs()..computeSink = sink;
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
    expect(gs.compute!.stepCounts['raster'], 2);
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
    expect(gs.compute!.stepCounts['raster'], 2);
    expect(gs.compute!.stepCounts['snapshot'], 1);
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
    expect(sink.made!.entries, contains(3));
    expect(bus.read32(0x1000a020), 0);
  });
}
