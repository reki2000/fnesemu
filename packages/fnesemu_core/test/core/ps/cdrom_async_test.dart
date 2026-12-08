import 'dart:async';
import 'dart:typed_data';

import 'package:cdrom_image/memory.dart';
import 'package:fnesemu_core/src/cdrom.dart';
import 'package:fnesemu_core/src/core/ps/bus.dart';
import 'package:fnesemu_core/src/core/ps/cdrom.dart';
import 'package:test/test.dart';

import '../../../tool/cdrom_drive.dart';
import '../../support/aggregated_cases.dart';

void main() {
  final agg = AggregatedCases();


  late Cdrom cdrom;
  late SimpleCdromDrive drive;
  late List<int> irqs;
  late List<List<int>> results;

  Uint8List makeBin(int sectors) {
    final data = Uint8List(sectors * cdSectorSize);
    for (int i = 0; i < sectors; i++) {
      data.fillRange(i * cdSectorSize, (i + 1) * cdSectorSize, i & 0xff);
    }
    return data;
  }

  void command(int cmd, [List<int> params = const []]) {
    cdrom.writePort8(0, 0);
    for (final p in params) {
      cdrom.writePort8(2, p);
    }
    cdrom.writePort8(1, cmd);
  }

  /// runs the cdrom with the event loop until [until] returns true
  Future<void> run(bool Function() until, {int maxFrames = 600}) async {
    for (int frame = 0; frame < maxFrames && !until(); frame++) {
      for (int i = 0; i < 100 && !until(); i++) {
        cdrom.exec(5645); // 1/60s in 100 steps
        if (cdrom.currentIntNo != 0) {
          irqs.add(cdrom.currentIntNo);
          if (cdrom.currentIntNo == 1) {
            cdrom.writePort8(0, 0);
            cdrom.writePort8(3, 0x80); // request data
          } else {
            results.add(cdrom.resultFifo.toList());
            cdrom.resultFifo.clear();
          }
          cdrom.writePort8(0, 1);
          cdrom.writePort8(3, 0x07); // ack
        }
      }
      await Future.delayed(Duration.zero);
    }
  }

  agg.setUp = () async {
    cdrom = Cdrom(Bus());
    drive = SimpleCdromDrive();
    irqs = [];
    results = [];
    cdrom.attachDrive(drive);
    await drive.insert(
        memoryDisc("a.bin", {"a.bin": MemoryDiscFile("a.bin", makeBin(2000))}));
    cdrom.exec(1); // open
    cdrom.exec(1); // close
    cdrom.exec(1); // TOC ready
  };

  agg.add('shell follows the drive', () async {
    expect(cdrom.isShellOpen, false);
    await drive.eject();
    cdrom.exec(1);
    expect(cdrom.isShellOpen, true);
  });

  agg.add('closing the tray without a disc closes the shell', () async {
    await drive.eject();
    cdrom.exec(1);
    expect(cdrom.isShellOpen, true);
    await drive.insert();
    cdrom.exec(33868800);
    expect(cdrom.isShellOpen, false);
    expect(cdrom.isSpindleMotorOn, false);
  });

  agg.add('a swap finished before the next exec is seen as shell open, close', () async {
    await drive.insert(
        memoryDisc("b.bin", {"b.bin": MemoryDiscFile("b.bin", makeBin(50))}));
    expect(drive.status.isReady, true);
    cdrom.exec(1);
    expect(cdrom.isShellOpen, true);
    cdrom.exec(1); // close
    expect(cdrom.isShellOpen, false);
    expect(cdrom.isSpindleMotorOn, false);
    cdrom.exec(1); // TOC ready
    expect(cdrom.isSpindleMotorOn, true);
  });

  agg.add('eject during seek raises INT5', () async {
    command(0x02, [0x00, 0x20, 0x00]); // SetLoc 00:20:00
    command(0x15); // SeekL
    final ejected = drive.eject();
    await run(() => irqs.contains(5));
    await ejected;
    expect(irqs, [3, 3, 5]);
  });

  agg.add('ReadN delivers sectors in order', () async {
    command(0x02, [0x00, 0x02, 0x10]); // SetLoc 00:02:10 => LBA 10
    command(0x06); // ReadN

    final read = <int>[];
    await run(() {
      if (irqs.isNotEmpty && irqs.last == 1 && !cdrom.sectorBufferEmpty) {
        read.add(cdrom.readBuffer8());
        cdrom.sectorBufferEmpty = true;
        irqs.add(0);
      }
      return read.length >= 100;
    });

    expect(read, List.generate(100, (i) => (10 + i) & 0xff));
  });

  agg.add('SeekL raises INT2 after the drive completes the seek', () async {
    command(0x02, [0x00, 0x20, 0x00]); // SetLoc 00:20:00
    command(0x15); // SeekL
    expect(cdrom.isSeeking, true);
    await run(() => irqs.contains(2));
    expect(irqs, [3, 3, 2]); // SetLoc, SeekL, SeekL
    expect(cdrom.isSeeking, false);
  });

  agg.add('SeekL out of the disc raises INT5', () async {
    command(0x02, [0x10, 0x00, 0x00]); // SetLoc 10:00:00
    command(0x15); // SeekL
    await run(() => irqs.contains(5));
    expect(irqs, [3, 3, 5]); // SetLoc, SeekL, SeekL error
    expect(results.last[0] & 0x05, 0x05); // error, seek error
  });

  agg.add('GetTN uses TOC of the drive', () async {
    command(0x13);
    await run(() => irqs.contains(3));
    expect(results.single.sublist(1), [0x01, 0x01]); // first, last track
  });

  agg.run(chunks: 3);
}
