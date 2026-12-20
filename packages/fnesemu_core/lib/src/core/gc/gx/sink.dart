import 'dart:typed_data';

import '../../../util/int.dart';

/// The layout of a screen-space vertex that the front end hands to a
/// [GxRasterSink]: x and y in EFB pixels (rounded to the subpixel grid),
/// z in 24-bit depth units, 1/w, color 0 and color 1 as RGBA in 0..255,
/// and s, t, q of the eight texture coordinates.
abstract final class GxVertex {
  static const x = 0, y = 1, z = 2, invW = 3, color0 = 4, color1 = 8;
  static const tex = 12, stride = 36;

  /// The subpixel grid of the screen positions: 1/16 pixel (assumption;
  /// the setup unit works on 12.4 fixed point).
  static const subpixel = 16.0;
}

/// The fields of one texture descriptor in [GxDrawState.textures].
abstract final class GxTex {
  static const format = 0, width = 1, height = 2, address = 3, wrapS = 4;
  static const wrapT = 5, tlutAddress = 6, tlutFormat = 7;

  /// The filter bits of TX_SETMODE0 (bits 4-7): bit 0 the linear
  /// magnification, bits 1-3 the minification filter (0 near, 1 near with
  /// the nearest mip level, 2 near between two levels, 4 linear, 5 linear
  /// with the nearest level, 6 linear between two levels).
  static const filter = 8;

  /// The LOD bias in 1/32 (signed), and the minimum and maximum LOD in
  /// 1/16 (TX_SETMODE0 bits 9-16, TX_SETMODE1 bits 0-7 and 8-15).
  static const lodBias = 9, minLod = 10, maxLod = 11;

  /// Edge (0) or diagonal (1) LOD (TX_SETMODE0 bit 8).
  static const diagonalLod = 12;

  /// The [GxDrawState.tlutGeneration] counts TLUT loads; a renderer that
  /// keeps a copy of the TLUT memory refreshes it when the count changes.
  static const fields = 13;
}

/// The LOD of the texture of a stage for one triangle, as [GxLod] computes
/// it: the LOD in 1/32 after the bias and the clamps, and [magnify] when
/// the biased LOD is not above 0.
abstract final class GxLodValue {
  static const magnify = 0x8000, mask = 0x7fff;
}

/// The indirect texture registers in [GxDrawState.indirect]: IND_CMD of
/// the 16 TEV stages (BP 0x10..0x1f), IND_MTXA/B/C of the three matrices
/// (BP 0x06..0x0e), RAS1_SS0/1 (BP 0x25, 0x26), RAS1_IREF (BP 0x27) and
/// the number of indirect stages (GEN_MODE bits 16-18).
abstract final class GxIndirect {
  static const command = 0, matrix = 16, scale = 25, reference = 27;
  static const stages = 28, fields = 29;
}

/// The fields of one decoded TEV stage in [GxDrawState.stages].
abstract final class GxStage {
  static const colorA = 0, colorB = 1, colorC = 2, colorD = 3;
  static const colorBias = 4, colorSub = 5, colorClamp = 6, colorShift = 7;
  static const colorDest = 8;
  static const alphaA = 9, alphaB = 10, alphaC = 11, alphaD = 12;
  static const alphaBias = 13, alphaSub = 14, alphaClamp = 15;
  static const alphaShift = 16, alphaDest = 17;
  static const rasSwap = 18, texSwap = 19;
  static const texMap = 20, texCoord = 21, texEnable = 22;

  /// 0 color channel 0, 1 color channel 1, 2 zero, 3 the bump alpha of the
  /// indirect lookup of the stage, 4 the bump alpha normalized to 0..255.
  static const channel = 23;
  static const konstColor = 24, konstAlpha = 25;
  static const fields = 26;
}

/// An immutable snapshot of the state a draw is rendered with. The front
/// end builds a new one when a register that it covers changes; [id]
/// identifies it.
class GxDrawState {
  final int id;

  /// The decoded TEV stages ([GxStage.fields] per stage) and their count.
  final Int32List stages;
  final int stageCount;

  /// The swap tables: four tables of the source channel of R, G, B and A.
  final Int32List swap;

  /// The values the TEV registers PREV, C0, C1, C2 start with (RGBA) and
  /// the konstant colors K0..K3 (RGBA).
  final Int32List registers, konst;

  /// TEV_ALPHAFUNC (BP 0xf3).
  final int alphaFunc;

  /// The eight texture descriptors, [GxTex.fields] each.
  final Int32List textures;
  final int tlutGeneration;

  /// PE_ZMODE, PE_CMODE0, PE_CMODE1 and PE_CONTROL (BP 0x40..0x43).
  final int zMode, colorMode, alphaMode, control;

  /// The scissor rectangle in EFB pixels, inclusive.
  final int scissorLeft, scissorTop, scissorRight, scissorBottom;

  /// The number of interpolated colors and texture coordinates.
  final int colors, texCoords;

  /// TEV_Z_ENV_0 and TEV_Z_ENV_1 (BP 0xf4, 0xf5): the bias, and the type
  /// (bits 0-1) and operation (bits 2-3) of the Z texture.
  final int zEnv0, zEnv1;

  /// The decoded fog (GxFog.fields values).
  final Int32List fog;

  /// The indirect texture registers ([GxIndirect]).
  final Int32List indirect;

  static final _noFog = Int32List(20), _noIndirect = Int32List(29);

  GxDrawState({
    required this.id,
    required this.stages,
    required this.stageCount,
    required this.swap,
    required this.registers,
    required this.konst,
    required this.alphaFunc,
    required this.textures,
    required this.tlutGeneration,
    required this.zMode,
    required this.colorMode,
    required this.alphaMode,
    required this.control,
    required this.scissorLeft,
    required this.scissorTop,
    required this.scissorRight,
    required this.scissorBottom,
    required this.colors,
    required this.texCoords,
    this.zEnv0 = 0,
    this.zEnv1 = 0,
    Int32List? fog,
    Int32List? indirect,
  })  : fog = fog ?? _noFog,
        indirect = indirect ?? _noIndirect;

  /// The operation of the Z texture: 0 off, 1 add, 2 replace.
  int get zOp => (zEnv1 >> 2).mask2;

  /// Whether a stage of the active ones samples a texture.
  bool get usesTexture {
    for (var s = 0; s < stageCount; s++) {
      if (stages[s * GxStage.fields + GxStage.texEnable] != 0) return true;
    }
    return false;
  }
}

/// The parameters of an EFB copy (BP 0x49..0x52).
class GxCopy {
  /// The source rectangle in the EFB.
  final int x, y, width, height;

  /// The physical destination address and the stride of a line (XFB) or of
  /// a row of tiles (texture) in bytes.
  final int address, stride;

  /// True for a copy to the XFB, false for a copy to a texture.
  final bool toXfb;

  /// The vertical scale of an XFB copy in 1/256 (256 = 1:1), 0 if off.
  final int yScale;

  /// The texture copy format (BP 0x52 bits 3-6), its intensity bit (15)
  /// and the 2x2 box downscale (bit 9).
  final int format;
  final bool intensity, half;

  /// PE_CONTROL at the time of the copy (the EFB pixel format).
  final int control;

  const GxCopy({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.address,
    required this.stride,
    required this.toXfb,
    required this.yScale,
    required this.format,
    required this.intensity,
    required this.half,
    required this.control,
  });
}

/// The narrow interface between the GX front end and a renderer. The front
/// end calls it in command order.
abstract class GxRasterSink {
  /// Renders [count] triangles of [vertices] (three [GxVertex] records each,
  /// already clipped, culled and in EFB coordinates) with [state].
  void triangles(GxDrawState state, Float64List vertices, int count);

  /// Copies a rectangle of the EFB to main memory.
  void copy(GxCopy copy);

  /// Clears a rectangle of the EFB to [color] (RGBA, R in the low byte)
  /// and the depth [z].
  void clear(int x, int y, int width, int height, int color, int z);

  /// Reads the EFB color (RGBA, R in the low byte) or depth at ([x], [y]).
  int peek(int x, int y, bool depth);

  /// Writes the EFB color (RGBA, R in the low byte) or depth at ([x], [y]).
  void poke(int x, int y, bool depth, int value);

  /// Clears the EFB to the color 0 and the depth 0xffffff, as at a reset.
  void reset();

  /// Reads the whole EFB: 640x528 colors and depths, for a saved state.
  void readEfb(Uint32List color, Uint32List depth);

  /// Replaces the whole EFB, from a saved state.
  void writeEfb(Uint32List color, Uint32List depth);

  /// Makes the guest RAM bytes [from, to) hold what the copies so far
  /// wrote there, for a renderer that delivers them late.
  void syncRam(int from, int to);
}
