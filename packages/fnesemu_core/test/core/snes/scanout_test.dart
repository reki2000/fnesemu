import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/snes/component/ppu.dart';
import 'package:fnesemu_core/src/core/snes/component/ppu_render.dart';
import 'package:fnesemu_core/src/field_output.dart';
import 'package:fnesemu_core/src/types.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

/// An output that keeps only the latest row that the renderer drew: every
/// row of a scan goes to the same place. Its raw picture is whatever the
/// test gives it, so that its state is the state of the legacy renderer.
class _RowCapture implements FieldProducer {
  final row = Uint32List(Ppu.widthHires);
  Uint32List raw = Uint32List(0);

  /// the width of the canvas, and the one that the row of the scan has: a row
  /// of a lower resolution is widened to it
  int canvasWidth = Ppu.widthNormal, rowWidth = Ppu.widthNormal;

  @override
  Uint32List configureRaw(
          int width, int height, int displayWidth, int displayHeight,
          {bool clear = false, int? length}) {
    canvasWidth = width;
    return Uint32List(length ?? width * height);
  }

  @override
  ScanTarget beginScan(
          {required bool interlaced, required int parity, int firstRow = 0}) {
    rowWidth = canvasWidth;
    return ScanTarget(row, 0, 0);
  }

  @override
  void progressiveRow(int row) {}

  @override
  void samplingFrom(int row, int key) {}

  @override
  void reshapeRaw(int width, int height, int displayWidth, int displayHeight,
      {required bool wasInterlaced,
      required bool interlaced,
      int promotedRows = 0,
      int? onlyParity}) {
    canvasWidth = width;
  }

  @override
  void scanRows(int rows) {}

  @override
  void endScan() {}

  @override
  void abandonScan() {}

  @override
  ImageBuffer? get picture => ImageBuffer(raw.length, 1, raw);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// The raw picture as the renderer wrote it before it went through the
/// output of the fields: one list of opaque black that a new width or length
/// replaces, and the row of a line at the place of its field in it.
class _Legacy {
  int width = Ppu.widthNormal;
  Uint32List buffer = _black(Ppu.widthNormal * Ppu.height);

  static Uint32List _black(int length) =>
      Uint32List(length)..fillRange(0, length, 0xff000000);

  void resize(Ppu ppu) {
    final next = ppu.bgMode == 5 || ppu.bgMode == 6 ? 512 : 256;
    final length = next * ppu.outputHeight;
    if (width != next || buffer.length != length) {
      width = next;
      buffer = _black(length);
    }
  }

  void line(Ppu ppu, int line, Uint32List row, int canvasWidth) {
    if (line < 1 || line > ppu.displayLines) return;
    resize(ppu);
    final y = line - 1;
    final outputY = ppu.fieldRows ? y * 2 + (ppu.oddField ? 1 : 0) : y;
    // the row is as wide as the canvas of the renderer: every pixel of it
    // twice when it was drawn narrower
    final scale = canvasWidth ~/ width;
    for (var x = 0; x < width; x++) {
      buffer[outputY * width + x] = row[x * scale];
    }
  }

  void load(Uint8List state) {
    final image = state.sublist(state.length - buffer.lengthInBytes);
    buffer = Uint32List.sublistView(Uint8List.fromList(image));
  }
}

Uint8List _save(Ppu ppu) {
  final w = StateWriter('t', 1, 0);
  ppu.saveState(w);
  return w.take();
}

/// the first index where the lists differ, or -1 (the matcher of whole
/// lists is slow on pictures)
int _diff(List<int> a, List<int> b) {
  if (a.length != b.length) return -2;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return i;
  }
  return -1;
}

void _load(Ppu ppu, Uint8List state) =>
    ppu.loadState(StateReader(state, 't', 1, 0));

void main() {
  // the modes that change the width, and those that draw other paths
  const bgModes = [0, 1, 5, 6, 7, 1];
  // interlace (bit 0), overscan (bit 2), OBJ interlace (bit 1)
  const setinis = [0, 1, 4, 5, 2, 3];
  for (final seed in List.generate(6, (i) => i)) {
    test('the renderer writes the bytes of the plain buffer, seed $seed', () {
      final random = Random(seed);
      final video = createFieldOutput();
      final video2 = createFieldOutput();
      final capture = _RowCapture();
      final ppu = Ppu(video: video.producer);
      final ppu2 = Ppu(video: video2.producer);
      final ref = Ppu(video: capture);
      final legacy = _Legacy();
      final all = [ppu, ppu2, ref];
      var line = 0;
      // the picture, and so the state, is the plain buffer in the weave mode
      var weave = true;

      void write(int addr, int value) {
        for (final p in all) {
          p.write(addr, value);
        }
        if (addr == 0x2133) legacy.resize(ref);
      }

      Uint8List refState() {
        capture.raw = legacy.buffer;
        return _save(ref);
      }

      // content for every mode
      for (var i = 0; i < 0x10000; i++) {
        final v = random.nextInt(256);
        for (final p in all) {
          p.vram[i] = v;
        }
      }
      write(0x2121, 0);
      for (var i = 0; i < 512; i++) {
        write(0x2122, random.nextInt(256));
      }
      write(0x212c, 0x1f);
      write(0x2100, 0x0f);

      // a field: every line, then the other parity
      void field() {
        do {
          ppu.renderScanline(line);
          ppu2.renderScanline(line);
          ref.renderScanline(line);
          legacy.line(ref, line, capture.row, capture.rowWidth);
          if (++line == 262) {
            line = 0;
            for (final p in all) {
              p.oddField = !p.oddField;
            }
          }
        } while (line != 0);
      }

      // The registers change between two fields, where the plain buffer of a
      // new shape is made at once: a field that draws all its rows is the
      // plain buffer of its shape then.
      for (var step = 0; step < 120; step++) {
        final r = random.nextInt(100);
        if (r < 8) {
          write(0x2105, bgModes[random.nextInt(bgModes.length)]);
        } else if (r < 16) {
          write(0x2133, setinis[random.nextInt(setinis.length)]);
        } else if (r < 22) {
          final mode = Deinterlace.values[random.nextInt(3)];
          video.config.mode = mode;
          video2.config.mode = mode;
          weave = mode == Deinterlace.weave;
        } else if (r < 28) {
          // brightness and forced blank
          write(0x2100, random.nextInt(8) == 0 ? 0x80 : random.nextInt(16));
        } else if (r < 40) {
          // the scroll, the tilemaps and the screens
          write(0x2107 + random.nextInt(4), random.nextInt(256));
          write(0x210d + random.nextInt(8), random.nextInt(256));
          write(0x212c, random.nextInt(32));
          write(0x211b + random.nextInt(6), random.nextInt(256));
        } else if (r < 46 && weave) {
          // a state goes into the second renderer, which then continues
          final state = _save(ppu);
          expect(_diff(state, refState()), -1, reason: 'step $step');
          _load(ppu2, state);
        } else if (r < 52 && weave) {
          // a state of the second renderer goes into the first one: a load
          // into a running core, in the mode that it has
          final state = _save(ppu2);
          expect(_diff(state, refState()), -1, reason: 'step $step');
          _load(ppu, state);
          _load(ref, state);
          legacy.width = ref.width;
          legacy.load(state);
        }
        field();
        if (weave) {
          expect(_diff(ppu.picture.buffer, legacy.buffer), -1,
              reason: 'step $step');
          expect(_diff(ppu2.picture.buffer, legacy.buffer), -1,
              reason: 'step $step');
          expect(_diff(_save(ppu), refState()), -1, reason: 'step $step');
        }
      }
    });
  }

  test('a new shape is a new black picture', () {
    final ppu = Ppu();
    ppu.write(0x2100, 0x0f);
    void backdrop(int c) {
      ppu.write(0x2121, 0);
      ppu.write(0x2122, c & 0xff);
      ppu.write(0x2122, c >> 8);
    }

    void field() {
      for (var line = 1; line <= 224; line++) {
        ppu.renderScanline(line);
      }
    }

    // SETINI bit 0 alone is the timing of the sync: the picture stays
    // progressive
    backdrop(0x001f);
    ppu.write(0x2133, 1);
    field();
    expect((ppu.picture.width, ppu.picture.height), (256, 224));
    expect(ppu.picture.buffer.every((p) => p == 0xff0000ff), isTrue);
    // a field of 512 x 448 is a picture of its own shape, with nothing of
    // the other one in it: the rows of the other field are black
    ppu.write(0x2105, 5);
    backdrop(0x03e0);
    field();
    expect((ppu.picture.width, ppu.picture.height), (512, 448));
    final rows = ppu.picture.buffer;
    for (var k = 0; k < 448; k++) {
      expect(rows[k * 512], k.isEven ? 0xff00ff00 : 0xff000000, reason: '$k');
    }
  });

  group('OBJ interlace', () {
    // the backdrop changes with each field, so that the filters see motion
    const colors = [0x001f, 0x7c00, 0x03e0, 0x7fff, 0x0010, 0x4000];
    var count = 0;
    void lines(Ppu ppu, int from, int to) {
      for (var line = from; line <= to; line++) {
        ppu.renderScanline(line);
      }
    }

    // the field of a parity of the raw picture, as a buffer of its rows
    ImageBuffer field(Uint32List raw, int parity) {
      final rows = Uint32List(512 * 224);
      for (var k = 0; k < 224; k++) {
        rows.setRange(k * 512, (k + 1) * 512, raw, (k * 2 + parity) * 512);
      }
      return ImageBuffer(512, 224, rows,
          displayWidth_: 256, displayHeight: 224);
    }

    // the pictures of the fields after a SETINI write in a field, against an
    // output that takes the completed fields of the raw picture
    void check(Deinterlace mode, int from, int to, {required bool inField}) {
      count = 0;
      final video = createFieldOutput();
      final ppu = Ppu(video: video.producer);
      // the same display in the weave mode: its picture is the raw rows
      final plain = Ppu(video: createFieldOutput().producer);
      final both = [ppu, plain];
      final ref = FieldOutput()..mode = mode;
      video.config.mode = mode;
      for (final p in both) {
        p.write(0x2100, 0x0f);
        // the rows of a field are those of the modes of 512 pixels
        p.write(0x2105, 5);
        p.write(0x2133, from);
      }
      Uint32List raw() => Uint32List.fromList(plain.picture.buffer);

      void complete() {
        ref.writeField(field(raw(), ppu.oddField ? 1 : 0), ppu.oddField ? 1 : 0);
        expect(_diff(ppu.picture.buffer, ref.picture!.buffer), -1,
            reason: 'field $count');
        for (final p in both) {
          p.oddField = !p.oddField;
        }
      }

      void field1(int from, int to) {
        // the same backdrop for both
        final c = colors[count++ % colors.length];
        for (final p in both) {
          p.write(0x2121, 0);
          p.write(0x2122, c & 0xff);
          p.write(0x2122, c >> 8);
        }
        if (to < 0) return;
        for (final p in both) {
          lines(p, from, to);
        }
      }

      for (var i = 0; i < 4; i++) {
        field1(1, 224);
        complete();
      }
      field1(1, inField ? 112 : -1);
      final before = raw();
      for (final p in both) {
        p.write(0x2133, to);
      }
      // the written rows stay
      expect(_diff(raw(), before), -1);
      // only OBJ interlace (bit 1) changes the sampling
      final changes = (from ^ to) & 2 != 0;
      final mixed = inField && changes;
      if (changes) {
        // the history starts again
        ref.loadWoven(ImageBuffer(512, 448, raw(),
            displayWidth_: 256, displayHeight: 224));
      }
      for (final p in both) {
        lines(p, inField ? 113 : 1, 224);
      }
      if (mixed) {
        // a field of two samplings is shown raw and is not part of the history
        ref.loadWoven(ImageBuffer(512, 448, raw(),
            displayWidth_: 256, displayHeight: 224));
        for (final p in both) {
          p.oddField = !p.oddField;
        }
      } else {
        complete();
      }
      for (var i = 0; i < 3; i++) {
        field1(1, 224);
        complete();
      }
    }

    for (final mode in [Deinterlace.bob, Deinterlace.adaptive]) {
      for (final (from, to) in [(1, 3), (3, 1), (1, 1), (3, 3), (1, 0x41)]) {
        test('SETINI $from -> $to in a field, ${mode.name}', () {
          check(mode, from, to, inField: true);
        });
      }
      test('SETINI 1 -> 3 in the blanking, ${mode.name}', () {
        check(mode, 1, 3, inField: false);
      });
    }
  });

  test('a state of a picture of another size fails', () {
    // the state of a picture of [length] pixels, of the width [width]
    Uint8List saved(int length, {int width = 256}) {
      final capture = _RowCapture()..raw = Uint32List(length);
      final state = _save(Ppu(video: capture));
      if (width != 256) {
        // the first value of the registers is the width of the canvas
        final tag = 'snes-ppu'.codeUnits;
        var at = 0;
        while (!List.generate(tag.length, (i) => state[at + i] == tag[i])
            .every((same) => same)) {
          at++;
        }
        state.buffer.asByteData().setInt64(at + tag.length + 4, width,
            Endian.little);
      }
      return state;
    }

    for (final (length, width) in [
      (256 * 224 + 1, 256), // not whole rows
      (256 * 100, 256),
      (256 * 225, 256),
      (256 * 224, 300),
      (256 * 224, 0),
    ]) {
      expect(() => _load(Ppu(), saved(length, width: width)),
          throwsA(isA<StateMismatch>()),
          reason: '$length x $width');
    }
    for (final (length, width) in [
      (256 * 224, 256),
      (256 * 239, 256),
      (256 * 448, 256),
      (256 * 478, 256),
      (512 * 224, 512),
      (512 * 478, 512),
    ]) {
      expect(() => _load(Ppu(), saved(length, width: width)), returnsNormally,
          reason: '$length x $width');
    }
  });

  test('the picture shows the display size of the registers', () {
    final ppu = Ppu();
    ImageBuffer picture() => ppu.picture;
    // overscan and the sync of the fields: 239 lines, one row each
    ppu.write(0x2133, 5);
    ppu.renderScanline(1);
    expect((picture().width, picture().height, picture().displayHeight),
        (256, 239, 239));
    // fields of 512 pixels
    ppu.write(0x2105, 6);
    ppu.renderScanline(2);
    expect((picture().width, picture().height, picture().displayWidth),
        (512, 478, 256));
  });
}
