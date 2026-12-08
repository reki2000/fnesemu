import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gb/gb.dart';

import '../../support/frame_runner.dart';

Gb createCore() {
  final rom = Uint8List(0x8000)..setAll(0x100, [0, 0xc3, 0, 1]);
  return Gb()..setRom(rom);
}

void main() {
  testFrameRunner(createCore);
}
