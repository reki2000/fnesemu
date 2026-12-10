import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gc/gx/sink.dart';
import 'package:fnesemu_core/src/core/gc/gx/vertex.dart';
import 'package:fnesemu_core/src/core/gc/gx/xf.dart';
import 'package:test/test.dart';

void main() {
  test('the color texgen takes s and t from the lit color', () {
    final unimplemented = <String, int>{};
    final xf = GcXf(unimplemented)..reset();
    xf.registerBits[0x09] = 1; // one color channel
    xf.registerBits[0x3f] = 1; // one texture coordinate
    xf.registerBits[0x40] = 2 << 4; // texgen type 2: color 0
    final v = GcRawVertex()
      ..hasColor0 = true
      ..color[0] = 0x80402010;
    final out = Float64List(GxVertex.stride);
    xf.transform(v, out, 0);
    expect(out[GxVertex.tex], closeTo(0x80 / 255, 1e-9));
    expect(out[GxVertex.tex + 1], closeTo(0x40 / 255, 1e-9));
    expect(out[GxVertex.tex + 2], 1.0);
    expect(unimplemented, isEmpty);
  });
}
