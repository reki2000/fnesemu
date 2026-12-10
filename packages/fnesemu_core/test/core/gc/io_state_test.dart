import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/io/ai.dart';
import 'package:fnesemu_core/src/core/gc/io/di.dart';
import 'package:fnesemu_core/src/core/gc/io/dsp.dart';
import 'package:fnesemu_core/src/core/gc/io/exi.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:fnesemu_core/src/core/gc/io/si.dart';
import 'package:fnesemu_core/src/core/gc/io/vi.dart';
import 'package:fnesemu_core/src/pad_button.dart';
import 'package:fnesemu_core/src/pad_source.dart';
import 'package:fnesemu_core/src/sram.dart';
import 'package:fnesemu_core/src/util/crc32.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

class _TestDspProgram extends GcDspProgram {
  int sum = 0;

  @override
  void mail(int value) {
    sum = (sum + value) & 0xffffffff;
    host.send(sum);
  }

  @override
  void tick(int cpuClocks) {}

  @override
  void save(StateWriter s) => s.int32(sum);

  @override
  void load(StateReader s) => sum = s.int32() & 0xffffffff;
}

void main() {
  test(
      'PI, VI, DI, SI, EXI/MemCard, DSP and AI continue identically after load',
      () {
    var irqA = false;
    final busA = GcBus();
    final piA = GcPi((v) => irqA = v);
    final viA = GcVi(busA, piA);
    final diA = GcDi(busA, piA);
    final padA = PadState()..press(0, const PadButton('A'));
    final siA = GcSi(piA, padA);
    final exiA = GcExi(busA, piA, now: () => DateTime.utc(2020, 1, 1));
    final dspA = GcDsp(busA, piA);
    final aiA = GcAi(piA, dspA);
    final cardSram = Sram();
    exiA.setSram(cardSram);

    // Register a custom DSP program matching 16 bytes of dummy microcode.
    final micro = Uint8List.fromList(List.generate(16, (i) => i + 1));
    final microHash = crc32(micro);
    busA.ram.setRange(0x1000, 0x1010, micro);
    dspA.programs[microHash] = _TestDspProgram.new;

    // 1. PI: mask VI, DI, DSP, AI; set FIFO pointers.
    piA.writeWord(0x04,
        (1 << GcIrq.vi) | (1 << GcIrq.di) | (1 << GcIrq.dsp) | (1 << GcIrq.ai));
    piA.writeWord(0x0c, 0x00100000);
    piA.writeWord(0x10, 0x00120000);
    piA.writeWord(0x14, 0x00100400);

    // 2. VI: enable DI0 at line 50, advance to line 45.
    viA.reset();
    viA.write(0x30, 4, (1 << 28) | (50 << 16) | 1);
    for (var i = 0; i < 44; i++) {
      viA.nextLine();
    }
    expect(viA.line, 45);

    // 3. DI: start inquiry command (0x12) into RAM 0x2000, tick halfway.
    diA.writeWord(0x00, 0x08); // TCINT mask
    diA.writeWord(0x08, 0x12000000);
    diA.writeWord(0x14, 0x2000);
    diA.writeWord(0x18, 0x20);
    diA.writeWord(0x1c, 3);
    diA.tick(10000); // still in-flight (_latency = 20000)
    expect(diA.readWord(0x00) & 0x10, 0);

    // 4. SI: enable ch0 poll and run vblank, leave RDST pending.
    siA.writeWord(0x30, 0x80);
    siA.vblank();

    // 5. EXI: mutate SRAM, start mid-transaction read of SRAM byte 0x12.
    exiA.sram[0x12] = 0x5a;
    exiA.writeWord(0x00, 0x0100); // ch0 dev1
    exiA.writeWord(0x10, 0x20000100 + (0x12 << 6));
    exiA.writeWord(0x0c, (3 << 4) | (1 << 2) | 1); // write 4-byte cmd

    // 6. DSP: boot custom program via boot ROM sequence, send mail, start ARAM DMA.
    void sendDspMail(GcDsp d, int w) {
      d.writeHalf(0x00, (w >> 16) & 0xffff);
      d.writeHalf(0x02, w & 0xffff);
      d.tick(100);
    }

    sendDspMail(dspA, GcDspBootRom.tagCodeAddress);
    sendDspMail(dspA, 0x80001000);
    sendDspMail(dspA, GcDspBootRom.tagDspAddress);
    sendDspMail(dspA, 0);
    sendDspMail(dspA, GcDspBootRom.tagLength);
    sendDspMail(dspA, 16);
    sendDspMail(dspA, GcDspBootRom.tagAramAddress);
    sendDspMail(dspA, 0);
    sendDspMail(dspA, GcDspBootRom.tagEntry);
    sendDspMail(dspA, 0x10);
    expect(dspA.program, isA<_TestDspProgram>());
    sendDspMail(dspA, 0x100);
    // Start ARAM DMA of 64 bytes from RAM 0x1000 to ARAM 0x200.
    dspA.writeHalf(0x0a, 1 << 6); // ARINT mask
    dspA.writeHalf(0x20, 0);
    dspA.writeHalf(0x22, 0x1000);
    dspA.writeHalf(0x24, 0);
    dspA.writeHalf(0x26, 0x200);
    dspA.writeHalf(0x28, 0);
    dspA.writeHalf(0x2a, 64);
    dspA.tick(100); // still busy (64 * 4 = 256 clocks)

    // 7. AI: start streaming counter towards AIIT = 10, tick part way.
    aiA.writeWord(0x0c, 10);
    aiA.writeWord(0x00, 0x05); // PSTAT | AIINTMSK
    aiA.tick(50000);

    // Save all devices.
    final writer = StateWriter('gc-io-test', 1, 0x1234);
    piA.save(writer);
    viA.save(writer);
    diA.save(writer);
    siA.save(writer);
    exiA.save(writer);
    dspA.save(writer);
    aiA.save(writer);
    final bytes = writer.take();

    // Load into brand-new instances.
    var irqB = false;
    final busB = GcBus();
    busB.ram.setAll(0, busA.ram);
    final piB = GcPi((v) => irqB = v);
    final viB = GcVi(busB, piB);
    final diB = GcDi(busB, piB);
    final padB = PadState()..press(0, const PadButton('A'));
    final siB = GcSi(piB, padB);
    final exiB = GcExi(busB, piB, now: () => DateTime.utc(2020, 1, 1));
    final dspB = GcDsp(busB, piB);
    final aiB = GcAi(piB, dspB);
    exiB.setSram(cardSram);
    dspB.programs[microHash] = _TestDspProgram.new;

    final reader = StateReader(bytes, 'gc-io-test', 1, 0x1234);
    piB.load(reader);
    viB.load(reader);
    diB.load(reader);
    siB.load(reader);
    exiB.load(reader);
    dspB.load(reader);
    aiB.load(reader);
    reader.end();

    expect(irqB, irqA);
    expect(dspB.program, isA<_TestDspProgram>());
    expect((dspB.program as _TestDspProgram).sum, 0x100);

    // Advance both A and B identically and compare results.
    for (var i = 0; i < 6; i++) {
      viA.nextLine();
      viB.nextLine();
    }
    expect(viB.line, viA.line);
    expect(viB.read(0x30, 4), viA.read(0x30, 4));

    diA.tick(20000);
    diB.tick(20000);
    expect(diB.readWord(0x00), diA.readWord(0x00));
    expect(busB.read32(0x2000), busA.read32(0x2000));
    expect(busB.read32(0x2004), busA.read32(0x2004));

    expect(siB.readWord(0x04), siA.readWord(0x04));
    expect(siB.readWord(0x38), siA.readWord(0x38));

    // Finish the mid-transaction EXI SRAM read on both A and B.
    exiA.writeWord(0x0c, 1); // read 1 byte
    exiB.writeWord(0x0c, 1);
    expect(exiB.readWord(0x10), exiA.readWord(0x10));
    expect(exiB.readWord(0x10) >>> 24, 0x5a);

    // Finish ARAM DMA and send another mail to the restored DSP program.
    dspA.tick(300);
    dspB.tick(300);
    expect(dspB.readHalf(0x0a), dspA.readHalf(0x0a));
    expect(dspB.aram.sublist(0x200, 0x210), dspA.aram.sublist(0x200, 0x210));
    sendDspMail(dspA, 0x55);
    sendDspMail(dspB, 0x55);
    expect((dspB.program as _TestDspProgram).sum, 0x155);
    expect(dspB.mailsToCpu, dspA.mailsToCpu);

    // Advance AI past AIIT=10 on both A and B.
    aiA.tick(200000);
    aiB.tick(200000);
    expect(aiB.readWord(0x00), aiA.readWord(0x00));
    expect(aiB.readWord(0x08), aiA.readWord(0x08));

    expect(piB.cause, piA.cause);
    expect(piB.mask, piA.mask);
    expect(irqB, irqA);
  });
}
