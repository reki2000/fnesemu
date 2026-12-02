import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:test/test.dart';

void main() {
  test('setBytes copies the range and leaves the rest', () {
    final src = Uint8List.fromList([for (var i = 0; i < 300; i++) i * 7 + 3]);
    for (final count in [0, 1, 5, 63, 64, 65, 67, 130, 200]) {
      for (final (start, srcStart) in [(0, 0), (1, 3), (6, 2), (3, 97)]) {
        final dst = Uint8List(320)..fillRange(0, 320, 0xee);
        dst.setBytes(start, src, srcStart, count);
        final expected = Uint8List(320)..fillRange(0, 320, 0xee);
        expected.setRange(start, start + count, src, srcStart);
        expect(dst, expected, reason: '$count $start $srcStart');
      }
    }
  });

  test('setBytes copies between views of other buffers', () {
    final words = Uint32List(40);
    final view = Uint8List.view(words.buffer, 2, 150);
    final src = Uint8List.fromList([for (var i = 0; i < 160; i++) 255 - i]);
    view.setBytes(1, src, 5, 101);
    expect(view.sublist(1, 102), src.sublist(5, 106));
    expect(view[0], 0);
    expect(view[102], 0);
  });
}
