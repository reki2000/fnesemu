import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/cpu/gekko.dart';
import 'package:fnesemu_core/src/core/gc/cpu/mmu.dart';
import 'package:test/test.dart';

// The programs below were assembled with llvm-mc (LLVM 14,
// -triple=powerpc) when the test was written. Words that the assembler
// does not know are encoded by hand.

const _base = 0x3000;

/// The self branch that ends the handlers.
const _loop = 0x48000000;

class _Machine {
  final bus = GcBus();
  final mmu = GekkoMmu();
  late final cpu = Gekko(bus, mmu);

  _Machine(List<int> program, {int at = _base}) {
    cpu.reset(_base);
    put(at, program);
  }

  void put(int address, List<int> words) {
    for (var i = 0; i < words.length; i++) {
      bus.write32(address + i * 4, words[i]);
    }
  }

  int reg(int n) => cpu.r[n];

  /// Steps until pc reaches [end] (a self branch).
  void runTo(int end, {int limit = 10000}) {
    for (var i = 0; i < limit && cpu.pc != end; i++) {
      cpu.step();
      expect(cpu.stopReason, isNull);
    }
    expect(cpu.pc, end);
  }
}

/// The address of the last word of [program] loaded at [_base].
int _end(List<int> program) => _base + (program.length - 1) * 4;

void main() {
  test('arithmetic with carry, overflow and CR0', () {
    final m = _Machine(_arith)..runTo(_end(_arith));
    expect(m.reg(5), 0x80000000);
    expect(m.reg(20), 0xc0000000, reason: 'addo. sets SO and OV');
    expect(m.reg(21), 0x90000000, reason: 'CR0 is LT and SO');
    expect(m.reg(7), 0);
    expect(m.reg(22), 0xe0000000, reason: 'addc sets CA, OV stays');
    expect(m.reg(10), 0xfffffffc);
    expect(m.reg(23), 0, reason: 'subfc with a borrow clears CA');
    expect(m.reg(11), 0xffffffff);
    expect(m.reg(14), 0xfffffffd);
    expect(m.reg(15), 0xffffffff, reason: 'divw by zero, negative');
    expect(m.reg(24), 0xc0000000);
    expect(m.reg(16), 0, reason: 'divwu by zero');
    expect(m.reg(17), 0xfffffffc);
    expect(m.reg(18), 0x7ffffffb);
    expect(m.reg(19), 1);
    expect(m.reg(25), 0xc0000000, reason: 'mullwo overflows');
    expect(m.reg(27), 0x80000000);
    expect(m.reg(28), 0xc0000000, reason: 'nego of -2^31 overflows');
    expect(m.reg(29), 0xfffffffc);
    expect(m.reg(30), 0x20000000, reason: 'srawi shifts out a one');
  });

  test('rotates, shifts, counts and logic', () {
    final m = _Machine(_logic)..runTo(_end(_logic));
    expect(m.reg(4), 0x34567812);
    expect(m.reg(5), 0x10000008, reason: 'a wrapping mask');
    expect(m.reg(6), 0x00780000);
    expect(m.reg(8), 0x81);
    expect(m.reg(9), 3);
    expect(m.reg(11), 32);
    expect(m.reg(13), 0xffffff80);
    expect(m.reg(15), 0xffff8000);
    expect(m.reg(16), 0x80000000);
    expect(m.reg(18), 0, reason: 'slw by 33');
    expect(m.reg(19), 0x01234567);
    expect(m.reg(21), 0xffffffff);
    expect(m.reg(22), 0xedcba987);
    expect(m.reg(23), 0x12345678);
    expect(m.reg(24), 0xffffffff);
    expect(m.reg(25), 0);
    expect(m.reg(26), 0x20000000);
    expect(m.cpu.xer, 0x20000000, reason: 'sraw by 40 of a negative');
  });

  test('compares and CR logic', () {
    final m = _Machine(_cmp)..runTo(_end(_cmp));
    expect(m.reg(5), 0x84200008);
    expect(m.reg(6), 0x8428000b);
    expect(m.reg(8), 0xf4280000);
    expect(m.reg(10), 0xf428a000);
    expect(m.reg(11), 0);
  });

  test('bdnz loop, bl, conditional branches and bctrl', () {
    final m = _Machine(_branch)..runTo(_end(_branch));
    expect(m.reg(4), 55);
    expect(m.reg(3), 0);
    expect(m.cpu.ctr, _base + 0x4c);
    expect(m.reg(5), 99);
    expect(m.reg(6), 0, reason: 'beq skips');
    expect(m.reg(7), 2, reason: 'bne falls through');
    expect(m.reg(9), 3);
    expect(m.cpu.lr, _base + 0x40);
  });

  test('loads and stores with update, index and byte reversal', () {
    final m = _Machine(_loadstore)..runTo(_end(_loadstore));
    expect(m.bus.read32(0x4000), 0x12348678);
    expect(m.bus.read32(0x4008), 0x12348678);
    expect(m.reg(5), 0x12);
    expect(m.reg(6), 0x34);
    expect(m.reg(7), 0xffff8678);
    expect(m.reg(8), 0x8678);
    expect(m.reg(10), 0x7800);
    expect(m.reg(11), 0x78000000);
    expect(m.reg(3), 0x4003);
    expect(m.reg(13), 0x78863412);
    expect(m.reg(14), 0x7886);
    expect(m.reg(15), 0x8678);
    expect(m.reg(16), 0x86788678);
    expect(m.reg(17), 0x86780078);
    expect(m.bus.read32(0x411c), 0x31);
    expect(
        [m.reg(28), m.reg(29), m.reg(30), m.reg(31)], [0x28, 0x28, 0x29, 0x30]);
  });

  test('string loads and stores, lwarx and stwcx.', () {
    final m = _Machine(_strings);
    for (var i = 0; i < 16; i++) {
      m.bus.write8(0x4000 + i, i + 1);
    }
    m.bus.write32(0x4104, 0xffffffff);
    m.runTo(_end(_strings));
    expect(m.reg(5), 0x01020304);
    expect(m.reg(6), 0x05060700);
    expect(m.bus.read32(0x4100), 0x01020304);
    expect(m.bus.read32(0x4104), 0x050607ff);
    expect(m.reg(30), 0x02030405);
    expect(m.reg(31), 0x06000000);
    expect(m.reg(13), 0x20000000, reason: 'stwcx. stores');
    expect(m.reg(14), 0, reason: 'no reservation left');
    expect(m.reg(15), 0x01020305);
    expect(m.cpu.reservation, -1);
  });

  test('sc enters the handler and rfi returns', () {
    final m = _Machine(_scrfi)..put(Gekko.systemCallVector, _handler);
    m.runTo(_end(_scrfi));
    expect(m.reg(3), 16);
    expect(m.reg(6), _base + 0x14, reason: 'SRR0 is the next instruction');
    expect(m.reg(7), 0x2000);
    expect(m.reg(8), 0, reason: 'the handler runs with MSR[FP] clear');
    expect(m.reg(5), 0x2000, reason: 'rfi restores the MSR');
  });

  test('tw traps with the trap bit in SRR1', () {
    final m = _Machine(_trap)..put(Gekko.programVector, [_loop]);
    m.runTo(Gekko.programVector);
    expect(m.cpu.state[Gekko.srr0Word], _base + 8);
    expect(m.cpu.state[Gekko.srr1Word] & 0x20000, 0x20000);
  });

  test('a 64-bit instruction is a program exception', () {
    final m = _Machine([0x08000000]) // tdi 0, 0, 0
      ..put(Gekko.programVector, [_loop]);
    m.runTo(Gekko.programVector);
    expect(m.cpu.state[Gekko.srr0Word], _base);
    expect(m.cpu.state[Gekko.srr1Word] & 0x80000, 0x80000);
  });

  test('an undecodable word stops without advancing', () {
    final m = _Machine([0]);
    m.cpu.step();
    expect(m.cpu.stopReason, 'unimplemented op 0x00000000');
    expect(m.cpu.pc, _base);
  });

  test('the decrementer fires once when it passes zero', () {
    final m = _Machine(_dec)..put(Gekko.decrementerVector, _dechandler);
    final cpu = m.cpu;
    cpu.run(cpu.clocks + 2000);
    expect(cpu.pc, Gekko.decrementerVector + 20);
    expect(m.reg(6), 1, reason: 'no second exception after MSR[EE] is set');
    expect(cpu.state[Gekko.srr0Word], _base + 20);
    expect(m.reg(7) & 0x80000000, 0x80000000, reason: 'DEC counts on');
    cpu.decrementer = 5;
    cpu.run(cpu.clocks + 2000);
    expect(m.reg(6), 2, reason: 'a write arms it again');
  });

  test('an external interrupt waits for MSR[EE]', () {
    final m = _Machine(_ext)..put(Gekko.externalVector, [_loop]);
    m.cpu.externalInterrupt = true;
    m.runTo(Gekko.externalVector);
    expect(m.cpu.state[Gekko.srr0Word], _base + 12);
    expect(m.reg(3), 0);
    expect(m.cpu.msr & 0x8000, 0);
  });

  test('a load from an address no BAT maps raises a DSI', () {
    final m = _Machine(_dsi)
      ..put(0x3100, _dsi2)
      ..put(Gekko.dsiVector, [_loop]);
    m.bus.write32(0x4000, 0xdeadbeef);
    m.runTo(Gekko.dsiVector);
    final cpu = m.cpu;
    expect(m.reg(10), 0x800003fe);
    expect(m.reg(7), 0xdeadbeef, reason: '0x80004000 maps to 0x4000');
    expect(cpu.spr[Gekko.darSpr], 0x90000010);
    expect(cpu.spr[Gekko.dsisrSpr], 0x40000000);
    expect(cpu.state[Gekko.srr0Word], 0x8000310c);
    expect(cpu.state[Gekko.srr1Word] & 0x30, 0x30);
    expect(cpu.msr & 0x30, 0, reason: 'the handler runs untranslated');
  });

  test('a fetch from an address no BAT maps raises an ISI', () {
    final m = _Machine(_dsi)
      ..put(0x3100, _isi)
      ..put(Gekko.isiVector, [_loop]);
    m.runTo(Gekko.isiVector);
    expect(m.cpu.state[Gekko.srr0Word], 0x90000000);
    expect(m.cpu.state[Gekko.srr1Word] & 0x40000000, 0x40000000);
  });

  test('dcbz clears the aligned block and icbi calls the hook', () {
    final m = _Machine(_dcbz);
    for (var a = 0x3fe0; a < 0x4040; a++) {
      m.bus.write8(a, 0xff);
    }
    final invalidated = <int>[];
    m.cpu.onInstructionInvalidate = invalidated.add;
    m.runTo(_end(_dcbz));
    for (var a = 0x4000; a < 0x4020; a++) {
      expect(m.bus.read8(a), 0, reason: a.toRadixString(16));
    }
    expect(m.bus.read8(0x3fff), 0xff);
    expect(m.bus.read8(0x4020), 0xff);
    expect(invalidated, [0x4000]);
  });

  test('dcbz_l clears a block of the locked cache', () {
    final m = _Machine([0x100327ec]); // dcbz_l 3, 4 (hand encoded)
    m.bus.lockedCache.fillRange(0, GcBus.lockedCacheSize, 0xff);
    m.cpu.r[3] = 0xe0000040;
    m.cpu.r[4] = 0x11;
    m.cpu.step();
    expect(m.cpu.pc, _base + 4);
    final locked = m.bus.lockedCache;
    expect(locked.sublist(0x40, 0x60), everyElement(0));
    expect(locked[0x3f], 0xff);
    expect(locked[0x60], 0xff);
  });

  test('locked cache DMA loads and stores lines', () {
    final m = _Machine(_dma);
    for (var i = 0; i < 0x40; i++) {
      m.bus.write8(0x5000 + i, i ^ 0x5a);
    }
    final locked = m.bus.lockedCache;
    for (var i = 0; i < 0x20; i++) {
      locked[0x100 + i] = 0xc0 + i;
    }
    m.runTo(_end(_dma));
    for (var i = 0; i < 0x40; i++) {
      expect(locked[i], i ^ 0x5a);
    }
    expect(locked[0x40], 0);
    expect(m.reg(10), 0xe0000018, reason: 'the trigger bit reads clear');
    for (var i = 0; i < 0x20; i++) {
      expect(m.bus.read8(0x6000 + i), 0xc0 + i);
    }
    expect(m.bus.read8(0x6020), 0);
  });

  test('time base, LR, CTR, SPRs and segment registers', () {
    final m = _Machine(_tb)..runTo(_end(_tb));
    expect(m.reg(5), 0x100);
    expect(m.reg(6), 7);
    expect(m.reg(7), 0x100);
    expect(m.reg(8), 7);
    expect(m.reg(9), 0x100);
    expect(m.reg(10), 0x00083214);
    expect(m.reg(12), 0x12340000);
    expect(m.reg(14), 0x12340000);
  });
}

const _arith = [
  0x3c607fff, // lis 3, 32767
  0x6063ffff, // ori 3, 3, 65535
  0x38800001, // li 4, 1
  0x7ca32615, // addo. 5, 3, 4
  0x7e8102a6, // mfxer 20
  0x7ea00026, // mfcr 21
  0x38c0ffff, // li 6, -1
  0x7ce62014, // addc 7, 6, 4
  0x7ec102a6, // mfxer 22
  0x39000000, // li 8, 0
  0x7d0103a6, // mtxer 8
  0x39200005, // li 9, 5
  0x7d492010, // subc 10, 4, 9
  0x7ee102a6, // mfxer 23
  0x7d684110, // subfe 11, 8, 8
  0x3980fff9, // li 12, -7
  0x39a00002, // li 13, 2
  0x7dcc6bd6, // divw 14, 12, 13
  0x7dec47d7, // divwo. 15, 12, 8
  0x7f0102a6, // mfxer 24
  0x7d0103a6, // mtxer 8
  0x7e0c4396, // divwu 16, 12, 8
  0x7e2c1896, // mulhw 17, 12, 3
  0x7e4c1816, // mulhwu 18, 12, 3
  0x7e631dd6, // mullwo 19, 3, 3
  0x7f2102a6, // mfxer 25
  0x7d0103a6, // mtxer 8
  0x3f408000, // lis 26, -32768
  0x7f7a04d0, // nego 27, 26
  0x7f8102a6, // mfxer 28
  0x7d0103a6, // mtxer 8
  0x7d9d0e70, // srawi 29, 12, 1
  0x7fc102a6, // mfxer 30
  0x48000000, // b .
];

const _logic = [
  0x3c601234, // lis 3, 4660
  0x60635678, // ori 3, 3, 22136
  0x5464403e, // rotlwi 4, 3, 8
  0x54650706, // rlwinm 5, 3, 0, 28, 3
  0x38c00000, // li 6, 0
  0x5066821e, // rlwimi 6, 3, 16, 8, 15
  0x38e00004, // li 7, 4
  0x5c683e3e, // rlwnm 8, 3, 7, 24, 31
  0x7c690034, // cntlzw 9, 3
  0x39400000, // li 10, 0
  0x7d4b0034, // cntlzw 11, 10
  0x39800080, // li 12, 128
  0x7d8d0774, // extsb 13, 12
  0x39c07fff, // li 14, 32767
  0x39ce0001, // addi 14, 14, 1
  0x7dcf0735, // extsh. 15, 14
  0x7e000026, // mfcr 16
  0x3a200021, // li 17, 33
  0x7c728830, // slw 18, 3, 17
  0x3a200004, // li 17, 4
  0x7c738c30, // srw 19, 3, 17
  0x3e808000, // lis 20, -32768
  0x3a200028, // li 17, 40
  0x7e958e30, // sraw 21, 20, 17
  0x7c761bb8, // nand 22, 3, 3
  0x7c777078, // andc 23, 3, 14
  0x7c781a38, // eqv 24, 3, 3
  0x70790000, // andi. 25, 3, 0
  0x7f400026, // mfcr 26
  0x48000000, // b .
];

const _cmp = [
  0x3860ffff, // li 3, -1
  0x38800001, // li 4, 1
  0x7c032000, // cmpw 3, 4
  0x7c832040, // cmplw 1, 3, 4
  0x2d040001, // cmpwi 2, 4, 1
  0x2b840002, // cmplwi 7, 4, 2
  0x7ca00026, // mfcr 5
  0x4d800000, // mcrf 3, 0
  0x4fe00982, // crxor 31, 0, 1
  0x4fc42b82, // cror 30, 4, 5
  0x4fa00042, // crnot 29, 0
  0x7cc00026, // mfcr 6
  0x3ce0f0f0, // lis 7, -3856
  0x7ce81120, // mtcrf 129, 7
  0x7d000026, // mfcr 8
  0x3d20a000, // lis 9, -24576
  0x7d2103a6, // mtxer 9
  0x7e000400, // mcrxr 4 (hand encoded)
  0x7d400026, // mfcr 10
  0x7d6102a6, // mfxer 11
  0x48000000, // b .
];

const _branch = [
  0x3860000a, // li 3, 10
  0x7c6903a6, // mtctr 3
  0x38800000, // li 4, 0
  0x7c841a14, // add 4, 4, 3
  0x3863ffff, // addi 3, 3, -1
  0x4200fff8, // bdnz 0xc
  0x4800002d, // bl 0x44
  0x2c040037, // cmpwi 4, 55
  0x41820008, // bt 2, 0x28
  0x38c00001, // li 6, 1
  0x40820008, // bf 2, 0x30
  0x38e00002, // li 7, 2
  0x3900304c, // li 8, 12364
  0x60000000, // nop
  0x7d0903a6, // mtctr 8
  0x4e800421, // bctrl
  0x48000000, // b .
  0x38a00063, // li 5, 99
  0x4e800020, // blr
  0x39200003, // li 9, 3
  0x4e800020, // blr
];

const _loadstore = [
  0x3c600000, // lis 3, 0
  0x60634000, // ori 3, 3, 16384
  0x3c801234, // lis 4, 4660
  0x60848678, // ori 4, 4, 34424
  0x90830000, // stw 4, 0(3)
  0x94830008, // stwu 4, 8(3)
  0x88a3fff8, // lbz 5, -8(3)
  0x8cc3fff9, // lbzu 6, -7(3)
  0xa8e30001, // lha 7, 1(3)
  0xa1030001, // lhz 8, 1(3)
  0x39200002, // li 9, 2
  0x7d434aae, // lhax 10, 3, 9
  0x7d63486e, // lwzux 11, 3, 9
  0x39804100, // li 12, 16640
  0x7c80652c, // stwbrx 4, 0, 12
  0x81ac0000, // lwz 13, 0(12)
  0x7c8c4f2c, // sthbrx 4, 12, 9
  0xa1cc0002, // lhz 14, 2(12)
  0x7de0662c, // lhbrx 15, 0, 12
  0x7e00642c, // lwbrx 16, 0, 12
  0xb08c0008, // sth 4, 8(12)
  0x988c000b, // stb 4, 11(12)
  0x822c0008, // lwz 17, 8(12)
  0x3b800028, // li 28, 40
  0x3ba00029, // li 29, 41
  0x3bc00030, // li 30, 48
  0x3be00031, // li 31, 49
  0xbf8c0010, // stmw 28, 16(12)
  0xbbac0010, // lmw 29, 16(12)
  0x48000000, // b .
];

const _strings = [
  0x38604000, // li 3, 16384
  0x7ca33caa, // lswi 5, 3, 7
  0x39404100, // li 10, 16640
  0x7caa3daa, // stswi 5, 10, 7
  0x39200005, // li 9, 5
  0x7d2103a6, // mtxer 9
  0x39600001, // li 11, 1
  0x7fc35c2a, // lswx 30, 3, 11 (hand encoded)
  0x7d801828, // lwarx 12, 0, 3
  0x398c0001, // addi 12, 12, 1
  0x7d80192d, // stwcx. 12, 0, 3
  0x7da00026, // mfcr 13
  0x7d80192d, // stwcx. 12, 0, 3
  0x7dc00026, // mfcr 14
  0x81e30000, // lwz 15, 0(3)
  0x48000000, // b .
];

const _scrfi = [
  0x38600005, // li 3, 5
  0x7c8000a6, // mfmsr 4
  0x60842000, // ori 4, 4, 8192
  0x7c800124, // mtmsr 4
  0x44000002, // sc
  0x3863000a, // addi 3, 3, 10
  0x7ca000a6, // mfmsr 5
  0x48000000, // b .
];

const _handler = [
  0x38630001, // addi 3, 3, 1
  0x7cda02a6, // mfsrr0 6
  0x7cfb02a6, // mfsrr1 7
  0x7d0000a6, // mfmsr 8
  0x4c000064, // rfi
];

const _trap = [
  0x38600004, // li 3, 4
  0x7c431808, // twllt 3, 3
  0x7c831808, // tweq 3, 3
  0x48000000, // b .
];

const _dec = [
  0x3860000a, // li 3, 10
  0x7c7603a6, // mtdec 3
  0x7c8000a6, // mfmsr 4
  0x60848000, // ori 4, 4, 32768
  0x7c800124, // mtmsr 4
  0x48000000, // b .
];

const _dechandler = [
  0x38c60001, // addi 6, 6, 1
  0x7cf602a6, // mfdec 7
  0x7ca000a6, // mfmsr 5
  0x60a58000, // ori 5, 5, 32768
  0x7ca00124, // mtmsr 5
  0x48000000, // b .
];

const _ext = [
  0x7c8000a6, // mfmsr 4
  0x60848000, // ori 4, 4, 32768
  0x7c800124, // mtmsr 4
  0x38600001, // li 3, 1
  0x48000000, // b .
];

const _dsi = [
  0x3c608000, // lis 3, -32768
  0x606303fe, // ori 3, 3, 1022
  0x38800002, // li 4, 2
  0x7c7883a6, // mtdbatu 0, 3
  0x7c9983a6, // mtdbatl 0, 4
  0x7c7083a6, // mtibatu 0, 3
  0x7c9183a6, // mtibatl 0, 4
  0x7d5882a6, // mfdbatu 10, 0
  0x3ca08000, // lis 5, -32768
  0x60a53100, // ori 5, 5, 12544
  0x7cba03a6, // mtsrr0 5
  0x7cc000a6, // mfmsr 6
  0x60c60030, // ori 6, 6, 48
  0x7cdb03a6, // mtsrr1 6
  0x4c000064, // rfi
];

const _dsi2 = [
  0x3c608000, // lis 3, -32768
  0x80e34000, // lwz 7, 16384(3)
  0x3c609000, // lis 3, -28672
  0x80830010, // lwz 4, 16(3)
  0x48000000, // b .
];

const _isi = [
  0x3c609000, // lis 3, -28672
  0x7c6903a6, // mtctr 3
  0x4e800420, // bctr
];

const _dcbz = [
  0x38604000, // li 3, 16384
  0x38800013, // li 4, 19
  0x7c0327ec, // dcbz 3, 4
  0x7c0327ac, // icbi 3, 4
  0x48000000, // b .
];

const _dma = [
  0x3c600000, // lis 3, 0
  0x60635000, // ori 3, 3, 20480
  0x7c7ae3a6, // mtspr 922, 3
  0x3c80e000, // lis 4, -8192
  0x6084001a, // ori 4, 4, 26
  0x7c9be3a6, // mtspr 923, 4
  0x7d5be2a6, // mfspr 10, 923
  0x3c600000, // lis 3, 0
  0x60636000, // ori 3, 3, 24576
  0x7c7ae3a6, // mtspr 922, 3
  0x3c80e000, // lis 4, -8192
  0x60840106, // ori 4, 4, 262
  0x7c9be3a6, // mtspr 923, 4
  0x48000000, // b .
];

const _tb = [
  0x38600100, // li 3, 256
  0x38800007, // li 4, 7
  0x7c7c43a6, // mttbl 3
  0x7c9d43a6, // mttbu 4
  0x7cac42e6, // mftb 5, 268
  0x7ccd42e6, // mftbu 6
  0x7c6803a6, // mtlr 3
  0x7ce802a6, // mflr 7
  0x7c8903a6, // mtctr 4
  0x7d0902a6, // mfctr 8
  0x7c70e3a6, // mtspr 912, 3
  0x7d30e2a6, // mfspr 9, 912
  0x7d5f42a6, // mfpvr 10
  0x3d601234, // lis 11, 4660
  0x7d6301a4, // mtsr 3, 11
  0x7d8304a6, // mfsr 12, 3
  0x3da03000, // lis 13, 12288
  0x7dc06d26, // mfsrin 14, 13
  0x48000000, // b .
];
