import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/io/exi.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:test/test.dart';

void main() {
  const exiBase = 0x0c006800;
  const ch0Csr = exiBase + 0x00;
  const ch0Mar = exiBase + 0x04;
  const ch0Len = exiBase + 0x08;
  const ch0Cr = exiBase + 0x0c;
  const ch0Data = exiBase + 0x10;
  const ch1Csr = exiBase + 0x14;
  const ch1Cr = exiBase + 0x20;
  const ch1Data = exiBase + 0x24;

  // CR helpers: TLEN=(bytes-1)<<4, RW=0 read / 1 write, DMA=bit1, TSTART=bit0.
  int immWrite(int bytes) => ((bytes - 1) << 4) | (1 << 2) | 1;
  int immRead(int bytes) => ((bytes - 1) << 4) | (0 << 2) | 1;
  const dmaRead = (0 << 2) | 2 | 1;
  const dmaWrite = (1 << 2) | 2 | 1;

  test('RTC read returns seconds since 2000-01-01 UTC and drives EXI IRQ', () {
    var irqLine = false;
    final pi = GcPi((level) => irqLine = level);
    final bus = GcBus();
    final fixedNow = DateTime.utc(2001, 1, 1, 0, 0, 0); // 366 days (leap year)
    final expectedSeconds = 366 * 86400;
    final exi = GcExi(bus, pi, now: () => fixedNow);
    bus.map(exiBase, exi);

    pi.writeWord(0x04, 1 << GcIrq.exi);

    // Select ch0 dev1 (CS bit 8 = 0x100) with TCINTMSK (bit 2 = 0x04).
    bus.write32(ch0Csr, 0x0104);
    bus.write32(ch0Data, 0x20000000);
    bus.write32(ch0Cr, immWrite(4));

    expect(bus.read32(ch0Csr) & 0x08, isNonZero); // TCINT set
    expect(pi.cause & (1 << GcIrq.exi), isNonZero);
    expect(irqLine, isTrue);

    // Ack TCINT (w1c) while keeping CS=dev1 and TCINTMSK.
    bus.write32(ch0Csr, 0x010c);
    expect(pi.cause & (1 << GcIrq.exi), 0);
    expect(irqLine, isFalse);

    // Read 4-byte RTC value.
    bus.write32(ch0Cr, immRead(4));
    expect(bus.read32(ch0Data), expectedSeconds);

    // Deselect CS and ack TCINT.
    bus.write32(ch0Csr, 0x0008);
    expect(pi.cause & (1 << GcIrq.exi), 0);
  });

  test('SRAM default checksum is valid and immediate/DMA read-write works', () {
    final pi = GcPi((_) {});
    final bus = GcBus();
    final exi = GcExi(bus, pi);
    bus.map(exiBase, exi);

    // Verify initial SRAM checksum per YAGCD chap10.5.3.
    final (c1, c2) = GcExi.computeSramChecksums(exi.sram);
    expect((exi.sram[0] << 8) | exi.sram[1], c1);
    expect((exi.sram[2] << 8) | exi.sram[3], c2);

    // DMA read all 64 bytes of SRAM into RAM at 0x1000.
    bus.write32(ch0Csr, 0x0100);
    bus.write32(ch0Data, 0x20000100);
    bus.write32(ch0Cr, immWrite(4));
    bus.write32(ch0Mar, 0x1000);
    bus.write32(ch0Len, 64);
    bus.write32(ch0Cr, dmaRead);
    bus.write32(ch0Csr, 0);

    for (var i = 0; i < 64; i++) {
      expect(bus.ram[0x1000 + i], exi.sram[i]);
    }

    // Modify RAM buffer and DMA write back to SRAM via 0xa0000100.
    bus.ram[0x1000 + 0x12] = 0x01; // language byte
    bus.ram[0x1000 + 0x13] = 0x0c; // flags byte
    final updated = bus.ram.sublist(0x1000, 0x1040);
    final (u1, u2) = GcExi.computeSramChecksums(updated);
    bus.ram[0x1000] = (u1 >> 8) & 0xff;
    bus.ram[0x1001] = u1 & 0xff;
    bus.ram[0x1002] = (u2 >> 8) & 0xff;
    bus.ram[0x1003] = u2 & 0xff;

    bus.write32(ch0Csr, 0x0100);
    bus.write32(ch0Data, 0xa0000100);
    bus.write32(ch0Cr, immWrite(4));
    bus.write32(ch0Mar, 0x1000);
    bus.write32(ch0Len, 64);
    bus.write32(ch0Cr, dmaWrite);
    bus.write32(ch0Csr, 0);

    expect(exi.sram[0x12], 0x01);
    expect(exi.sram[0x13], 0x0c);
    final (v1, v2) = GcExi.computeSramChecksums(exi.sram);
    expect((exi.sram[0] << 8) | exi.sram[1], v1);
    expect((exi.sram[2] << 8) | exi.sram[3], v2);
  });

  test('IPL ROM reads zero and memory card slots report disconnected', () {
    final pi = GcPi((_) {});
    final bus = GcBus();
    final exi = GcExi(bus, pi);
    bus.map(exiBase, exi);

    // IPL ROM read at 0x00000000 returns 0.
    bus.write32(ch0Csr, 0x0100);
    bus.write32(ch0Data, 0x00000000);
    bus.write32(ch0Cr, immWrite(4));
    bus.write32(ch0Data, 0xffffffff);
    bus.write32(ch0Cr, immRead(4));
    expect(bus.read32(ch0Data), 0);
    bus.write32(ch0Csr, 0);

    // Memory card A (ch0 dev0) and B (ch1 dev0): EXT=0 and ID read returns 0.
    expect(bus.read32(ch0Csr) & (1 << 12), 0);
    expect(bus.read32(ch1Csr) & (1 << 12), 0);

    bus.write32(ch1Csr, 0x0080); // ch1 dev0
    bus.write32(ch1Data, 0x00000000);
    bus.write32(ch1Cr, immWrite(2));
    bus.write32(ch1Data, 0xdeadbeef);
    bus.write32(ch1Cr, immRead(4));
    expect(bus.read32(ch1Data), 0);
  });
}
