import 'dart:typed_data';

import 'package:fnesemu_core/src/util/decoded_block.dart';
import 'package:test/test.dart';

final class _Block extends DecodedBlock<_Block> {
  _Block(int startPc, int pageVersion)
      : super(startPc, pageVersion, Int32List(2), Uint8List(1), startPc + 4, 1,
            true);
}

void main() {
  test('a cached block is valid until its page is written', () {
    final cache = DecodedBlockCache<_Block>(0x10000);
    final block = _Block(0x80001000, cache.version(0x1000));
    cache.store(0x1000, block);
    expect(cache.lookup(null, false, 0x80001000, 0x1000), same(block));
    // the same RAM word through another address is another block
    expect(cache.lookup(null, false, 0xa0001000, 0x1000), isNull);

    cache.code.mark(0x1000, 0x1004);
    cache.code.write(0x1000, 4);
    expect(cache.lookup(null, false, 0x80001000, 0x1000), isNull);
  });

  test('a looked up block is linked to the previous one by exit', () {
    final cache = DecodedBlockCache<_Block>(0x10000);
    final first = _Block(0x80000000, 0), taken = _Block(0x80000100, 0);
    final next = _Block(0x80000004, 0);
    cache.store(0x100, taken);
    cache.store(0x4, next);
    expect(cache.lookup(first, true, 0x80000100, 0x100), same(taken));
    expect(cache.lookup(first, false, 0x80000004, 0x4), same(next));
    expect(first.nextTaken, same(taken));
    expect(first.nextFallthrough, same(next));
  });

  test('a self-loop repeats only with unchanged registers', () {
    final detector = SelfLoopDetector(Uint32List(32));
    final r = Uint32List(32)..[5] = 1;
    expect(detector.repeats(0x100, r), isFalse);
    expect(detector.repeats(0x100, r), isTrue);
    r[5] = 2;
    expect(detector.repeats(0x100, r), isFalse);
    expect(detector.repeats(0x200, r), isFalse);
    detector.reset();
    expect(detector.repeats(0x200, r), isFalse);
    expect(detector.repeats(0x200, r), isTrue);
  });

  test('lui fuses with ori and addiu of the same register', () {
    int imm(int op, int rs, int rt, int value) =>
        op << 26 | rs << 21 | rt << 16 | value & 0xffff;
    expect(fuseMipsLui(8, 0x12340000, imm(0x0d, 8, 8, 0x8765)), 0x12348765);
    expect(fuseMipsLui(8, 0x12340000, imm(0x09, 8, 8, -1)), 0x1233ffff);
    expect(fuseMipsLui(8, 0xffff0000, imm(0x09, 8, 8, 0x10)), 0xffff0010);
    expect(fuseMipsLui(8, 0x12340000, imm(0x09, 9, 8, 1)), isNull);
    expect(fuseMipsLui(8, 0x12340000, imm(0x0c, 8, 8, 1)), isNull);
    expect(fuseMipsLui(0, 0x12340000, imm(0x0d, 0, 0, 1)), isNull);
    expect(packMips(3, 1, 2, 4, 5), 3 | 1 << 8 | 2 << 13 | 4 << 18 | 5 << 23);
  });
}
