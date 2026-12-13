import 'package:fnesemu_core/src/core/dc/bus.dart';
import 'package:fnesemu_core/src/core/dc/fault.dart';
import 'package:fnesemu_core/src/core/dc/sh4.dart';
import 'package:test/test.dart';

void main() {
  late DcBus bus;
  late Sh4 cpu;
  const code = 0x0c010000, vector = 0x8c020000;

  setUp(() {
    bus = DcBus();
    cpu = Sh4(bus)..sr = 0x40000000;
    cpu.pc = code;
    cpu.vbr = vector;
    bus.write16(code, 0x0009); // NOP.
  });

  void expectAddressError(int address, {required int spc, int ssr = 0}) {
    expect(cpu.pc, vector + 0x100);
    expect(bus.expevt, 0x0e0);
    expect(bus.tea, address);
    expect(cpu.spc, spc);
    expect(cpu.ssr, ssr);
    expect(cpu.sr & 0x70000000, 0x70000000);
  }

  test('fetch at an odd address raises an instruction address error', () {
    cpu.pc = code + 1;
    final ssr = cpu.sr;
    cpu.step();
    expectAddressError(code + 1, spc: code + 1, ssr: ssr);
  });

  test('user fetch from a privileged area raises the same error', () {
    for (final pc in [0x80000000, 0xa0010000, 0xe0000000, 0xffffffe0]) {
      final user = Sh4(bus)..sr = 0x00000000;
      user.pc = pc;
      user.vbr = vector;
      user.step();
      expect(user.pc, vector + 0x100, reason: '$pc');
      expect(bus.tea, pc, reason: '$pc');
      expect(bus.expevt, 0x0e0);
      expect(user.spc, pc);
      expect(user.ssr, 0);
      expect(user.sr & 0x70000000, 0x70000000);
    }
  });

  test('user fetch of the P4 area 0x1c000000 is allowed only with the MMU', () {
    final user = Sh4(bus)..sr = 0;
    user.pc = 0x1c000000;
    user.vbr = vector;
    user.step();
    expect(bus.tea, 0x1c000000);
    expect(bus.expevt, 0x0e0);
  });

  test('a privileged fetch from P1 raises nothing', () {
    cpu.pc = 0x8c010000;
    cpu.step();
    expect(cpu.pc, 0x8c010002);
    expect(bus.expevt, 0);
  });

  test('BL set resets instead of raising, as before', () {
    cpu.sr = 0x50000000;
    cpu.pc = code + 1;
    cpu.step();
    expect(cpu.pc, 0xa0000000);
    expect(bus.expevt, 0x20);
  });

  test('store queue translation fault is reported without a throw', () {
    bus.write32(0xff000010, 1); // MMUCR.AT.
    final fault = bus.tryTransferStoreQueue(0xe0000000, privileged: false);
    expect(fault, isA<DcCpuException>());
    expect(fault!.event, 0x40);
    expect(fault.vector, 0x400);
    expect(fault.address, 0xe0000000);
    expect(() => bus.transferStoreQueue(0xe0000000, privileged: false),
        throwsA(isA<DcCpuException>().having((e) => e.event, 'event', 0x40)));
  });

  test('a store queue burst without a fault transfers exactly once', () {
    bus.write32(0xff000038, 0x0c);
    for (var i = 0; i < 8; i++) {
      bus.write32(0xe0000000 + i * 4, 0x11110000 + i);
    }
    expect(bus.tryTransferStoreQueue(0xe0000000), isNull);
    expect(bus.read32(0x0c000000), 0x11110000);
    expect(bus.read32(0x0c00001c), 0x11110007);
  });

  test('a user store queue access without MMUCR.SQMD is a fault', () {
    bus.write32(0xff000010, 0x200);
    final fault = bus.tryTransferStoreQueue(0xe0000000, privileged: false);
    expect(fault!.event, 0x0e0);
    expect(fault.address, 0xe0000000);
  });
}
