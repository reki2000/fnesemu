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

    test('shows the bob of its latest field when asked to', () {
      bus.gpu.deinterlace = Deinterlace.bob;
      interlaced(bus);
      expect(bus.gpu.presentedImage.buffer,
          [0xff101010, 0xff101010, 0xff181818, 0xff202020]);
    });
  });
}
