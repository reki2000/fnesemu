// Checks that the compute GS shows a transfer that stops short to the next
// draw as the software raster does, on the GPU of the adapter.
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/ps2/gs/gs.dart';
import 'package:test/test.dart';

import '../../../packages/fnesemu_core/tool/headless/gpu_sink.dart';

Gs _gs() => Gs()
  ..writePrivileged(0, 1)
  ..writeRegister(0x4c, 1 << 16)
  ..writeRegister(0x4e, 1 << 32)
  ..writeRegister(0x40, 63 << 16 | 95 << 48);

/// uploads 8 x 4 CT32 pixels to block 128 with [words] of their 32 words,
/// then draws them to the frame buffer as a sprite
void _scene(Gs gs, int words) {
  gs
    ..writeRegister(0x50, 128 << 32 | 1 << 48)
    ..writeRegister(0x51, 0)
    ..writeRegister(0x52, 8 | 4 << 32)
    ..writeRegister(0x53, 0);
  final data =
      Uint32List.fromList(List.generate(words, (i) => 0xff000000 | i * 7919));
  // the Gs without a sink takes the words one by one
  if (!gs.hostQuads(data, 0, words ~/ 4)) {
    for (final word in data) {
      gs.hostWord(word);
    }
  }
  gs
    ..writeRegister(0x06, 128 | 1 << 14 | 3 << 26 | 2 << 30 | 1 << 34)
    ..writeRegister(0x14, 0)
    ..writeRegister(0x3f, 0)
    ..writeRegister(0x00, Gs.primSprite | 1 << 4 | 1 << 8)
    ..writeRegister(0x01, 0x80808080)
    ..writeRegister(0x03, 0)
    ..writeRegister(0x05, 0)
    ..writeRegister(0x03, 8 * 16 | 4 * 16 << 16)
    ..writeRegister(0x05, 8 * 16 | 4 * 16 << 16);
}

void main() {
  final sink = WgpuComputeSink.open();
  if (sink == null) {
    test('a transfer that stops short on the GPU', () {}, skip: 'no adapter');
    return;
  }

  for (final words in [32, 28]) {
    test('a transfer of $words of 32 words shows the same pixels as the CPU',
        () {
      final software = _gs();
      _scene(software, words);
      final hardware = _gs()..computeSink = sink;
      _scene(hardware, words);
      hardware.compute!.sync();
      final a = software.mem.words, b = hardware.mem.words;
      // the frame buffer page and the page of the texture
      for (final page in [0, 4]) {
        for (var i = page * 2048; i < (page + 1) * 2048; i++) {
          if (a[i] != b[i]) {
            fail('word $i of page $page: ${a[i]} on the CPU, ${b[i]} on the GPU');
          }
        }
      }
    });
  }
}
