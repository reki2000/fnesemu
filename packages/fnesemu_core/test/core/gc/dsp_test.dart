import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/io/dsp.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:fnesemu_core/src/util/crc32.dart';
import 'package:test/test.dart';

class _Echo extends GcDspProgram {
  final got = <int>[];

  @override
  void mail(int value) {
    got.add(value);
    host.send(value ^ 0xffff);
    host.raiseDspInt();
  }

  @override
  void tick(int cpuClocks) {}
}

void main() {
  late GcBus bus;
  late GcPi pi;
  late GcDsp dsp;

  bool line() => pi.cause & 1 << GcIrq.dsp != 0;

  void mail(int value) {
    dsp.write(0x00, 2, value >> 16);
    dsp.write(0x02, 2, value & 0xffff);
  }

  int readMail() => dsp.read(0x04, 2) << 16 | dsp.read(0x06, 2);

  setUp(() {
    bus = GcBus();
    pi = GcPi((_) {});
    dsp = GcDsp(bus, pi);
  });

  test('mailbox to the DSP is busy until the DSP takes it', () {
    mail(0x80F3A001);
    expect(dsp.read(0x00, 2) & 0x8000, 0x8000);
    expect(dsp.mailsToDsp, [0x80F3A001]);
    dsp.write(0x0a, 2, 1 << 2); // halt
    dsp.tick(100);
    expect(dsp.read(0x00, 2) & 0x8000, 0x8000);
    dsp.write(0x0a, 2, 0);
    dsp.tick(100);
    expect(dsp.read(0x00, 2) & 0x8000, 0);
  });

  test('mail round trip through a program', () {
    final echo = _Echo();
    dsp.programs[0] = () => echo;
    // start a task over zero length code, whose CRC32 is 0
    for (final m in [
      0x80F3A001, 0x1000, 0x80F3C002, 0, 0x80F3A002, 0, //
      0x80F3B002, 0, 0x80F3D001, 0x10,
    ]) {
      mail(m);
    }
    dsp.tick(1);
    expect(dsp.program, same(echo));
    expect(dsp.read(0x04, 2) & 0x8000, 0);
    mail(0x12345678);
    dsp.tick(1);
    expect(echo.got, [0x12345678]);
    expect(dsp.read(0x04, 2) & 0x8000, 0x8000);
    expect(readMail(), 0x9234a987); // bit 31 reads as the valid bit
    expect(dsp.read(0x04, 2) & 0x8000, 0);
    expect(line(), isFalse); // DSPINT set but masked
    expect(dsp.read(0x0a, 2) & 1 << 7, 1 << 7);
  });

  test('CSR status, mask, acknowledge and the PI line', () {
    final echo = _Echo();
    dsp.programs[0] = () => echo;
    for (final m in [0x80F3A002, 0, 0x80F3D001, 0]) {
      mail(m);
    }
    dsp.tick(1);
    expect(dsp.program, same(echo));
    mail(1);
    dsp.tick(1);
    expect(line(), isFalse);
    dsp.write(0x0a, 2, 1 << 8); // DSPINTMSK
    expect(line(), isTrue);
    // writing zero to the status bit keeps it
    dsp.write(0x0a, 2, 1 << 8);
    expect(line(), isTrue);
    dsp.write(0x0a, 2, 1 << 8 | 1 << 7);
    expect(line(), isFalse);
    expect(dsp.read(0x0a, 2), 1 << 8);
  });

  void arDma(int mm, int ar, int length, {required bool toRam}) {
    dsp.write(0x20, 4, mm);
    dsp.write(0x24, 4, ar);
    dsp.write(0x28, 2, (toRam ? 0x8000 : 0) | length >> 16);
    dsp.write(0x2a, 2, length & 0xffff);
  }

  test('ARAM DMA both directions, busy then ARINT', () {
    for (var i = 0; i < 64; i++) {
      bus.ram[0x2000 + i] = i + 1;
    }
    dsp.write(0x0a, 2, 1 << 6); // ARINTMSK
    arDma(0x80002000, 0x100000, 64, toRam: false);
    expect(dsp.aram[0x100000], 1);
    expect(dsp.aram[0x10003f], 64);
    expect(dsp.read(0x0a, 2) & 1 << 9, 1 << 9);
    dsp.tick(64 * GcDsp.arDmaClocksPerByte - 1);
    expect(dsp.read(0x0a, 2) & 1 << 9, 1 << 9);
    expect(line(), isFalse);
    dsp.tick(1);
    expect(dsp.read(0x0a, 2) & (1 << 9 | 1 << 5), 1 << 5);
    expect(line(), isTrue);
    dsp.write(0x0a, 2, 1 << 6 | 1 << 5);
    expect(line(), isFalse);

    arDma(0x4000, 0x100020, 32, toRam: true);
    expect(bus.ram[0x4000], 33);
    expect(bus.ram[0x401f], 64);
    dsp.tick(32 * GcDsp.arDmaClocksPerByte);
    expect(line(), isTrue);
  });

  test('task start records the microcode and falls back to unknown', () {
    for (var i = 0; i < 0x100; i++) {
      bus.ram[0x8000 + i] = i * 7;
    }
    for (final m in [
      0x80F3A001, 0x80008000, 0x80F3C002, 0x0000, 0x80F3A002, 0x100, //
      0x80F3B002, 0, 0x80F3D001, 0x0010,
    ]) {
      mail(m);
    }
    dsp.tick(1);
    final code = dsp.lastMicrocode!;
    expect(code.address, 0x80008000);
    expect(code.length, 0x100);
    expect(code.entry, 0x10);
    expect(code.hash, crc32(bus.ram.sublist(0x8000, 0x8100)));
    expect(dsp.program, isA<GcDspUnknownProgram>());
    mail(0xcdd10000);
    dsp.tick(1);
    expect((dsp.program as GcDspUnknownProgram).mails, [0xcdd10000]);
    expect(dsp.read(0x04, 2) & 0x8000, 0); // no fabricated reply
    // a reset returns to the boot ROM
    dsp.write(0x0a, 2, 1 | 1 << 11);
    expect(dsp.program, isA<GcDspBootRom>());
    expect(dsp.read(0x0a, 2) & 1 << 11, 1 << 11);
  });

  test('boot ROM sends the reset mail when one is given', () {
    dsp.bootResetMail = 0x8071FEED;
    dsp.write(0x0a, 2, 1 | 1 << 11);
    dsp.tick(1);
    expect(readMail(), 0x8071FEED);
  });

  test('audio DMA consumes the buffer and raises AIDINT', () {
    bus.write32(0x10000, 0x7fff8000);
    for (var i = 1; i < 16; i++) {
      bus.write32(0x10000 + i * 4, i);
    }
    bus.write32(0x20000, 0x11112222);
    dsp.write(0x0a, 2, 1 << 4); // AIDINTMSK
    expect(dsp.pullFrame(), 0); // stopped
    dsp.write(0x30, 4, 0x10000);
    dsp.write(0x36, 2, 0x8000 | 2); // two blocks of 8 frames
    expect(dsp.read(0x3a, 2), 2);
    expect(dsp.pullFrame(), 0x7fff8000);
    for (var i = 1; i < 8; i++) {
      expect(dsp.pullFrame(), i);
    }
    expect(dsp.read(0x3a, 2), 1);
    // queue the next buffer
    dsp.write(0x30, 4, 0x20000);
    dsp.write(0x36, 2, 0x8000 | 1);
    for (var i = 8; i < 16; i++) {
      expect(line(), isFalse);
      expect(dsp.pullFrame(), i);
    }
    expect(line(), isTrue);
    expect(dsp.pullFrame(), 0x11112222);
    dsp.write(0x0a, 2, 1 << 4 | 1 << 3);
    expect(line(), isFalse);
    dsp.write(0x36, 2, 0);
    expect(dsp.pullFrame(), 0);
  });
}
