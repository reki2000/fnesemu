part of 'gpu_render.dart';

// The CPU half of a render on a compute program: the region array and the
// object lists are walked as [DcGpuRender._tile] walks them, with the same
// checks, and each triangle that is not culled becomes a record of edge and
// plane equations in the coordinates of its tile. The GPU half is in
// dc_compute_shader.dart; it shades each pixel of a tile from these records.

extension on DcGpuRender {
  /// Records every region entry of the render from the current one, and
  /// submits it. An entry whose lists fail a check keeps the error, which
  /// [_tile] throws when it reaches that entry.
  void _recordRender(DcCompute compute) {
    final frame = compute.frame..clear();
    _recording = frame;
    _computeIndex = 0;
    try {
      frame.constants(
          palette: palette,
          fog: fog,
          control: read(0x80),
          shadow: read(0x74),
          alphaReference: read(0x11c));
      final type2 = read(0x7c) & 0x200000 != 0;
      var region = _region;
      for (;;) {
        final control = _word(region);
        try {
          _recordEntry(frame, region, control, type2);
        } on DcUnsupported catch (error) {
          frame.fail(error);
          break;
        }
        if (control & 0x80000000 != 0) break;
        region += type2 ? 24 : 20;
      }
    } on DcUnsupported catch (error) {
      frame.fail(error);
    } finally {
      _recording = null;
      _sortMode = 0;
      _materialArea = _shadowArea = -1;
    }
    compute.submit();
  }

  void _recordEntry(DcComputeFrame frame, int region, int control, bool type2) {
    _primitiveOrder = 0;
    final x = (control >> 2) & 63, y = (control >> 8) & 63;
    final originX = x * 32, originY = y * 32;
    final drawsBackground = control & 0x40000000 == 0;
    final backgroundShadow = drawsBackground && read(0x8c) & 0x08000000 != 0;
    final opaque = _word(region + 4);
    final opaqueModifier = _nonEmptyModifier(_word(region + 8));
    final translucent = _word(region + 12),
        translucentModifier = _nonEmptyModifier(_word(region + 16));
    final punch = type2 ? _word(region + 20) : 0x80000000;
    var mode = 0;
    if (translucent & 0x80000000 == 0) {
      final presort = type2 ? control & 0x20000000 != 0 : read(0x98) & 1 != 0;
      if (presort) {
        if (translucentModifier & 0x80000000 == 0) {
          throw const DcUnsupported(
              'CORE translucent modifiers require auto-sort');
        }
        mode = 1;
      } else {
        mode = translucentModifier & 0x80000000 == 0 ? 3 : 2;
      }
    }
    final hasModifier = opaqueModifier & 0x80000000 == 0;
    frame.beginEntry(
        drawsBackground: drawsBackground,
        backgroundShadow: backgroundShadow && hasModifier,
        opaqueModifier: hasModifier,
        translucentMode: mode,
        writes: control & 0x10000000 == 0,
        backgroundDepth: drawsBackground ? _value(read(0x88)) : 0);
    frame.section(DcComputeFrame.backgroundList);
    if (drawsBackground) _background(originX, originY);
    frame.section(DcComputeFrame.opaqueList);
    _sortMode = 0;
    if (opaque & 0x80000000 == 0) {
      _objects(opaque & 0xfffffc, originX, originY);
    }
    frame.section(DcComputeFrame.punchList);
    if (punch & 0x80000000 == 0) {
      _sortMode = 2;
      _primitiveOrder = 0;
      _objects(punch & 0xfffffc, originX, originY);
    }
    frame.section(DcComputeFrame.translucentList);
    if (mode == 1) {
      _sortMode = 0;
      _objects(translucent & 0xfffffc, originX, originY);
    } else if (mode != 0) {
      _sortMode = mode == 2 ? 3 : 4;
      _primitiveOrder = 0;
      _objects(translucent & 0xfffffc, originX, originY);
    }
    _sortMode = 0;
    frame.section(DcComputeFrame.opaqueModifierList);
    if (hasModifier) {
      _recordModifier(frame, opaqueModifier & 0xfffffc, originX, originY);
    }
    frame.section(DcComputeFrame.translucentModifierList);
    if (mode == 3) {
      _recordModifier(frame, translucentModifier & 0xfffffc, originX, originY);
    }
    frame.endEntry();
  }

  void _recordModifier(
      DcComputeFrame frame, int list, int originX, int originY) {
    final offset = read(0x80) & 1 != 0 ? 0.5 : 0.0;
    modifier.walk(list, read(0x20), (vertices, plane) {
      frame.modifierTriangle(vertices, plane, originX, originY, offset);
    }, frame.modifierClose);
  }

  /// [_triangle] while recording: the triangle after its cull test and
  /// winding, with the vertices of its shading plane.
  @pragma('vm:unsafe:no-bounds-checks')
  void _recordTriangle(
      DcComputeFrame frame,
      _Vertex a,
      _Vertex b,
      _Vertex c,
      _Vertex sa,
      _Vertex sb,
      _Vertex sc,
      double shadeArea,
      int isp,
      int tsp,
      DcGpuTexture? texture,
      Float64List? mipNumerators,
      int order,
      bool plane,
      double? backgroundDepth,
      int originX,
      int originY) {
    final offset = read(0x80) & 1 != 0 ? 0.5 : 0.0;
    final minX = a.x < b.x ? (a.x < c.x ? a.x : c.x) : (b.x < c.x ? b.x : c.x);
    final maxX = a.x > b.x ? (a.x > c.x ? a.x : c.x) : (b.x > c.x ? b.x : c.x);
    final minY = a.y < b.y ? (a.y < c.y ? a.y : c.y) : (b.y < c.y ? b.y : c.y);
    final maxY = a.y > b.y ? (a.y > c.y ? a.y : c.y) : (b.y > c.y ? b.y : c.y);
    final left = DcGpuRender._tileFloor(minX - originX - offset);
    final right = DcGpuRender._tileCeiling(maxX - originX - offset);
    final top = DcGpuRender._tileFloor(minY - originY - offset);
    final bottom = DcGpuRender._tileCeiling(maxY - originY - offset);
    if (left >= right || top >= bottom) return;
    final r = frame.addRecord();
    final words = frame.records, floats = frame.recordFloats;
    words[r] = isp;
    words[r + 1] = tsp;
    words[r + 2] = texture == null ? 0xffffffff : frame.texture(texture, tsp);
    words[r + 3] = order;
    words[r + 4] = ((_materialArea + 1) & 3) |
        (((_shadowArea + 1) & 3) << 2) |
        (_shadowObject ? 16 : 0) |
        (plane ? 32 : 0) |
        (backgroundDepth != null ? 64 : 0) |
        (_topLeft(b, c) ? 0x100 : 0) |
        (_topLeft(c, a) ? 0x200 : 0) |
        (_topLeft(a, b) ? 0x400 : 0);
    words[r + 5] = left | (right << 8) | (top << 16) | (bottom << 24);
    frame.edge(r + 6, b.x, b.y, c.x, c.y, originX, originY);
    frame.edge(r + 9, c.x, c.y, a.x, a.y, originX, originY);
    frame.edge(r + 12, a.x, a.y, b.x, b.y, originX, originY);
    // The weights of the shading plane as linear functions of the position.
    final ox = originX.toDouble(), oy = originY.toDouble();
    final inverse = 1 / shadeArea;
    final ax = (sb.y - sc.y) * inverse,
        ay = (sc.x - sb.x) * inverse,
        a0o = ((sc.y - sb.y) * sb.x - (sc.x - sb.x) * sb.y) * inverse +
            ax * ox +
            ay * oy;
    final bx = (sc.y - sa.y) * inverse,
        by = (sa.x - sc.x) * inverse,
        b0o = ((sa.y - sc.y) * sc.x - (sa.x - sc.x) * sc.y) * inverse +
            bx * ox +
            by * oy;
    final cx = (sa.y - sb.y) * inverse,
        cy = (sb.x - sa.x) * inverse,
        c0o = ((sb.y - sa.y) * sa.x - (sb.x - sa.x) * sa.y) * inverse +
            cx * ox +
            cy * oy;
    final za = sa.z, zb = sb.z, zc = sc.z;
    final zax = za * ax, zay = za * ay, za0 = za * a0o;
    final zbx = zb * bx, zby = zb * by, zb0 = zb * b0o;
    final zcx = zc * cx, zcy = zc * cy, zc0 = zc * c0o;
    floats[r + 15] = zax + zbx + zcx;
    floats[r + 16] = zay + zby + zcy;
    floats[r + 17] = za0 + zb0 + zc0;
    if (texture != null) {
      final uza = sa.u * za, uzb = sb.u * zb, uzc = sc.u * zc;
      floats[r + 18] = uza * ax + uzb * bx + uzc * cx;
      floats[r + 19] = uza * ay + uzb * by + uzc * cy;
      floats[r + 20] = uza * a0o + uzb * b0o + uzc * c0o;
      final vza = sa.v * za, vzb = sb.v * zb, vzc = sc.v * zc;
      floats[r + 21] = vza * ax + vzb * bx + vzc * cx;
      floats[r + 22] = vza * ay + vzb * by + vzc * cy;
      floats[r + 23] = vza * a0o + vzb * b0o + vzc * c0o;
    }
    if (isp & 0x00800000 != 0) {
      floats[r + 24] = zax;
      floats[r + 25] = zay;
      floats[r + 26] = za0;
      floats[r + 27] = zbx;
      floats[r + 28] = zby;
      floats[r + 29] = zb0;
      floats[r + 30] = zcx;
      floats[r + 31] = zcy;
      floats[r + 32] = zc0;
    }
    words[r + 33] = sa.color;
    words[r + 34] = sb.color;
    words[r + 35] = sc.color;
    words[r + 36] = sa.offsetColor;
    words[r + 37] = sb.offsetColor;
    words[r + 38] = sc.offsetColor;
    if (mipNumerators != null) {
      floats[r + 39] = mipNumerators[0];
      floats[r + 40] = mipNumerators[1];
      floats[r + 41] = mipNumerators[2];
      floats[r + 42] = mipNumerators[3];
    } else {
      words[r + 39] = 0;
      words[r + 40] = 0;
      words[r + 41] = 0;
      words[r + 42] = 0;
    }
    floats[r + 43] = backgroundDepth ?? 0;
  }
}
