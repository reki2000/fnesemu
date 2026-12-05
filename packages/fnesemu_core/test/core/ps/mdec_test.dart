import 'dart:math';

import 'package:fnesemu_core/src/core/ps/mdec.dart';
import 'package:test/test.dart';

/// Decodes pseudo-random macroblocks in [depth] and returns a hash of the
/// output words.
int _decodeHash(int depth, {required bool signed, required int seed}) {
  final mdec = Mdec();
  final random = Random(seed);

  // quantization tables for luminance and chrominance
  mdec.writeCommand(0x40000001);
  for (var i = 0; i < 32; i++) {
    mdec.writeCommand(random.nextInt(0x10000) | random.nextInt(0x10000) << 16);
  }
  // the IDCT scale table is not used by the decoder, but is loaded as games do
  mdec.writeCommand(0x60000000);
  for (var i = 0; i < 32; i++) {
    mdec.writeCommand(random.nextInt(0x10000) | random.nextInt(0x10000) << 16);
  }

  // RLE data: per block a DC value with a quantization factor, a few AC
  // values with short runs, and the end of block code
  final halfwords = <int>[];
  for (var block = 0; block < 6 * 4; block++) {
    halfwords.add(random.nextInt(0x400) | (random.nextInt(63) + 1) << 10);
    for (var n = random.nextInt(12); n > 0; n--) {
      halfwords.add(random.nextInt(0x400) | random.nextInt(4) << 10);
    }
    halfwords.add(0xfe00);
  }
  if (halfwords.length.isOdd) halfwords.add(0xfe00);

  mdec.writeCommand(1 << 29 |
      depth << 27 |
      (signed ? 1 << 24 : 0) |
      1 << 23 |
      halfwords.length ~/ 2);
  var hash = 0x811c9dc5;
  void collect() {
    while (mdec.output.isNotEmpty) {
      hash = ((hash ^ mdec.readData()) * 0x01000193) & 0xffffffff;
    }
  }

  for (var i = 0; i < halfwords.length; i += 2) {
    mdec.writeCommand(halfwords[i] | halfwords[i + 1] << 16);
    collect();
  }
  collect();
  return hash;
}

void main() {
  test('decoded macroblocks keep their output in every depth', () {
    final hashes = [
      for (final depth in [0, 1, 2, 3])
        for (final signed in [false, true])
          _decodeHash(depth, signed: signed, seed: depth * 2 + (signed ? 1 : 0)),
    ];
    // the hashes of the output before the decoder was optimized
    expect(hashes, [
      0x368ef67f, 0x53605c86, 0x8ad2cd6a, 0x29debf02, //
      0x2d334840, 0x9a098600, 0x2137352a, 0xc26713b8,
    ]);
  });
}
