import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/src/field_output.dart';
import 'package:fnesemu_core/src/state.dart';
import 'package:fnesemu_core/src/types.dart';
import 'package:test/test.dart';

const _w = 4, _rows = 3;

/// a field of [_rows] rows whose pixel at row y is [value](y)
ImageBuffer _field(int Function(int y) value, {int rows = _rows}) {
  final pixels = Uint32List(_w * rows);
  for (var y = 0; y < rows; y++) {
    pixels.fillRange(y * _w, (y + 1) * _w, value(y));
  }
  return ImageBuffer(_w, rows, pixels, displayWidth_: 8, displayHeight: rows);
}

int _gray(int v) => 0xff000000 | v << 16 | v << 8 | v;

List<int> _column(ImageBuffer image) =>
    [for (var y = 0; y < image.height; y++) image.buffer[y * _w]];

Uint8List _state(FieldOutput f) {
  final w = StateWriter('t', 1, 0);
  f.saveState(w);
  return w.take();
}

void main() {
  group('a progressive picture', () {
    test('has no picture, in every mode', () {
      for (final mode in Deinterlace.values) {
        final f = FieldOutput()..mode = mode;
        expect(f.picture, isNull);
        expect(f.picture, isNull);
      }
    });
  });

  group('weave', () {
    test('shows the raw picture', () {
      final f = FieldOutput();
      f.writeField(_field((y) => _gray(10 + y)), 0);
      f.writeField(_field((y) => _gray(100 + y)), 1);
      expect(identical(f.picture, f.picture), isTrue);
      expect(
          _column(f.picture!), [10, 100, 11, 101, 12, 102].map(_gray).toList());
    });
  });

  group('bob', () {
    for (final parity in [0, 1]) {
      test('averages the rows around a missing one, parity $parity', () {
        final f = FieldOutput()..mode = Deinterlace.bob;
        final field = _field((y) => _gray(10 + y * 20));
        f.writeField(field, parity);
        final shown = _column(f.picture!);
        // fresh rows: 10, 30, 50 at rows 2y + parity
        for (var y = 0; y < _rows; y++) {
          expect(shown[2 * y + parity], _gray(10 + y * 20));
        }
        if (parity == 0) {
          expect(shown[1], _gray(20));
          expect(shown[3], _gray(40));
          expect(shown[5], _gray(50)); // the last row repeats the one above
        } else {
          expect(shown[0], _gray(10)); // the first repeats the one below
          expect(shown[2], _gray(20));
          expect(shown[4], _gray(40));
        }
      });
    }

    test('rounds up and keeps every channel', () {
      final f = FieldOutput()..mode = Deinterlace.bob;
      final pixels = Uint32List(_w * 2);
      pixels.fillRange(0, _w, 0xff010203);
      pixels.fillRange(_w, 2 * _w, 0xff040506);
      f.writeField(ImageBuffer(_w, 2, pixels), 0);
      expect(f.picture!.buffer[_w], 0xff030405);
    });

    test('does not change the input or the raw picture', () {
      final f = FieldOutput()..mode = Deinterlace.bob;
      final field = _field((y) => _gray(7 + y));
      final before = Uint32List.fromList(field.buffer);
      f.writeField(field, 1);
      expect(field.buffer, before);
      // the picture is the field and the bob of it; the raw weave of the
      // same field has black rows between
      final weave = FieldOutput()..writeField(field, 1);
      expect(weave.picture!.buffer[0], 0xff000000);
      expect(weave.picture!.buffer[_w], _gray(7));
      expect(f.picture!.buffer[_w], _gray(7));
      expect(f.picture!.buffer[0], _gray(7));
    });
  });

  group('adaptive', () {
    // a still picture of one-row detail, delivered field by field
    int still(int y) => y.isEven ? _gray(200) : _gray(20 + y);

    ImageBuffer fieldOf(int parity, int Function(int y) frame) =>
        _field((k) => frame(k * 2 + parity));

    test('is bob until a field of the same parity has been seen', () {
      final f = FieldOutput()..mode = Deinterlace.adaptive;
      final bob = FieldOutput()..mode = Deinterlace.bob;
      for (final p in [0, 1]) {
        f.writeField(fieldOf(p, still), p);
        bob.writeField(fieldOf(p, still), p);
        expect(f.picture!.buffer, bob.picture!.buffer, reason: 'field $p');
      }
    });

    test('keeps the detail of a still picture from the third field', () {
      final f = FieldOutput()..mode = Deinterlace.adaptive;
      for (var n = 0; n < 6; n++) {
        final p = n & 1;
        f.writeField(fieldOf(p, still), p);
        if (n >= 2) {
          expect(_column(f.picture!), [for (var y = 0; y < 6; y++) still(y)],
              reason: 'field ${n + 1}');
        }
      }
    });

    test('takes the bob where the picture moves', () {
      final f = FieldOutput()..mode = Deinterlace.adaptive;
      final bob = FieldOutput()..mode = Deinterlace.bob;
      // the same parity changes by far more than the threshold
      for (final (p, base) in [(0, 0), (1, 0), (0, 120), (1, 120)]) {
        final field = fieldOf(p, (y) => _gray(base + y * 10));
        f.writeField(field, p);
        bob.writeField(field, p);
      }
      expect(f.picture!.buffer, bob.picture!.buffer);
    });

    test('ignores a change of luma within the noise margin', () {
      Uint32List run(int change) {
        final f = FieldOutput()..mode = Deinterlace.adaptive;
        f.writeField(_field((y) => _gray(100)), 0);
        f.writeField(_field((y) => _gray(200)), 1);
        f.writeField(_field((y) => _gray(100 + change)), 0);
        return Uint32List.fromList(f.picture!.buffer);
      }

      // the weave row between the fresh rows is the 200 of the other field
      expect(run(3)[_w] & 0xff, 200);
      expect(run(9)[_w] & 0xff, 109);
    });

    test('sees the motion of the woven rows alone', () {
      final f = FieldOutput()..mode = Deinterlace.adaptive;
      final bob = FieldOutput()..mode = Deinterlace.bob;
      // the rows of parity 0 never change; the rows between them do
      for (final (p, v) in [(0, 50), (1, 90), (0, 50), (1, 200)]) {
        f.writeField(_field((y) => _gray(v + y)), p);
      }
      final last = _field((y) => _gray(50 + y));
      f.writeField(last, 0);
      bob.writeField(last, 0);
      expect(f.picture!.buffer, bob.picture!.buffer);
    });

    test('spreads the motion to the pixel on each side', () {
      final f = FieldOutput()..mode = Deinterlace.adaptive;
      ImageBuffer field(int v, {int moved = -1}) {
        final pixels = Uint32List(_w * _rows)
          ..fillRange(0, _w * _rows, _gray(v));
        if (moved >= 0) pixels[_w + moved] = _gray(v + 100);
        return ImageBuffer(_w, _rows, pixels,
            displayWidth_: 8, displayHeight: _rows);
      }

      f.writeField(field(60), 0);
      f.writeField(field(70), 1);
      // the pixel 2 of the row 1 of parity 0 moves; the weave row 1 of the
      // picture is the row 0 of the other field (gray 70)
      f.writeField(field(60, moved: 2), 0);
      final row = [
        for (var x = 0; x < _w; x++) f.picture!.buffer[_w * 3 + x] & 255
      ];
      // row 3 lies between the rows 1 and 2 of the field
      expect(row[0], 70); // still: the weave
      expect(row[1], isNot(70));
      expect(row[2], isNot(70));
      expect(row[3], isNot(70));
    });

    test('restarts on a scene cut', () {
      final f = FieldOutput()..mode = Deinterlace.adaptive;
      final bob = FieldOutput()..mode = Deinterlace.bob;
      for (final p in [0, 1, 0, 1]) {
        f.writeField(fieldOf(p, still), p);
      }
      final cut = fieldOf(0, (y) => _gray(250 - y));
      f.writeField(cut, 0);
      bob.writeField(cut, 0);
      // the other parity of the raw picture is still the old picture, but the
      // motion is large, so the bob is shown
      expect(f.picture!.buffer, bob.picture!.buffer);
    });

    test('drops its history when a parity repeats', () {
      final f = FieldOutput()..mode = Deinterlace.adaptive;
      final bob = FieldOutput()..mode = Deinterlace.bob;
      for (final p in [0, 1, 0, 1, 0]) {
        f.writeField(fieldOf(p, still), p);
        bob.writeField(fieldOf(p, still), p);
      }
      // the second 0 in a row: no field of the same parity before it counts
      f.writeField(fieldOf(0, still), 0);
      bob.writeField(fieldOf(0, still), 0);
      expect(f.picture!.buffer, bob.picture!.buffer);
    });
  });

  group('the filter state', () {
    test('a mode change drops the filtered picture, the same mode does not',
        () {
      final f = FieldOutput()..mode = Deinterlace.bob;
      final raw = FieldOutput();
      f.writeField(_field((y) => _gray(10 * y)), 0);
      raw.writeField(_field((y) => _gray(10 * y)), 0);
      final shown = f.picture;
      expect(shown!.buffer, isNot(raw.picture!.buffer));
      f.mode = Deinterlace.bob;
      expect(identical(f.picture, shown), isTrue);
      // the filtered picture goes: the raw rows show until a field completes
      f.mode = Deinterlace.adaptive;
      expect(f.picture!.buffer, raw.picture!.buffer);
      f.writeField(_field((y) => _gray(10 * y)), 1);
      raw.writeField(_field((y) => _gray(10 * y)), 1);
      expect(f.picture!.buffer, isNot(raw.picture!.buffer));
      f.mode = Deinterlace.weave;
      expect(f.picture!.buffer, raw.picture!.buffer);
    });

    test('a state load drops the filtered picture and the history', () {
      final f = FieldOutput()..mode = Deinterlace.adaptive;
      for (final p in [0, 1, 0]) {
        f.writeField(_field((y) => _gray(30 * y + p)), p);
      }
      final bytes = _state(f);
      f.writeField(_field((y) => _gray(30 * y)), 1);
      final r = StateReader(bytes, 't', 1, 0);
      f.loadState(r);
      final loadedRaw = FieldOutput()..loadState(StateReader(bytes, 't', 1, 0));
      expect(f.picture!.buffer, loadedRaw.picture!.buffer);
      expect(f.mode, Deinterlace.adaptive);
      // the next field has no history: it is the bob
      final bob = FieldOutput()..mode = Deinterlace.bob;
      bob.loadState(StateReader(bytes, 't', 1, 0));
      final field = _field((y) => _gray(30 * y + 5));
      f.writeField(field, 1);
      bob.writeField(field, 1);
      expect(f.picture!.buffer, bob.picture!.buffer);
    });

    test('a reset keeps the mode', () {
      final f = FieldOutput()..mode = Deinterlace.bob;
      f.writeField(_field((y) => _gray(y)), 0);
      f.reset();
      expect(f.mode, Deinterlace.bob);
      expect(f.picture, isNull);
    });

    test('a field that is not completed leaves the filter as it is', () {
      Uint32List run(bool withRead) {
        final f = FieldOutput()..mode = Deinterlace.adaptive;
        ImageBuffer g(int p, int v) => _field((y) => _gray(v + y * 3));
        f.writeField(g(0, 50), 0);
        if (withRead) f.writeField(g(0, 220), 0, completed: false);
        f.writeField(g(1, 90), 1);
        f.writeField(g(0, 52), 0);
        return Uint32List.fromList(f.picture!.buffer);
      }

      expect(run(true), run(false));
    });

    test('a read before the first completed field shows the raw picture', () {
      final f = FieldOutput()..mode = Deinterlace.adaptive;
      f.writeField(_field((y) => _gray(y)), 0, completed: false);
      f.writeField(_field((y) => _gray(y)), 0, completed: false);
      expect(identical(f.picture, f.picture), isTrue);
    });

    test('the state holds the picture that is shown, in every mode', () {
      for (final mode in Deinterlace.values) {
        final f = FieldOutput()..mode = mode;
        for (var n = 0; n < 5; n++) {
          f.writeField(_field((y) => _gray(n * 17 + y * 5)), n & 1);
        }
        final shown = f.picture!;
        final held = StateWriter('t', 1, 0)
          ..ints([shown.width, shown.height, shown.displayWidth,
              shown.displayHeight ?? shown.height])
          ..bytes(shown.bytes);
        expect(_state(f), held.take(), reason: '$mode');
        // and it loads as the fields of both parities
        final loaded = FieldOutput()..loadState(StateReader(_state(f), 't', 1, 0));
        expect(loaded.picture!.buffer, shown.buffer, reason: '$mode');
      }
    });

    test('the geometry change drops the history', () {
      final f = FieldOutput()..mode = Deinterlace.adaptive;
      for (final p in [0, 1]) {
        f.writeField(_field((y) => _gray(y)), p);
      }
      final taller = _field((y) => _gray(y * 2), rows: 4);
      final bob = FieldOutput()..mode = Deinterlace.bob;
      f.writeField(taller, 0);
      bob.writeField(taller, 0);
      expect(f.picture!.buffer, bob.picture!.buffer);
    });
  });

  group('a shape with the same number of words in other rows', () {
    // 640 x 112 and 320 x 224 take the same words of motion bits
    ImageBuffer zero(int width, int rows) =>
        ImageBuffer(width, rows, Uint32List(width * rows));

    for (final resetBetween in [false, true]) {
      test(resetBetween ? 'after a reset' : 'right after the other', () {
        final f = FieldOutput()..mode = Deinterlace.adaptive;
        f.writeField(zero(640, 112), 0);
        if (resetBetween) f.reset();
        final fresh = FieldOutput()..mode = Deinterlace.adaptive;
        for (final p in [1, 0, 1]) {
          f.writeField(zero(320, 224), p);
          fresh.writeField(zero(320, 224), p);
          expect(f.picture!.buffer, fresh.picture!.buffer);
        }
      });
    }
  });

  group('a row that is not a multiple of 4 pixels wide', () {
    ImageBuffer wide(int Function(int y, int x) value) {
      final pixels = Uint32List(7 * 3);
      for (var y = 0; y < 3; y++) {
        for (var x = 0; x < 7; x++) {
          pixels[y * 7 + x] = _gray(value(y, x));
        }
      }
      return ImageBuffer(7, 3, pixels);
    }

    test('keeps a still picture and follows a moving one', () {
      final f = FieldOutput()..mode = Deinterlace.adaptive;
      final bob = FieldOutput()..mode = Deinterlace.bob;
      for (final p in [0, 1, 0, 1]) {
        f.writeField(wide((y, x) => 10 * y + x + 40 * p), p);
      }
      // still: the picture is the weave
      expect(f.picture!.buffer, f.picture!.buffer);
      for (final (n, p) in [(0, 0), (1, 1), (2, 0), (3, 1)]) {
        final field = wide((y, x) => 120 * p + 30 * y + x + 20 * n);
        f.writeField(field, p);
        bob.writeField(field, p);
      }
      // everything moved by more than the margin since the field before
      expect(f.picture!.buffer, bob.picture!.buffer);
    });
  });

  group('the adaptive filter against a plain model', () {
    // One pixel at a time: the luma change against the field of the parity
    // before is a motion bit when it exceeds 4; a missing pixel is the bob
    // when a bit is set in the rows around it, in the woven row or in the
    // pixel on either side.
    int luma(int c) =>
        ((c & 255) + ((c >> 8) & 255) * 2 + ((c >> 16) & 255)) >> 2;
    int average(int p, int q) {
      var r = 0;
      for (var s = 0; s < 32; s += 8) {
        r |= ((((p >> s) & 255) + ((q >> s) & 255) + 1) >> 1) << s;
      }
      return r;
    }

    for (final width in [1, 2, 3, 4, 7, 8, 13, 64, 70]) {
      test('matches on random fields, width $width', () {
        final random = Random(width);
        const rows = 6;
        final f = FieldOutput()..mode = Deinterlace.adaptive;
        final raw = List<int>.filled(width * rows * 2, 0xff000000);
        final lumas = <List<int>?>[null, null];
        final bits = <List<int>?>[null, null];
        final last = <List<int>?>[null, null];
        for (var n = 0; n < 40; n++) {
          final p = n & 1, before = last[p];
          // a pixel stays, moves a little or is new
          final pixels = [
            for (var i = 0; i < width * rows; i++)
              before != null && random.nextInt(3) > 0
                  ? (random.nextInt(4) == 0
                      ? 0xff000000 |
                          ((before[i] & 0xffffff) +
                                  (random.nextInt(9) - 4) * 0x010101)
                              .clamp(0x040404, 0xfbfbfb)
                      : before[i])
                  : 0xff000000 | random.nextInt(0x1000000)
          ];
          last[p] = pixels;
          // every other field is a view that does not start on 8 bytes
          final buffer = Uint32List(width * rows + 1);
          final view = n.isOdd
              ? buffer.buffer.asUint32List(4, width * rows)
              : buffer.buffer.asUint32List(0, width * rows);
          view.setAll(0, pixels);
          f.writeField(ImageBuffer(width, rows, view), p);

          final now = [for (final c in pixels) luma(c)];
          final old = lumas[p];
          final mine = old == null
              ? null
              : [
                  for (var i = 0; i < now.length; i++)
                    (now[i] - old[i]).abs() > 4 ? 1 : 0
                ];
          final theirs = bits[1 - p];
          for (var k = 0; k < rows; k++) {
            for (var x = 0; x < width; x++) {
              raw[(k * 2 + p) * width + x] = pixels[k * width + x];
            }
          }
          final expected = List<int>.of(raw);
          for (var k = 0; k < rows; k++) {
            var above = p == 0 ? k : k - 1, below = p == 0 ? k + 1 : k;
            if (above < 0) above = below;
            if (below >= rows) below = above;
            for (var x = 0; x < width; x++) {
              var moved = mine == null;
              for (var c = x - 1; c <= x + 1 && !moved; c++) {
                if (c < 0 || c >= width) continue;
                moved = mine![above * width + c] == 1 ||
                    mine[below * width + c] == 1 ||
                    (theirs != null && theirs[k * width + c] == 1);
              }
              if (moved) {
                expected[(k * 2 + 1 - p) * width + x] = average(
                    pixels[above * width + x], pixels[below * width + x]);
              }
            }
          }
          lumas[p] = now;
          bits[p] = mine;
          expect(f.picture!.buffer, expected, reason: 'field $n');
        }
      });
    }
  });

  group('the planes of the fields', () {
    // converts a field of the value [v] straight into the plane and commits
    void put(FieldOutput f, int parity, int v, {bool completed = true}) {
      final plane = f.beginField(_w, _rows, 8, _rows);
      plane.fillRange(0, plane.length, _gray(v));
      if (completed) {
        f.commitField(parity);
      } else {
        f.publishRawField(parity);
      }
    }

    test('an abandoned field changes nothing', () {
      // E0 O1 E2 O3 with O1 = O3, then E4 starts and never completes
      FieldOutput run(bool interrupted) {
        final f = FieldOutput()..mode = Deinterlace.adaptive;
        put(f, 0, 10);
        put(f, 1, 20);
        put(f, 0, 30);
        put(f, 1, 20);
        if (interrupted) {
          f.beginField(_w, _rows, 8, _rows).fillRange(0, _w * _rows, _gray(99));
        }
        return f;
      }
      final control = run(false), f = run(true);
      expect(f.picture!.buffer, control.picture!.buffer);
      expect(f.picture!.buffer, control.picture!.buffer);
      // the next completed field compares with the planes that were kept
      put(f, 0, 30);
      put(control, 0, 30);
      expect(f.picture!.buffer, control.picture!.buffer);
      expect(_column(f.picture!)[1], _gray(20));
    });

    test('the picture is read lazily and its fields stay in the planes', () {
      final f = FieldOutput()..mode = Deinterlace.bob;
      put(f, 0, 100);
      put(f, 1, 200);
      final image = f.picture!;
      expect(identical(f.picture, image), isTrue);
      put(f, 0, 50);
      expect(_column(f.picture!)[0], _gray(50));
      // the field of the other parity is still in the planes
      f.mode = Deinterlace.weave;
      expect(_column(f.picture!)[1], _gray(200));
    });

    test('a field that did not complete is raw only', () {
      final f = FieldOutput()..mode = Deinterlace.bob;
      put(f, 0, 100);
      put(f, 1, 200, completed: false);
      expect(_column(f.picture!)[1], _gray(100));
      // the raw rows have the field that did not complete
      f.mode = Deinterlace.weave;
      expect(_column(f.picture!)[1], _gray(200));
    });

    test('the state is the woven rows in the legacy layout', () {
      final f = FieldOutput();
      put(f, 0, 1);
      put(f, 1, 2);
      // the layout of the states of the earlier versions, written by hand: the
      // size, then the bytes of the full-height picture
      final woven = Uint32List(_w * _rows * 2);
      for (var y = 0; y < _rows * 2; y++) {
        woven.fillRange(y * _w, (y + 1) * _w, _gray(y.isEven ? 1 : 2));
      }
      final legacy = StateWriter('t', 1, 0)
        ..ints([_w, _rows * 2, 8, _rows])
        ..bytes(woven.buffer.asUint8List());
      final old = legacy.take();
      expect(_state(f), old);
      final loaded = FieldOutput()..loadState(StateReader(old, 't', 1, 0));
      expect(loaded.picture!.buffer, woven);
      expect(_state(loaded), old);
      final empty = StateWriter('t', 1, 0)..ints(const []);
      expect(_state(FieldOutput()), empty.take());
    });
  });

  group('a change of the shape', () {
    // commits a field of [w] x [rows] pixels, the pixel x of which is [v] or
    // [v](x) when it is a function
    void shape(FieldOutput f, int parity, int w, int rows, int Function(int) v,
        {int dw = 8, int? dh}) {
      final plane = f.beginField(w, rows, dw, dh ?? rows);
      for (var k = 0; k < rows; k++) {
        for (var x = 0; x < w; x++) {
          plane[k * w + x] = _gray(v(x));
        }
      }
      f.commitField(parity);
    }

    // three fields of one shape with a moving pixel, each one read
    List<List<int>> warm(FieldOutput f, int w, int rows) {
      final seen = <List<int>>[];
      for (var i = 0; i < 3; i++) {
        shape(f, i & 1, w, rows, (x) => x == i ? 200 : 40);
        seen.add(List.of(f.picture!.buffer));
      }
      return seen;
    }

    test('with the same number of mask words does not read the old masks', () {
      for (final (w1, r1, w2, r2) in [(8, 4, 4, 8), (5, 4, 3, 8), (6, 2, 12, 1)]) {
        final f = FieldOutput()..mode = Deinterlace.adaptive;
        warm(f, w1, r1);
        final second = warm(f, w2, r2);
        final fresh = warm(FieldOutput()..mode = Deinterlace.adaptive, w2, r2);
        expect(second, fresh, reason: '${w1}x$r1 then ${w2}x$r2');
      }
    });

    test('does not keep a motion bit at the edge of a narrower row', () {
      FieldOutput run(bool first) {
        final f = FieldOutput()..mode = Deinterlace.adaptive;
        if (first) {
          shape(f, 0, 4, 1, (x) => 16);
          shape(f, 1, 4, 1, (x) => 80);
          shape(f, 0, 4, 1, (x) => x == 3 ? 100 : 16);
          f.picture;
        }
        shape(f, 0, 3, 1, (x) => 16);
        shape(f, 1, 3, 1, (x) => 80);
        shape(f, 0, 3, 1, (x) => x == 0 ? 100 : 16);
        return f;
      }
      final a = run(true).picture!.buffer, b = run(false).picture!.buffer;
      expect(a, b);
      expect(b[3 + 2], _gray(80));
    });

    test('of a state load does not reuse the picture of another size', () {
      for (final mode in [Deinterlace.bob, Deinterlace.adaptive]) {
        for (final (w1, r1, w2, r2) in [(4, 1, 8, 2), (8, 2, 4, 1)]) {
          final small = FieldOutput()..mode = mode;
          shape(small, 0, w2, r2, (x) => 30);
          shape(small, 1, w2, r2, (x) => 90);
          final saved = _state(small);
          final f = FieldOutput()..mode = mode;
          warm(f, w1, r1);
          f.loadState(StateReader(saved, 't', 1, 0));
          shape(f, 0, w2, r2, (x) => 30);
          shape(f, 1, w2, r2, (x) => 90);
          shape(f, 0, w2, r2, (x) => 30);
          final fresh = FieldOutput()..mode = mode;
          shape(fresh, 0, w2, r2, (x) => 30);
          shape(fresh, 1, w2, r2, (x) => 90);
          shape(fresh, 0, w2, r2, (x) => 30);
          final got = f.picture!;
          expect([got.width, got.height], [w2, r2 * 2]);
          expect(got.buffer, fresh.picture!.buffer);
        }
      }
    });

    test('of the display size only gives a picture of that size', () {
      for (final mode in [Deinterlace.bob, Deinterlace.adaptive]) {
        final f = FieldOutput()..mode = mode;
        shape(f, 0, 4, 2, (x) => 10);
        shape(f, 1, 4, 2, (x) => 20);
        expect(f.picture!.displayWidth, 8);
        shape(f, 0, 4, 2, (x) => 10, dw: 6, dh: 3);
        final p = f.picture!;
        expect([p.displayWidth, p.displayHeight], [6, 3]);
      }
    });
  });

  group('a change of the mode', () {
    void put(FieldOutput f, int parity, int v) {
      final plane = f.beginField(_w, _rows, 8, _rows);
      plane.fillRange(0, plane.length, _gray(v));
    }

    test('comes at once between fields, and when the field under way ends', () {
      final f = FieldOutput();
      put(f, 0, 100);
      f.commitField(0);
      put(f, 1, 200);
      f.commitField(1);
      f.mode = Deinterlace.bob;
      expect(f.mode, Deinterlace.bob);
      // a field under way is made by the mode that it began with
      put(f, 0, 50);
      f.mode = Deinterlace.weave;
      f.commitField(0);
      expect(f.mode, Deinterlace.weave);
      // the weave shows the rows as they are
      expect(_column(f.picture!)[0], _gray(50));
      expect(_column(f.picture!)[1], _gray(200));
      // a discarded field takes the mode too
      put(f, 1, 60);
      f.mode = Deinterlace.adaptive;
      f.discardField();
      put(f, 0, 70);
      f.commitField(0);
      put(f, 1, 80);
      f.commitField(1);
      final filtered = Uint32List.fromList(f.picture!.buffer);
      f.mode = Deinterlace.weave;
      expect(f.picture!.buffer, isNot(filtered));
    });

    test('given while a field is made does not change the field', () {
      FieldOutput run(bool change) {
        final f = FieldOutput()..mode = Deinterlace.bob;
        put(f, 0, 100);
        f.commitField(0);
        put(f, 1, 200);
        if (change) f.mode = Deinterlace.weave;
        f.commitField(1);
        if (change) f.mode = Deinterlace.bob;
        return f;
      }
      // the same rows, whichever way they are shown
      final changed = run(true), kept = run(false);
      changed.mode = kept.mode = Deinterlace.weave;
      expect(changed.picture!.buffer, kept.picture!.buffer);
    });
  });

  group('the progressive picture', () {
    test('the surface is the same list while its shape stays', () {
      final f = FieldOutput();
      final a = f.beginPicture(8, 4, 8, 4);
      expect(a.length, 32);
      expect(identical(f.beginPicture(8, 4, 8, 4), a), isTrue);
      expect(identical(f.beginPicture(8, 6, 8, 6), a), isFalse);
      expect(f.hasImage, isFalse);
    });

    test('a commit shows the surface, the same object while nothing changes',
        () {
      final f = FieldOutput()..mode = Deinterlace.bob;
      final surface = f.beginPicture(8, 4, 8, 4);
      surface.fillRange(0, 32, _gray(9));
      f.commitPicture();
      final shown = f.picture!;
      expect(identical(shown.buffer, surface), isTrue);
      expect(f.hasFields, isFalse);
      f.beginPicture(8, 4, 8, 4);
      f.commitPicture();
      expect(identical(f.picture, shown), isTrue);
      // the display size follows the surface at once
      f.beginPicture(8, 4, 4, 4);
      f.commitPicture();
      expect(f.picture!.displayWidth, 4);
      expect(identical(f.picture!.buffer, surface), isTrue);
    });

    test('a progressive picture saves the empty sentinel', () {
      final f = FieldOutput();
      f.beginPicture(8, 4, 8, 4);
      f.commitPicture();
      expect(_state(f), _state(FieldOutput()));
    });

    test('a published picture is shown by reference and fields replace it',
        () {
      final f = FieldOutput();
      final image = ImageBuffer(8, 4, Uint32List(32));
      f.publishPicture(image);
      expect(identical(f.picture, image), isTrue);
      f.writeField(_field((y) => _gray(y)), 0);
      expect(identical(f.picture, image), isFalse);
      expect(f.hasFields, isTrue);
      f.publishPicture(image);
      expect(identical(f.picture, image), isTrue);
      expect(f.hasFields, isFalse);
    });

    test('the allocate hook makes the surface', () {
      var made = 0;
      final out = createFieldOutput(allocate: (n) {
        made++;
        return Uint32List(n);
      });
      out.producer.beginPicture(8, 4, 8, 4);
      out.producer.beginPicture(8, 4, 8, 4);
      expect(made, 1);
    });
  });

  group('the carry over of rows and the drop of fields', () {
    test('carryOverRows gives the open field the rows of the latest field',
        () {
      final f = FieldOutput();
      expect(f.carryOverRows(0), isFalse);
      f.writeField(_field((y) => _gray(10 + y)), 0);
      // no field is open
      expect(f.carryOverRows(0), isFalse);
      final stage = f.beginField(_w, _rows, 8, _rows);
      stage.fillRange(0, stage.length, 0);
      expect(f.carryOverRows(2), isTrue);
      expect(stage.sublist(0, 2 * _w).every((v) => v == 0), isTrue);
      expect(stage[2 * _w], _gray(12));
      // another shape is left alone
      f.beginField(_w, _rows + 1, 8, _rows + 1);
      expect(f.carryOverRows(0), isFalse);
    });

    test('dropFields keeps the progressive picture and forgets the fields',
        () {
      final f = FieldOutput();
      final image = ImageBuffer(8, 4, Uint32List(32));
      f.publishPicture(image);
      f.dropFields();
      expect(identical(f.picture, image), isTrue);
      f.writeField(_field((y) => _gray(y)), 0);
      expect(f.hasFields, isTrue);
      f.dropFields();
      expect(f.hasFields, isFalse);
      expect(f.picture, isNull);
    });
  });
}
