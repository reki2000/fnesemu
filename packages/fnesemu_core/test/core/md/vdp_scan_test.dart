@TestOn('vm')
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/md/vdp.dart';
import 'package:fnesemu_core/src/core/md/vdp_renderer.dart';
import 'package:fnesemu_core/src/field_output.dart';
import 'package:fnesemu_core/src/types.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

Uint8List _save(Vdp vdp) {
  final w = StateWriter('md-vdp', 1, 0);
  vdp.saveState(w);
  return w.take();
}

void _load(Vdp vdp, Uint8List state) {
  final r = StateReader(state, 'md-vdp', 1, 0);
  vdp.loadState(r);
}

void _ctrl(Vdp vdp, int value) => vdp.write16(4, value);

// A display with random patterns, colors, scroll values and sprites; the same
// seed gives the same one.
Vdp _vdp(int seed, FieldProducer video) {
  final rnd = Random(seed);
  final vdp = Vdp(video: video);
  vdp.reset();
  for (var i = 0; i < vdp.vram.length; i++) {
    vdp.vram[i] = rnd.nextInt(256);
  }
  for (var i = 0; i < vdp.cram.length; i++) {
    vdp.cram[i] = rnd.nextInt(0x200);
  }
  for (var i = 0; i < vdp.vsram.length; i++) {
    vdp.vsram[i] = rnd.nextInt(0x400);
  }
  for (final (reg, value) in [
    (0, 0x04), (1, 0x44), (2, 0x30), (3, 0x2c), (4, 0x07), (5, 0x5c), //
    (7, 0x13), (11, 0x03), (12, 0x81), (13, 0x2f), (15, 0x02), (16, 0x11),
  ]) {
    _ctrl(vdp, 0x8000 | reg << 8 | value);
  }
  for (var i = 0; i < 12; i++) {
    final at = 0xb800 + i * 8;
    final y = 0x80 + rnd.nextInt(200), x = 0x80 + rnd.nextInt(300);
    vdp.vram.setAll(at, [
      y >> 8, y & 0xff, 0x05, i + 1 < 12 ? i + 1 : 0, //
      rnd.nextInt(256), rnd.nextInt(256), x >> 8, x & 0xff
    ]);
  }
  vdp.vCounter = 4;
  return vdp;
}

// the lines of the frames; the line that signals the z80 is skipped
void _lines(Vdp vdp, int n) {
  for (var i = 0; i < n; i++) {
    if (vdp.vCounter == 226) vdp.vCounter = 260;
    vdp.renderLine();
  }
}

void main() {
  for (final seed in List.generate(8, (i) => i)) {
    test('a filtered output saves the bytes of the woven one, seed $seed', () {
      final rnd = Random(seed + 100);
      final out = [for (var i = 0; i < 3; i++) createFieldOutput(fill: 0)];
      // [0] the woven reference, [1] changes its mode, [2] receives states
      final a = _vdp(seed, out[0].producer);
      final b = _vdp(seed, out[1].producer);
      var c = _vdp(seed, out[2].producer);
      out[2].config.mode = Deinterlace.bob;
      var weaveB = true, weaveC = false;
      for (var step = 0; step < 90; step++) {
        final r = rnd.nextInt(100);
        if (r < 12) {
          // the display mode: width and interlace
          final h40 = rnd.nextBool() ? 0x81 : 0x00;
          final im = rnd.nextInt(4) << 1;
          for (final v in [a, b, c]) {
            _ctrl(v, 0x8c00 | h40 | im);
          }
        } else if (r < 20) {
          // between two fields, so that the mode is the one that shows at
          // once
          while (a.vCounter != 0) {
            for (final v in [a, b, c]) {
              _lines(v, 1);
            }
          }
          final modeB = Deinterlace.values[rnd.nextInt(3)];
          final modeC = Deinterlace.values[rnd.nextInt(3)];
          out[1].config.mode = modeB;
          out[2].config.mode = modeC;
          weaveB = modeB == Deinterlace.weave;
          weaveC = modeC == Deinterlace.weave;
        } else if (r < 25) {
          final on = rnd.nextBool() ? 0x44 : 0x04;
          for (final v in [a, b, c]) {
            _ctrl(v, 0x8100 | on);
          }
        } else if (r < 30) {
          final track = rnd.nextInt(3) == 0;
          for (final v in [a, b, c]) {
            v.trackOpacity = track;
          }
        } else if (r < 36) {
          // a state goes into the running third one, in its mode
          _load(c, _save(a));
        } else if (r < 40) {
          // and into the second one
          _load(b, _save(a));
        }
        final n = 1 + rnd.nextInt(70);
        _lines(a, n);
        _lines(b, n);
        _lines(c, n);
        final expected = _save(a);
        // the state holds what is shown, which is the picture as it is in the
        // weave mode; the rows that the other modes keep come back with it
        if (weaveB) expect(_save(b), expected, reason: 'b at $step');
        if (weaveC) expect(_save(c), expected, reason: 'c at $step');
        // a progressive output is shown as it is, in every mode
        if (!a.interlacedOutput) {
          expect(b.imageBuffer.buffer, a.imageBuffer.buffer,
              reason: 'b shown at $step');
          expect(c.imageBuffer.buffer, a.imageBuffer.buffer,
              reason: 'c shown at $step');
        }
      }
    });
  }

  // the rows of the parity [p] of the logical picture, as a packed field
  ImageBuffer rowsOf(Vdp v, FieldProducer out, int p) {
    final raw = v.imageBuffer;
    final w = raw.width, rows = raw.height ~/ 2;
    final field = Uint32List(w * rows);
    final all = raw.buffer;
    for (var k = 0; k < rows; k++) {
      field.setRange(k * w, (k + 1) * w, all, (k * 2 + p) * w);
    }
    return ImageBuffer(w, rows, field, displayWidth_: 320, displayHeight: 224);
  }

  // one frame ends after row 223 of its field
  void toRow(Vdp v, int row) {
    while (v.vCounter - 2 != row) {
      _lines(v, 1);
    }
  }

  // a display in the mode [mode] of the interlace (reg 12 bits 1 and 2)
  Vdp inMode(int seed, FieldProducer out, int mode, {bool h40 = true}) {
    final v = _vdp(seed, out);
    _ctrl(v, 0x8100 | 0x44);
    _ctrl(v, 0x8c00 | (h40 ? 0x81 : 0) | mode << 1);
    _lines(v, 262 * 3 + 20);
    return v;
  }

  for (final mode in Deinterlace.values) {
    test('the interlace mode 1 is a progressive picture of 224 rows, $mode',
        () {
      final out = createFieldOutput(fill: 0);
      out.config.mode = mode;
      final v = inMode(5, out.producer, 1);
      final plain = inMode(5, createFieldOutput(fill: 0).producer, 0);
      for (var n = 0; n < 4; n++) {
        _lines(v, 262);
        _lines(plain, 262);
        final shown = v.imageBuffer;
        expect((shown.width, shown.height), (320, 224), reason: 'field $n');
        expect(shown.displayHeight, 224);
        // the same lines as the mode 0, whatever the field
        expect(shown.buffer.sublist(0, 320 * 224),
            plain.imageBuffer.buffer.sublist(0, 320 * 224),
            reason: 'field $n');
      }
    });

    test('a field boundary between the modes 1 and 3 changes the shape, $mode',
        () {
      final out = createFieldOutput(fill: 0);
      out.config.mode = mode;
      final v = inMode(6, out.producer, 1);
      // the same display, shown as it is, and the display of the mode 0
      final twinOut = createFieldOutput(fill: 0);
      final twin = inMode(6, twinOut.producer, 1);
      final plain = inMode(6, createFieldOutput(fill: 0).producer, 0);
      // the writes come when row 223 is done, between two fields, and the
      // first field after each one is the picture
      void nextField(List<Vdp> all) {
        for (final d in all) {
          toRow(d, 0);
          toRow(d, 223);
        }
      }

      nextField([v, twin, plain]);
      expect(v.imageBuffer.height, 224);
      for (final d in [v, twin]) {
        _ctrl(d, 0x8c00 | 0x81 | 3 << 1);
      }
      nextField([v, twin]);
      expect(v.imageBuffer.height, 448);
      // the field is the first of a new picture, with no history
      final parity = v.oddFrame ? 1 : 0;
      final ref = FieldOutput(fill: 0);
      ref.mode = mode;
      ref.writeField(rowsOf(twin, twinOut.producer, parity), parity);
      expect(v.imageBuffer.buffer.sublist(0, 320 * 448),
          ref.picture!.buffer.sublist(0, 320 * 448));

      for (final d in [v, twin]) {
        _ctrl(d, 0x8c00 | 0x81 | 1 << 1);
      }
      nextField([v, twin, plain]);
      expect(v.imageBuffer.height, 224);
      // the lines of the mode 0, shown as they are
      expect(v.imageBuffer.buffer.sublist(0, 320 * 224),
          plain.imageBuffer.buffer.sublist(0, 320 * 224));
    });
  }

  group('a state of the mode 1 from before it was progressive', () {
    // the state that an earlier version saved: the mode 1 at the double
    // height, with the rest of the allocation as it was. The picture of a
    // display of the mode 3 is that, and the register says the mode 1.
    Uint8List legacy(bool h40, {bool opacity = false}) {
      final v = inMode(7, createFieldOutput(fill: 0).producer, 3, h40: h40);
      if (opacity) {
        v.trackOpacity = true;
        v.opaque.fillRange(0, v.opaque.length, 1);
      }
      v.interlaceMode = 1;
      return _save(v);
    }

    for (final (h40, opacity) in [(true, false), (false, false), (false, true)]) {
      test('is shown as saved and saved again as it is, h40 $h40 '
          'opacity $opacity', () {
        final state = legacy(h40, opacity: opacity);
        final out = createFieldOutput(fill: 0);
        final v = _vdp(1, out.producer);
        _load(v, state);
        expect(v.imageBuffer.height, 448);
        expect(_save(v), state);
        if (opacity) return;
        // a field that is not whole does not replace it: one that starts
        // below its first row, or is cut by a save
        _lines(v, 100);
        expect(v.imageBuffer.height, 448);
        final resumed = _vdp(1, createFieldOutput(fill: 0).producer);
        _load(resumed, _save(v));
        expect(resumed.imageBuffer.height, 448);
        // the first complete field from its first row does
        _lines(v, 262 * 2);
        expect(v.imageBuffer.height, 224);
        _lines(resumed, 262 * 2);
        expect(resumed.imageBuffer.height, 224);
      });
    }

    // the picture shown: its width, its height and its rows [width] apart
    List<int> shown(Vdp v) {
      final p = v.imageBuffer;
      return [p.width, p.height, ...p.buffer.sublist(0, p.width * p.height)];
    }

    // a write of another mode or width ends the picture of the state, one of
    // the same geometry keeps it; a state saved after it comes back as shown
    for (final (value, keeps) in [
      (0x8c81, false), // the mode 0
      (0x8c02, false), // the mode 1 at the width of 256
      (0x8c83, true), // the mode 1 as it was saved
    ]) {
      test('a write of ${value.toRadixString(16)} is saved with the picture '
          'that it shows', () {
        final v = _vdp(1, createFieldOutput(fill: 0).producer);
        _load(v, legacy(true));
        _ctrl(v, value);
        expect(v.imageBuffer.height, keeps ? 448 : 224);
        _lines(v, 10);
        final resumed = _vdp(1, createFieldOutput(fill: 0).producer);
        _load(resumed, _save(v));
        expect(shown(resumed), shown(v));
        expect(_save(resumed), _save(v));
        // and runs on as the display that was saved, a frame at a time
        for (var n = 0; n < 3; n++) {
          _lines(v, 228);
          _lines(resumed, 228);
          expect(shown(resumed), shown(v), reason: 'frame $n');
        }
        expect(v.imageBuffer.height, 224);
      });
    }
  });

  for (final mode in [Deinterlace.bob, Deinterlace.adaptive]) {
    for (final (from, to) in [(0x8c02, 0x8c06), (0x8c06, 0x8c02)]) {
      test('a switch of the interlace mode $from to $to in a field, $mode',
          () {
        final out = createFieldOutput(fill: 0);
        out.config.mode = mode;
        final v = _vdp(3, out.producer);
        // the same display, shown as it is
        final twinOut = createFieldOutput(fill: 0);
        final twin = _vdp(3, twinOut.producer);
        for (final d in [v, twin]) {
          _ctrl(d, 0x8100 | 0x44);
          _ctrl(d, from);
          _lines(d, 262 * 3 + 20);
          toRow(d, 223);
          _lines(d, 1);
          // the field is written up to row 112, the mode changes, the rest
          // of the field goes on
          toRow(d, 112);
          _ctrl(d, to);
          toRow(d, 223);
        }
        final w = v.width, h = v.outputHeight;
        // it is raw: no row of it is filtered, no history of before is used
        expect(v.imageBuffer.buffer.sublist(0, w * h),
            twin.imageBuffer.buffer.sublist(0, w * h));
        if (to == 0x8c02) {
          // mode 1 is a progressive picture: the fields after the switch are
          // shown as they are, in every mode, at 224 rows
          for (var n = 0; n < 3; n++) {
            for (final d in [v, twin]) {
              toRow(d, 0);
              toRow(d, 223);
            }
            expect(v.imageBuffer.height, 224, reason: 'field $n');
            expect(v.imageBuffer.buffer.sublist(0, w * 224),
                twin.imageBuffer.buffer.sublist(0, w * 224),
                reason: 'field $n');
          }
          return;
        }
        // the fields after it are filtered as the plain fields are
        final ref = FieldOutput(fill: 0);
        ref.mode = mode;
        var parity = v.oddFrame ? 1 : 0;
        // the field before the next one: its rows are raw
        ref.writeField(rowsOf(v, out.producer, parity), parity, completed: false);
        for (var n = 0; n < 3; n++) {
          toRow(v, 0);
          parity = v.oddFrame ? 1 : 0;
          toRow(v, 223);
          ref.writeField(rowsOf(v, out.producer, parity), parity);
          expect(v.imageBuffer.buffer.sublist(0, w * h),
              ref.picture!.buffer.sublist(0, w * h),
              reason: 'field $n');
        }
      });
    }

    test('a write that keeps the interlace mode changes nothing, $mode', () {
      final a = createFieldOutput(fill: 0), b = createFieldOutput(fill: 0);
      a.config.mode = mode;
      b.config.mode = mode;
      final x = _vdp(4, a.producer), y = _vdp(4, b.producer);
      for (final v in [x, y]) {
        _ctrl(v, 0x8100 | 0x44);
        _ctrl(v, 0x8c06);
        _lines(v, 262 * 3 + 20);
        toRow(v, 112);
      }
      _ctrl(x, 0x8c06); // the same value
      _ctrl(x, 0x8c06);
      toRow(x, 223);
      toRow(y, 223);
      expect(_save(x), _save(y));
    });
  }
}
