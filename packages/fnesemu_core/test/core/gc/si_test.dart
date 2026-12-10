import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:fnesemu_core/src/core/gc/io/si.dart';
import 'package:fnesemu_core/src/pad_button.dart';
import 'package:fnesemu_core/src/pad_source.dart';
import 'package:test/test.dart';

void main() {
  test('ID, origin and calibrate commands on port 0 and NOREP on ports 1..3',
      () {
    var irqLine = false;
    final pi = GcPi((level) => irqLine = level);
    final pad = PadState();
    final si = GcSi(pi, pad);
    final bus = GcBus()..map(0x0c006400, si);

    // Enable SI IRQ in PI.
    pi.writeWord(0x04, 1 << GcIrq.si);

    // Write command 0x00 (Get ID) to SI I/O buffer and start on channel 0 with TCINTMSK.
    bus.write32(0x0c006480, 0x00000000);
    // OUTLNGTH=1, INLNGTH=3, TCINTMSK=1, CH=0, TSTART=1
    bus.write32(0x0c006434, (1 << 30) | (1 << 16) | (3 << 8) | 1);

    final idWord = bus.read32(0x0c006480);
    expect(idWord >>> 8, 0x090003);
    final comCsr = bus.read32(0x0c006434);
    expect(comCsr & (1 << 31), isNonZero); // TCINT set
    expect(comCsr & (1 << 29), 0); // no COMERR
    expect(comCsr & 1, 0); // TSTART cleared
    expect(pi.cause & (1 << GcIrq.si), isNonZero);
    expect(irqLine, isTrue);

    // Ack TCINT (w1c) lowers SI interrupt.
    bus.write32(0x0c006434, (1 << 31) | (1 << 30));
    expect(pi.cause & (1 << GcIrq.si), 0);
    expect(irqLine, isFalse);

    // Origin command 0x41 returns neutral stick centers (0x80).
    bus.write32(0x0c006480, 0x41000000);
    bus.write32(0x0c006434, (1 << 16) | (10 << 8) | 1);
    final orig0 = bus.read32(0x0c006480);
    final orig1 = bus.read32(0x0c006484);
    expect(orig0 & 0xffff, 0x8080); // stick X/Y center
    expect(orig1 >>> 16, 0x8080); // C-stick X/Y center
    expect(orig1 & 0xffff, 0x0000); // L/R analog origin

    // Command on channel 1 (unconnected) raises COMERR and NOREP1.
    bus.write32(0x0c006480, 0x00000000);
    bus.write32(0x0c006434, (1 << 16) | (3 << 8) | (1 << 1) | 1);
    expect(bus.read32(0x0c006434) & (1 << 29), isNonZero); // COMERR
    expect(bus.read32(0x0c006438) & (0x08 << 16), isNonZero); // NOREP1
  });

  test('vblank polling packs buttons, sticks and triggers and drives RDSTINT',
      () {
    var irqLine = false;
    final pi = GcPi((level) => irqLine = level);
    final pad = PadState();
    final si = GcSi(pi, pad);
    final bus = GcBus()..map(0x0c006400, si);

    pi.writeWord(0x04, 1 << GcIrq.si);
    // Enable channel 0 and channel 1 in SIPOLL (EN0=bit7, EN1=bit6).
    bus.write32(0x0c006430, 0x000000c0);
    // Enable RDSTINTMSK in SICOMCSR.
    bus.write32(0x0c006434, 1 << 27);

    // Press A, Start, L, Up and deflect sticks.
    pad.press(0, const PadButton('A'));
    pad.press(0, const PadButton('Start'));
    pad.press(0, const PadButton('L'));
    pad.press(0, PadButton.up);
    pad.setAxis(0, PadAxis.leftX, 0.5);
    pad.setAxis(0, PadAxis.leftY, -1.0); // screen up => stick Y up (+100)
    pad.setAxis(0, PadAxis.rightX, -0.5);

    si.vblank();

    expect(pi.cause & (1 << GcIrq.si), isNonZero);
    expect(irqLine, isTrue);
    expect(bus.read32(0x0c006438) & (0x20 << 24), isNonZero); // RDST0
    expect(bus.read32(0x0c006438) & (0x08 << 16), isNonZero); // NOREP1

    // Reading INBUFH0 clears RDST0 and lowers RDSTINT.
    final inH = bus.read32(0x0c006404);
    final inL = bus.read32(0x0c006408);
    expect(pi.cause & (1 << GcIrq.si), 0);
    expect(irqLine, isFalse);

    final b0 = (inH >> 24) & 0xff;
    final b1 = (inH >> 16) & 0xff;
    final stickX = (inH >> 8) & 0xff;
    final stickY = inH & 0xff;
    final cX = (inL >> 24) & 0xff;
    final cY = (inL >> 16) & 0xff;
    final lAnalog = (inL >> 8) & 0xff;
    final rAnalog = inL & 0xff;

    expect(b0, 0x11); // Start (bit4) | A (bit0)
    expect(b1, 0x80 | 0x40 | 0x08); // origin bit | L (bit6) | Up (bit3)
    expect(stickX, 0x80 + 50);
    expect(stickY, 0x80 + 100);
    expect(cX, 0x80 - 50);
    expect(cY, 0x80);
    expect(lAnalog, 0xff);
    expect(rAnalog, 0x00);
  });
}
