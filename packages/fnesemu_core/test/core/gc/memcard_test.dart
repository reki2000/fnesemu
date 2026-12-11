import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/io/exi.dart';
import 'package:fnesemu_core/src/core/gc/io/memcard.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:fnesemu_core/src/sram.dart';
import 'package:test/test.dart';

void main() {
  const exiBase = 0x0c006800;
  const ch0Csr = exiBase + 0x00;
  const ch0Mar = exiBase + 0x04;
  const ch0Len = exiBase + 0x08;
  const ch0Cr = exiBase + 0x0c;
  const ch0Data = exiBase + 0x10;

  int immWrite(int bytes) => ((bytes - 1) << 4) | (1 << 2) | 1;
  int immRead(int bytes) => ((bytes - 1) << 4) | (0 << 2) | 1;
  const dmaRead = (0 << 2) | 2 | 1;
  const dmaWrite = (1 << 2) | 2 | 1;

  // Encodes a byte address into the 4-byte Macronix address format.
  List<int> encodeAddr4(int addr) => [
        (addr >> 17) & 0x7f,
        (addr >> 9) & 0xff,
        (addr >> 7) & 0x03,
        addr & 0x7f,
      ];

  test('attaching Sram sets EXT, initializes blank 512 KiB card and returns ID',
      () {
    final pi = GcPi((_) {});
    final bus = GcBus();
    final exi = GcExi(bus, pi);
    bus.map(exiBase, exi);

    // Without setSram, Slot A is disconnected (EXT=0).
    expect(bus.read32(ch0Csr) & (1 << 12), 0);

    final sram = Sram();
    exi.setSram(sram);
    expect(sram.id, GcMemCard.sramId);
    expect(sram.data.length, GcMemCard.cardSize);
    expect(sram.read8(0), 0xff);
    expect(bus.read32(ch0Csr) & (1 << 12), isNonZero); // EXT=1
    expect(bus.read32(ch0Csr) & (1 << 11), isNonZero); // EXTINT set on attach

    // Command 0x00: read 4-byte card ID (0x00000004 = Memory Card 59).
    bus.write32(ch0Csr, 0x0080 | (1 << 11)); // select ch0 dev0, ack EXTINT
    bus.write32(ch0Data, 0x00000000);
    bus.write32(ch0Cr, immWrite(2));
    bus.write32(ch0Cr, immRead(4));
    expect(bus.read32(ch0Data), GcMemCard.cardId);
    bus.write32(ch0Csr, 0);

    // Command 0x83: read status (bit 0 = ready).
    bus.write32(ch0Csr, 0x0080);
    bus.write32(ch0Data, 0x83000000);
    bus.write32(ch0Cr, immWrite(2));
    bus.write32(ch0Cr, immRead(1));
    expect(bus.read32(ch0Data) >>> 24, 0x01);
    bus.write32(ch0Csr, 0);

    // Command 0x89: clear status keeps ready bit.
    bus.write32(ch0Csr, 0x0080);
    bus.write32(ch0Data, 0x89000000);
    bus.write32(ch0Cr, immWrite(1));
    bus.write32(ch0Csr, 0);
  });

  test('page write (0xF2), readback (0x52), sector erase (0xF1) and interrupts',
      () {
    var irqLine = false;
    final pi = GcPi((level) => irqLine = level);
    final bus = GcBus();
    final exi = GcExi(bus, pi);
    bus.map(exiBase, exi);

    final sram = Sram();
    exi.setSram(sram);
    // Clear EXTINT and enable EXI IRQ in PI.
    bus.write32(ch0Csr, 1 << 11);
    pi.writeWord(0x04, 1 << GcIrq.exi);

    // Enable card completion interrupt via command 0x81, 0x01.
    bus.write32(ch0Csr, 0x0080);
    bus.write32(ch0Data, 0x81010000);
    bus.write32(ch0Cr, immWrite(2));
    bus.write32(ch0Csr, 0);

    // Prepare 128-byte payload in RAM at 0x2000.
    for (var i = 0; i < 128; i++) {
      bus.ram[0x2000 + i] = (i * 3 + 7) & 0xff;
    }

    // Write 128-byte page at sector 2 (0x4000) + page 1 (0x80) = 0x4080.
    const targetAddr = 0x4080;
    final addr = encodeAddr4(targetAddr);
    // Enable EXIINTMSK (bit 0) while selecting ch0 dev0.
    bus.write32(ch0Csr, 0x0081);
    bus.write32(
        ch0Data, (0xf2 << 24) | (addr[0] << 16) | (addr[1] << 8) | addr[2]);
    bus.write32(ch0Cr, immWrite(4));
    bus.write32(ch0Data, addr[3] << 24);
    bus.write32(ch0Cr, immWrite(1));
    bus.write32(ch0Mar, 0x2000);
    bus.write32(ch0Len, 128);
    bus.write32(ch0Cr, dmaWrite);
    // Deselect CS completes the page program and fires EXIINT.
    bus.write32(ch0Csr, 0x0001);

    expect(bus.read32(ch0Csr) & 0x02, isNonZero); // EXIINT set
    expect(pi.cause & (1 << GcIrq.exi), isNonZero);
    expect(irqLine, isTrue);

    // Ack EXIINT lowers the interrupt.
    bus.write32(ch0Csr, 0x0003);
    expect(pi.cause & (1 << GcIrq.exi), 0);
    expect(irqLine, isFalse);

    // Verify Sram holds the written bytes.
    for (var i = 0; i < 128; i++) {
      expect(sram.read8(targetAddr + i), (i * 3 + 7) & 0xff);
    }

    // Read back 128 bytes via command 0x52 (4 address bytes + 4 dummy bytes + DMA read).
    bus.write32(ch0Csr, 0x0080);
    bus.write32(
        ch0Data, (0x52 << 24) | (addr[0] << 16) | (addr[1] << 8) | addr[2]);
    bus.write32(ch0Cr, immWrite(4));
    bus.write32(ch0Data, addr[3] << 24);
    bus.write32(ch0Cr, immWrite(1));
    bus.write32(ch0Data, 0x00000000); // 4 dummy bytes
    bus.write32(ch0Cr, immWrite(4));
    bus.write32(ch0Mar, 0x3000);
    bus.write32(ch0Len, 128);
    bus.write32(ch0Cr, dmaRead);
    bus.write32(ch0Csr, 0);

    for (var i = 0; i < 128; i++) {
      expect(bus.ram[0x3000 + i], (i * 3 + 7) & 0xff);
    }

    // Also write a marker in sector 3 (0x6000) to confirm sector erase is scoped.
    sram.write8(0x6000, 0x42);

    // Erase sector 2 (0x4000) via command 0xF1 + 2 address bytes.
    bus.write32(ch0Csr, 0x0081);
    bus.write32(ch0Data, (0xf1 << 24) | (addr[0] << 16) | (addr[1] << 8));
    bus.write32(ch0Cr, immWrite(3));
    bus.write32(ch0Csr, 0x0001); // deselect fires EXIINT

    expect(bus.read32(ch0Csr) & 0x02, isNonZero);
    expect(sram.read8(targetAddr), 0xff);
    expect(sram.read8(targetAddr + 127), 0xff);
    expect(sram.read8(0x6000), 0x42); // adjacent sector untouched

    // Erase entire card via command 0xF4.
    bus.write32(ch0Csr, 0x0080 | 0x0002); // ack EXIINT, select dev0
    bus.write32(ch0Data, 0xf4000000);
    bus.write32(ch0Cr, immWrite(3));
    bus.write32(ch0Csr, 0);
    expect(sram.read8(0x6000), 0xff);
  });

  test('the card reads as unlocked after its first read-array command', () {
    final pi = GcPi((_) {});
    final bus = GcBus();
    final exi = GcExi(bus, pi);
    bus.map(exiBase, exi);
    exi.setSram(Sram());

    int status() {
      bus.write32(ch0Csr, 0x0080);
      bus.write32(ch0Data, 0x83000000);
      bus.write32(ch0Cr, immWrite(2));
      bus.write32(ch0Cr, immRead(1));
      final v = bus.read32(ch0Data) >>> 24;
      bus.write32(ch0Csr, 0);
      return v;
    }

    expect(status(), 0x01);
    bus.write32(ch0Csr, 0x0080);
    bus.write32(ch0Data, 0x52000000);
    bus.write32(ch0Cr, immWrite(4));
    bus.write32(ch0Cr, immRead(4));
    bus.write32(ch0Csr, 0);
    expect(status(), 0x41);
    // clearing the status keeps the unlock
    bus.write32(ch0Csr, 0x0080);
    bus.write32(ch0Data, 0x89000000);
    bus.write32(ch0Cr, immWrite(1));
    bus.write32(ch0Csr, 0);
    expect(status(), 0x41);
    exi.reset();
    expect(status(), 0x01);
  });
}
