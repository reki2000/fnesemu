import 'package:fnesemu_core/src/util/decoded_code_map.dart';
import 'package:test/test.dart';

void main() {
  test('a write into a code line drops the page', () {
    final map = DecodedCodeMap(0x10000);
    map.mark(0x1040, 0x1080);
    final version = map.versions[1];

    map.write(0x1000, 4); // data next to the code
    map.write(0x10c0, 8);
    expect(map.versions[1], version);
    expect(map.lines[0x1040 >>> DecodedCodeMap.lineShift], isNonZero);

    map.write(0x107e, 2);
    expect(map.versions[1], version + 1);
    expect(map.lines[0x1040 >>> DecodedCodeMap.lineShift], 0);

    // The page has no code now.
    map.write(0x1040, 4);
    expect(map.versions[1], version + 1);
  });

  test('a long write drops every page it covers', () {
    final map = DecodedCodeMap(0x10000)
      ..mark(0x2000, 0x2010)
      ..mark(0x4ff0, 0x5000);
    map.write(0x1800, 0x4000);
    expect(map.versions[2], 1);
    expect(map.versions[4], 1);
    expect(map.versions[3], 0);
  });

  test('offsets wrap at the size, as RAM mirrors do', () {
    final map = DecodedCodeMap(0x10000)..mark(0x0000, 0x0004);
    map.write(0x30000, 4);
    expect(map.versions[0], 1);
  });

  test('invalidateAll drops only pages with code', () {
    final map = DecodedCodeMap(0x10000)..mark(0x3000, 0x3004);
    map.invalidateAll();
    expect(map.versions[3], 1);
    expect(map.versions[2], 0);
    map.invalidateAll();
    expect(map.versions[3], 1);
  });
}
