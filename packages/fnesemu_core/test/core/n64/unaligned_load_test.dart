import 'dart:math' as math;

import 'package:fnesemu_core/src/core/n64/bus.dart';
import 'package:fnesemu_core/src/core/n64/cpu.dart';
import 'package:test/test.dart';

// The register after LWL, LWR, LDL or LDR, merged byte by byte in big-endian
// order: the left forms take the bytes from the address to the end of the
// aligned unit into the upper bytes, the right forms take the bytes from the
// start of the unit to the address into the lower bytes.
int _reference(int code, int register, List<int> memory, int offset) {
  final size = code == 26 || code == 27 ? 8 : 4;
  final left = code == 26 || code == 34;
  final bytes = [
    for (var i = 0; i < size; i++) register >>> (size - 1 - i) * 8 & 0xff
  ];
  if (left) {
    for (var i = offset; i < size; i++) {
      bytes[i - offset] = memory[i];
    }
  } else {
    for (var i = 0; i <= offset; i++) {
      bytes[size - 1 - offset + i] = memory[i];
    }
  }
  var value = 0;
  for (final b in bytes) {
    value = value << 8 | b;
  }
  return size == 4 ? value.toSigned(32) : value;
}

void main() {
  test('unaligned loads merge the memory bytes into the register', () {
    final random = math.Random(64);
    final cpu = Vr4300(N64Bus());
    for (final code in [34, 38, 26, 27]) {
      final size = code == 26 || code == 27 ? 8 : 4;
      for (var offset = 0; offset < size; offset++) {
        for (var round = 0; round < 8; round++) {
          final memory = [for (var i = 0; i < size; i++) random.nextInt(256)];
          for (var i = 0; i < size; i++) {
            cpu.bus.ramWrite(0x2000 + i, memory[i], 1);
          }
          // the load at 0(t0) into t1
          cpu.bus.ramWrite(0x1000, code << 26 | 8 << 21 | 9 << 16, 4);
          cpu.reset(0x80001000);
          final register =
              random.nextInt(1 << 32) << 32 | random.nextInt(1 << 32);
          cpu.r[8] = (0x80002000 + offset).toSigned(32);
          cpu.r[9] = register;
          cpu.step();
          expect(cpu.r[9], _reference(code, register, memory, offset),
              reason: 'op $code offset $offset');
        }
      }
    }
  });
}
