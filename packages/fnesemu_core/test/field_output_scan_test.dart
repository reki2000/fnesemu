import 'dart:typed_data';

import 'package:fnesemu_core/src/field_output.dart';
import 'package:fnesemu_core/src/types.dart';
import 'package:test/test.dart';

const _w = 6, _h = 8, _rows = 4;

// the rows of a field: a value for each parity and field number
Uint32List _field(int parity, int n) => Uint32List(_w * _rows)
  ..setAll(0, List.generate(_w * _rows,
      (i) => 0xff000000 | (parity * 0x400000 + n * 0x10000 + (i ~/ _w) * 0x300 + i % _w * 7 + n)));

// a field written the way a scanline writer does, [rows] rows of it
void _scan(FieldProducer p, int parity, int n, int rows, {bool end = true}) {
  final t = p.beginScan(interlaced: true, parity: parity);
  final f = _field(parity, n);
  for (var k = 0; k < rows; k++) {
    t.buffer.setRange(t.offset + k * t.stride, t.offset + k * t.stride + _w, f, k * _w);
    p.scanRows(k + 1);
  }
  if (end) p.endScan();
}

void _legacy(FieldProducer p, int parity, int n) =>
    p.writeField(ImageBuffer(_w, _rows, _field(parity, n), displayWidth_: 4, displayHeight: 3), parity);

void main() {
  for (final from in Deinterlace.values) {
    for (final to in Deinterlace.values) {
      test('a mode change in mid-field, $from to $to, with a save and two fields',
          () {
        final a = createFieldOutput(fill: 0);
        final b = createFieldOutput(fill: 0);
        final direct = a.producer, plane = b.producer;
        a.config.mode = from;
        b.config.mode = from;
        direct.configureRaw(_w, _h, 4, 3);
        // the fields of distinct parities, no read of the picture yet
        _scan(direct, 0, 1, _rows);
        _legacy(plane, 0, 1);
        _scan(direct, 1, 2, _rows);
        _legacy(plane, 1, 2);
        _scan(direct, 0, 3, _rows);
        _legacy(plane, 0, 3);
        // a field of the other parity, saved in the middle, with the mode
        // changed
        _scan(direct, 1, 4, 2, end: false);
        a.config.mode = to;
        // a read of the picture leaves the open scan alone
        direct.picture;
        direct.abandonScan();
        // the rest of the field is resumed in the same mode as it started
        a.config.mode = from;
        _scan(direct, 1, 4, _rows);
        _legacy(plane, 1, 4);
        a.config.mode = to;
        b.config.mode = to;
        for (var n = 5; n < 7; n++) {
          _scan(direct, n.isEven ? 0 : 1, n, _rows);
          _legacy(plane, n.isEven ? 0 : 1, n);
          expect(direct.picture!.buffer, plane.picture!.buffer,
              reason: 'shown $n');
        }
      });
    }
  }

  for (final from in Deinterlace.values) {
    for (final to in Deinterlace.values) {
      test('a mode change at row two finishes the same target, $from to $to',
          () {
        final a = createFieldOutput(fill: 0);
        final b = createFieldOutput(fill: 0);
        final direct = a.producer, plane = b.producer;
        a.config.mode = from;
        b.config.mode = from;
        direct.configureRaw(_w, _h, 4, 3);
        for (var n = 1; n < 4; n++) {
          _scan(direct, n % 2, n, _rows);
          _legacy(plane, n % 2, n);
        }
        // the field is started in [from], the mode changes at row two, and
        // the writes go on into the target that was given
        final t = direct.beginScan(interlaced: true, parity: 0);
        final f = _field(0, 4);
        for (var k = 0; k < _rows; k++) {
          if (k == 2) a.config.mode = to;
          t.buffer.setRange(
              t.offset + k * t.stride, t.offset + k * t.stride + _w, f, k * _w);
          direct.scanRows(k + 1);
        }
        direct.endScan();
        b.config.mode = to; // as if it had come before the field
        _legacy(plane, 0, 4);
        for (var n = 4; n < 7; n++) {
          if (n > 4) {
            _scan(direct, n % 2, n, _rows);
            _legacy(plane, n % 2, n);
          }
          expect(direct.picture!.buffer, plane.picture!.buffer,
              reason: 'shown $n');
        }
      });
    }
  }

  for (final mode in [Deinterlace.bob, Deinterlace.adaptive]) {
    test('the planes own the pixels in $mode: the weave is not refreshed', () {
      final a = createFieldOutput(fill: 0);
      final b = createFieldOutput(fill: 0);
      a.config.mode = mode;
      b.config.mode = mode;
      final original = a.producer.configureRaw(_w, _h, 4, 3);
      for (var n = 1; n < 7; n++) {
        _scan(a.producer, n % 2, n, _rows);
        _legacy(b.producer, n % 2, n);
        // geometry and the picture are known without the weave
        expect(original.every((v) => v == 0), isTrue, reason: 'field $n');
        a.producer.picture;
      }
      // the weave, which a change to the weave mode shows, has every byte, in
      // the list that was given first
      a.config.mode = Deinterlace.weave;
      b.config.mode = Deinterlace.weave;
      final raw = a.producer.picture!.buffer;
      expect(raw, b.producer.picture!.buffer);
      expect(identical(raw, original), isTrue);
    });
  }

  for (final mode in Deinterlace.values) {
    test('an abandoned scan drops the shown picture and the history, $mode',
        () {
      final a = createFieldOutput(fill: 0);
      a.config.mode = mode;
      a.producer.configureRaw(_w, _h, 4, 3);
      _scan(a.producer, 0, 1, _rows);
      _scan(a.producer, 1, 2, _rows);
      _scan(a.producer, 0, 3, _rows);
      a.producer.picture; // shown, with its history
      _scan(a.producer, 1, 4, 2, end: false);
      a.producer.abandonScan();
      // the rows that were written stay, and nothing of the filter does
      final raw = Uint32List.fromList(a.producer.picture!.buffer);
      final f4 = _field(1, 4);
      for (var k = 0; k < 2; k++) {
        expect(raw.sublist((k * 2 + 1) * _w, (k * 2 + 2) * _w),
            f4.sublist(k * _w, (k + 1) * _w));
      }
      // what is shown is those rows
      a.config.mode = Deinterlace.weave;
      expect(a.producer.picture!.buffer, raw);
    });
  }

  group('progressive rows', () {
    // field rows 0 and 1 are progressive, 2 is of the field, 3 progressive
    const progressive = [true, true, false, true];

    void field(FieldProducer p, int parity, int n,
        {List<bool> pattern = progressive, int first = 0}) {
      final t = p.beginScan(interlaced: true, parity: parity, firstRow: first);
      final f = _field(parity, n);
      for (var k = first; k < _rows; k++) {
        t.buffer.setRange(
            t.offset + k * t.stride, t.offset + k * t.stride + _w, f, k * _w);
        if (pattern[k]) p.progressiveRow(k);
        p.scanRows(k + 1);
      }
      p.endScan();
    }

    List<int> row(ImageBuffer b, int r) =>
        b.buffer.sublist(r * _w, (r + 1) * _w);

    for (final mode in Deinterlace.values) {
      for (final parity in [0, 1]) {
        test('are the same in both rows and not filtered, ${mode.name} '
            'parity $parity', () {
          final o = createFieldOutput(fill: 0);
          o.config.mode = mode;
          final p = o.producer;
          p.configureRaw(_w, _h, 4, 3);
          for (var n = 1; n <= 5; n++) {
            field(p, (n + parity) & 1, n);
          }
          final shown = p.picture!;
          final last = (5 + parity) & 1;
          final f = _field(last, 5);
          for (var k = 0; k < _rows; k++) {
            expect(row(shown, k * 2 + last), f.sublist(k * _w, (k + 1) * _w),
                reason: 'row $k');
            if (progressive[k]) {
              expect(row(shown, k * 2 + 1 - last),
                  f.sublist(k * _w, (k + 1) * _w),
                  reason: 'progressive row $k');
            }
          }
          if (mode != Deinterlace.weave) {
            // the row of the other field beside a progressive row is the row
            // of the field
            final edge = last == 0 ? 2 * 2 + 1 : 2 * 2;
            expect(row(shown, edge), row(shown, 2 * 2 + last),
                reason: 'edge of the field row');
          }
        });
      }
    }

    test('a new pattern drops the history of the adaptive filter', () {
      final o = createFieldOutput(fill: 0);
      o.config.mode = Deinterlace.adaptive;
      final p = o.producer;
      p.configureRaw(_w, _h, 4, 3);
      for (var n = 1; n <= 4; n++) {
        field(p, n & 1, n);
      }
      final a = Uint32List.fromList(p.picture!.buffer);
      field(p, 1, 5, pattern: const [false, false, false, false]);
      final b = p.picture!;
      // the fields of the pattern before were no history for this one: the
      // result is that of a field with none
      final reference = createFieldOutput(fill: 0);
      reference.config.mode = Deinterlace.adaptive;
      reference.producer.configureRaw(_w, _h, 4, 3);
      field(reference.producer, 1, 5, pattern: const [false, false, false, false]);
      expect(a, isNot(equals(b.buffer)));
      expect(b.buffer, equals(reference.producer.picture!.buffer));
    });

    test('a moving pattern leaves no mark of the patterns before it', () {
      const red = 0xff0000ff, black = 0xff000000;
      final o = createFieldOutput(fill: black);
      o.config.mode = Deinterlace.bob;
      final p = o.producer;
      p.configureRaw(_w, _h, 4, 3);
      // the line 2 is red; the rows 0 to 2 are progressive in three fields,
      // and then only the row 0
      void red2(int parity, List<bool> pattern) {
        final t = p.beginScan(interlaced: true, parity: parity);
        for (var k = 0; k < _rows; k++) {
          final color = k == 2 ? red : black;
          for (var x = 0; x < _w; x++) {
            t.buffer[t.offset + k * t.stride + x] = color;
          }
          if (pattern[k]) p.progressiveRow(k);
          p.scanRows(k + 1);
        }
        p.endScan();
      }

      for (var n = 0; n < 3; n++) {
        red2(n & 1, const [true, true, true, false]);
      }
      for (var n = 3; n < 9; n++) {
        red2(n & 1, const [true, false, false, false]);
        final last = n & 1;
        final shown = p.picture!;
        expect(shown.buffer[(2 * 2 + last) * _w], red);
        // between the red row and the black row of the field
        expect(shown.buffer[(2 * 2 + 1 - last) * _w], 0xff000080,
            reason: 'field $n');
      }
    });

    test('a field that ends before its last line is not a field of the filter',
        () {
      for (final mode in Deinterlace.values) {
        final o = createFieldOutput(fill: 0);
        o.config.mode = mode;
        final p = o.producer;
        p.configureRaw(_w, _h, 4, 3);
        for (var n = 1; n <= 4; n++) {
          _scan(p, n & 1, n, _rows);
        }
        _scan(p, 1, 5, 2);
        final raw = Uint32List.fromList(p.picture!.buffer);
        final f5 = _field(1, 5);
        for (var k = 0; k < 2; k++) {
          expect(raw.sublist((k * 2 + 1) * _w, (k * 2 + 2) * _w),
              f5.sublist(k * _w, (k + 1) * _w),
              reason: mode.name);
        }
        // the rows after it are those of the field before, as they were
        final f3 = _field(1, 3);
        for (var k = 2; k < _rows; k++) {
          expect(raw.sublist((k * 2 + 1) * _w, (k * 2 + 2) * _w),
              f3.sublist(k * _w, (k + 1) * _w),
              reason: mode.name);
        }
      }
    });
  });
}
