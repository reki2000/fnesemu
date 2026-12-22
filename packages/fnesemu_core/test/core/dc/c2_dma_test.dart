import 'dart:typed_data';

import 'package:fnesemu_core/src/core/dc/bus.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

void main() {
  test('TA software reset retains list configuration for the next frame', () {
    final bus = DcBus();
    final ta = bus.gpu.ta;
    for (final (offset, value) in [
      (0x124, 0x1000),
      (0x128, 0x3000),
      (0x12c, 0x2000),
      (0x130, 0x4000),
      (0x13c, 0x10001),
      (0x140, 1),
      (0x164, 0x1800)
    ]) {
      ta.write(offset, value);
    }
    bus.gpu.write(8, 4, 1);
    bus.gpu.write(8, 4, 0);
    expect(ta.globalClip, 0x10001);
    expect(ta.allocation, 1);
    expect(ta.objectBase, 0x1000);
    expect(ta.parameterBase, 0x3000);
    ta.write(0x144, 0x80000000);
    expect(ta.currentParameter, 0x3000);
    expect(ta.nextObject, 0x1800);
    bus.gpu.reset();
    expect(ta.globalClip, 0);
    expect(ta.allocation, 0);
  });

  test('conversion-only TA input retains geometry outside the tile clip', () {
    final bus = DcBus();
    final ta = bus.gpu.ta;
    ta.write(0x128, 0x20000);
    ta.write(0x130, 0x2fffc);
    ta.write(0x144, 0x80000000);
    void packet(List<int> words) {
      final data = ByteData(32);
      for (var i = 0; i < words.length; i++) {
        data.setUint32(i * 4, words[i], Endian.little);
      }
      ta.accept(data.buffer.asUint8List());
    }

    int bits(double value) => (ByteData(4)..setFloat32(0, value, Endian.little))
        .getUint32(0, Endian.little);
    packet([0x80800000, 0xe0000000, 0x20800000, 0]);
    for (final (i, point)
        in [(64.0, 64.0), (95.0, 64.0), (64.0, 95.0)].indexed) {
      packet([
        i == 2 ? 0xf0000000 : 0xe0000000,
        bits(point.$1),
        bits(point.$2),
        bits(1),
        0,
        0,
        0xffff0000,
        0
      ]);
    }
    expect(ta.currentParameter, 0x20000 + 60);
    expect(ByteData.sublistView(bus.gpu.vram).getUint32(0x2000c, Endian.little),
        bits(64));
    expect(bus.systemBus.errorStatus, 0);
  });

  test('channel-2 DREQ sends actual TA packets and completes both controllers',
      () {
    final bus = DcBus();
    bus.gpu.write(8, 4, 0);
    final ta = bus.gpu.ta;
    ta.write(0x128, 0x20000);
    ta.write(0x130, 0x2fffc);
    ta.write(0x144, 0x80000000);
    final memory = ByteData.sublistView(bus.ram);
    memory.setUint32(0x2000, 0x80000000, Endian.little);
    bus.write32(0xffa00020, 0x0c002000);
    bus.write32(0xffa00028, 2);
    bus.write32(0xffa0002c, 0x12c1);
    bus.write32(0xffa00040, 0x8201);
    bus.write32(0xa05f6800, 0x10000000);
    bus.write32(0xa05f6804, 64);
    bus.write32(0xa05f6808, 1);
    bus.tickMasterClocks(2);
    expect(bus.read32(0xa05f6808), 1);
    expect(bus.read32(0xa05f6804), 32);
    expect(bus.read32(0xffa00028), 1);
    expect(bus.systemBus.normalStatus & (1 << 19), 0);
    bus.tickMasterClocks(2);
    expect(bus.read32(0xa05f6808), 0);
    expect(bus.read32(0xa05f6804), 0);
    expect(bus.read32(0xffa00028), 0);
    expect(bus.read32(0xffa00020), 0x0c002040);
    expect(bus.read32(0xffa0002c) & 2, 2);
    expect(bus.systemBus.normalStatus & ((1 << 19) | (1 << 7)),
        (1 << 19) | (1 << 7));
  });

  test('channel-2 units sent together leave the state of single bus clocks',
      () {
    const units = 97;
    DcBus start() {
      final bus = DcBus();
      bus.gpu.write(8, 4, 0);
      final ta = bus.gpu.ta;
      ta.write(0x128, 0x20000);
      ta.write(0x130, 0x4fffc);
      ta.write(0x144, 0x80000000);
      final memory = ByteData.sublistView(bus.ram);
      // a polygon header, vertices with the end of a strip in each fourth,
      // and the end of the list
      for (var n = 0; n < units; n++) {
        final at = 0x2000 + n * 32;
        final head = n == 0
            ? 0x80800000
            : n == units - 1
                ? 0
                : n % 4 == 0 || n == units - 2
                    ? 0xf0000000
                    : 0xe0000000;
        memory.setUint32(at, head, Endian.little);
        if (n == 0 || n == units - 1) continue;
        memory
          ..setFloat32(at + 4, 8.0 * n, Endian.little)
          ..setFloat32(at + 8, n.isEven ? 0 : 40, Endian.little)
          ..setFloat32(at + 12, 1, Endian.little);
      }
      bus.write32(0xffa00020, 0x0c002000);
      bus.write32(0xffa00028, units);
      bus.write32(0xffa0002c, 0x12c1);
      bus.write32(0xffa00040, 0x8201);
      bus.write32(0xa05f6800, 0x10000000);
      bus.write32(0xa05f6804, units * 32);
      bus.write32(0xa05f6808, 1);
      return bus;
    }

    Uint8List state(DcBus bus) {
      final w = StateWriter('t', 1, 0);
      bus.saveState(w);
      return w.take();
    }

    int firstDifference(Uint8List a, Uint8List b) {
      if (a.length != b.length) return 0;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) return i;
      }
      return -1;
    }

    for (final chunks in [[1000], [7, 50, 3, 940], [193, 1, 806]]) {
      final single = start(), together = start();
      for (final chunk in chunks) {
        for (var n = 0; n < chunk; n++) {
          single.tickMasterClocks(1);
        }
        together.tickMasterClocks(chunk);
        together.deviceEpoch = single.deviceEpoch;
        expect(firstDifference(state(together), state(single)), -1,
            reason: '$chunk of $chunks');
      }
      expect(together.read32(0xa05f6808), 0);
      expect(together.gpu.ta.currentParameter, greaterThan(0x20000));
    }
  });

  test('TA initialization makes an allocated but unused object list empty', () {
    final bus = DcBus();
    final ta = bus.gpu.ta;
    ta.write(0x124, 0x1000);
    ta.write(0x12c, 0x2000);
    ta.write(0x128, 0x3000);
    ta.write(0x130, 0x4000);
    ta.write(0x140, 1);
    ta.write(0x164, 0x1800);
    ta.write(0x144, 0x80000000);
    expect(ByteData.sublistView(bus.gpu.vram).getUint32(0x1000, Endian.little),
        0xf0000000);
    expect(ta.currentParameter, 0x3000);
    expect(bus.systemBus.normalStatus, 0);
  });

  test('End of List with no open list is ignored', () {
    final bus = DcBus();
    final ta = bus.gpu.ta;
    ta.write(0x124, 0x1000);
    ta.write(0x12c, 0x2000);
    ta.write(0x128, 0x3000);
    ta.write(0x130, 0x4000);
    ta.write(0x140, 1);
    ta.write(0x164, 0x1800);
    ta.write(0x144, 0x80000000);
    final end = Uint8List(32);
    ta.accept(end);
    expect(bus.systemBus.normalStatus, 0);
    expect(bus.systemBus.errorStatus, 0);
    // an opaque list (list type 0) with only its header, then two ends
    final header = Uint8List(32)
      ..buffer.asByteData().setUint32(0, 0x80000000, Endian.little);
    ta.accept(header);
    ta.accept(end);
    expect(bus.systemBus.normalStatus, 1 << 7);
    ta.accept(end);
    expect(bus.systemBus.normalStatus, 1 << 7);
    expect(bus.systemBus.errorStatus, 0);
    expect(ByteData.sublistView(bus.gpu.vram).getUint32(0x1000, Endian.little),
        0xf0000000);
  });

  test('the last polygon of a modifier volume reaches every tile of the volume',
      () {
    final bus = DcBus();
    final ta = bus.gpu.ta;
    ta.write(0x124, 0x1000);
    ta.write(0x12c, 0x2000);
    ta.write(0x128, 0x3000);
    ta.write(0x130, 0x4000);
    ta.write(0x13c, 1); // two tiles in one row
    ta.write(0x140, 0x10); // an 8-word opaque modifier list
    ta.write(0x164, 0x1800);
    ta.write(0x144, 0x80000000);
    int bits(double value) => (ByteData(4)..setFloat32(0, value, Endian.little))
        .getUint32(0, Endian.little);
    void packet(List<int> words) {
      final data = ByteData(32);
      for (var i = 0; i < words.length; i++) {
        data.setUint32(i * 4, words[i], Endian.little);
      }
      ta.accept(data.buffer.asUint8List());
    }

    void triangle(List<(double, double)> points) {
      final words = [
        0xf0000000,
        for (final (x, y) in points) ...[bits(x), bits(y), bits(1)],
        0,
        0,
        0,
        0,
        0,
        0
      ];
      packet(words.sublist(0, 8));
      packet(words.sublist(8, 16));
    }

    // a triangle in tile 0, then the last polygon (Inside Last) in tile 1
    packet([0x81000000, 0, 0, 0, 0, 0, 0, 0]);
    triangle([(2, 2), (20, 2), (2, 20)]);
    packet([0x81000040, 1 << 29, 0, 0, 0, 0, 0, 0]);
    triangle([(40, 2), (60, 2), (40, 20)]);
    packet([0, 0, 0, 0, 0, 0, 0, 0]);
    final vram = ByteData.sublistView(bus.gpu.vram);
    List<int> list(int address) => [
          for (var i = 0; i < 3; i++)
            vram.getUint32(address + i * 4, Endian.little)
        ];
    // Tile 0 holds both triangles as one two-triangle array.
    expect(list(0x1000).sublist(0, 2), [0x82000c00, 0xf0000000]);
    expect(list(0x1020).sublist(0, 2), [0x80000c0c, 0xf0000000]);
    expect(bus.systemBus.errorStatus, 0);
  });
}
