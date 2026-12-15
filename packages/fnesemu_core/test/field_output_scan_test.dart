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
        final saved = Uint32List.fromList(direct.rawPixels);
        final expectRaw = Uint32List.fromList(plane.image!.buffer);
        final f4 = _field(1, 4);
        for (var k = 0; k < 2; k++) {
          expectRaw.setRange((k * 2 + 1) * _w, (k * 2 + 2) * _w, f4, k * _w);
        }
        expect(saved, expectRaw);
        // the read left the open scan alone
        final t = direct.rawPixels;
        expect(t, expectRaw);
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
          expect(direct.rawPixels, plane.image!.buffer, reason: 'raw $n');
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
          expect(direct.rawPixels, plane.image!.buffer, reason: 'raw $n');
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
      // the raw picture, and so a save, still has every byte
      final raw = a.producer.rawPixels;
      expect(raw, b.producer.image!.buffer);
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
      final raw = a.producer.rawPixels;
      final f4 = _field(1, 4);
      for (var k = 0; k < 2; k++) {
        expect(raw.sublist((k * 2 + 1) * _w, (k * 2 + 2) * _w),
            f4.sublist(k * _w, (k + 1) * _w));
      }
      expect(a.producer.picture!.buffer, raw);
    });
  }
}
