import 'dart:typed_data';

import 'package:fnesemu_core/src/core/gc/bus.dart';
import 'package:fnesemu_core/src/core/gc/disc.dart';
import 'package:fnesemu_core/src/core/gc/io/di.dart';
import 'package:fnesemu_core/src/core/gc/io/pi.dart';
import 'package:test/test.dart';

import '../../support/fake_cdrom_drive.dart';

/// A drive that has not loaded sector 1 while [held].
class _SlowDrive extends FakeCdromDrive {
  bool held = true;

  _SlowDrive(super.sectors);

  @override
  Uint8List? read(int lba) => held && lba == 1 ? null : super.read(lba);
}

/// A raw mode 1 sector whose user data is [fill], with the disc magic in
/// the first one.
Uint8List _sector(int fill, {bool magic = false}) {
  final raw = Uint8List(2352)..[15] = 1;
  raw.fillRange(16, 16 + 2048, fill);
  if (magic) {
    ByteData.sublistView(raw).setUint32(16 + 0x1c, GcDisc.magic);
  }
  return raw;
}

void main() {
  test('a read that waits for the drive completes once the sectors come',
      () async {
    final drive = _SlowDrive([_sector(0, magic: true), _sector(0xab)]);
    final disc = (await GcDisc.open(drive))!;
    final bus = GcBus();
    final di = GcDi(bus, GcPi((_) {}))..disc = disc;
    di.reset();
    di.writeWord(0x08, 0xa8000000);
    di.writeWord(0x0c, 0x800 >> 2);
    di.writeWord(0x14, 0x100);
    di.writeWord(0x18, 0x20);
    di.writeWord(0x1c, 1);
    di.tick(1 << 20);
    expect(di.waitsForDrive, isTrue);
    expect(di.retry(), isFalse);
    expect(bus.ram[0x100], 0);

    final wait = di.driveWait();
    expect(wait, isNotNull);
    drive.held = false;
    await wait;
    expect(di.retry(), isTrue);
    expect(di.waitsForDrive, isFalse);
    expect(bus.ram.sublist(0x100, 0x120), List.filled(0x20, 0xab));
    expect(di.readWord(0x00) & 0x10, isNot(0), reason: 'transfer complete');
  });
}
