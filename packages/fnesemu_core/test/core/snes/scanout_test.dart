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

  @override
  Uint32List configureRaw(
          int width, int height, int displayWidth, int displayHeight,
          {bool clear = false, int? length}) =>
      Uint32List(length ?? width * height);

  @override
  ScanTarget beginScan(
          {required bool interlaced, required int parity, int firstRow = 0}) =>
      ScanTarget(row, 0, 0);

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

  void line(Ppu ppu, int line, Uint32List row) {
    if (line < 1 || line > ppu.displayLines) return;
    resize(ppu);
    final y = line - 1;
    final outputY = ppu.interlaced ? y * 2 + (ppu.oddField ? 1 : 0) : y;
    buffer.setRange(outputY * width, (outputY + 1) * width, row);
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

      for (var step = 0; step < 400; step++) {
        final r = random.nextInt(100);
        if (r < 4) {
          write(0x2105, bgModes[random.nextInt(bgModes.length)]);
        } else if (r < 8) {
          write(0x2133, setinis[random.nextInt(setinis.length)]);
        } else if (r < 11) {
          // between two fields, so that the mode shows at once
          do {
            ppu.renderScanline(line);
            ppu2.renderScanline(line);
            ref.renderScanline(line);
            legacy.line(ref, line, capture.row);
            if (++line == 262) {
              line = 0;
              for (final p in all) {
                p.oddField = !p.oddField;
              }
            }
          } while (line != 0);
          final mode = Deinterlace.values[random.nextInt(3)];
          video.config.mode = mode;
          video2.config.mode = mode;
          weave = mode == Deinterlace.weave;
        } else if (r < 14) {
          // brightness and forced blank
          write(0x2100, random.nextInt(8) == 0 ? 0x80 : random.nextInt(16));
        } else if (r < 20) {
          // the scroll, the tilemaps and the screens
          write(0x2107 + random.nextInt(4), random.nextInt(256));
          write(0x210d + random.nextInt(8), random.nextInt(256));
          write(0x212c, random.nextInt(32));
          write(0x211b + random.nextInt(6), random.nextInt(256));
        } else if (r < 23 && weave) {
          // a state goes into the second renderer, which then continues
          final state = _save(ppu);
          expect(_diff(state, refState()), -1, reason: 'step $step');
          _load(ppu2, state);
        } else if (r < 25 && weave) {
          // a state of the second renderer goes into the first one: a load
          // into a running core, in the mode that it has
          final state = _save(ppu2);
          expect(_diff(state, refState()), -1, reason: 'step $step');
          _load(ppu, state);
          _load(ref, state);
          legacy.width = ref.width;
          legacy.load(state);
        }
        // a few lines of the frame
        for (var i = random.nextInt(120); i > 0; i--) {
          ppu.renderScanline(line);
          ppu2.renderScanline(line);
          ref.renderScanline(line);
          legacy.line(ref, line, capture.row);
          if (++line == 262) {
            line = 0;
            for (final p in all) {
              p.oddField = !p.oddField;
            }
          }
        }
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

  test('a new shape is a new black picture, also of the same length', () {
    final ppu = Ppu();
    ppu.write(0x2100, 0x0f);
    ppu.write(0x2121, 0);
    ppu.write(0x2122, 0x1f);
    ppu.write(0x2122, 0);
    ppu.write(0x2133, 1); // 256 x 448
    for (var line = 1; line <= 224; line++) {
      ppu.renderScanline(line);
    }
    expect(ppu.picture.buffer.every((p) => p == 0xff000000), isFalse);
    // 512 x 224 has the length of 256 x 448: the BG mode waits for the
    // SETINI write, which changes the shape at once
    ppu.write(0x2105, 5);
    ppu.write(0x2133, 0);
    expect((ppu.picture.width, ppu.picture.height), (512, 224));
    expect(ppu.picture.buffer.every((p) => p == 0xff000000), isTrue);
  });

  group('OBJ interlace', () {
    // the backdrop changes with each field, so that the filters see motion
    const colors = [0x001f, 0x7c00, 0x03e0, 0x7fff, 0x0010, 0x4000];
    var count = 0;
    void backdrop(Ppu ppu) {
      final c = colors[count++ % colors.length];
      ppu.write(0x2121, 0);
      ppu.write(0x2122, c & 0xff);
      ppu.write(0x2122, c >> 8);
    }

    void lines(Ppu ppu, int from, int to) {
      for (var line = from; line <= to; line++) {
        ppu.renderScanline(line);
      }
    }

    // the field of a parity of the raw picture, as a buffer of its rows
    ImageBuffer field(Uint32List raw, int parity) {
      final rows = Uint32List(256 * 224);
      for (var k = 0; k < 224; k++) {
        rows.setRange(k * 256, (k + 1) * 256, raw, (k * 2 + parity) * 256);
      }
      return ImageBuffer(256, 224, rows,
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
        ref.loadWoven(ImageBuffer(256, 448, raw(),
            displayWidth_: 256, displayHeight: 224));
      }
      for (final p in both) {
        lines(p, inField ? 113 : 1, 224);
      }
      if (mixed) {
        // a field of two samplings is shown raw and is not part of the history
        ref.loadWoven(ImageBuffer(256, 448, raw(),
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
    final ppu = Ppu();
    Uint8List saved(int width) {
      ppu.width = width;
      return _save(ppu);
    }

    for (final width in [512, 300]) {
      expect(() => _load(Ppu(), saved(width)), throwsA(isA<StateMismatch>()));
    }
    expect(() => _load(Ppu(), saved(256)), returnsNormally);
  });

  test('the picture shows the display size of the registers', () {
    final ppu = Ppu();
    ImageBuffer picture() => ppu.picture;
    ppu.write(0x2133, 5);
    expect((picture().width, picture().height, picture().displayHeight),
        (256, 478, 239));
    ppu.write(0x2105, 6);
    ppu.renderScanline(1);
    expect((picture().width, picture().displayWidth), (512, 256));
  });
}
