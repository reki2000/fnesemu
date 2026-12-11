import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:fnesemu_core/src/core/gc/io/vi.dart';
import 'package:test/test.dart';

/// The RGBA of a YCbCr 4:2:2 pair by the formula of YAGCD chapter 17.
List<int> _reference(int y1, int cb, int y2, int cr) {
  int clamp(int v) => v < 0
      ? 0
      : v > 0xffff
          ? 0xff
          : v >> 8;
  int rgb(int y, int r, int g, int b) =>
      0xff000000 |
      clamp((y << 8) + b) << 16 |
      clamp((y << 8) + g) << 8 |
      clamp((y << 8) + r);
  final u = cb - 128, v = cr - 128;
  final r = 351 * v, g = -179 * v - 86 * u, b = 443 * u;
  return [rgb(y1, r, g, b), rgb(y2, r, g, b)];
}

Uint32List _scan(int base, Uint8List line) {
  final bus = GcBus();
  final vi = GcVi(bus, GcPi((_) {}))..reset();
  bus.ram.setRange(base, base + line.length, line);
  // progressive, 1 line of 640 pixels at base
  vi.writeHalf(0x00, 1 << 4);
  vi.writeHalf(0x02, 4);
  vi.writeHalf(0x1c, base >> 16);
  vi.writeHalf(0x1e, base & 0xffff);
  return Uint32List.fromList(vi.image().buffer);
}

void main() {
  test('the scan converts every pair as the YAGCD formula', () {
    final rng = Random(1);
    final line = Uint8List(1280);
    for (var i = 0; i < line.length; i++) {
      line[i] = i < 64 ? const [0, 255, 16, 128][i & 3] : rng.nextInt(256);
    }
    // the extremes of each channel come first
    for (var i = 64; i < 64 + 4 * 4; i += 4) {
      line[i + 1] = (i & 4) != 0 ? 0 : 255;
      line[i + 3] = (i & 8) != 0 ? 0 : 255;
    }
    final expected = [
      for (var i = 0; i < line.length; i += 4)
        ..._reference(line[i], line[i + 1], line[i + 2], line[i + 3]),
    ];
    // a line of words, and one at an address that is not
    for (final base in [0x1000, 0x2002]) {
      expect(_scan(base, line), expected, reason: 'line at $base');
    }
  });

  test('a line is converted again when its words change', () {
    final bus = GcBus();
    final vi = GcVi(bus, GcPi((_) {}))..reset();
    // progressive, 2 lines of 640 pixels at 0x1000
    vi.writeHalf(0x00, 2 << 4);
    vi.writeHalf(0x02, 4);
    vi.writeHalf(0x1e, 0x1000);
    vi.writeHalf(0x48, 0x2828);
    final rng = Random(2);
    for (var i = 0x1000; i < 0x1000 + 2560; i++) {
      bus.ram[i] = rng.nextInt(256);
    }
    List<int> expected() => [
          for (var i = 0x1000; i < 0x1000 + 2560; i += 4)
            ..._reference(
                bus.ram[i], bus.ram[i + 1], bus.ram[i + 2], bus.ram[i + 3]),
        ];
    expect(vi.image().buffer, expected());
    expect(vi.image().buffer, expected());
    // the last pair of the first line, and the frame moved to the copy
    bus.ram[0x1000 + 1279] ^= 0x80;
    expect(vi.image().buffer, expected());
    bus.ram.setRange(0x4000, 0x4000 + 2560, bus.ram, 0x1000);
    bus.ram[0x4000 + 1280] ^= 0x40;
    vi.writeHalf(0x1e, 0x4000);
    final moved = Uint32List.fromList(vi.image().buffer);
    bus.ram.setRange(0x1000, 0x1000 + 2560, bus.ram, 0x4000);
    expect(moved, expected());
  });
}
