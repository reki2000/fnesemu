import 'dart:math' as math;
import 'dart:typed_data';

import '../../../util/int.dart';

/// The fog of the TEV (BP 0xe8..0xf2, YAGCD 5.11.2), decoded into
/// integers so that the renderers compute the same fog with integer
/// arithmetic.
///
/// The eye-space depth of the screen depth z (24 bits) is, after YAGCD,
/// `ze = A / (B_MAG - (z >> B_SHF))` with B_MAG and z as 0.24 fractions,
/// that is `A * 2^24 / (B_MAG - (z >> B_SHF))`. Assumption for the
/// orthographic projection: `ze = A * z / 2^24`. The range adjustment
/// multiplies ze by the factor (u4.8) of the table entry of the distance
/// of the pixel from the center column, 32 pixels an entry (assumption);
/// then `f = ze - C`, clamped to 0..1, goes through the fog function.
///
/// Assumptions on the precision: ze is kept in 1/4096 up to 256, f in
/// 1/4096 and the fog function takes f in 1/256 and gives the fog amount F
/// in 0..256; the color becomes `(c * (256 - F) + fog * F + 128) >> 8` for
/// red, green and blue. A depth that makes the denominator 0 or negative
/// is taken as infinitely far. The fog works on the rasterized depth,
/// before a Z texture.
abstract final class GxFog {
  /// The fields of a decoded fog ([decode]).
  static const select = 0, ortho = 1, numerator = 2, shift = 3, c = 4;
  static const bMag = 5, bShift = 6, color = 7, range = 8, center = 9;
  static const k = 10, fields = 20;

  static const _zeMax = 1 << 20;

  /// The fog amounts of the functions 4..7 (exp, exp2, backward exp,
  /// backward exp2) for f = i / 256, 257 entries each.
  static final Int32List table = () {
    final t = Int32List(4 * 257);
    for (var i = 0; i <= 256; i++) {
      final f = i / 256;
      final values = [
        1 - math.pow(2, -8 * f),
        1 - math.pow(2, -8 * f * f),
        math.pow(2, -8 * (1 - f)),
        math.pow(2, -8 * (1 - f) * (1 - f)),
      ];
      for (var n = 0; n < 4; n++) {
        t[n * 257 + i] = (values[n] * 256 + 0.5).floor().clamp(0, 256);
      }
    }
    return t;
  }();

  /// The value of the 20-bit float of the fog parameters: sign in bit 19,
  /// an 8-bit exponent and an 11-bit mantissa (as the upper bits of an
  /// IEEE single); 0 for a zero exponent.
  static double _float(int v) {
    final e = (v >> 11).mask8;
    if (e == 0) return 0;
    final m = 1 + (v.mask11) / 2048;
    final x = m * math.pow(2, e - 127);
    return v.bit19 ? -x : x;
  }

  /// Decodes the fog registers of [bp] into [out] ([fields] values);
  /// [offsetX] is the screen x of EFB column 0.
  static void decode(Uint32List bp, int offsetX, Int32List out) {
    final p3 = bp[0xf1];
    var sel = (p3 >> 21).mask3;
    if (sel == 1 || sel == 3) sel = 0;
    final orthographic = (p3 >> 20).mask1;
    final a = _float(bp[0xee]);
    var n = 0, s = 0;
    if (a > 0 && a < double.infinity) {
      final e = (math.log(a) / math.ln2).floor();
      if (orthographic == 0) {
        // N = a * 2^(24 + s) below 2^31
        s = 5 - e;
        n = (a * math.pow(2, 24 + s)).floor();
      } else {
        // N = a * 2^s below 2^16
        s = 14 - e;
        n = (a * math.pow(2, s)).floor();
      }
      if (n >= 1 << 31) n = (1 << 31) - 1;
    }
    var cf = (_float(p3) * 4096).round();
    if (cf > 1 << 24) cf = 1 << 24;
    if (cf < -(1 << 24)) cf = -(1 << 24);
    // Assumption: YAGCD gives no layout for BP 0xe8 and lists a center and
    // an enable in BP 0xec with names it marks as guesses. Here BP 0xe8
    // holds the center column (bits 0-9) and the enable (bit 10), and BP
    // 0xe9..0xed hold the ten 12-bit factors, two to a register.
    final r = bp[0xe8];
    out
      ..[select] = sel
      ..[ortho] = orthographic
      ..[numerator] = n
      ..[shift] = s
      ..[c] = cf
      ..[bMag] = bp[0xef].mask24
      ..[bShift] = bp[0xf0].mask5
      ..[color] = ((bp[0xf2] >> 16).mask8) |
          ((bp[0xf2] >> 8).mask8) << 8 |
          (bp[0xf2].mask8) << 16
      ..[range] = (r >> 10).mask1
      ..[center] = (r.mask10) - offsetX;
    for (var i = 0; i < 10; i++) {
      out[k + i] = (bp[0xe9 + (i >> 1)] >> (i & 1) * 12).mask12;
    }
  }

  /// The fog amount (0..256) of the decoded fog [d] at the depth [z] in
  /// EFB column [x].
  static int amount(Int32List d, int z, int x) {
    final sel = d[select];
    if (sel == 0) return 0;
    final n = d[numerator], s = d[shift];
    int ze;
    if (d[ortho] == 0) {
      final den = d[bMag] - (z >> d[bShift]);
      if (den <= 0) {
        ze = _zeMax;
      } else {
        ze = _scale(n ~/ den, s - 12);
      }
    } else {
      ze = _scale((z >> 8) * n, s + 4);
    }
    if (d[range] != 0) {
      var dx = x - d[center];
      if (dx < 0) dx = -dx;
      final i = dx >> 5;
      ze = (ze * d[k + (i > 9 ? 9 : i)]) >> 8;
    }
    var f = ze - d[c];
    if (f < 0) f = 0;
    if (f > 4096) f = 4096;
    return sel == 2 ? f >> 4 : table[(sel - 4) * 257 + (f >> 4)];
  }

  /// [q] in 1/2^(12 + [shift]) as a value in 1/4096 up to 256.
  @pragma('vm:prefer-inline')
  static int _scale(int q, int shift) {
    if (shift >= 0) {
      final v = shift >= 31 ? 0 : q >> shift;
      return v > _zeMax ? _zeMax : v;
    }
    final up = -shift;
    if (up >= 20 || q > _zeMax >> up) return _zeMax;
    return q << up;
  }
}
