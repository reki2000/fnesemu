import 'dart:typed_data';

import '../../../util/int.dart';
import '../../../util/state.dart';

import 'sink.dart';
import 'texture.dart';

/// The TEV registers on the front end side: the stage registers, the color
/// registers, the konstant colors, the swap tables and the alpha compare,
/// decoded into a [GxDrawState] when a draw needs them.
///
/// Assumption on the register numbering: TEV_REGISTER 0 (BP 0xe0/0xe1) is
/// PREV and 1..3 are C0..C2, in the order of the DEST field; a write with
/// the type bit (23) set goes to the konstant color of the same number.
class GcTevRegs {
  /// The register values BP 0xe0..0xe7 load: PREV, C0, C1, C2 as RGBA.
  final initial = Int32List(16);

  /// The konstant colors K0..K3 as RGBA.
  final konst = Int32List(16);

  final colorEnv = Uint32List(16), alphaEnv = Uint32List(16);
  final ksel = Uint32List(8), tref = Uint32List(8);
  int alphaFunc = 0;

  void reset() {
    initial.fillRange(0, 16, 0);
    konst.fillRange(0, 16, 0);
    colorEnv.fillRange(0, 16, 0);
    alphaEnv.fillRange(0, 16, 0);
    // the swap tables of the boot ROM: RGBA, RRRA, GGGA, BBBA
    ksel.setAll(0, const [
      0x018064, 0x01806e, 0x018060, 0x01806c, //
      0x018065, 0x01806d, 0x01806a, 0x01806e,
    ]);
    tref.fillRange(0, 8, 0);
    alphaFunc = 0x3f0000; // always pass
  }

  void save(StateWriter s) {
    for (final list in [initial, konst, colorEnv, alphaEnv, ksel, tref]) {
      s.ints(list);
    }
    s.int32(alphaFunc);
  }

  void load(StateReader s) {
    for (final list in [initial, konst, colorEnv, alphaEnv, ksel, tref]) {
      s.intsInto(list);
    }
    alphaFunc = s.int32();
  }

  /// Stores a write to a TEV_REGISTER (BP 0xe0..0xe7).
  void writeRegister(int reg, int value) {
    final n = (reg - 0xe0) >> 1;
    final list = value.bit23 ? konst : initial;
    final lo = _s11(value), hi = _s11(value >> 12);
    if (!reg.bit0) {
      list[n * 4] = lo; // R
      list[n * 4 + 3] = hi; // A
    } else {
      list[n * 4 + 2] = lo; // B
      list[n * 4 + 1] = hi; // G
    }
  }

  static int _s11(int v) => (v.mask11) - ((v & 0x400) << 1);

  /// Decodes the 16 stages into [stages] and the swap tables into [swap].
  void decode(Int32List stages, Int32List swap) {
    for (var t = 0; t < 4; t++) {
      final lo = ksel[t * 2], hi = ksel[t * 2 + 1];
      swap[t * 4] = lo.mask2;
      swap[t * 4 + 1] = (lo >> 2).mask2;
      swap[t * 4 + 2] = hi.mask2;
      swap[t * 4 + 3] = (hi >> 2).mask2;
    }
    for (var s = 0; s < 16; s++) {
      final c = colorEnv[s], a = alphaEnv[s], o = s * GxStage.fields;
      stages[o + GxStage.colorA] = (c >> 12).mask4;
      stages[o + GxStage.colorB] = (c >> 8).mask4;
      stages[o + GxStage.colorC] = (c >> 4).mask4;
      stages[o + GxStage.colorD] = c.mask4;
      stages[o + GxStage.colorBias] = (c >> 16).mask2;
      stages[o + GxStage.colorSub] = (c >> 18).mask1;
      stages[o + GxStage.colorClamp] = (c >> 19).mask1;
      stages[o + GxStage.colorShift] = (c >> 20).mask2;
      stages[o + GxStage.colorDest] = (c >> 22).mask2;
      stages[o + GxStage.alphaA] = (a >> 13).mask3;
      stages[o + GxStage.alphaB] = (a >> 10).mask3;
      stages[o + GxStage.alphaC] = (a >> 7).mask3;
      stages[o + GxStage.alphaD] = (a >> 4).mask3;
      stages[o + GxStage.alphaBias] = (a >> 16).mask2;
      stages[o + GxStage.alphaSub] = (a >> 18).mask1;
      stages[o + GxStage.alphaClamp] = (a >> 19).mask1;
      stages[o + GxStage.alphaShift] = (a >> 20).mask2;
      stages[o + GxStage.alphaDest] = (a >> 22).mask2;
      stages[o + GxStage.rasSwap] = a.mask2;
      stages[o + GxStage.texSwap] = (a >> 2).mask2;
      final order = tref[s >> 1] >> (s.mask1) * 12;
      stages[o + GxStage.texMap] = order.mask3;
      stages[o + GxStage.texCoord] = (order >> 3).mask3;
      stages[o + GxStage.texEnable] = (order >> 6).mask1;
      // Assumption: YAGCD lists the channel IDs with SDK names; the
      // hardware takes 0 for channel 0, 1 for channel 1, 5 for the bump
      // alpha, 6 for the normalized bump alpha and 7 for zero. Other even
      // values are taken as channel 0 and other odd values as channel 1.
      final cc = (order >> 7).mask3;
      stages[o + GxStage.channel] = switch (cc) {
        5 => 3,
        6 => 4,
        7 => 2,
        _ => cc.mask1,
      };
      final k = ksel[s >> 1] >> (s.mask1) * 10;
      stages[o + GxStage.konstColor] = (k >> 4).mask5;
      stages[o + GxStage.konstAlpha] = (k >> 9).mask5;
    }
  }
}

/// The TEV of the CPU renderer: runs the stages of a [GxDrawState].
///
/// A stage computes, per channel, `(d +/- lerp(a, b, c) + bias) * scale`
/// with `lerp(a, b, c) = (a * (256 - c) + b * c) >> 8`, c being expanded
/// from 255 to 256 so that c = 1 selects b exactly. a, b and c take the low
/// 8 bits of their input, d the full signed 11-bit value (assumption, after
/// the description of the GX combiner). The bias 3 selects the compare
/// modes. Clamping is to 0..255 when the clamp bit is set and to
/// -1024..1023 otherwise. The result is the output of the last stage.
class GxTevUnit {
  final GxSampler sampler;

  /// The rasterized colors of the pixel: channel 0 RGBA, channel 1 RGBA.
  final ras = Int32List(8);

  /// The texture coordinates of the pixel, normalized and divided by q.
  final texS = Float64List(8), texT = Float64List(8);

  /// The [GxLodValue] of the texture of each stage, for the triangle.
  final lod = Int32List(16);

  /// The result of [run].
  int outR = 0, outG = 0, outB = 0, outA = 0;

  /// The value of the Z texture after [run]: the texel the last stage
  /// samples (before the swap), as the type of TEV_Z_ENV_1 reads it; 0
  /// when the last stage samples no texture.
  ///
  /// Assumption: the Z formats are sampled in the layouts of I8, IA8 and
  /// RGBA8; u8 takes the intensity, u16 the first byte as the high byte
  /// (the alpha of IA8) and the second as the low byte, and u24 the red,
  /// green and blue bytes from high to low (the alpha of RGBA8 is the
  /// unused byte).
  int zTexel = 0;
  int _zType = 0;

  final _regs = Int32List(16);
  final _tex = Int32List(4), _ras = Int32List(4), _k = Int32List(4);
  final _a = Int32List(4), _b = Int32List(4);
  int _ka = 0;

  // The state bound by [bind].
  Int32List _stage = Int32List(16 * GxStage.fields);
  Int32List _swap = Int32List(16);
  Int32List _initial = Int32List(16), _konstRegs = Int32List(16);
  Int32List _textures = Int32List(8 * GxTex.fields);
  int _stages = 1, _alphaFunc = 0x3f0000;

  /// The konstant fractions 1, 7/8, 3/4, 5/8, 1/2, 3/8, 1/4, 1/8 in bytes.
  final _fraction = Int32List.fromList([255, 223, 191, 159, 128, 96, 64, 32]);

  GxTevUnit(this.sampler);

  void bind(GxDrawState s) {
    _stage = s.stages;
    _swap = s.swap;
    _initial = s.registers;
    _konstRegs = s.konst;
    _textures = s.textures;
    _stages = s.stageCount;
    _alphaFunc = s.alphaFunc;
    _zType = s.zEnv1.mask2;
    _indirect = s.indirect;
    _texCoords = s.texCoords;
  }

  Int32List _indirect = Int32List(GxIndirect.fields);
  int _texCoords = 0;

  /// The components S, T and U of the indirect lookups of the pixel.
  final _indS = Int32List(4), _indT = Int32List(4), _indU = Int32List(4);

  /// The texture coordinate of the stage before, in 1/128 texel.
  int _prevX = 0, _prevY = 0;

  /// The coordinate of the stage after the indirect offset, and its bump
  /// alpha, set by [_coordinates].
  int _x = 0, _y = 0, _bump = 0;

  /// Samples the indirect textures of the pixel (RAS1_IREF, RAS1_SS).
  ///
  /// Assumption: an indirect texture is sampled at level 0 with its
  /// magnification filter, at its coordinate divided by 2^SS and 2^TS; its
  /// alpha, blue and green bytes are the components S, T and U.
  void _lookups() {
    final ind = _indirect, n = ind[GxIndirect.stages];
    for (var j = 0; j < 4 && j < n; j++) {
      final ref = ind[GxIndirect.reference] >> j * 6;
      final map = ref.mask3, coord = (ref >> 3).mask3;
      final ss = ind[GxIndirect.scale + (j >> 1)] >> (j.mask1) * 8;
      final d = map * GxTex.fields;
      var x = 0, y = 0;
      if (coord < _texCoords) {
        x = GxSampler.coordinate(texS[coord], _textures[d + GxTex.width]) >>
            (ss.mask4);
        y = GxSampler.coordinate(texT[coord], _textures[d + GxTex.height]) >>
            ((ss >> 4).mask4);
      }
      sampler.sample(_textures, d, x, y, GxLodValue.magnify);
      _indS[j] = sampler.a;
      _indT[j] = sampler.b;
      _indU[j] = sampler.g;
    }
  }

  static int _s11(int v) => (v.mask11) - ((v & 0x400) << 1);

  /// The texture coordinate of stage [s] in [_x], [_y] and its bump alpha
  /// in [_bump], after IND_CMD.
  ///
  /// Assumptions: the components keep their low 8, 5, 4 or 3 bits (format
  /// 0..3), and the bias adds -128 in format 0 and 1 otherwise. The bump
  /// alpha is the high 5 bits of the selected component in format 0 and
  /// the bits the format leaves otherwise. A static matrix gives the offset
  /// `(MA s + MC t + ME u, MB s + MD t + MF u)` with s.10 elements, scaled
  /// by 2^(scale - 17), in texels of the texture of the stage. The regular
  /// coordinate wraps to 256 .. 16 texels or to 0 first, and the
  /// coordinate of the stage before is added when FB asks. The dynamic
  /// matrices and the LOD from the unmodified coordinate (LB) are not
  /// modelled.
  void _coordinates(int s, int coord, int map) {
    final d = map * GxTex.fields;
    var x = 0, y = 0;
    if (coord < _texCoords) {
      x = GxSampler.coordinate(texS[coord], _textures[d + GxTex.width]);
      y = GxSampler.coordinate(texT[coord], _textures[d + GxTex.height]);
    }
    final ind = _indirect, cmd = ind[GxIndirect.command + s];
    _bump = 0;
    if (cmd != 0) {
      final bt = cmd.mask2, format = (cmd >> 2).mask2, bias = (cmd >> 4).mask3;
      var cs = 0, ct = 0, cu = 0;
      if (bt < ind[GxIndirect.stages]) {
        cs = _indS[bt];
        ct = _indT[bt];
        cu = _indU[bt];
      }
      final bits = const [8, 5, 4, 3][format];
      final low = (1 << bits) - 1, high = format == 0 ? 0xf8 : 0xff & ~low;
      switch ((cmd >> 7).mask2) {
        case 1:
          _bump = cs & high;
        case 2:
          _bump = ct & high;
        case 3:
          _bump = cu & high;
      }
      final add = format == 0 ? -128 : 1;
      var vs = cs & low, vt = ct & low, vu = cu & low;
      if (bias.bit0) vs += add;
      if (bias.bit1) vt += add;
      if (bias.bit2) vu += add;
      final m = (cmd >> 9).mask4;
      var ox = 0, oy = 0;
      if (m >= 1 && m <= 3) {
        final at = GxIndirect.matrix + (m - 1) * 3;
        final ma = ind[at], mb = ind[at + 1], mc = ind[at + 2];
        final scale = ((ma >> 22).mask2) | ((mb >> 22).mask2) << 2 | ((mc >> 22).mask1) << 4;
        ox = _s11(ma) * vs + _s11(mb) * vt + _s11(mc) * vu;
        oy = _s11(ma >> 11) * vs + _s11(mb >> 11) * vt + _s11(mc >> 11) * vu;
        // s.10 elements in 1/128 texel: 2^(scale - 17 - 3)
        final sh = scale - 20;
        if (sh >= 0) {
          ox <<= sh;
          oy <<= sh;
        } else {
          ox >>= -sh;
          oy >>= -sh;
        }
      }
      x = _wrapIndirect(x, (cmd >> 13).mask3) + ox.toSigned(32);
      y = _wrapIndirect(y, (cmd >> 16).mask3) + oy.toSigned(32);
      if (cmd.bit20) {
        x += _prevX;
        y += _prevY;
      }
      // the 32-bit arithmetic of the GPU
      x = x.toSigned(32);
      y = y.toSigned(32);
    }
    _prevX = _x = x;
    _prevY = _y = y;
  }

  /// Wraps a coordinate in 1/128 texel to 256 >> (mode - 1) texels, to 0
  /// for mode 6; mode 0 and 7 leave it.
  @pragma('vm:prefer-inline')
  static int _wrapIndirect(int v, int mode) {
    if (mode == 0 || mode == 7) return v;
    if (mode == 6) return 0;
    return v & ((256 << 7 >> (mode - 1)) - 1);
  }

  void _konst(int sel, Int32List out) {
    if (sel < 8) {
      out[0] = out[1] = out[2] = _fraction[sel];
    } else if (sel < 12) {
      out[0] = out[1] = out[2] = 0; // reserved
    } else if (sel < 16) {
      final n = (sel - 12) * 4;
      out[0] = _konstRegs[n];
      out[1] = _konstRegs[n + 1];
      out[2] = _konstRegs[n + 2];
    } else {
      out[0] = out[1] = out[2] = _konstRegs[(sel.mask2) * 4 + ((sel - 16) >> 2)];
    }
  }

  int _konstAlpha(int sel) {
    if (sel < 8) return _fraction[sel];
    if (sel < 16) return 0; // reserved
    return _konstRegs[(sel.mask2) * 4 + ((sel - 16) >> 2)];
  }

  @pragma('vm:prefer-inline')
  int _colorIn(int sel, int ch) {
    switch (sel) {
      case 0:
        return _regs[ch];
      case 1:
        return _regs[3];
      case 2:
        return _regs[4 + ch];
      case 3:
        return _regs[7];
      case 4:
        return _regs[8 + ch];
      case 5:
        return _regs[11];
      case 6:
        return _regs[12 + ch];
      case 7:
        return _regs[15];
      case 8:
        return _tex[ch];
      case 9:
        return _tex[3];
      case 10:
        return _ras[ch];
      case 11:
        return _ras[3];
      case 12:
        return 255;
      case 13:
        return 128;
      case 14:
        return _k[ch];
      default:
        return 0;
    }
  }

  @pragma('vm:prefer-inline')
  int _alphaIn(int sel) {
    switch (sel) {
      case 0:
        return _regs[3];
      case 1:
        return _regs[7];
      case 2:
        return _regs[11];
      case 3:
        return _regs[15];
      case 4:
        return _tex[3];
      case 5:
        return _ras[3];
      case 6:
        return _ka;
      default:
        return 0;
    }
  }

  @pragma('vm:prefer-inline')
  static int _lerp(
      int a, int b, int c, int d, int bias, int sub, int shift, int clamp) {
    a &= 255;
    b &= 255;
    c &= 255;
    c += c >> 7;
    final lerp = (a * (256 - c) + b * c) >> 8;
    var v = sub != 0 ? d - lerp : d + lerp;
    if (bias == 1) {
      v += 128;
    } else if (bias == 2) {
      v -= 128;
    }
    switch (shift) {
      case 1:
        v <<= 1;
      case 2:
        v <<= 2;
      case 3:
        v >>= 1;
    }
    return _clamp(v, clamp);
  }

  @pragma('vm:prefer-inline')
  static int _clamp(int v, int clamp) => clamp != 0
      ? (v < 0 ? 0 : (v > 255 ? 255 : v))
      : (v < -1024 ? -1024 : (v > 1023 ? 1023 : v));

  /// The packed value of the compare modes 0..5 of the inputs [v].
  @pragma('vm:prefer-inline')
  static int _packed(Int32List v, int mode) {
    switch (mode >> 1) {
      case 0:
        return v[0].mask8;
      case 1:
        return (v[1].mask8) << 8 | v[0].mask8;
      default:
        return (v[2].mask8) << 16 | (v[1].mask8) << 8 | v[0].mask8;
    }
  }

  /// Runs the active stages on [ras], [texS] and [texT] into [outR],
  /// [outG], [outB] and [outA].
  void run() {
    final regs = _regs, st = _stage, swap = _swap, init = _initial;
    for (var i = 0; i < 16; i++) {
      regs[i] = init[i];
    }
    var r = 0, g = 0, b = 0, a = 0;
    if (_indirect[GxIndirect.stages] != 0) _lookups();
    _prevX = _prevY = 0;
    for (var s = 0; s < _stages; s++) {
      final o = s * GxStage.fields;
      _coordinates(s, st[o + 21], st[o + 20]);
      // the texture input
      if (st[o + 22] != 0) {
        sampler.sample(_textures, st[o + 20] * GxTex.fields, _x, _y, lod[s]);
        final sw = st[o + 19] * 4;
        final t0 = sampler.r, t1 = sampler.g, t2 = sampler.b, t3 = sampler.a;
        if (s == _stages - 1) {
          zTexel = switch (_zType) {
            0 => t0,
            1 => t3 << 8 | t0,
            2 => t0 << 16 | t1 << 8 | t2,
            _ => 0,
          };
        }
        _tex[0] = _pick(swap[sw], t0, t1, t2, t3);
        _tex[1] = _pick(swap[sw + 1], t0, t1, t2, t3);
        _tex[2] = _pick(swap[sw + 2], t0, t1, t2, t3);
        _tex[3] = _pick(swap[sw + 3], t0, t1, t2, t3);
      } else {
        _tex[0] = _tex[1] = _tex[2] = _tex[3] = 0;
        if (s == _stages - 1) zTexel = 0;
      }
      // the rasterized color
      final chan = st[o + 23];
      if (chan == 2) {
        _ras[0] = _ras[1] = _ras[2] = _ras[3] = 0;
      } else if (chan >= 3) {
        final v = chan == 3 ? _bump : _bump | _bump >> 5;
        _ras[0] = _ras[1] = _ras[2] = _ras[3] = v;
      } else {
        final c = chan * 4, sw = st[o + 18] * 4;
        final r0 = ras[c], r1 = ras[c + 1], r2 = ras[c + 2], r3 = ras[c + 3];
        _ras[0] = _pick(swap[sw], r0, r1, r2, r3);
        _ras[1] = _pick(swap[sw + 1], r0, r1, r2, r3);
        _ras[2] = _pick(swap[sw + 2], r0, r1, r2, r3);
        _ras[3] = _pick(swap[sw + 3], r0, r1, r2, r3);
      }
      _konst(st[o + 24], _k);
      _ka = _konstAlpha(st[o + 25]);

      // color
      final sa = st[o], sb = st[o + 1], sc = st[o + 2], sd = st[o + 3];
      final bias = st[o + 4], sub = st[o + 5], clamp = st[o + 6];
      final shift = st[o + 7];
      for (var ch = 0; ch < 3; ch++) {
        _a[ch] = _colorIn(sa, ch);
        _b[ch] = _colorIn(sb, ch);
      }
      if (bias != 3) {
        r = _lerp(_a[0], _b[0], _colorIn(sc, 0), _colorIn(sd, 0), bias, sub,
            shift, clamp);
        g = _lerp(_a[1], _b[1], _colorIn(sc, 1), _colorIn(sd, 1), bias, sub,
            shift, clamp);
        b = _lerp(_a[2], _b[2], _colorIn(sc, 2), _colorIn(sd, 2), bias, sub,
            shift, clamp);
      } else {
        final mode = shift << 1 | sub;
        if (mode < 6) {
          final pa = _packed(_a, mode), pb = _packed(_b, mode);
          final pass = !mode.bit0 ? pa > pb : pa == pb;
          r = _clamp(
              _colorIn(sd, 0) + (pass ? _colorIn(sc, 0).mask8 : 0), clamp);
          g = _clamp(
              _colorIn(sd, 1) + (pass ? _colorIn(sc, 1).mask8 : 0), clamp);
          b = _clamp(
              _colorIn(sd, 2) + (pass ? _colorIn(sc, 2).mask8 : 0), clamp);
        } else {
          r = _compare(
              mode, _a[0], _b[0], _colorIn(sc, 0), _colorIn(sd, 0), clamp);
          g = _compare(
              mode, _a[1], _b[1], _colorIn(sc, 1), _colorIn(sd, 1), clamp);
          b = _compare(
              mode, _a[2], _b[2], _colorIn(sc, 2), _colorIn(sd, 2), clamp);
        }
      }

      // alpha
      final aa = _alphaIn(st[o + 9]), ab = _alphaIn(st[o + 10]);
      final ac = _alphaIn(st[o + 11]), ad = _alphaIn(st[o + 12]);
      final abias = st[o + 13], asub = st[o + 14], aclamp = st[o + 15];
      final ashift = st[o + 16];
      if (abias != 3) {
        a = _lerp(aa, ab, ac, ad, abias, asub, ashift, aclamp);
      } else {
        final mode = ashift << 1 | asub;
        if (mode < 6) {
          // Assumption: the packed compares of the alpha combiner compare
          // the color inputs A and B of the color combiner of the stage.
          final pa = _packed(_a, mode), pb = _packed(_b, mode);
          final pass = !mode.bit0 ? pa > pb : pa == pb;
          a = _clamp(ad + (pass ? ac.mask8 : 0), aclamp);
        } else {
          a = _compare(mode, aa, ab, ac, ad, aclamp);
        }
      }

      final cd = st[o + 8] * 4, ad4 = st[o + 17] * 4 + 3;
      regs[cd] = r;
      regs[cd + 1] = g;
      regs[cd + 2] = b;
      regs[ad4] = a;
    }
    outR = r < 0 ? 0 : (r > 255 ? 255 : r);
    outG = g < 0 ? 0 : (g > 255 ? 255 : g);
    outB = b < 0 ? 0 : (b > 255 ? 255 : b);
    outA = a < 0 ? 0 : (a > 255 ? 255 : a);
  }

  @pragma('vm:prefer-inline')
  static int _pick(int sel, int c0, int c1, int c2, int c3) {
    switch (sel) {
      case 0:
        return c0;
      case 1:
        return c1;
      case 2:
        return c2;
      default:
        return c3;
    }
  }

  @pragma('vm:prefer-inline')
  static int _compare(int mode, int a, int b, int c, int d, int clamp) {
    a &= 255;
    b &= 255;
    final pass = mode == 6 ? a > b : a == b;
    return _clamp(d + (pass ? c.mask8 : 0), clamp);
  }

  /// The alpha compare (BP 0xf3) of the alpha [a].
  bool alphaTest(int a) {
    final f = _alphaFunc;
    final p0 = _test((f >> 16).mask3, a, f.mask8);
    final p1 = _test((f >> 19).mask3, a, (f >> 8).mask8);
    switch ((f >> 22).mask2) {
      case 0:
        return p0 && p1;
      case 1:
        return p0 || p1;
      case 2:
        return p0 != p1;
      default:
        return p0 == p1;
    }
  }

  /// Whether the alpha compare passes every alpha value.
  bool get alphaAlwaysPasses {
    final f = _alphaFunc;
    final op0 = (f >> 16).mask3, op1 = (f >> 19).mask3;
    switch ((f >> 22).mask2) {
      case 0:
        return op0 == 7 && op1 == 7;
      case 1:
        return op0 == 7 || op1 == 7;
      default:
        return false;
    }
  }

  @pragma('vm:prefer-inline')
  static bool _test(int op, int a, int ref) {
    switch (op) {
      case 0:
        return false;
      case 1:
        return a < ref;
      case 2:
        return a == ref;
      case 3:
        return a <= ref;
      case 4:
        return a > ref;
      case 5:
        return a != ref;
      case 6:
        return a >= ref;
      default:
        return true;
    }
  }
}
