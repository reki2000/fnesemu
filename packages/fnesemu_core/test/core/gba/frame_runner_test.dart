import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gba/gba.dart';

import '../../support/frame_runner.dart';

Gba createCore() {
  final rom = ByteData(4)..setUint32(0, 0xeafffffe, Endian.little);
  return Gba()..setRom(rom.buffer.asUint8List());
}

void main() {
  testFrameRunner(createCore);
}
