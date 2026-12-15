@TestOn('browser || node')
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/n64/bus.dart';
import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:test/test.dart';

void main() {
  test('host words and their subviews cross the JS boundary without cloning', () {
    final words = hostWords(8);
    expect(words, everyElement(0));
    words[2] = 0x89abcdef;
    final view = Uint32List.sublistView(words, 2, 4);
    final js = view.toJS;
    expect(js.toDart, [0x89abcdef, 0]);
    js.toDart[1] = 0xfedcba98;
    expect(words[3], 0xfedcba98);
    final bytes = Uint8List.sublistView(view);
    expect(bytes.sublist(0, 4), [0xef, 0xcd, 0xab, 0x89]);
  });

  test('scanout pixels use host storage for image decoding', () {
    final image = N64Bus().picture();
    final js = image.buffer.toJS;
    js.toDart[0] = 0x12345678;
    expect(image.buffer[0], 0x12345678);
  });
}
