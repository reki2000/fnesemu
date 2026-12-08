import 'dart:typed_data';

import 'package:fnesemu_core/src/core/nes/nes.dart';

import '../../support/frame_runner.dart';

Nes createCore() {
  final rom = Uint8List(16 + 0x4000 + 0x2000);
  rom.setAll(0, [0x4e, 0x45, 0x53, 0x1a, 1, 1]);
  rom.setAll(16, [0xea, 0x4c, 0, 0x80]);
  rom[16 + 0x3ffd] = 0x80;
  return Nes()..setRom(rom);
}

void main() {
  testFrameRunner(createCore);
}
