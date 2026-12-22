import 'dart:typed_data';

import 'package:fnesemu_core/src/core/ps2/gif.dart';
import 'package:fnesemu_core/src/core/ps2/gs/gs.dart';
import 'package:fnesemu_core/src/core/ps2/gs/gs_memory.dart';
import 'package:fnesemu_core/src/field_output.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

import '../../support/aggregated_cases.dart';

const _offset = 2048 << 4;

int _xyz(num x, num y, [int z = 0]) =>
    ((x * 16).round() + _offset) |
    (((y * 16).round() + _offset) << 16) |
    (z << 32);

int _rgba(int r, int g, int b, [int a = 0x80]) =>
    r | (g << 8) | (b << 16) | (a << 24);

int _frame(int fbp, int fbw, int psm, [int mask = 0]) =>
    fbp | (fbw << 16) | (psm << 24) | (mask << 32);

/// a GS with a 64x64 CT32 frame at block 0 and nothing else enabled
Gs _gs({int psm = GsPsm.ct32, FieldOutput? output}) {
  final gs = Gs(output: output);
  gs.writeRegister(0x4c, _frame(0, 1, psm));
  gs.writeRegister(0x18, _offset | (_offset << 32));
  gs.writeRegister(0x40, 63 << 16 | 63 << 48);
  return gs;
}

int _px(Gs gs, int x, int y, [int psm = GsPsm.ct32]) =>
    gs.mem.read(psm, 0, 1, x, y);

void _sprite(Gs gs, num x0, num y0, num x1, num y1, int color,
    {int z = 0, int prim = 6}) {
  gs.writeRegister(0x00, prim);
  gs.writeRegister(0x01, color);
  gs.writeRegister(0x05, _xyz(x0, y0, z));
  gs.writeRegister(0x05, _xyz(x1, y1, z));
}

void main() {
  final agg = AggregatedCases();


  agg.group('transfers', () {
    agg.add('host to local and back in PSMCT32', () {
      final gs = _gs();
      gs.writeRegister(0x50, 0 | (1 << 16) | (0 << 24) | (0 << 32) | (1 << 48));
      gs.writeRegister(0x51, 0);
      gs.writeRegister(0x52, 3 | (2 << 32));
      gs.writeRegister(0x53, 0);
      for (var i = 0; i < 6; i++) {
        gs.hostWord(0x100 + i);
      }
      expect(_px(gs, 0, 0), 0x100);
      expect(_px(gs, 2, 0), 0x102);
      expect(_px(gs, 0, 1), 0x103);
      expect(_px(gs, 2, 1), 0x105);
      // read back
      gs.writeRegister(0x50, 0 | (1 << 16) | (0 << 24));
      gs.writeRegister(0x51, 0);
      gs.writeRegister(0x52, 3 | (2 << 32));
      gs.writeRegister(0x53, 1);
      final out = Int64List(2);
      gs.readQuad(out);
      expect(out[0], (0x101 << 32) | 0x100);
      expect(out[1], (0x103 << 32) | 0x102);
    });

    agg.add('24-bit pixels are packed across words', () {
      final gs = _gs();
      gs.writeRegister(0x50, (1 << 32) * 0 | (1 << 48) | (1 << 56));
      gs.writeRegister(0x52, 4 | (1 << 32));
      gs.writeRegister(0x53, 0);
      // pixels 0x030201, 0x060504, 0x090807, 0x0c0b0a
      gs.hostWord(0x04030201);
      gs.hostWord(0x08070605);
      gs.hostWord(0x0c0b0a09);
      expect(gs.mem.read(GsPsm.ct24, 0, 1, 0, 0), 0x030201);
      expect(gs.mem.read(GsPsm.ct24, 0, 1, 1, 0), 0x060504);
      expect(gs.mem.read(GsPsm.ct24, 0, 1, 3, 0), 0x0c0b0a);
    });

    agg.add('8-bit pixels use four to a word and the transfer stops at the end', () {
      final gs = _gs();
      gs.writeRegister(0x50, (1 << 48) | (GsPsm.t8 << 56));
      gs.writeRegister(0x52, 3 | (1 << 32));
      gs.writeRegister(0x53, 0);
      gs.hostWord(0x44332211);
      gs.hostWord(0x88776655);
      expect(gs.mem.read(GsPsm.t8, 0, 1, 2, 0), 0x33);
      expect(gs.mem.read(GsPsm.t8, 0, 1, 3, 0), 0);
    });

    agg.add('local to local copy', () {
      final gs = _gs();
      gs.mem.write(GsPsm.ct32, 0, 1, 1, 1, 0xabcdef01);
      gs.writeRegister(
          0x50, 0 | (1 << 16) | (0 << 24) | (32 << 32) | (1 << 48));
      gs.writeRegister(0x51, 1 | (1 << 16) | (4 << 32) | (5 << 48));
      gs.writeRegister(0x52, 1 | (1 << 32));
      gs.writeRegister(0x53, 2);
      expect(gs.mem.read(GsPsm.ct32, 32, 1, 4, 5), 0xabcdef01);
    });

    agg.add('a local copy follows the transmission order of TRXPOS', () {
      final gs = _gs();
      for (var x = 0; x < 4; x++) {
        gs.mem.write(GsPsm.ct32, 0, 1, x, 0, x + 1);
      }
      gs.writeRegister(0x50, (1 << 16) | (1 << 48));
      // right to left, so the copy one pixel to the right does not smear
      gs.writeRegister(0x51, (1 << 32) | (2 << 59));
      gs.writeRegister(0x52, 4 | (1 << 32));
      gs.writeRegister(0x53, 2);
      expect([for (var x = 0; x < 5; x++) _px(gs, x, 0)], [1, 1, 2, 3, 4]);
    });
  });

  agg.group('drawing', () {
    agg.add('a sprite covers the pixels whose sample points are inside', () {
      final gs = _gs();
      _sprite(gs, 2, 3, 6, 5, _rgba(10, 20, 30));
      var count = 0;
      for (var y = 0; y < 64; y++) {
        for (var x = 0; x < 64; x++) {
          final inside = x >= 2 && x < 6 && y >= 3 && y < 5;
          if (inside) count++;
          expect(_px(gs, x, y), inside ? _rgba(10, 20, 30) : 0,
              reason: '($x,$y)');
        }
      }
      expect(count, 8);
    });

    agg.add('fractional sprite corners follow integer sample points', () {
      final gs = _gs();
      _sprite(gs, 1.5, 0, 3.5, 1, _rgba(1, 2, 3));
      // the sample points 2 and 3 are inside; 1 is before the left edge
      expect(_px(gs, 1, 0), 0);
      expect(_px(gs, 2, 0), _rgba(1, 2, 3));
      expect(_px(gs, 3, 0), _rgba(1, 2, 3));
      expect(_px(gs, 4, 0), 0);
    });

    agg.add('two triangles of a quad cover every pixel exactly once', () {
      final gs = _gs();
      // additive blend: Cs + Cd
      gs.writeRegister(0x42, 0 | (2 << 2) | (2 << 4) | (1 << 6) | (0x80 << 32));
      gs.writeRegister(0x01, _rgba(0x20, 0x20, 0x20));
      gs.writeRegister(0x00, 3 | 0x40);
      for (final (x, y) in [(3, 3), (21.25, 4), (4.5, 17.75)]) {
        gs.writeRegister(0x05, _xyz(x, y));
      }
      for (final (x, y) in [(21.25, 4), (22, 20), (4.5, 17.75)]) {
        gs.writeRegister(0x05, _xyz(x, y));
      }
      var covered = 0, doubled = 0;
      for (var y = 0; y < 30; y++) {
        for (var x = 0; x < 30; x++) {
          final c = _px(gs, x, y) & 0xff;
          if (c > 0) covered++;
          if (c > 0x20) doubled++;
        }
      }
      expect(covered, greaterThan(150));
      expect(doubled, 0, reason: 'the shared edge must not be drawn twice');
    });

    agg.add('a list triangle ends at its third vertex even without a kick', () {
      final gs = _gs();
      gs.writeRegister(0x01, _rgba(0x20, 0x20, 0x20));
      gs.writeRegister(0x00, 3);
      // the first triangle is culled: its last vertex goes to XYZ3
      gs.writeRegister(0x05, _xyz(0, 0));
      gs.writeRegister(0x05, _xyz(20, 0));
      gs.writeRegister(0x0d, _xyz(0, 20));
      gs.writeRegister(0x05, _xyz(25, 5));
      gs.writeRegister(0x05, _xyz(30, 25));
      expect(_px(gs, 18, 6), 0, reason: 'no triangle mixes the two');
      gs.writeRegister(0x05, _xyz(5, 25));
      expect(_px(gs, 20, 20), _rgba(0x20, 0x20, 0x20));
      expect(_px(gs, 2, 2), 0);
    });

    agg.add('Gouraud shading interpolates colours', () {
      final gs = _gs();
      gs.writeRegister(0x00, 3 | 0x08);
      gs.writeRegister(0x01, _rgba(0, 0, 0));
      gs.writeRegister(0x05, _xyz(0, 0));
      gs.writeRegister(0x01, _rgba(200, 0, 0));
      gs.writeRegister(0x05, _xyz(40, 0));
      gs.writeRegister(0x01, _rgba(0, 0, 0));
      gs.writeRegister(0x05, _xyz(0, 40));
      final left = _px(gs, 1, 1) & 0xff, mid = _px(gs, 20, 1) & 0xff;
      expect(left, lessThan(10));
      expect(mid, inInclusiveRange(90, 110));
    });

    agg.add('depth test rejects a farther sprite and the Z buffer is written', () {
      final gs = _gs();
      gs.writeRegister(0x4e, 64 | ((GsPsm.z32 - 0x30) << 24));
      gs.writeRegister(0x47, (1 << 16) | (2 << 17)); // ZTE, GEQUAL
      _sprite(gs, 0, 0, 4, 4, _rgba(1, 1, 1), z: 1000);
      _sprite(gs, 0, 0, 4, 4, _rgba(2, 2, 2), z: 500);
      expect(_px(gs, 1, 1), _rgba(1, 1, 1));
      _sprite(gs, 0, 0, 4, 4, _rgba(3, 3, 3), z: 1500);
      expect(_px(gs, 1, 1), _rgba(3, 3, 3));
      expect(gs.mem.read(GsPsm.z32, 64 * 32, 1, 1, 1), 1500);
    });

    agg.add('depth comparisons and masked writes work for every Z format', () {
      for (final psm in [GsPsm.z32, GsPsm.z24, GsPsm.z16, GsPsm.z16s]) {
        final gs = _gs();
        for (final enabled in [false, true]) {
          for (var test = 0; test < 4; test++) {
            for (final masked in [false, true]) {
              for (final z in [250, 500, 750]) {
                final pass = !enabled ||
                    test == 1 ||
                    test == 2 && z >= 500 ||
                    test == 3 && z > 500;
                gs.writeRegister(
                    0x4e, 64 | ((psm - 0x30) << 24) | (masked ? 1 << 32 : 0));
                gs.writeRegister(0x47, (enabled ? 1 << 16 : 0) | (test << 17));
                gs.mem.write(GsPsm.ct32, 0, 1, 0, 0, 0x10203040);
                gs.mem.write(psm, 64 * 32, 1, 0, 0, 500);
                _sprite(gs, 0, 0, 1, 1, _rgba(1, 2, 3), z: z);
                final reason = 'psm=$psm enabled=$enabled test=$test '
                    'masked=$masked z=$z';
                expect(_px(gs, 0, 0), pass ? _rgba(1, 2, 3) : 0x10203040,
                    reason: reason);
                // a draw with ZTE=0 writes no depth
                expect(gs.mem.read(psm, 64 * 32, 1, 0, 0),
                    pass && enabled && !masked ? z : 500,
                    reason: reason);
              }
            }
          }
        }
      }
    });

    agg.add('alpha and destination tests still control depth writes', () {
      final gs = _gs();
      gs.writeRegister(0x4e, 64); // Z32 at block 2048
      gs.mem.write(GsPsm.ct32, 0, 1, 0, 0, 0x00112233);
      gs.mem.write(GsPsm.z32, 64 * 32, 1, 0, 0, 500);
      // Alpha NEVER, ZB_ONLY on failure, depth GEQUAL.
      gs.writeRegister(0x47, 1 | (2 << 12) | (1 << 16) | (2 << 17));
      _sprite(gs, 0, 0, 1, 1, _rgba(1, 2, 3), z: 750);
      expect(_px(gs, 0, 0), 0x00112233);
      expect(gs.mem.read(GsPsm.z32, 64 * 32, 1, 0, 0), 750);
      _sprite(gs, 0, 0, 1, 1, _rgba(4, 5, 6), z: 600);
      expect(gs.mem.read(GsPsm.z32, 64 * 32, 1, 0, 0), 750);
      // Destination alpha must be set, so both writes are rejected.
      gs.writeRegister(0x47, (1 << 14) | (1 << 15) | (1 << 16) | (1 << 17));
      _sprite(gs, 0, 0, 1, 1, _rgba(7, 8, 9), z: 900);
      expect(_px(gs, 0, 0), 0x00112233);
      expect(gs.mem.read(GsPsm.z32, 64 * 32, 1, 0, 0), 750);
    });

    agg.add('alpha blending mixes with the destination', () {
      final gs = _gs();
      _sprite(gs, 0, 0, 4, 4, _rgba(200, 100, 0, 0xff));
      // Cv = (Cs - Cd) * As >> 7 + Cd
      gs.writeRegister(0x42, 0 | (1 << 2) | (0 << 4) | (1 << 6));
      gs.writeRegister(0x01, _rgba(0, 100, 200, 0x40));
      gs.writeRegister(0x00, 6 | 0x40);
      gs.writeRegister(0x05, _xyz(0, 0));
      gs.writeRegister(0x05, _xyz(4, 4));
      final p = _px(gs, 1, 1);
      expect(p & 0xff, 100);
      expect((p >> 8) & 0xff, 100);
      expect((p >> 16) & 0xff, 100);
    });

    agg.add('dithering adds the DIMX entry to a 16-bit frame', () {
      final gs = _gs(psm: GsPsm.ct16);
      gs.writeRegister(0x44, 3); // +3 at (0, 0)
      gs.writeRegister(0x45, 1);
      _sprite(gs, 0, 0, 2, 2, _rgba(5, 0, 0));
      expect(_px(gs, 0, 0, GsPsm.ct16) & 31, 1);
      expect(_px(gs, 1, 0, GsPsm.ct16) & 31, 0);
    });

    agg.add('the destination alpha test passes every pixel of a 24-bit frame', () {
      final gs = _gs(psm: GsPsm.ct24);
      gs.writeRegister(0x47, (1 << 14) | (1 << 15) | (1 << 16) | (1 << 17));
      _sprite(gs, 0, 0, 2, 2, _rgba(0x12, 0x34, 0x56));
      expect(_px(gs, 0, 0, GsPsm.ct24), 0x563412);
    });

    agg.add('frame mask keeps masked bits', () {
      final gs = _gs();
      _sprite(gs, 0, 0, 2, 2, _rgba(0xff, 0xff, 0xff, 0xff));
      gs.writeRegister(0x4c, _frame(0, 1, 0, 0x0000ffff));
      _sprite(gs, 0, 0, 2, 2, _rgba(0, 0, 0, 0));
      expect(_px(gs, 0, 0), 0x0000ffff);
    });

    agg.add('16-bit frames pack 5551', () {
      final gs = _gs(psm: GsPsm.ct16);
      _sprite(gs, 0, 0, 2, 2, _rgba(0xf8, 0x80, 0x08, 0x80));
      expect(_px(gs, 0, 0, GsPsm.ct16), 0x861f);
    });

    agg.add('alpha test with FB_ONLY style failure skips the pixel', () {
      final gs = _gs();
      gs.writeRegister(0x47, 1 | (6 << 1) | (0x80 << 4)); // ATE, GREATER 0x80
      _sprite(gs, 0, 0, 2, 2, _rgba(5, 5, 5, 0x80));
      expect(_px(gs, 0, 0), 0);
      _sprite(gs, 0, 0, 2, 2, _rgba(5, 5, 5, 0x81));
      expect(_px(gs, 0, 0), _rgba(5, 5, 5, 0x81));
    });
  });

  agg.group('texturing', () {
    void upload(Gs gs, int bp, int psm, int w, int h, List<int> words,
        {int bw = 1}) {
      gs.writeRegister(0x50, (bp << 32) | (bw << 48) | (psm << 56));
      gs.writeRegister(0x51, 0);
      gs.writeRegister(0x52, w | (h << 32));
      gs.writeRegister(0x53, 0);
      for (final word in words) {
        gs.hostWord(word);
      }
    }

    int tex0(int bp, int bw, int psm, int tw, int th,
            {int tfx = 1,
            int tcc = 1,
            int cbp = 0,
            int cpsm = 0,
            int csa = 0,
            int cld = 1}) =>
        bp |
        (bw << 14) |
        (psm << 20) |
        (tw << 26) |
        (th << 30) |
        (tcc << 34) |
        (tfx << 35) |
        (cbp << 37) |
        (cpsm << 51) |
        (csa << 56) |
        (cld << 61);

    agg.add('a LOD above 0 samples the mipmap level that MIPTBP1 points to', () {
      final gs = _gs();
      upload(gs, 100, GsPsm.ct32, 4, 4, List.filled(16, _rgba(10, 0, 0)));
      upload(gs, 200, GsPsm.ct32, 2, 2, List.filled(4, _rgba(20, 0, 0)));
      gs.writeRegister(0x06, tex0(100, 1, GsPsm.ct32, 2, 2));
      // TEX1: LCM (fixed K), MXL 1, MMIN nearest mipmap nearest, K 1.0
      gs.writeRegister(0x14, 1 | (1 << 2) | (2 << 6) | (16 << 32));
      gs.writeRegister(0x34, 200 | (1 << 14));
      gs.writeRegister(0x00, 6 | 0x10 | 0x100);
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, _xyz(10, 10));
      gs.writeRegister(0x03, (4 * 16) | ((4 * 16) << 16));
      gs.writeRegister(0x05, _xyz(14, 14));
      expect(_px(gs, 11, 11) & 0xff, 20);
      // K 0 uses level 0
      gs.writeRegister(0x14, 1 | (1 << 2) | (2 << 6));
      gs.writeRegister(0x05, _xyz(10, 10));
      gs.writeRegister(0x05, _xyz(14, 14));
      expect(_px(gs, 11, 11) & 0xff, 10);
    });

    agg.add('a decal sprite maps texels one to one', () {
      final gs = _gs();
      upload(gs, 100, GsPsm.ct32, 4, 4, [
        for (var i = 0; i < 16; i++) _rgba(i * 10, 0, 0, 0xff),
      ]);
      gs.writeRegister(0x06, tex0(100, 1, GsPsm.ct32, 2, 2));
      gs.writeRegister(0x00, 6 | 0x10 | 0x100); // TME, FST
      gs.writeRegister(0x03, 0 | (0 << 16));
      gs.writeRegister(0x05, _xyz(10, 10));
      gs.writeRegister(0x03, (4 * 16) | ((4 * 16) << 16));
      gs.writeRegister(0x05, _xyz(14, 14));
      for (var y = 0; y < 4; y++) {
        for (var x = 0; x < 4; x++) {
          expect(_px(gs, 10 + x, 10 + y) & 0xff, (y * 4 + x) * 10,
              reason: '($x,$y)');
        }
      }
    });

    agg.add('textured pixels keep alpha-failure and depth-write behavior', () {
      final gs = _gs();
      upload(gs, 100, GsPsm.ct32, 2, 1,
          [_rgba(1, 2, 3, 0x40), _rgba(4, 5, 6, 0x80)]);
      gs.writeRegister(0x06, tex0(100, 1, GsPsm.ct32, 1, 0));
      gs.writeRegister(0x4e, 64); // Z32 at block 2048
      for (var x = 10; x < 12; x++) {
        gs.mem.write(GsPsm.ct32, 0, 1, x, 10, 0x11223344);
        gs.mem.write(GsPsm.z32, 64 * 32, 1, x, 10, 500);
      }
      // Alpha GREATER 0x60, ZB_ONLY on failure, depth GEQUAL.
      gs.writeRegister(
          0x47, 1 | (6 << 1) | (0x60 << 4) | (2 << 12) | (1 << 16) | (2 << 17));
      void draw(int depth) {
        gs.writeRegister(0x00, 6 | 0x10 | 0x100);
        gs.writeRegister(0x03, 0);
        gs.writeRegister(0x05, _xyz(10, 10, depth));
        gs.writeRegister(0x03, (2 * 16) | (16 << 16));
        gs.writeRegister(0x05, _xyz(12, 11, depth));
      }

      draw(750);
      expect(_px(gs, 10, 10), 0x11223344);
      expect(_px(gs, 11, 10), _rgba(4, 5, 6, 0x80));
      for (var x = 10; x < 12; x++) {
        expect(gs.mem.read(GsPsm.z32, 64 * 32, 1, x, 10), 750);
      }
      draw(600);
      expect(_px(gs, 10, 10), 0x11223344);
      expect(_px(gs, 11, 10), _rgba(4, 5, 6, 0x80));
      for (var x = 10; x < 12; x++) {
        expect(gs.mem.read(GsPsm.z32, 64 * 32, 1, x, 10), 750);
      }
    });

    agg.add('a Z buffer read as a texture and drawn as a frame keeps its value', () {
      final gs = _gs();
      for (var y = 0; y < 4; y++) {
        for (var x = 0; x < 4; x++) {
          gs.mem.write(GsPsm.z24, 100, 1, x, y, 0x123456 + y * 4 + x);
        }
      }
      gs.writeRegister(0x4c, _frame(6, 1, GsPsm.z24));
      gs.writeRegister(0x06, tex0(100, 1, GsPsm.z24, 2, 2));
      gs.writeRegister(0x00, 6 | 0x10 | 0x100); // TME, FST
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, _xyz(0, 0));
      gs.writeRegister(0x03, (4 * 16) | ((4 * 16) << 16));
      gs.writeRegister(0x05, _xyz(4, 4));
      for (var y = 0; y < 4; y++) {
        for (var x = 0; x < 4; x++) {
          expect(gs.mem.read(GsPsm.z24, 6 * 32, 1, x, y), 0x123456 + y * 4 + x,
              reason: '($x,$y)');
        }
      }
    });

    agg.add('ST coordinates are divided by Q', () {
      final gs = _gs();
      upload(gs, 100, GsPsm.ct32, 2, 2,
          [_rgba(10, 0, 0), _rgba(20, 0, 0), _rgba(30, 0, 0), _rgba(40, 0, 0)]);
      gs.writeRegister(0x06, tex0(100, 1, GsPsm.ct32, 1, 1));
      gs.writeRegister(0x00, 6 | 0x10);
      final one = Float32List(2)..[0] = 1.0;
      int bits(double v) {
        final d = ByteData(4)..setFloat32(0, v);
        return d.getUint32(0);
      }

      gs.writeRegister(0x01, _rgba(0x80, 0x80, 0x80) | (bits(2.0) << 32));
      gs.writeRegister(0x02, bits(0) | (bits(0) << 32));
      gs.writeRegister(0x05, _xyz(0, 0));
      gs.writeRegister(0x02, bits(2.0) | (bits(2.0) << 32)); // s/q = 1
      gs.writeRegister(0x05, _xyz(2, 2));
      expect(_px(gs, 0, 0) & 0xff, 10);
      expect(_px(gs, 1, 1) & 0xff, 40);
      expect(one[0], 1.0);
    });

    agg.add('an indexed texture reads its palette', () {
      final gs = _gs();
      // a 16x16 CSM1 palette at block 200 in CT32, where the image position
      // of an entry swaps bits 3 and 4 of the index
      final palette = List.filled(256, 0);
      int at(int entry) =>
          (entry & ~0x18) | (entry & 8) << 1 | (entry & 16) >> 1;
      palette[at(3)] = _rgba(255, 0, 0, 0xff);
      palette[at(4)] = _rgba(0, 0, 255, 0xff);
      palette[at(8)] = _rgba(0, 255, 0, 0xff);
      palette[at(16)] = _rgba(255, 255, 255, 0xff);
      upload(gs, 200, GsPsm.ct32, 16, 16, palette);
      upload(gs, 300, GsPsm.t8, 4, 1, [0x10080403]);
      gs.writeRegister(0x06, tex0(300, 1, GsPsm.t8, 2, 0, cbp: 200));
      gs.writeRegister(0x00, 6 | 0x10 | 0x100);
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, _xyz(0, 0));
      gs.writeRegister(0x03, (4 * 16) | (1 * 16 << 16));
      gs.writeRegister(0x05, _xyz(4, 1));
      expect(_px(gs, 0, 0) & 0xffffff, 0x0000ff);
      expect(_px(gs, 1, 0) & 0xffffff, 0xff0000);
      expect(_px(gs, 2, 0) & 0xffffff, 0x00ff00);
      expect(_px(gs, 3, 0) & 0xffffff, 0xffffff);
    });

    agg.add('a 4-bit texture reads 16 palette entries at CSA', () {
      final gs = _gs();
      // an 8x2 CSM1 palette in CT16: entry 1 = red, entry 9 = blue
      upload(gs, 200, GsPsm.ct16, 8, 2,
          [0x001f << 16, 0, 0, 0, 0x7c00 << 16, 0, 0, 0]);
      upload(gs, 300, GsPsm.t4, 2, 1, [0x91]);
      gs.writeRegister(
          0x06, tex0(300, 1, GsPsm.t4, 1, 0, cbp: 200, cpsm: 2, csa: 2));
      // CLD 0 keeps the loaded entries although CBP changes
      gs.writeRegister(0x06,
          tex0(300, 1, GsPsm.t4, 1, 0, cbp: 900, cpsm: 2, csa: 2, cld: 0));
      gs.writeRegister(0x00, 6 | 0x10 | 0x100);
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, _xyz(0, 0));
      gs.writeRegister(0x03, (2 * 16) | (1 * 16 << 16));
      gs.writeRegister(0x05, _xyz(2, 1));
      expect(_px(gs, 0, 0) & 0xffffff, 0x0000f8);
      expect(_px(gs, 1, 0) & 0xffffff, 0xf80000);
    });

    agg.add('modulate scales the texel by the vertex colour', () {
      final gs = _gs();
      upload(gs, 100, GsPsm.ct32, 1, 1, [_rgba(200, 100, 50, 0x80)]);
      gs.writeRegister(0x06, tex0(100, 1, GsPsm.ct32, 0, 0, tfx: 0));
      gs.writeRegister(0x00, 6 | 0x10 | 0x100);
      gs.writeRegister(0x01, _rgba(0x40, 0x80, 0xff, 0x80));
      gs.writeRegister(0x03, 0);
      gs.writeRegister(0x05, _xyz(0, 0));
      gs.writeRegister(0x03, 16 | (16 << 16));
      gs.writeRegister(0x05, _xyz(1, 1));
      final p = _px(gs, 0, 0);
      expect(p & 0xff, 100);
      expect((p >> 8) & 0xff, 100);
      expect((p >> 16) & 0xff, (50 * 0xff) >> 7);
    });
  });

  agg.group('GIF', () {
    int tag(int nloop, int flg, int nreg, int regs,
            {bool eop = true, int prim = -1}) =>
        nloop |
        (eop ? 1 << 15 : 0) |
        (prim >= 0 ? (1 << 46) | (prim << 47) : 0) |
        (flg << 58) |
        (nreg << 60);

    agg.add('packed A+D writes general registers', () {
      final gs = _gs();
      final path = GifPath(gs);
      path.put(tag(2, 0, 1, 0xe), 0xe);
      path.put(_frame(5, 2, 0), 0x4c);
      path.put(0x1234, 0x50);
      expect(gs.contexts[0].frame, _frame(5, 2, 0));
      expect(gs.bitbltbuf, 0x1234);
      expect(path.busy, isFalse);
    });

    agg.add('a tag sets Q to 1.0 and NLOOP 0 ignores PRIM', () {
      final gs = _gs();
      final path = GifPath(gs);
      gs.writeRegister(0x00, 3);
      gs.setQ(0x40000000);
      path.put(tag(0, 0, 1, 0xe, prim: 6), 0xe);
      expect(gs.prim, 3);
      expect(gs.qBits, 0x3f800000);
    });

    agg.add('packed RGBAQ and XYZ2 draw a sprite', () {
      final gs = _gs();
      final path = GifPath(gs);
      // PRIM sprite via PRE, then RGBAQ, XYZ2, XYZ2 per loop
      path.put(tag(1, 0, 3, 0x551, prim: 6), 0x551);
      path.put(0x10 | (0x20 << 32), 0x30 | (0x80 << 32));
      path.put(_xyz(0, 0) & 0xffff | ((_xyz(0, 0) >> 16 & 0xffff) << 32), 0);
      path.put((_xyz(2, 2) & 0xffff) | ((_xyz(2, 2) >> 16 & 0xffff) << 32), 0);
      expect(_px(gs, 1, 1), _rgba(0x10, 0x20, 0x30));
    });

    agg.add('image data goes to the transfer', () {
      final gs = _gs();
      gs.writeRegister(0x50, (1 << 48));
      gs.writeRegister(0x52, 2 | (2 << 32));
      gs.writeRegister(0x53, 0);
      final path = GifPath(gs);
      path.put(tag(1, 2, 0, 0), 0);
      expect(path.busy, isTrue);
      path.put(7 | (8 << 32), 9 | (10 << 32));
      expect(_px(gs, 0, 0), 7);
      expect(_px(gs, 1, 1), 10);
      expect(path.busy, isFalse);
    });

    agg.add('reglist carries two registers per quadword', () {
      final gs = _gs();
      final path = GifPath(gs);
      // registers 0x0a (FOG) is not needed; use TEX0_1 (6) and CLAMP_1 (8)
      path.put(tag(1, 1, 2, 0x86), 0x86);
      path.put(0x1111, 0x2222);
      expect(gs.contexts[0].tex0, 0x1111);
      expect(gs.contexts[0].clamp, 0x2222);
    });
  });

  agg.group('status', () {
    agg.add('vblank sets CSR and interrupts unless masked', () {
      final gs = _gs();
      var interrupts = 0;
      gs.onInterrupt = () => interrupts++;
      gs.writePrivileged(0x12001010, 0); // unmask all
      gs.vblank();
      expect(gs.readPrivileged(0x12001000) & 8, 8);
      expect(interrupts, 1);
      gs.writePrivileged(0x12001000, 8); // clear
      expect(gs.readPrivileged(0x12001000) & 8, 0);
      gs.writePrivileged(0x12001010, 1 << 11); // mask VSINT
      gs.vblank();
      expect(interrupts, 1);
    });

    agg.add('FIELD of CSR toggles at the vblank and reads ahead of it', () {
      final gs = _gs();
      var upcoming = false;
      gs.vblankUpcoming = () => upcoming;
      int field() => (gs.readPrivileged(0x12001000) >> 13) & 1;
      expect(field(), 0);
      gs.vblank();
      expect(field(), 1);
      // a read that ends after the vblank starts sees the next field
      upcoming = true;
      expect(field(), 0);
      upcoming = false;
      gs.vblank();
      expect(field(), 0);
    });

    agg.add('FINISH sets its flag', () {
      final gs = _gs();
      gs.writePrivileged(0x12001010, 0);
      gs.writeRegister(0x61, 0);
      expect(gs.readPrivileged(0x12001000) & 2, 2);
    });

    agg.add('a second SIGNAL stops the GS until the flag is cleared', () {
      final gs = _gs();
      gs.writePrivileged(0x12001010, 0);
      gs.writeRegister(0x60, 0);
      expect(gs.readPrivileged(0x12001000) & 1, 1);
      gs.writeRegister(0x60, 0); // the flag is still set: the GS stops
      _sprite(gs, 0, 0, 4, 4, _rgba(1, 2, 3));
      gs.writeRegister(0x61, 0);
      gs.writeRegister(0x60, 0);
      gs.writeRegister(0x61, 0);
      expect(gs.mem.read(GsPsm.ct32, 0, 1, 1, 1), 0);
      expect(gs.readPrivileged(0x12001000) & 2, 0);
      // clearing the flag runs the held writes up to the third SIGNAL
      gs.writePrivileged(0x12001000, 1);
      expect(gs.mem.read(GsPsm.ct32, 0, 1, 1, 1), _rgba(1, 2, 3));
      expect(gs.readPrivileged(0x12001000) & 3, 3);
      gs.writePrivileged(0x12001000, 2);
      gs.writePrivileged(0x12001000, 1);
      expect(gs.readPrivileged(0x12001000) & 3, 3);
      gs.writePrivileged(0x12001000, 3);
      expect(gs.readPrivileged(0x12001000) & 3, 0);
    });

    agg.add('held registers, image data and a sprite run as the direct ones',
        () {
      // the same writes, direct and after a stop; the image rows cross
      // from page row 31 to 32
      void sequence(Gs gs) {
        gs.writeRegister(0x50, 1 << 48); // BITBLTBUF: DBW 1, CT32 at 0
        gs.writeRegister(0x51, 31 << 48); // TRXPOS: DSAY 31
        gs.writeRegister(0x52, 8 | 2 << 32);
        gs.writeRegister(0x53, 0);
        for (var i = 0; i < 8; i++) {
          gs.writeRegister(0x54, (0x11111111 * (i + 1)) | (i << 40));
        }
        _sprite(gs, 16, 0, 20, 4, _rgba(1, 2, 3));
        gs.writeRegister(0x61, 0);
      }

      final direct = _gs();
      sequence(direct);
      final held = _gs();
      held.writePrivileged(0x12001010, 0);
      held.writeRegister(0x60, 0);
      held.writeRegister(0x60, 0); // the GS stops
      sequence(held);
      expect(held.mem.read(GsPsm.ct32, 0, 1, 16, 0), 0);
      held.writePrivileged(0x12001000, 1);
      for (var y = 0; y < 34; y++) {
        for (var x = 0; x < 24; x++) {
          expect(held.mem.read(GsPsm.ct32, 0, 1, x, y),
              direct.mem.read(GsPsm.ct32, 0, 1, x, y),
              reason: '$x,$y');
        }
      }
      expect(held.mem.read(GsPsm.ct32, 0, 1, 16, 0), _rgba(1, 2, 3));
      expect(held.mem.read(GsPsm.ct32, 0, 1, 0, 31), 0x11111111);
      expect(held.mem.read(GsPsm.ct32, 0, 1, 0, 32), 0x55555555);
    });

    agg.add('a run of packed vertices acts as its single quadwords', () {
      // PATH1 sends flat triangles of a strip around the wrap of its memory,
      // PATH2 an RGBAQ that takes the Q of PATH1 and a SIGNAL, and PATH1 the
      // rest of its tag
      const memory = 16;
      final head = Uint32List(memory * 4), tail = Uint32List(memory * 4);
      void quad(Uint32List m, int q, List<int> words) =>
          m.setAll((q & (memory - 1)) * 4, words);
      List<int> vertex(int k, [int adc = 0]) =>
          [_offset + (k >> 1) * 256, _offset + (k & 1) * 256, k, adc << 15];
      // NLOOP 5 with EOP, PRIM strip, 3 registers: ST, RGBAQ, XYZ2
      const first = 12;
      quad(head, first, [
        5 | 1 << 15,
        1 << 14 | (Gs.primTriangleStrip << 15) | 3 << 28,
        0x512,
        0
      ]);
      for (var k = 0; k < 5; k++) {
        quad(head, first + 1 + k * 3, [k, k + 1, 0x3f800000 + k, 0]);
        quad(head, first + 2 + k * 3, [k * 40, 200 - k * 40, 7, 128]);
        quad(head, first + 3 + k * 3, vertex(k, k == 3 ? 1 : 0));
      }
      // NOP, RGBAQ, UV, a vertex that does not draw and one that does
      quad(tail, 0, [
        2 | 1 << 15,
        1 << 14 | (Gs.primSprite << 15) | 5 << 28,
        0x5d31f,
        0
      ]);
      for (var k = 0; k < 2; k++) {
        quad(tail, 1 + k * 5, [1, 2, 3, 4]);
        quad(tail, 2 + k * 5, [50 + k, 60, 70, 128]);
        quad(tail, 3 + k * 5, [k * 16, 32, 0, 0]);
        quad(tail, 4 + k * 5, [_offset + 512 + k * 160, _offset, 0, 0]);
        quad(tail, 5 + k * 5, [_offset + 576 + k * 160, _offset + 96, 0, 0]);
      }

      void send(GifPath path, Uint32List m, int from, bool runs) {
        if (runs) {
          path.kick(m, from, memory);
          return;
        }
        for (var n = 0; n < memory; n++) {
          final w = ((from + n) & (memory - 1)) * 4;
          path.put(m[w] | m[w + 1] << 32, m[w + 2] | m[w + 3] << 32);
          if (!path.busy && path.lastEop) break;
        }
      }

      Uint8List state(Gs gs) {
        final w = StateWriter('t', 1, 0);
        gs.saveState(w);
        return w.take();
      }

      (List<int>, List<int>, List<int>) result(bool runs, bool restore) {
        var gs = _gs()..writePrivileged(0x12001010, 0);
        gs
          ..writeRegister(0x60, 0)
          ..writeRegister(0x60, 0); // the GS stops
        final path1 = GifPath(gs), path2 = GifPath(gs);
        send(path1, head, first, runs);
        path2
          ..put(3 | 1 << 15 | 1 << 60, 0xe)
          ..put(1 | 2 << 8 | gs.qBits << 32, 0x01)
          ..put(0, 0x60)
          ..put(0, 0x3f);
        send(path1, tail, 0, runs);
        final stopped = state(gs);
        if (restore) {
          gs = _gs()..loadState(StateReader(stopped, 't', 1, 0));
        }
        gs.writePrivileged(0x12001000, 1); // up to the next SIGNAL
        final again = state(gs);
        if (restore) {
          gs = _gs()..loadState(StateReader(again, 't', 1, 0));
        }
        gs.writePrivileged(0x12001000, 1);
        return (stopped, again, state(gs));
      }

      final single = result(false, false);
      for (final restore in [false, true]) {
        final runs = result(true, restore);
        expect(runs.$1, single.$1);
        expect(runs.$2, single.$2);
        expect(runs.$3, single.$3);
      }
      // the direct route draws the same
      final gs = _gs();
      send(GifPath(gs), head, first, true);
      final other = _gs();
      send(GifPath(other), head, first, false);
      expect(state(gs), state(other));
      expect(gs.mem.bytes.any((b) => b != 0), isTrue);
    });

    agg.add('a read before a completed field shows the raw picture', () {
      final output = FieldOutput()..mode = Deinterlace.bob;
      final gs = _gs(output: output);
      _sprite(gs, 0, 0, 64, 8, _rgba(9, 8, 7));
      gs.writePrivileged(0x12000000, 1);
      gs.writePrivileged(0x12000020, 1); // SMODE2: interlaced
      gs.writePrivileged(0x12000070, 0 | (1 << 9));
      gs.writePrivileged(0x12000080, (63 << 32) | (63 << 44)); // 64x64
      final raw = 0xff000000 | (7 << 16) | (8 << 8) | 9;
      // a read that makes the field itself leaves the other rows empty
      var image = gs.image();
      expect(image.buffer[0], raw);
      expect(image.buffer[64], 0xff000000);
      // the field that the vblank completes is filtered
      gs.vblank();
      image = gs.image();
      expect(image.buffer[64], raw);
      // the weave mode shows the raw rows again
      output.mode = Deinterlace.weave;
      expect(gs.image().buffer[64], 0xff000000);
    });

    agg.add('the display circuit is read into the image', () {
      final gs = _gs();
      _sprite(gs, 0, 0, 8, 8, _rgba(9, 8, 7));
      gs.writePrivileged(0x12000000, 1); // PMODE EN1
      gs.writePrivileged(0x12000070, 0 | (1 << 9)); // DISPFB1: FBP 0, FBW 1
      gs.writePrivileged(0x12000080, (63 << 32) | (31 << 44)); // 64x32
      final image = gs.image();
      expect((image.width, image.height), (64, 32));
      expect(image.buffer[0], 0xff000000 | (7 << 16) | (8 << 8) | 9);
      expect(image.buffer[63], 0xff000000);
    });

    agg.add('a display taller than the visible lines is cut', () {
      final gs = _gs();
      gs.writePrivileged(0x12000000, 1);
      gs.writePrivileged(0x12000070, 1 << 9);
      gs.writePrivileged(0x12000080, (63 << 32) | (831 << 44));
      expect(gs.image().height, 240);
      gs.writePrivileged(0x12000020, 3); // SMODE2: interlaced
      expect(gs.image().height, 480);
    });
  });

  agg.run(chunks: 3);
}
