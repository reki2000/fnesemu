import 'dart:typed_data';

import 'package:fnesemu_core/src/core/dc/bus.dart';
import 'package:fnesemu_core/src/core/dc/dc.dart';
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

  test('the delay slot of RTE is fetched with the privilege of the RTE', () {
    // RTE restores a user SR, but its slot still runs privileged, so a P1
    // slot is not an access violation; the next fetch is.
    bus.write16(0x8c010000, 0x002b); // RTE
    bus.write16(0x8c010002, 0x0009); // NOP in the slot.
    cpu.sr = 0x40000000;
    cpu.pc = 0x8c010000;
    cpu.spc = 0x8c010100;
    cpu.ssr = 0x00000000;
    cpu.step();
    expect(cpu.inDelaySlot, isTrue);
    cpu.step();
    expect(bus.expevt, 0);
    expect(cpu.pc, 0x8c010100);
    expect(cpu.sr, 0);
    final spc = cpu.pc, ssr = cpu.sr;
    cpu.step();
    expect(bus.expevt, 0x0e0);
    expect(bus.tea, spc);
    expect(cpu.spc, spc);
    expect(cpu.ssr, ssr);
    expect(cpu.pc, vector + 0x100);
  });

  test('a faulting store queue translation changes the MMU like a throw', () {
    bus.write32(0xff000010, 1);
    bus.write32(0xe0000000, 0x12345678);
    final epoch = bus.deviceEpoch, before = bus.mmucr;
    final fault = bus.tryTransferStoreQueue(0xe0000000);
    final after = bus.mmucr;
    expect(fault, isNotNull);
    expect(bus.deviceEpoch, epoch);
    expect(bus.read32(0x0c000000), 0);
    // The replacement counter advanced once, as for the thrown miss.
    expect((after >> 10) & 63, (((before >> 10) & 63) + 1) & 63);
    bus.mmucr = before;
    expect(() => bus.transferStoreQueue(0xe0000000),
        throwsA(isA<DcCpuException>()));
    expect(bus.mmucr, after);
    expect(bus.deviceEpoch, epoch);
  });

  test('a store queue PREF that misses the UTLB retries once, as interpreted',
      () {
    // The handler maps the page at TEA to 0x0c030000 and returns to the
    // PREF, which then transfers the queue once. Compiled code leaves for
    // the interpreter at the failing PREF; both must end alike.
    const code = [
      0xd402, // mov.l @(pool,pc),r4: 0xe0000000
      0x0483 | 0x0000, // pref @r4
      0xe701, // mov #1,r7
      0xaffe, // bra self
      0x0009, // nop
      0x0009, // nop
      0x0000, 0xe000, // pool
    ];
    const handler = [
      0xd004, // mov.l @(pool,pc),r0: 0xff000000
      0x5103, // mov.l @(12,r0),r1: TEA
      0x1010, // mov.l r1,@(0,r0): PTEH
      0xd104, // mov.l @(pool,pc),r1: 0x0c030174
      0x1011, // mov.l r1,@(4,r0): PTEL
      0x0038, // ldtlb
      0x7901, // add #1,r9
      0x002b, // rte
      0x0009, // nop
      0x0009, // nop
      0x0000, 0xff00, // pool
      0x0174, 0x0c03, // pool
    ];
    Dc run(bool jit) {
      final core = Dc(jit: jit);
      addTearDown(core.dispose);
      core.setRom(Uint8List.fromList([
        for (final w in code) ...[w & 255, w >> 8]
      ]));
      for (final (i, word) in handler.indexed) {
        core.bus.write16(0x8c020400 + 2 * i, word);
      }
      for (var i = 0; i < 8; i++) {
        core.bus.write32(0xe0000000 + i * 4, 0x01010101 * (i + 1));
      }
      core.bus.write32(0xff000038, 0x0c);
      core.bus.mmucr = 1;
      core.cpu
        ..sr = 0x400000f0
        ..vbr = 0x8c020000;
      core.runFrame(8);
      return core;
    }

    final compiled = run(true), interpreted = run(false);
    expect(interpreted.cpu.r[9], 1, reason: 'one miss');
    expect(interpreted.cpu.r[7], 1, reason: 'the PREF completed');
    for (var i = 0; i < 8; i++) {
      expect(interpreted.bus.read32(0x0c030000 + i * 4), 0x01010101 * (i + 1));
    }
    expect(compiled.cpu.r, interpreted.cpu.r);
    expect(compiled.cpu.sr, interpreted.cpu.sr);
    expect(compiled.cpu.spc, interpreted.cpu.spc);
    expect(compiled.cpu.ssr, interpreted.cpu.ssr);
    expect(compiled.bus.tea, interpreted.bus.tea);
    expect(compiled.bus.expevt, interpreted.bus.expevt);
    expect(compiled.bus.mmucr, interpreted.bus.mmucr);
    for (var i = 0; i < 8; i++) {
      expect(compiled.bus.read32(0x0c030000 + i * 4),
          interpreted.bus.read32(0x0c030000 + i * 4));
    }
  });
}
