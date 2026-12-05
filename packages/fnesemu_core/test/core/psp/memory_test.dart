import 'package:fnesemu_core/src/core/psp/memory.dart';
import 'package:test/test.dart';

void main() {
  test('accesses reach RAM, its mirrors, VRAM and the scratchpad', () {
    final mem = PspMemory();
    mem.write32(PspMemory.ramAt + 0x100, 0x12345678);
    expect(mem.read32(0x88000100), 0x12345678); // kernel mirror
    expect(mem.read16(0x48000102), 0x1234); // uncached mirror
    expect(mem.read8(PspMemory.ramAt + 0x100), 0x78);
    expect(mem.ram[0x100], 0x78);

    mem.write16(PspMemory.vramAt + 0x10, 0xabcd);
    expect(mem.read16(PspMemory.vramAt + PspMemory.vramSize + 0x10), 0xabcd);
    mem.write8(PspMemory.scratchAt + 3, 0x5a);
    expect(mem.read32(PspMemory.scratchAt), 0x5a000000);

    // unmapped addresses read as zero and ignore writes
    mem.write32(0x02000000, 1);
    expect(mem.read32(0x02000000), 0);
  });

  test('accesses that run past the end of RAM read zero and write nothing',
      () {
    final mem = PspMemory();
    const last = PspMemory.ramEnd - 1;
    mem.write8(last, 0x11);
    expect(mem.read8(last), 0x11);
    expect(mem.read16(last), 0);
    expect(mem.read32(PspMemory.ramEnd - 2), 0);
    mem.write16(last, 0xffff);
    mem.write32(PspMemory.ramEnd - 3, 0xffffffff);
    expect(mem.ram.sublist(PspMemory.ramSize - 3), [0, 0, 0x11]);
    mem.write32(PspMemory.ramEnd - 4, 0x01020304);
    expect(mem.read32(PspMemory.ramEnd - 4), 0x01020304);
    expect(mem.read16(PspMemory.ramEnd - 2), 0x0102);
  });
}
