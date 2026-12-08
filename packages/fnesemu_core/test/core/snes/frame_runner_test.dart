import 'dart:typed_data';

import 'package:fnesemu_core/src/core/snes/snes.dart';

import '../../support/frame_runner.dart';

Snes createCore() {
  final rom = Uint8List(0x8000)..setAll(0, [0xea, 0x80, 0xfd]);
  rom[0x7ffd] = 0x80;
  return Snes()..setRom(rom);
}

void main() {
  testFrameRunner(createCore);
}
