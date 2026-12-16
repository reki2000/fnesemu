import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/ss/vdp1.dart';
import 'package:fnesemu_core/src/core/ss/vdp2.dart';
import 'package:fnesemu_core/src/field_output.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

/// The picture as the renderer wrote it before it went through the output of
/// the fields: one list that a new shape replaces when a line is rendered, of
/// lines that show the back screen color of their logical row.
class _Legacy {
  int width = 320, height = 224;
  Uint32List buffer = Uint32List(320 * 224);
  // the picture of the double density that stays while the rows of the single
  // density interlace go aside, and where they go
  bool held = false, top = false;
  Uint32List aside = Uint32List(0);

  void reset() {
    width = 320;
    height = 224;
    buffer = Uint32List(320 * 224);
    held = false;
  }

  void load(Vdp2 vdp2, int w, int h, Uint32List pixels) {
    width = w;
    height = h;
    buffer = Uint32List.fromList(pixels);
    held = _heldShape(vdp2);
    top = false;
  }

  bool _heldShape(Vdp2 v) =>
      v.tvmd >> 6 & 3 == 1 && width == v.width && height == 2 * v.displayLines;

  static int _rgb555(int c) {
    final r = c & 31, g = (c >> 5) & 31, b = (c >> 10) & 31;
    return ((b << 3 | b >> 2) << 16) |
        ((g << 3 | g >> 2) << 8) |
        (r << 3 | r >> 2);
  }

  void _row(Vdp2 vdp2, Uint32List into, int y, int w) {
    final out = y * w;
    final color = vdp2.displayOn
        ? 0xff000000 | _rgb555(vdp2.vramData.getUint16(y * 2))
        : 0xff000000;
    into.fillRange(out, out + w, color);
  }

  void renderLine(Vdp2 vdp2, int y) {
    final w = vdp2.width, h = vdp2.height;
    if (!held && _heldShape(vdp2)) {
      held = true;
      top = false;
    }
    if (held) {
      if (_heldShape(vdp2)) {
        if (y >= h) return;
        if (y == 0) top = true;
        if (aside.length != w * h) aside = Uint32List(w * h);
        _row(vdp2, aside, y, w);
        if (y == h - 1) {
          if (top) {
            held = false;
            width = w;
            height = h;
            buffer = Uint32List.fromList(aside);
          }
          top = false;
        }
        return;
      }
      // the picture is made new, whatever its size
      held = false;
      top = false;
      width = w;
      height = h;
      buffer = Uint32List(w * h);
    }
    if (w != width || h != height) {
      width = w;
      height = h;
      buffer = Uint32List(w * h);
    }
    if (y >= h) return;
    _row(vdp2, buffer, y, w);
  }
}

Vdp2 _vdp2(Vdp1 vdp1, FieldProducer? video) => Vdp2(video: video)
  ..vdp1 = vdp1
  ..reset();

Uint8List _save(Vdp2 vdp2) {
  final w = StateWriter('t', 1, 0);
  vdp2.saveState(w);
  return w.take();
}

void _load(Vdp2 vdp2, Uint8List state) =>
    vdp2.loadState(StateReader(state, 't', 1, 0));

// a plain comparison: the matcher of lists is slow on pictures
bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Uint32List _tail(Uint8List state, int words) => Uint32List.sublistView(
    Uint8List.fromList(state.sublist(state.length - words * 4)));

void main() {
  // the back screen has a color for each line (BKTAU bit 15, at address 0),
  // so that a line shows which logical row it is
  void setup(Vdp2 vdp2, Uint16List colors) {
    for (var i = 0; i < colors.length; i++) {
      vdp2.vramData.setUint16(i * 2, colors[i]);
    }
    vdp2
      ..writeReg(0xac, 0x8000)
      ..writeReg(0xae, 0);
  }

  for (final seed in List.generate(5, (i) => i)) {
    test('the scanout writes the bytes of the plain buffer, seed $seed', () {
      final random = Random(seed);
      final vdp1 = Vdp1()..reset();
      final video = createFieldOutput(fill: 0);
      final video2 = createFieldOutput(fill: 0);
      final vdp2 = _vdp2(vdp1, video.producer);
      final second = _vdp2(vdp1, video2.producer);
      // always woven: its picture is the plain buffer
      final woven = _vdp2(vdp1, null);
      final all = [vdp2, second, woven];
      final ref = _Legacy();
      final colors = Uint16List.fromList(
          List.generate(512, (_) => random.nextInt(0x8000)));
      for (final v in all) {
        setup(v, colors);
      }
      var line = 0;
      var odd = false;
      // the picture is the plain buffer in the weave mode only
      var weave = true;

      for (var step = 0; step < 400; step++) {
        final r = random.nextInt(100);
        if (r < 5) {
          // display on or off, any vertical mode (single and double density
          // interlace included), resolution and width; 640 x 224 and
          // 320 x 448 have the same length
          final tvmd = (random.nextInt(8) == 0 ? 0 : 0x8000) |
              random.nextInt(4) << 6 |
              random.nextInt(3) << 4 |
              random.nextInt(8);
          for (final v in all) {
            v.writeReg(0x00, tvmd);
          }
        } else if (r < 8) {
          // between two fields, so that the mode shows at once
          while (line != 0) {
            if (line < vdp2.displayLines) {
              final y = vdp2.interlaced ? line * 2 + (odd ? 1 : 0) : line;
              ref.renderLine(vdp2, y);
              for (final v in all) {
                v.renderLine(y);
              }
            }
            if (++line >= Vdp2.scanlinesNtsc) {
              line = 0;
              odd = !odd;
            }
          }
          final mode = Deinterlace.values[random.nextInt(3)];
          video.config.mode = mode;
          video2.config.mode = mode;
          weave = mode == Deinterlace.weave;
        } else if (r < 10 && weave) {
          // a state goes into the second one, which then continues
          final state = _save(vdp2);
          expect(_same(_tail(state, ref.buffer.length), ref.buffer), isTrue,
              reason: 'step $step');
          expect(_same(state, _save(woven)), isTrue, reason: 'step $step');
          _load(second, state);
        } else if (r < 11 && weave) {
          // a state of the second one goes into the first one: a load into a
          // running core, in the mode that it has
          final state = _save(second);
          _load(vdp2, state);
          _load(woven, state);
          final shape = woven.imageBuffer;
          ref.load(vdp2, shape.width, shape.height,
              _tail(state, shape.width * shape.height));
        } else if (r < 12) {
          for (final v in all) {
            v.reset();
            setup(v, colors);
          }
          ref.reset();
          line = 0;
          odd = false;
        }
        // a few lines, as the core renders them
        for (var i = random.nextInt(200); i > 0; i--) {
          if (line < vdp2.displayLines) {
            final y = vdp2.interlaced ? line * 2 + (odd ? 1 : 0) : line;
            ref.renderLine(vdp2, y);
            for (final v in all) {
              v.renderLine(y);
            }
          }
          if (++line >= Vdp2.scanlinesNtsc) {
            line = 0;
            odd = !odd;
          }
        }
        if (weave) {
          expect(_same(video.producer.picture!.buffer, ref.buffer), isTrue,
              reason: 'step $step');
          expect(_same(video2.producer.picture!.buffer, ref.buffer), isTrue,
              reason: 'step $step');
          expect(
              _same(_tail(_save(vdp2), ref.buffer.length), ref.buffer), isTrue,
              reason: 'step $step');
        }
        final picture = woven.imageBuffer;
        expect([picture.width, picture.height], [ref.width, ref.height]);
        expect(_same(picture.buffer, ref.buffer), isTrue, reason: 'step $step');
      }
    });
  }

  test('a filtered field is shown when its last visible line is rendered', () {
    final vdp1 = Vdp1()..reset();
    final video = createFieldOutput(fill: 0);
    final vdp2 = _vdp2(vdp1, video.producer);
    final colors = Uint16List.fromList(List.generate(512, (i) => i * 64));
    setup(vdp2, colors);
    video.config.mode = Deinterlace.bob;
    vdp2.writeReg(0x00, 0x80c0); // display on, double density, 320 x 448
    for (var line = 0; line < 224; line++) {
      vdp2.renderLine(line * 2);
    }
    // the even field alone: the odd rows repeat or blend the even ones, and
    // the raw picture keeps zeros in them
    final picture = vdp2.imageBuffer;
    expect(picture.height, 448);
    expect(picture.buffer[320 * 447], picture.buffer[320 * 446]);
    expect(picture.buffer[320 * 446], isNot(0));
    video.config.mode = Deinterlace.weave;
    expect(video.producer.picture!.buffer[320 * 447], 0);
  });

  // The two densities differ in the shape of the picture: a switch in the
  // middle of a field makes a new picture, the rows that came before it are
  // gone, and the rest of the field is shown as it was written. Only a
  // complete field of double density is filtered.
  for (final toSingle in [true, false]) {
    test('a switch of the density in a field, '
        '${toSingle ? 'double to single' : 'single to double'}', () {
      final video = createFieldOutput(fill: 0);
      final vdp2 = _vdp2(Vdp1()..reset(), video.producer);
      final weave = createFieldOutput(fill: 0);
      final plain = _vdp2(Vdp1()..reset(), weave.producer);
      final both = [vdp2, plain];
      final colors = Uint16List.fromList(List.generate(512, (i) => i * 64));
      for (final v in both) {
        setup(v, colors);
      }
      video.config.mode = Deinterlace.bob;
      const double = 0x80c0, single = 0x8040;
      void density(int reg) {
        for (final v in both) {
          v.writeReg(0x00, reg);
        }
      }

      // the lines of a field of the density that the registers have
      void lines(int from, int to, {required bool dbl, int parity = 0}) {
        for (var line = from; line < to; line++) {
          for (final v in both) {
            v.renderLine(dbl ? line * 2 + parity : line);
          }
        }
      }

      bool raw() => _same(vdp2.imageBuffer.buffer, plain.imageBuffer.buffer);
      final first = toSingle ? double : single;
      final second = toSingle ? single : double;
      density(first);
      for (var i = 0; i < 3; i++) {
        lines(0, 224, dbl: toSingle, parity: i & 1);
      }
      expect(vdp2.imageBuffer.height, toSingle ? 448 : 224);
      final shownBefore = Uint32List.fromList(vdp2.imageBuffer.buffer);
      // the switch comes at line 100 of the field
      lines(0, 100, dbl: toSingle, parity: 1);
      density(second);
      lines(100, 224, dbl: !toSingle, parity: 1);
      final picture = vdp2.imageBuffer;
      if (toSingle) {
        // what was shown before is still shown, as it was
        expect(_same(picture.buffer, shownBefore), isTrue);
      } else {
        // shown as the independent instance shows it
        expect(raw(), isTrue);
      }
      if (toSingle) {
        // the picture of the double density stays until a field of the single
        // density that began at its first line is complete
        expect(picture.height, 448);
        expect(picture.buffer[300 * 320 + 7], isNot(0));
      } else {
        // a new picture: a row of the line 150 is of the new field, and one
        // of the line 50 is gone with the old picture
        expect(picture.height, 448);
        expect(picture.buffer[301 * 320 + 7], isNot(0));
        expect(picture.buffer[100 * 320 + 7], 0);
      }
      // the fields that follow: the single density is never filtered, and the
      // double density is once a field of it is complete
      lines(0, 224, dbl: !toSingle, parity: 0);
      if (toSingle) {
        expect(raw(), isTrue);
        expect(vdp2.imageBuffer.height, 224);
      } else {
        expect(raw(), isFalse);
        expect(vdp2.imageBuffer.height, 448);
      }
    });
  }

  for (final mode in Deinterlace.values) {
    for (final (reg, rows) in [(0x8040, 224), (0x8060, 256)]) {
      test('the single-density interlace is a picture of $rows rows, '
          'never filtered, $mode', () {
        final video = createFieldOutput(fill: 0);
        video.config.mode = mode;
        final vdp2 = _vdp2(Vdp1()..reset(), video.producer);
        final progressive = _vdp2(Vdp1()..reset(), createFieldOutput(fill: 0).producer);
        final colors = Uint16List.fromList(List.generate(512, (i) => i * 64));
        setup(vdp2, colors);
        setup(progressive, colors);
        vdp2.writeReg(0x00, reg);
        progressive.writeReg(0x00, reg & ~0xc0);
        for (var n = 0; n < 4; n++) {
          // the guest sees the parity change; the lines are each sampled once
          for (var line = 0; line < rows; line++) {
            vdp2.renderLine(line);
            progressive.renderLine(line);
          }
          vdp2.oddField = !vdp2.oddField;
          expect(vdp2.imageBuffer.height, rows, reason: 'field $n');
          expect(_same(vdp2.imageBuffer.buffer, progressive.imageBuffer.buffer),
              isTrue,
              reason: 'field $n');
        }
      });
    }
  }

  group('a state of the single-density interlace from before it was progressive',
      () {
    // the picture of the double density, with the registers of the single one
    Uint8List legacy() {
      final v = _vdp2(Vdp1()..reset(), createFieldOutput(fill: 0).producer);
      setup(v, Uint16List.fromList(List.generate(512, (i) => i * 64)));
      v.writeReg(0x00, 0x80c0);
      for (var line = 0; line < 224; line++) {
        v.renderLine(line * 2);
      }
      v.writeReg(0x00, 0x8040);
      return _save(v);
    }

    for (final mode in Deinterlace.values) {
      test('is shown as saved until a field from the first line, $mode', () {
        final state = legacy();
        final video = createFieldOutput(fill: 0);
        video.config.mode = mode;
        final v = _vdp2(Vdp1()..reset(), video.producer);
        setup(v, Uint16List.fromList(List.generate(512, (i) => i * 64)));
        _load(v, state);
        expect(v.imageBuffer.height, 448);
        expect(_save(v), state);
        // a field that begins below its first line does not replace it
        for (var line = 100; line < 224; line++) {
          v.renderLine(line);
        }
        expect(v.imageBuffer.height, 448);
        final resumed = _vdp2(Vdp1()..reset(), createFieldOutput(fill: 0).producer);
        setup(resumed, Uint16List.fromList(List.generate(512, (i) => i * 64)));
        _load(resumed, _save(v));
        expect(resumed.imageBuffer.height, 448);
        // the first complete one does
        for (final d in [v, resumed]) {
          for (var line = 0; line < 224; line++) {
            d.renderLine(line);
          }
          expect(d.imageBuffer.height, 224);
        }
      });
    }

    test('has the shape that it was saved with, whatever the registers say',
        () {
      final v = _vdp2(Vdp1()..reset(), createFieldOutput(fill: 0).producer);
      setup(v, Uint16List.fromList(List.generate(512, (i) => i * 64)));
      for (var line = 0; line < 224; line++) {
        v.renderLine(line);
      }
      // the registers already describe the double density
      v.writeReg(0x00, 0x80c0);
      final w = _vdp2(Vdp1()..reset(), createFieldOutput(fill: 0).producer);
      _load(w, _save(v));
      expect(w.imageBuffer.height, 224);
      expect(_save(w), _save(v));
    });
  });

  group('a field under way when the registers or the state change', () {
    final colors = Uint16List.fromList(List.generate(512, (i) => i * 64));

    Vdp2 make({Deinterlace mode = Deinterlace.bob}) {
      final video = createFieldOutput(fill: 0);
      video.config.mode = mode;
      final v = _vdp2(Vdp1()..reset(), video.producer);
      setup(v, colors);
      return v;
    }

    // a double-density picture, whole, and then lines of the next field
    Vdp2 doubleUntil(int line) {
      final v = make();
      v.writeReg(0x00, 0x80c0);
      for (var n = 0; n < 2; n++) {
        for (var l = 0; l < 224; l++) {
          v.renderLine(l * 2 + n);
        }
      }
      for (var l = 0; l < line; l++) {
        v.renderLine(l * 2);
      }
      return v;
    }

    Vdp2 restored(Vdp2 v) {
      final r = make();
      _load(r, _save(v));
      return r;
    }

    void rest(Vdp2 v, int from, {required bool dbl}) {
      for (var l = from; l < 224; l++) {
        v.renderLine(dbl ? l * 2 : l);
      }
    }

    // The registers write after line 99 and the state is saved before line
    // 100: the state is that of a live run, and the two go on alike.
    for (final tvmd in [0x8000, 0x8040]) {
      test('a switch from the double density to ${tvmd.toRadixString(16)} '
          'goes on alike after a restore', () {
        final live = doubleUntil(100);
        live.writeReg(0x00, tvmd);
        final copy = restored(live);
        rest(live, 100, dbl: false);
        rest(copy, 100, dbl: false);
        expect(copy.imageBuffer.height, live.imageBuffer.height);
        expect(_same(copy.imageBuffer.buffer, live.imageBuffer.buffer), isTrue);
        expect(_same(_save(copy), _save(live)), isTrue);
        // the picture of the double density stays only in the single-density
        // interlace
        expect(live.imageBuffer.height, tvmd == 0x8040 ? 448 : 224);
        // a whole field from the first line replaces it
        for (final v in [live, copy]) {
          rest(v, 0, dbl: false);
          expect(v.imageBuffer.height, 224);
        }
      });
    }

    test('rows that went aside are dropped when the width changes', () {
      final live = doubleUntil(0);
      live.writeReg(0x00, 0x8040);
      rest(live, 0, dbl: false);
      expect(live.imageBuffer.height, 224);
      final v = doubleUntil(0);
      v.writeReg(0x00, 0x8040);
      for (var l = 0; l < 100; l++) {
        v.renderLine(l);
      }
      expect(v.imageBuffer.height, 448);
      final copy = restored(v);
      // the width changes: the picture is no longer the one that they replace
      v.writeReg(0x00, 0x8041);
      rest(v, 100, dbl: false);
      expect((v.imageBuffer.width, v.imageBuffer.height), (352, 224));
      expect(v.imageBuffer.buffer[10 * 352 + 7], 0);
      expect(v.imageBuffer.buffer[150 * 352 + 7], isNot(0));
      // saved at the write: the state goes on the same way
      copy.writeReg(0x00, 0x8041);
      rest(copy, 100, dbl: false);
      expect(_same(_save(copy), _save(v)), isTrue);
    });

    test('rows that went aside are dropped when the double density returns, '
        'at the size that the picture has', () {
      final v = doubleUntil(0);
      v.writeReg(0x00, 0x8040);
      for (var l = 0; l < 100; l++) {
        v.renderLine(l);
      }
      expect(v.imageBuffer.height, 448);
      expect(v.imageBuffer.buffer[5 * 320 + 7], isNot(0));
      v.writeReg(0x00, 0x80c0);
      for (var l = 100; l < 224; l++) {
        v.renderLine(l * 2);
      }
      // the stale picture is gone, though the size is the same
      expect(v.imageBuffer.height, 448);
      expect(v.imageBuffer.buffer[5 * 320 + 7], 0);
      expect(v.imageBuffer.buffer[300 * 320 + 7], isNot(0));
    });

    test('a state saved right after the return of the double density goes '
        'on alike', () {
      final live = doubleUntil(0);
      live.writeReg(0x00, 0x8040);
      for (var l = 0; l < 100; l++) {
        live.renderLine(l);
      }
      live.writeReg(0x00, 0x80c0);
      final copy = restored(live);
      for (final v in [live, copy]) {
        for (var l = 100; l < 224; l++) {
          v.renderLine(l * 2);
        }
      }
      expect(copy.imageBuffer.height, live.imageBuffer.height);
      expect(_same(copy.imageBuffer.buffer, live.imageBuffer.buffer), isTrue);
      expect(copy.imageBuffer.buffer[5 * 320 + 7], 0);
    });

    test('two writes between lines go on alike after a restore', () {
      final live = doubleUntil(100);
      live.writeReg(0x00, 0x8040);
      final copy = restored(live);
      for (final v in [live, copy]) {
        v.writeReg(0x00, 0x80c0);
        for (var l = 100; l < 224; l++) {
          v.renderLine(l * 2);
        }
      }
      expect(copy.imageBuffer.height, live.imageBuffer.height);
      expect(_same(copy.imageBuffer.buffer, live.imageBuffer.buffer), isTrue);
      expect(live.imageBuffer.buffer[5 * 320 + 7], 0);
    });
  });
}
