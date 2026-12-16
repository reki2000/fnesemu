import 'dart:typed_data';

import 'package:fnesemu_core/src/core/dc/bus.dart';
import 'package:fnesemu_core/src/field_output.dart';
import 'package:fnesemu_core/src/state.dart';
import 'package:test/test.dart';

void main() {
  const base = 0xa05f8000;
  late DcBus bus;
  setUp(() => bus = DcBus());

  void configure(DcBus bus,
      {int width = 2,
      int height = 3,
      bool interlace = false,
      bool doubleLine = false}) {
    bus.write32(base + 8, 0);
    bus.write32(base + 0x44, 0x80000d | (doubleLine ? 2 : 0));
    bus.write32(base + 0x5c, (width - 1) | ((height - 1) << 10) | (1 << 20));
    bus.write32(base + 0xe8, 0);
    bus.write32(base + 0xec, 2);
    bus.write32(base + 0xf0, 0);
    bus.write32(base + 0xd8, 0x00050008); // Nine pixels, six counter lines.
    bus.write32(base + 0xd4, 0x00010008);
    bus.write32(base + 0xdc, 0x00000005);
    bus.write32(base + 0xd0, interlace ? 0x110 : 0x100);
  }

  test('display-start registers reset and mask reserved bits', () {
    expect(bus.read32(base + 0xec), 0x9d);
    expect(bus.read32(base + 0xf0), 0x00150015);
    bus.write32(base + 0xec, 0xffffffff);
    bus.write32(base + 0xf0, 0xffffffff);
    expect(bus.read32(base + 0xec), 1023);
    expect(bus.read32(base + 0xf0), 0x03ff03ff);
  });

  test('past rows retain old pixels while not-yet-scanned rows see new VRAM',
      () {
    configure(bus, width: 1);
    bus.write32(0xa5000000, 0x00112233);
    bus.write32(0xa5000004, 0x00445566);
    bus.write32(0xa5000008, 0x00778899);
    bus.tickMasterClocks(15); // Line zero has reached display pixel two.
    expect(bus.gpu.presentedImage.buffer, isEmpty);
    bus.write32(0xa5000000, 0x00abcdef);
    bus.write32(0xa5000004, 0x00123456);
    bus.tickMasterClocks(67); // Line one is now captured.
    bus.write32(0xa5000004, 0x00fedcba);
    bus.write32(0xa5000008, 0x00224466);
    bus.tickMasterClocks(318);
    final first = bus.gpu.presentedImage;
    expect(first.buffer, [0xff332211, 0xff563412, 0xff664422]);
    bus.tickMasterClocks(400);
    expect(bus.gpu.presentedImage.buffer, [0xffefcdab, 0xffbadcfe, 0xff664422]);
    expect(first.buffer, [0xff332211, 0xff563412, 0xff664422]);
  });

  test('VO_STARTY delays source row zero until the selected display line', () {
    configure(bus, width: 1, height: 1);
    bus.write32(base + 0xf0, 1);
    bus.write32(0xa5000000, 0x00112233);
    bus.tickMasterClocks(15);
    bus.write32(0xa5000000, 0x00445566);
    bus.tickMasterClocks(67);
    bus.write32(0xa5000000, 0x00778899);
    bus.tickMasterClocks(318);
    expect(bus.gpu.presentedImage.buffer, [0xff665544]);
  });

  group('an interlaced scanout', () {
    // two fields of a one pixel wide picture of two rows; the second field
    // reads the same rows, offset by one display line
    void interlaced(DcBus bus) {
      configure(bus, width: 1, height: 2, interlace: true);
      bus.write32(base + 0xf0, 0x00020002);
      bus.write32(0xa5000000, 0x00101010);
      bus.write32(0xa5000004, 0x00202020);
      bus.tickMasterClocks(1000);
    }

    test('weaves its fields, and a state keeps the woven rows', () {
      interlaced(bus);
      expect(bus.gpu.presentedImage.buffer,
          [0xff101010, 0xff101010, 0xff202020, 0xff202020]);
      final saved = StateWriter('t', 1, 0);
      bus.gpu.saveState(saved);
      final bytes = saved.take();
      final other = DcBus()..gpu.loadState(StateReader(bytes, 't', 1, 0));
      expect(other.gpu.presentedImage.buffer, bus.gpu.presentedImage.buffer);
      final again = StateWriter('t', 1, 0);
      other.gpu.saveState(again);
      expect(again.take(), bytes);
    });

    test('continues from the rows of a loaded state', () {
      interlaced(bus);
      final saved = StateWriter('t', 1, 0);
      bus.gpu.saveState(saved);
      final other = DcBus()
        ..gpu.loadState(StateReader(saved.take(), 't', 1, 0));
      other.write32(0xa5000000, 0x00303030);
      other.write32(0xa5000004, 0x00404040);
      var fields = other.gpu.spg.completedFields;
      while (other.gpu.spg.completedFields == fields) {
        other.tickMasterClocks(10);
      }
      // one field completed: the other rows are the loaded ones, not black
      final rows = other.gpu.presentedImage.buffer;
      expect(rows.length, 4);
      expect(rows, isNot(contains(0xff000000)));
    });

    // the one pixel wide scanout of two rows that the tests of fields use,
    // its video control register being [control]
    void scan(DcBus bus, {bool interlace = true, int control = 0}) {
      configure(bus, width: 1, height: 2, interlace: interlace);
      bus.write32(base + 0xe8, control);
      bus.write32(base + 0xf0, 0x00020002);
    }

    // the rows of the one pixel wide picture, from the VRAM byte [at]
    void rows(DcBus bus, int at, int first, int second) {
      bus.write32(0xa5000000 + at, first);
      bus.write32(0xa5000000 + at + 4, second);
    }

    Uint8List saved(DcBus bus) {
      final writer = StateWriter('t', 1, 0);
      bus.gpu.saveState(writer);
      return writer.take();
    }

    test('weaves the fields of distinct sources in the order they select', () {
      // the rows that a field reads: the first sources 0x100, the second 0x200
      final expected = {
        0: [0xff111111, 0xff333333, 0xff222222, 0xff444444],
        0x10: [0xff333333, 0xff111111, 0xff444444, 0xff222222],
        0x20: [0xff111111, 0xff111111, 0xff222222, 0xff222222],
        0x30: [0xff333333, 0xff333333, 0xff444444, 0xff444444],
      };
      for (final MapEntry(key: control, value: rowsOf) in expected.entries) {
        final bus = DcBus();
        scan(bus, control: control);
        bus.write32(base + 0x50, 0x100);
        bus.write32(base + 0x54, 0x200);
        rows(bus, 0x100, 0x111111, 0x222222);
        rows(bus, 0x200, 0x333333, 0x444444);
        bus.tickMasterClocks(1500);
        expect(bus.gpu.presentedImage.buffer, rowsOf, reason: 'control $control');
      }
    });

    test('a state in the middle of a scan continues as the original', () {
      for (final clocks in [150, 250, 350, 450]) {
        final original = DcBus();
        scan(original);
        rows(original, 0, 0x101010, 0x202020);
        original.tickMasterClocks(1000 + clocks);
        final restored = DcBus()
          ..gpu.loadState(StateReader(saved(original), 't', 1, 0));
        for (final bus in [original, restored]) {
          rows(bus, 0, 0x303030, 0x404040);
          bus.tickMasterClocks(1000);
        }
        expect(restored.gpu.presentedImage.buffer,
            original.gpu.presentedImage.buffer);
        expect(saved(restored), saved(original));
      }
      // the rows that the scan at 350 clocks took before and after the change
      final bus = DcBus();
      scan(bus);
      rows(bus, 0, 0x101010, 0x202020);
      bus.tickMasterClocks(1350);
      final copy = DcBus()..gpu.loadState(StateReader(saved(bus), 't', 1, 0));
      rows(copy, 0, 0x303030, 0x404040);
      copy.tickMasterClocks(1000);
      expect(copy.gpu.presentedImage.buffer,
          [0xff303030, 0xff101010, 0xff404040, 0xff404040]);
    });

    test('changes between the progressive and the interlaced scanout', () {
      final bus = DcBus();
      scan(bus);
      rows(bus, 0, 0x101010, 0x202020);
      bus.tickMasterClocks(1000);
      expect(bus.gpu.presentedImage.buffer,
          [0xff101010, 0xff101010, 0xff202020, 0xff202020]);
      scan(bus, interlace: false);
      rows(bus, 0, 0x505050, 0x606060);
      bus.tickMasterClocks(400);
      expect(bus.gpu.presentedImage.buffer, [0xff101010, 0xff606060]);
      bus.tickMasterClocks(2000);
      expect(bus.gpu.presentedImage.buffer, [0xff505050, 0xff606060]);
      scan(bus);
      rows(bus, 0, 0x707070, 0x808080);
      bus.tickMasterClocks(400);
      expect(bus.gpu.presentedImage.buffer,
          [0xff505050, 0xff000000, 0xff808080, 0xff000000]);
      bus.tickMasterClocks(400);
      expect(bus.gpu.presentedImage.buffer,
          [0xff505050, 0xff707070, 0xff808080, 0xff808080]);
    });

    test('a state at the end of a field continues into the next', () {
      final original = DcBus();
      scan(original);
      rows(original, 0, 0x101010, 0x202020);
      original.tickMasterClocks(1000);
      final fields = original.gpu.spg.completedFields;
      while (original.gpu.spg.completedFields == fields) {
        original.tickMasterClocks(1);
      }
      final bytes = saved(original);
      final restored = DcBus()..gpu.loadState(StateReader(bytes, 't', 1, 0));
      expect(saved(restored), bytes);
      for (final bus in [original, restored]) {
        rows(bus, 0, 0x909090, 0xa0a0a0);
        bus.tickMasterClocks(450);
        expect(bus.gpu.presentedImage.buffer,
            [0xff101010, 0xff909090, 0xff202020, 0xffa0a0a0]);
      }
    });

    test('a restored GPU shows the mode that comes after the restore', () {
      for (final clocks in [650, 800, 950]) {
        final outputs = [FieldOutput(), FieldOutput()];
        final original = DcBus(video: outputs[0]);
        scan(original);
        rows(original, 0, 0x101010, 0x202020);
        original.tickMasterClocks(clocks);
        final restored = DcBus(video: outputs[1])
          ..gpu.loadState(StateReader(saved(original), 't', 1, 0));
        final buses = [original, restored];
        for (final bus in buses) {
          rows(bus, 0, 0x303030, 0x404040);
          bus.tickMasterClocks(1000 - clocks);
        }
        // Weave to Bob while the restored GPU may be in the middle of a field
        for (final output in outputs) {
          output.mode = Deinterlace.bob;
        }
        for (final bus in buses) {
          bus.tickMasterClocks(200);
        }
        expect(restored.gpu.presentedImage.buffer,
            original.gpu.presentedImage.buffer,
            reason: 'at $clocks');
        if (clocks == 800) {
          // the bob of the field of 0x30 and 0x40: the missing rows are the
          // average of the rows around them, or the last row repeated
          expect(original.gpu.presentedImage.buffer,
              [0xff303030, 0xff383838, 0xff404040, 0xff404040]);
        }
        // and the next field, which both make with the mode
        for (final bus in buses) {
          final fields = bus.gpu.spg.completedFields;
          while (bus.gpu.spg.completedFields < fields + 2) {
            bus.tickMasterClocks(10);
          }
        }
        expect(restored.gpu.presentedImage.buffer,
            original.gpu.presentedImage.buffer,
            reason: 'next field at $clocks');
        expect(saved(restored), saved(original));
      }
    });

    test('saves the picture that is shown, and a restore shows it again', () {
      (Uint8List, Uint32List) run(Deinterlace mode) {
        final bus = DcBus(video: FieldOutput()..mode = mode);
        scan(bus);
        rows(bus, 0, 0x101010, 0x202020);
        bus.tickMasterClocks(1350);
        rows(bus, 0, 0x303030, 0x404040);
        bus.tickMasterClocks(450);
        return (saved(bus), Uint32List.fromList(bus.gpu.presentedImage.buffer));
      }

      final (weaveBytes, weave) = run(Deinterlace.weave);
      expect(run(Deinterlace.weave).$1, weaveBytes);
      for (final mode in Deinterlace.values) {
        final (bytes, shown) = run(mode);
        expect(bytes.length, weaveBytes.length, reason: '$mode');
        // restored into the weave and into the mode that saved it
        for (final into in [Deinterlace.weave, mode]) {
          final restored = DcBus(video: FieldOutput()..mode = into)
            ..gpu.loadState(StateReader(bytes, 't', 1, 0));
          expect(restored.gpu.presentedImage.buffer, shown,
              reason: '$mode into $into');
          expect(saved(restored), bytes, reason: '$mode into $into');
        }
      }
      // the filters show a row that the weave does not
      expect(weave, [0xff101010, 0xff101010, 0xff202020, 0xff404040]);
      for (final mode in [Deinterlace.bob, Deinterlace.adaptive]) {
        expect(run(mode).$2[2], 0xff282828, reason: '$mode');
      }
    });

    test('shows the bob of its latest field when asked to', () {
      bus = DcBus(video: FieldOutput()..mode = Deinterlace.bob);
      interlaced(bus);
      expect(bus.gpu.presentedImage.buffer,
          [0xff101010, 0xff101010, 0xff181818, 0xff202020]);
    });
  });
}
