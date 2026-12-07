import 'dart:typed_data';

import 'package:mp_jit_recompiler/src/wasm/module_bytes.dart'
    if (dart.library.js_interop) 'package:mp_jit_recompiler/src/wasm/module_bytes_web.dart';
import 'package:test/test.dart';

void main() {
  test('module bytes preserve section contents through growth', () {
    final bytes = moduleBytes();
    final first = Uint8List.fromList(List.generate(513, (i) => i & 255));
    bytes.addAll([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]);
    bytes.addAll(first);
    bytes.add(0xff);
    bytes.addAll(List.generate(2049, (i) => (i * 7) & 255));
    final output = finishModuleBytes(bytes);
    expect(output.length, bytes.length);
    expect(output, [
      0, 0x61, 0x73, 0x6d, 1, 0, 0, 0,
      ...first,
      0xff,
      ...List.generate(2049, (i) => (i * 7) & 255),
    ]);
  });
}
