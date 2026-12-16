import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/snes/component/ppu.dart';
import 'package:fnesemu_core/src/core/snes/component/ppu_render.dart';
import 'package:fnesemu_core/src/field_output.dart';
import 'package:fnesemu_core/src/types.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

// A game that draws the upper part of the screen at a low resolution (BG mode
// 1, no interlace) and the lower part at the high one (BG mode 5, interlace),
// and sets the first mode again at the top of the next field. The picture has
// to keep one shape through all of it: the rows of the upper part are
// progressive rows, the same in both fields, and those of the lower part are
// the rows of the field.

/// the line after which the high resolution starts
const _split = 144;

void _setup(Ppu p) {
  final random = Random(11);
  for (var i = 0; i < 0x10000; i++) {
    p.vram[i] = random.nextInt(256);
  }
  p.write(0x2121, 0);
  for (var i = 0; i < 512; i++) {
    p.write(0x2122, random.nextInt(256));
  }
  for (var i = 0; i < 4; i++) {
    p.write(0x2107 + i, random.nextInt(256));
  }
  p.write(0x212c, 0x1f);
  p.write(0x2100, 0x0f);
}

void _lines(Ppu p, int from, int to) {
  for (var line = from; line <= to; line++) {
    p.renderScanline(line);
  }
}

void _top(Ppu p) {
  p.write(0x2133, 0);
  p.write(0x2105, 1);
}

void _bottom(Ppu p) {
  p.write(0x2133, 1);
  p.write(0x2105, 5);
}

/// a field of the game of the parity that the output has; the next one has the
/// other parity
void _field(Ppu p) {
  _top(p);
  _lines(p, 1, _split);
  _bottom(p);
  _lines(p, _split + 1, 224);
  p.oddField = !p.oddField;
}

List<int> _row(ImageBuffer b, int row) =>
    b.buffer.sublist(row * b.width, (row + 1) * b.width);

List<int> _widen(List<int> row) => [
      for (final p in row) ...[p, p]
    ];

int _diff(List<int> a, List<int> b) {
  if (a.length != b.length) return -2;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return i;
  }
  return -1;
}

Uint8List _save(Ppu ppu) {
  final w = StateWriter('t', 1, 0);
  ppu.saveState(w);
  return w.take();
}

void _load(Ppu ppu, Uint8List state) =>
    ppu.loadState(StateReader(state, 't', 1, 0));

/// the rows that the renderers of one mode draw, as the pictures of the fields
class _Reference {
  late final ImageBuffer low, high;

  _Reference() {
    final lowPpu = Ppu();
    _setup(lowPpu);
    _top(lowPpu);
    _lines(lowPpu, 1, 224);
    low = lowPpu.picture;
    // both parities of the high-resolution picture
    final highPpu = Ppu();
    _setup(highPpu);
    for (var i = 0; i < 2; i++) {
      _bottom(highPpu);
      _lines(highPpu, 1, 224);
      highPpu.oddField = !highPpu.oddField;
    }
    high = highPpu.picture;
  }

  /// the row of the 512 x 448 picture that a field of [parity] makes
  List<int> row(int line, int parity) =>
      line < _split ? _widen(_row(low, line)) : _row(high, line * 2 + parity);
}

void main() {
  final reference = _Reference();

  group('the picture of a split field', () {
    for (final first in [0, 1]) {
      test('grows in the field, starting with parity $first', () {
        final ppu = Ppu();
        _setup(ppu);
        ppu.oddField = first == 1;
        _field(ppu);
        final picture = ppu.picture;
        expect((picture.width, picture.height), (512, 448));
        expect((picture.displayWidth, picture.displayHeight), (256, 224));
        for (var line = 0; line < 224; line++) {
          // the rows of the field are the rows of the game
          expect(
              _diff(
                  _row(picture, line * 2 + first), reference.row(line, first)),
              -1,
              reason: 'line $line');
          // the other rows are the upper rows as they were, or black
          expect(
              _diff(
                  _row(picture, line * 2 + 1 - first),
                  line < _split
                      ? reference.row(line, first)
                      : List.filled(512, 0xff000000)),
              -1,
              reason: 'line $line, other row');
        }
      });
    }

    test('is the same two fields on, in every mode of the output', () {
      for (final mode in Deinterlace.values) {
        final video = createFieldOutput();
        video.config.mode = mode;
        final ppu = Ppu(video: video.producer);
        _setup(ppu);
        final pictures = <ImageBuffer>[];
        // the output of the fields that is told the rows as they are
        final filter = FieldOutput()..mode = mode;
        filter.configureRaw(512, 448, 256, 224, clear: true);
        for (var i = 0; i < 6; i++) {
          final parity = i & 1;
          _field(ppu);
          final picture = ppu.picture;
          expect((picture.width, picture.height), (512, 448),
              reason: '${mode.name} field $i');
          pictures.add(picture);
          // the first field resumes the rows of the field, and is no field of
          // the history
          final target = filter.beginScan(
              interlaced: true, parity: parity, firstRow: i == 0 ? 1 : 0);
          for (var line = i == 0 ? 1 : 0; line < 224; line++) {
            final row = reference.row(line, parity);
            target.buffer.setRange(target.offset + line * target.stride,
                target.offset + line * target.stride + 512, row);
            if (line < _split) filter.progressiveRow(line);
            filter.scanRows(line + 1);
          }
          filter.endScan();
          if (i == 0) continue;
          expect(_diff(picture.buffer, filter.picture!.buffer), -1,
              reason: '${mode.name} field $i');
          // the rows of the upper part are the same in both fields, in every
          // mode; so is the row next to the lower part
          for (var line = 0; line < _split; line++) {
            expect(
                _diff(_row(picture, line * 2), _row(picture, line * 2 + 1)), -1,
                reason: '${mode.name} field $i line $line');
          }
          if (mode != Deinterlace.weave) {
            // the row between the last progressive one and the first of the
            // field is the row of the field, not a mix
            final own = _split * 2 + parity, other = _split * 2 + 1 - parity;
            if (parity == 1) {
              expect(_diff(_row(picture, other), _row(picture, own)), -1,
                  reason: '${mode.name} field $i edge');
            }
          }
        }
        // the shape stayed from the first field: one picture of one size
        expect(pictures.every((p) => p.buffer.length == 512 * 448), isTrue);
      }
    });

    test('shrinks when the field draws low-resolution rows only', () {
      for (final mode in Deinterlace.values) {
        final video = createFieldOutput();
        video.config.mode = mode;
        final ppu = Ppu(video: video.producer);
        _setup(ppu);
        _field(ppu);
        _field(ppu);
        expect(ppu.picture.height, 448);
        // a field of 256 x 224 only: the canvas that stayed is no reason to
        // filter it
        _top(ppu);
        _lines(ppu, 1, 224);
        ppu.oddField = !ppu.oddField;
        final picture = ppu.picture;
        expect((picture.width, picture.height), (256, 224), reason: mode.name);
        expect(_diff(picture.buffer, reference.low.buffer), -1,
            reason: mode.name);
        // and the split comes back as it came
        _field(ppu);
        _field(ppu);
        expect((ppu.picture.width, ppu.picture.height), (512, 448));
      }
    });

    test('is not changed by the writes of the blanking', () {
      final ppu = Ppu();
      _setup(ppu);
      _field(ppu);
      _field(ppu);
      final before = Uint32List.fromList(ppu.picture.buffer);
      final picture = ppu.picture;
      // the registers of the game in the blanking, and the others at the top
      for (final (setini, mode) in [(1, 5), (0, 1), (5, 6), (1, 1), (0, 5)]) {
        ppu.write(0x2133, setini);
        ppu.write(0x2105, mode);
        expect(identical(ppu.picture, picture), isTrue);
        expect(_diff(ppu.picture.buffer, before), -1);
      }
      // the forced blank of the lines of a field does not change it either
      ppu.write(0x2100, 0x80);
      _top(ppu);
      _lines(ppu, 1, 10);
      ppu.write(0x2100, 0x0f);
      _lines(ppu, 11, _split);
      _bottom(ppu);
      _lines(ppu, _split + 1, 224);
      expect((ppu.picture.width, ppu.picture.height), (512, 448));
    });

    test('does not double the height when only the width grows', () {
      for (final mode in Deinterlace.values) {
        final video = createFieldOutput();
        video.config.mode = mode;
        final ppu = Ppu(video: video.producer);
        _setup(ppu);
        for (var i = 0; i < 3; i++) {
          // mode 1, and then mode 5 without the interlace from line 101
          ppu.write(0x2133, 0);
          ppu.write(0x2105, 1);
          _lines(ppu, 1, 100);
          ppu.write(0x2105, 5);
          _lines(ppu, 101, 224);
          ppu.oddField = !ppu.oddField;
          final picture = ppu.picture;
          expect((picture.width, picture.height), (512, 224),
              reason: '${mode.name} field $i');
          for (var line = 0; line < 100; line++) {
            expect(
                _diff(_row(picture, line), _widen(_row(reference.low, line))),
                -1,
                reason: '${mode.name} line $line');
          }
        }
      }
    });

    test('keeps the rows of the field when a hi-res row widens it', () {
      for (final mode in Deinterlace.values) {
        final video = createFieldOutput();
        video.config.mode = mode;
        final ppu = Ppu(video: video.producer);
        _setup(ppu);
        // a picture of two shapes: the upper rows of the field of 256 pixels
        // are progressive rows, and the rest of it is hi-res
        ppu.oddField = true;
        ppu.write(0x2133, 1);
        ppu.write(0x2105, 1);
        _lines(ppu, 1, 100);
        ppu.write(0x2105, 5);
        _lines(ppu, 101, 224);
        final picture = ppu.picture;
        expect((picture.width, picture.height), (512, 448), reason: mode.name);
        for (var line = 0; line < 100; line++) {
          for (var half = 0; half < 2; half++) {
            expect(
                _diff(_row(picture, line * 2 + half),
                    _widen(_row(reference.low, line))),
                -1,
                reason: '${mode.name} line $line');
          }
        }
      }
    });

    test('is extended from the row where it ends, and ends where it is cut',
        () {
      for (final mode in Deinterlace.values) {
        final video = createFieldOutput();
        video.config.mode = mode;
        final ppu = Ppu(video: video.producer);
        _setup(ppu);
        for (var i = 0; i < 2; i++) {
          _top(ppu);
          _lines(ppu, 1, 224);
          ppu.oddField = !ppu.oddField;
        }
        final before = Uint32List.fromList(ppu.picture.buffer);
        // 224 lines, and then the overscan makes it 239
        _top(ppu);
        _lines(ppu, 1, 224);
        ppu.write(0x2133, 4);
        _lines(ppu, 225, 239);
        var picture = ppu.picture;
        expect((picture.width, picture.height), (256, 239), reason: mode.name);
        expect(_diff(picture.buffer.sublist(0, 256 * 224), before), -1,
            reason: mode.name);
        ppu.oddField = !ppu.oddField;
        // 239 lines, and then it is cut at line 224
        ppu.write(0x2133, 4);
        _lines(ppu, 1, 224);
        ppu.write(0x2133, 0);
        _lines(ppu, 225, 239);
        ppu.oddField = !ppu.oddField;
        // the rows that it drew are all that it has: 224 of them
        picture = ppu.picture;
        expect((picture.width, picture.height), (256, 224), reason: mode.name);
        // the next field is complete, at its own size
        _top(ppu);
        _lines(ppu, 1, 224);
        expect((ppu.picture.width, ppu.picture.height), (256, 224),
            reason: mode.name);
      }
    });
  });

  group('the findings of the review', () {
    const red = 0xff0000ff, black = 0xff000000, blue = 0xffff0000;
    const half = 0xff000080;

    void backdrop(Ppu p, int c) {
      p.write(0x2121, 0);
      p.write(0x2122, c & 0xff);
      p.write(0x2122, c >> 8);
    }

    Ppu make(Deinterlace mode) {
      final video = createFieldOutput();
      video.config.mode = mode;
      final p = Ppu(video: video.producer);
      p.write(0x2100, 0x0f);
      p.write(0x212c, 0);
      return p;
    }

    int at(Ppu p, int row, [int x = 10]) =>
        p.picture.buffer[row * p.picture.width + x];

    // a field whose lines to [split] are progressive (mode 1) and the others
    // rows of the field (mode 5), over a black backdrop, with the line
    // [redLine] of the backdrop red
    void field(Ppu p, int split, int redLine,
        {int lines = 224, int top = 0, int bottom = 1, int base = 0}) {
      backdrop(p, base);
      p.write(0x2133, top);
      p.write(0x2105, 1);
      for (var line = 1; line <= lines; line++) {
        if (line == split + 1) {
          p.write(0x2133, bottom);
          p.write(0x2105, 5);
        }
        if (line == redLine + 1) backdrop(p, 0x001f);
        if (line == redLine + 2) backdrop(p, base);
        p.renderScanline(line);
      }
      p.oddField = !p.oddField;
    }

    for (final mode in [Deinterlace.bob, Deinterlace.adaptive]) {
      for (final first in [0, 1]) {
        test('a split that moves leaves no stale progressive row, '
            '${mode.name} parity $first', () {
          final ppu = make(mode);
          ppu.oddField = first == 1;
          for (var i = 0; i < 3; i++) {
            field(ppu, 144, 120);
          }
          // the split moves above the red line: row 120 is a row of the field
          // the adaptive filter shows a still picture as it is once it has
          // its history, which a new pattern starts again
          for (var i = 0; i < (mode == Deinterlace.bob ? 6 : 1); i++) {
            field(ppu, 100, 120);
            final last = (first + 3 + i) & 1;
            expect(at(ppu, 240 + last), red, reason: 'field $i, own row');
            // the row of the other field is between a red row and a black one
            expect(at(ppu, 240 + 1 - last), half,
                reason: 'field $i, row between');
          }
        });
      }
    }

    for (final mode in [Deinterlace.bob, Deinterlace.adaptive]) {
      test('a split that leaves and enters again leaves no stale row, '
          '${mode.name}', () {
        final ppu = make(mode);
        for (var i = 0; i < 3; i++) {
          field(ppu, 144, 120);
        }
        // a field that is progressive all through
        field(ppu, 500, 120);
        expect(ppu.picture.height, 224);
        final seen = <int>[];
        for (var i = 0; i < 3; i++) {
          field(ppu, 100, 120);
          final last = ppu.oddField ? 0 : 1;
          expect(at(ppu, 240 + last), red, reason: 'field $i');
          seen.add(at(ppu, 240 + 1 - last));
        }
        // the first field resumes a progressive picture: its rows after the
        // split are drawn and the others are black. The fields after it have
        // no history of the split before: the row between is the filter of
        // the rows around it, and a mark of the splits before is not kept
        expect(seen.first, black);
        expect(seen.skip(1), everyElement(half));
      });
    }

    for (final mode in Deinterlace.values) {
      for (final first in [0, 1]) {
        test('a shorter field keeps the progressive rows in both rows, '
            '${mode.name} parity $first', () {
          final ppu = make(mode);
          ppu.oddField = first == 1;
          // three fields of 239 lines that are mixed, then two of 224
          for (var i = 0; i < 3; i++) {
            field(ppu, 100, 500, lines: 239, top: 4, bottom: 5, base: 0x7c00);
          }
          expect(ppu.picture.height, 478);
          for (var i = 0; i < 2; i++) {
            field(ppu, 100, 500, base: 0x7c00);
            expect(ppu.picture.height, 448, reason: 'field $i');
            final last = (first + 3 + i) & 1;
            // the lines that both fields show are blue in both rows
            for (final line in [0, 50, 99]) {
              expect(at(ppu, line * 2), blue, reason: 'line $line');
              expect(at(ppu, line * 2 + 1), blue, reason: 'line $line');
            }
            expect(at(ppu, 150 * 2 + last), blue);
          }
        });
      }
    }

    for (final mode in Deinterlace.values) {
      test('overscan ends in a field: only the rows that were drawn, '
          '${mode.name}', () {
        final ppu = make(mode);
        for (var i = 0; i < 3; i++) {
          backdrop(ppu, 0x001f);
          ppu.write(0x2105, 5);
          ppu.write(0x2133, 5);
          for (var line = 1; line <= 239; line++) {
            ppu.renderScanline(line);
          }
          ppu.oddField = !ppu.oddField;
        }
        expect(ppu.picture.height, 478);
        // the overscan ends at line 100
        ppu.write(0x2133, 5);
        for (var line = 1; line <= 239; line++) {
          if (line == 100) ppu.write(0x2133, 1);
          ppu.renderScanline(line);
        }
        final picture = ppu.picture;
        expect(picture.height, 448);
        final last = ppu.oddField ? 1 : 0;
        // the rows of the field are all red, and nothing is invented
        for (var line = 0; line < 224; line++) {
          expect(at(ppu, line * 2 + last), red, reason: 'line $line');
        }
        expect(picture.buffer.every((p) => p == red || p == black), isTrue);
      });
    }

    for (final mode in Deinterlace.values) {
      for (final first in [0, 1]) {
        test('the first split shows nothing of the scene before, '
            '${mode.name} parity $first', () {
          final ppu = make(mode);
          ppu.oddField = first == 1;
          // a progressive picture of blue
          backdrop(ppu, 0x7c00);
          ppu.write(0x2105, 1);
          for (var i = 0; i < 2; i++) {
            for (var line = 1; line <= 224; line++) {
              ppu.renderScanline(line);
            }
            ppu.oddField = !ppu.oddField;
          }
          expect(at(ppu, 0), blue);
          // a split in red
          final parity = ppu.oddField ? 1 : 0;
          backdrop(ppu, 0x001f);
          ppu.write(0x2105, 1);
          ppu.write(0x2133, 0);
          for (var line = 1; line <= 224; line++) {
            if (line == 145) {
              ppu.write(0x2105, 5);
              ppu.write(0x2133, 1);
            }
            ppu.renderScanline(line);
          }
          ppu.oddField = !ppu.oddField;
          final picture = ppu.picture;
          expect((picture.width, picture.height), (512, 448));
          for (var line = 0; line < 224; line++) {
            if (line < 144) {
              expect(at(ppu, line * 2), red, reason: 'line $line');
              expect(at(ppu, line * 2 + 1), red, reason: 'line $line');
            } else {
              expect(at(ppu, line * 2 + parity), red, reason: 'line $line');
              // the other field is not drawn yet
              expect(at(ppu, line * 2 + 1 - parity), black,
                  reason: 'line $line');
            }
          }
        });
      }
    }

    for (final mode in [Deinterlace.bob]) {
      test('a split that sets the sprite interlace each field is filtered, '
          '${mode.name}', () {
        final ppu = make(mode);
        for (var i = 0; i < 8; i++) {
          // bit 1 is set below the split only
          field(ppu, 100, 120, top: 0, bottom: 3);
        }
        final last = ppu.oddField ? 0 : 1;
        expect(at(ppu, 240 + last), red);
        // the row between is the filter of the rows around it, not the row
        // of the field before
        expect(at(ppu, 240 + 1 - last), half);
      });
    }
  });

  group('the state of an old progressive picture', () {
    test('of a tall sync-only picture is shown until a field replaces it', () {
      final state = _stateOf(256 * 448);
      final ppu = Ppu();
      _load(ppu, state);
      expect((ppu.picture.width, ppu.picture.height), (256, 448));
      // registers of the modes that are progressive now
      ppu.write(0x2133, 1);
      ppu.write(0x2105, 1);
      expect((ppu.picture.width, ppu.picture.height), (256, 448));
      _setup(ppu);
      ppu.write(0x2133, 1);
      ppu.write(0x2105, 1);
      _lines(ppu, 1, 100);
      expect((ppu.picture.width, ppu.picture.height), (256, 448));
      _lines(ppu, 101, 224);
      expect((ppu.picture.width, ppu.picture.height), (256, 224));
    });
  });

  group('the state of a split field', () {
    for (final mode in [Deinterlace.weave, Deinterlace.bob]) {
      test('resumes on either side of the line, ${mode.name}', () {
        Ppu make() {
          final video = createFieldOutput();
          video.config.mode = mode;
          final ppu = Ppu(video: video.producer);
          _setup(ppu);
          return ppu;
        }

        final ppu = make();
        _field(ppu);
        _field(ppu);
        // the field is cut at line 100 and line 160, and saved
        _top(ppu);
        _lines(ppu, 1, 100);
        final before = _save(ppu);
        _lines(ppu, 101, _split);
        _bottom(ppu);
        _lines(ppu, _split + 1, 160);
        final after = _save(ppu);
        _lines(ppu, 161, 224);
        ppu.oddField = !ppu.oddField;
        final expected = Uint32List.fromList(ppu.picture.buffer);
        _field(ppu);
        final next = Uint32List.fromList(ppu.picture.buffer);

        for (final (state, from) in [(before, 101), (after, 161)]) {
          final resumed = make();
          _load(resumed, state);
          expect((resumed.picture.width, resumed.picture.height), (512, 448));
          if (from == 101) {
            _lines(resumed, 101, _split);
            _bottom(resumed);
            _lines(resumed, _split + 1, 224);
          } else {
            _lines(resumed, 161, 224);
          }
          resumed.oddField = !resumed.oddField;
          // a field that resumed is shown as the raw rows, a whole one as its
          // filter makes them
          if (mode == Deinterlace.weave) {
            expect(_diff(resumed.picture.buffer, expected), -1,
                reason: 'from line $from');
          }
          // the field that follows is a field of the history of the filter
          _field(resumed);
          final i = _diff(resumed.picture.buffer, next);
          expect(i, -1, reason: 'from line $from, next field');
        }
      });
    }
  });
}

/// An output that shows a picture of any length that it is given, to make
/// the state of a picture that a PPU does not make now.
class _Fixed implements FieldProducer {
  Uint32List raw = Uint32List(0);

  @override
  Uint32List configureRaw(
          int width, int height, int displayWidth, int displayHeight,
          {bool clear = false, int? length}) =>
      Uint32List(length ?? width * height);

  @override
  void abandonScan() {}

  @override
  ImageBuffer? get picture => ImageBuffer(raw.length, 1, raw);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// the state of a PPU whose picture has [length] pixels
Uint8List _stateOf(int length) {
  final video = _Fixed();
  final ppu = Ppu(video: video);
  video.raw = Uint32List(length)..fillRange(0, length, 0xff123456);
  return _save(ppu);
}
