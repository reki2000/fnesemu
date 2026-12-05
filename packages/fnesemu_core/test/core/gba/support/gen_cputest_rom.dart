import 'dart:io';

import 'cputest_rom.dart';

/// Writes the CPU test ROM to test/core/gba/roms/arm7_cputest.gba
/// (`dart run test/core/gba/support/gen_cputest_rom.dart`); the results are in
/// EWRAM as described in cputest_rom.dart.
void main() {
  final rom = buildCpuTestRom();
  final file = File('test/core/gba/roms/arm7_cputest.gba')
    ..createSync(recursive: true)
    ..writeAsBytesSync(rom);
  stdout.writeln('wrote ${file.path} (${rom.length} bytes)');
}
