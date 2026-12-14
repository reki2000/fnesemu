import 'dart:async';
import 'dart:typed_data';

import 'package:cdrom_image/cdrom_image.dart';
import 'package:cdrom_image/memory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fnesemu/gui/async_cdrom_drive.dart';
import 'package:fnesemu_core/app_api.dart';

import '../support/cdi_fixture.dart';
import '../support/subcode_chd_fixture.dart';

const size = DiscImage.sectorSize;

/// each sector is filled with (file id + sector number) & 0xff
Uint8List makeBin(int sectors, {int id = 0}) {
  final data = Uint8List(sectors * size);
  for (int i = 0; i < sectors; i++) {
    data.fillRange(i * size, (i + 1) * size, (id + i) & 0xff);
  }
  return data;
}

Future<void> pump() async {
  for (int i = 0; i < 10; i++) {
    await Future.delayed(Duration.zero);
  }
}

void main() {
  test('CDI sessions and cooked/raw sectors cross the generic drive adapter',
      () async {
    final drive = AsyncCdromDrive();
    final file = MemoryDiscFile('authored.cdi', cdiSessionsFixture());
    await drive.insert((file, [file]));
    expect(drive.status.isReady, isTrue);
    expect(
        drive.status.toc.sessions!
            .map((s) => (s.number, s.firstTrack, s.startLba)),
        [(1, 1, 0), (2, 3, 45000)]);
    expect(drive.status.toc.isXa, isNull);
    expect(drive.read(45000), isNull);
    await drive.settle();
    final raw = drive.read(45000)!;
    expect(raw[15], 2);
    expect(raw.sublist(16),
        List.generate(2336, (i) => (47 + 2 * 17 + i * 3) & 255));
    await drive.eject();
    expect(drive.status.toc.sessions, isNull);
  });

  group('raw subchannel capability', () {
    late AsyncCdromDrive drive;
    late MemoryDiscFile file;
    late DateTime now;
    setUp(() async {
      now = DateTime(2026);
      drive = AsyncCdromDrive(now: () => now);
      file = MemoryDiscFile('sub.chd', subcodeChd());
      await drive.insert((file, [file]));
    });

    test('core switch forgets pending subcode wait but keeps the disc',
        () async {
      expect(drive.readSubcode(0), isNull);
      expect(drive.isWaiting, isTrue);
      final discId = drive.status.discId;

      drive.clearPendingWait();
      expect(drive.isWaiting, isFalse);
      expect(drive.status.isReady, isTrue);
      expect(drive.status.discId, discId);

      await drive.settle();
      expect(drive.readSubcode(0), isNotNull);
    });

    test('raw image symbols become CRC-validated position metadata', () async {
      expect(drive.readSubcode(0), isNull);
      expect(drive.isWaiting, isTrue);
      await drive.settle();
      expect(drive.isWaiting, isFalse);
      final result = drive.readSubcode(0)!;
      expect(result.readable, isTrue);
      expect(result.raw!.length, 96);
      expect(result.position!.control, 6);
      expect(result.position!.track, 1);
      expect(result.position!.index, 3);
      expect(result.position!.trackFrames, 934);
      expect(result.position!.discFrames, 6270);
    });

    test(
        'requests coalesce and sector/subcode reads share the image hunk cache',
        () async {
      var reads = 0;
      file.onRead = (offset, _) {
        if (offset >= 9792) reads++;
      };
      expect(drive.readSubcode(0), isNull);
      expect(drive.readSubcode(0), isNull);
      expect(drive.read(0), isNull);
      await drive.settle();
      expect(reads, 1);
      expect(drive.readSubcode(0)!.position, isNotNull);
      expect(drive.read(0)!.first, 5);
      expect(drive.status.seekError, isFalse);
    });

    test(
        'guest SPI commands read Q data from a CHD through the public core API',
        () async {
      final core = CoreFactory.of('dc');
      try {
        core.setRom(subcodeGuestProgram());
        core.setCdromDrive(drive);
        for (var instruction = 0;
            instruction < 10000 && core.read(0, 0x8c020100) == 0;
            instruction++) {
          expect(core.exec(false).stopped, isFalse, reason: core.dump());
          if (drive.isWaiting) await drive.settle();
        }
        expect(core.read(0, 0x8c020100), 1);
        expect(List.generate(14, (offset) => core.read(0, 0x8c020000 + offset)),
            [0, 0x15, 0, 14, 0x61, 1, 3, 0, 3, 166, 0, 0, 24, 126]);
      } finally {
        core.dispose();
      }
    },
        skip: CoreFactory.systemOrNull('dc') == null
            ? 'DC module is not installed'
            : false);

    test('raw ISRC from the CHD is decoded and returned to a guest SPI command',
        () async {
      // Original bit-packed ISRC with an independently computed CRC.
      final recordingFile = MemoryDiscFile(
          'isrc.chd',
          subcodeChd(qRecord: [
            3,
            0x96,
            0x30,
            0x51,
            0xa8,
            0x99,
            0x12,
            0x34,
            0x50,
            0x56,
            0x55,
            0x64
          ]));
      await drive.insert((recordingFile, [recordingFile]));
      expect(drive.readSubcode(0), isNull);
      await drive.settle();
      expect(drive.readSubcode(0)!.recording!.value, 'US1AZ9912345');
      expect(drive.readSubcode(0)!.recording!.frame, 56);
      final core = CoreFactory.of('dc');
      try {
        core.setRom(subcodeGuestProgram(format: 3, responseBytes: 24));
        core.setCdromDrive(drive);
        for (var instruction = 0;
            instruction < 10000 && core.read(0, 0x8c020100) == 0;
            instruction++) {
          expect(core.exec(false).stopped, isFalse, reason: core.dump());
          if (drive.isWaiting) await drive.settle();
        }
        expect(core.read(0, 0x8c020100), 1);
        expect(
            List.generate(24, (offset) => core.read(0, 0x8c020000 + offset)), [
          0,
          0x15,
          0,
          24,
          3,
          0,
          0,
          0,
          0x80,
          ...'US1AZ9912345'.codeUnits,
          0,
          56,
          0
        ]);
      } finally {
        core.dispose();
      }
    },
        skip: CoreFactory.systemOrNull('dc') == null
            ? 'DC module is not installed'
            : false);

    test('metadata cache expires and is refetched after sixty seconds',
        () async {
      drive.readSubcode(0);
      await drive.settle();
      now = now.add(const Duration(seconds: 59));
      expect(drive.readSubcode(0), isNotNull);
      now = now.add(const Duration(seconds: 2));
      expect(drive.readSubcode(0), isNull);
      expect(drive.isWaiting, isTrue);
      await drive.settle();
      expect(drive.readSubcode(0)!.position, isNotNull);
    });

    test(
        'missing subchannels remain unknown instead of a fabricated zero record',
        () async {
      final noSubcode = MemoryDiscFile('none.chd', subcodeChd(subtype: 'NONE'));
      await drive.insert((noSubcode, [noSubcode]));
      expect(drive.readSubcode(0), isNull);
      await drive.settle();
      final result = drive.readSubcode(0)!;
      expect(result.readable, isTrue);
      expect(result.raw, isNull);
      expect(result.position, isNull);
      final bin = MemoryDiscFile('plain.bin', makeBin(4));
      await drive.insert((bin, [bin]));
      expect(drive.readSubcode(0)!.raw, isNull);
      expect(drive.isWaiting, isFalse);
    });

    test(
        'subcode failures are cached separately from sector seek status and retried',
        () async {
      file.onRead = (offset, _) {
        if (offset >= 9792) throw StateError('broken');
      };
      expect(drive.readSubcode(0), isNull);
      await drive.settle();
      expect(drive.readSubcode(0)!.readable, isFalse);
      expect(drive.status.seekError, isFalse);
      file.onRead = null;
      now = now.add(const Duration(seconds: 61));
      expect(drive.readSubcode(0), isNull);
      await drive.settle();
      expect(drive.readSubcode(0)!.readable, isTrue);
    });

    test('out-of-range and ejected reads return unreadable without a host wait',
        () async {
      expect(drive.readSubcode(-1)!.readable, isFalse);
      expect(drive.readSubcode(4)!.readable, isFalse);
      await drive.eject();
      expect(drive.readSubcode(0)!.readable, isFalse);
      expect(drive.isWaiting, isFalse);
    });

    test(
        'a previous disc generation cannot overwrite a replacement subcode cache',
        () async {
      final gate = Completer<void>();
      final blocked = _SubcodeBlockingFile(subcodeChd(), gate.future);
      await drive.insert((blocked, [blocked]));
      expect(drive.readSubcode(0), isNull);
      await pump();
      await drive.eject();
      final replacement = MemoryDiscFile('new.chd', subcodeChd(pHigh: true));
      await drive.insert((replacement, [replacement]));
      expect(drive.readSubcode(0), isNull);
      await drive.settle();
      expect(drive.readSubcode(0)!.raw![0] & 0x80, 0x80);
      gate.complete();
      await pump();
      expect(drive.readSubcode(0)!.raw![0] & 0x80, 0x80);
      expect(drive.isWaiting, isFalse);
    });
  });

  test('paused swaps queue physical events separately from TOC completion',
      () async {
    final drive = AsyncCdromDrive();
    await drive.insert(memoryDisc('a.bin', {
      'a.bin': MemoryDiscFile('a.bin', makeBin(4)),
    }));
    drive.clearEvents();
    await drive.insert(memoryDisc('b.bin', {
      'b.bin': MemoryDiscFile('b.bin', makeBin(4)),
    }));
    expect(drive.takeEvent()?.type, CdromDriveEventType.trayOpened);
    expect(drive.takeEvent()?.type, CdromDriveEventType.trayClosed);
    final ready = drive.takeEvent();
    expect(ready?.type, CdromDriveEventType.discReady);
    expect(ready?.discId, drive.status.discId);
    expect(drive.takeEvent(), isNull);
    drive.read(0);
    await drive.settle();
    expect(drive.takeEvent(), isNull);
    await drive.eject();
    expect(drive.takeEvent()?.type, CdromDriveEventType.trayOpened);
    await drive.insert();
    expect(drive.takeEvent()?.type, CdromDriveEventType.trayClosed);
    expect(drive.takeEvent(), isNull);
  });

  test('the TOC of the image is given to the core', () async {
    const cue = '''
FILE "a.bin" BINARY
  TRACK 01 MODE2/2352
    INDEX 01 00:00:00
  TRACK 02 AUDIO
    INDEX 00 00:01:00
    INDEX 01 00:01:10
''';
    final drive = AsyncCdromDrive();
    await drive.insert(memoryDisc("a.cue", {
      "a.cue": MemoryDiscFile("a.cue", Uint8List.fromList(cue.codeUnits)),
      "a.bin": MemoryDiscFile("a.bin", makeBin(200)),
    }));
    final toc = drive.status.toc;
    expect(toc.trackCount, 2);
    expect(toc.startLba(2), 85);
    expect(toc.totalSectors, 200);
    expect(toc.isAudioLba(85), true);
    expect(toc.isAudioLba(84), false); // INDEX 00 belongs to track 1 in TOC
  });

  test('reads are null while pending, empty out of the disc', () async {
    final drive = AsyncCdromDrive();
    await drive.insert(
        memoryDisc("a.bin", {"a.bin": MemoryDiscFile("a.bin", makeBin(4))}));
    expect(drive.status.toc.totalSectors, 4);
    expect(drive.read(1), isNull);
    await drive.settle();
    expect(drive.read(1)![16], 1);
    expect(drive.read(-1), isEmpty);
    expect(drive.read(4), isEmpty);
  });

  test('the drive is waiting until the read sector is available', () async {
    final drive = AsyncCdromDrive();
    await drive.insert(
        memoryDisc("a.bin", {"a.bin": MemoryDiscFile("a.bin", makeBin(4))}));
    expect(drive.isWaiting, false);
    expect(drive.read(1), isNull);
    expect(drive.isWaiting, true);
    await drive.settle();
    expect(drive.isWaiting, false);
    drive.seek(2);
    expect(drive.isWaiting, false); // already read ahead
    await drive.eject();
    expect(drive.isWaiting, false);
  });

  test('core switch clears stale seek and sector waits without ejecting',
      () async {
    final drive = AsyncCdromDrive();
    await drive.insert(memoryDisc('disc.bin', {
      'disc.bin': MemoryDiscFile('disc.bin', makeBin(200)),
    }));
    final discId = drive.status.discId;
    drive.seek(150);
    expect(drive.status.isSeeking, isTrue);
    expect(drive.read(160), isNull);
    expect(drive.isWaiting, isTrue);

    drive.clearPendingWait();
    expect(drive.isWaiting, isFalse);
    expect(drive.status.isSeeking, isFalse);
    expect(drive.status.isReady, isTrue);
    expect(drive.status.discId, discId);
    expect(drive.status.toc.totalSectors, 200);

    // Old reads may complete in the background and still populate the cache.
    await drive.settle();
    expect(drive.read(160), isNotNull);

    // The new core can issue its own seek and the indicator becomes active.
    drive.seek(1);
    expect(drive.isWaiting, isTrue);
    await drive.settle();
    expect(drive.isWaiting, isFalse);
  });

  test('the status is converted only when it changes', () async {
    final drive = AsyncCdromDrive();
    expect(identical(drive.status, drive.status), true);
    await drive.insert(
        memoryDisc("a.bin", {"a.bin": MemoryDiscFile("a.bin", makeBin(4))}));
    final ready = drive.status;
    expect(ready.isReady, true);
    expect(identical(drive.status, ready), true);
    await drive.eject();
    expect(drive.status.isTrayOpen, true);
    expect(drive.status.toc.isEmpty, true);
  });

  group('AsyncCdromDrive', () {
    late MemoryDiscFile bin;
    late List<(int, int)> fileReads;
    late AsyncCdromDrive drive;
    late DateTime now;

    setUp(() async {
      fileReads = [];
      bin = MemoryDiscFile("a.bin", makeBin(1000))
        ..onRead =
            (offset, length) => fileReads.add((offset ~/ size, length ~/ size));
      now = DateTime(2026);
      drive = AsyncCdromDrive(now: () => now);
      await drive.insert(memoryDisc("a.bin", {"a.bin": bin}));
    });

    test('reads TOC on insert', () async {
      expect(drive.status.isReady, true);
      expect(drive.status.toc.totalSectors, 1000);
      expect(fileReads, isEmpty); // no sector is read for an iso

      // disc id changes on each state change: trayOpen, loading, ready
      final id = drive.status.discId;
      final states = <CdromDriveState>[];
      final ejected = drive.insert(memoryDisc("a.bin", {"a.bin": bin}));
      states.add(drive.status.state);
      await ejected;
      states.add(drive.status.state);
      expect(states, [CdromDriveState.trayOpen, CdromDriveState.ready]);
      expect(drive.status.discId, id + 3);
    });

    test('read returns null until the sector is read, with read-ahead',
        () async {
      expect(drive.read(10), isNull);
      await pump();

      expect(drive.read(10)![0], 10);
      expect(drive.read(10)!.length, size);
      // the requested sectors first, then the read-ahead separately
      expect(fileReads.take(2),
          [(10, AsyncCdromDrive.firstReadSectors), (18, 8)]);
    });

    test('the read-ahead fills its window in small reads, one at a time',
        () async {
      expect(drive.read(10), isNull);
      // the first read and one read-ahead
      expect(fileReads.length, 2);
      for (int i = 0; i < 40; i++) {
        drive.read(10);
        await pump();
      }
      // reads of a hunk each, until the window after the sector is cached
      expect(fileReads.every((r) => r.$2 <= AsyncCdromDrive.firstReadSectors),
          true);
      for (int s = 10; s <= 10 + AsyncCdromDrive.readAheadSectors; s++) {
        expect(drive.read(s)?[0], s);
      }
      final reads = fileReads.length;

      // reading on keeps the window filled ahead of the sector
      for (int s = 11; s < 300; s++) {
        expect(drive.read(s)![0], s & 0xff);
        await pump();
      }
      expect(fileReads.length, greaterThan(reads));
      expect(fileReads.last.$1 + fileReads.last.$2,
          greaterThan(299 + AsyncCdromDrive.readAheadSectors - 8));
    });

    test('repeated reads share the same file access', () async {
      expect(drive.read(0), isNull);
      expect(drive.read(1), isNull);
      expect(drive.read(0), isNull);
      // the first sectors and the read-ahead
      expect(fileReads.length, 2);
      await pump();
      expect(drive.read(0), isNotNull);
      expect(drive.read(1), isNotNull);
      expect(fileReads.where((r) => r.$1 == 0).length, 1);
    });

    test('cache expires after 60 seconds', () async {
      drive.read(0);
      await pump();
      expect(fileReads.take(2).map((r) => r.$1), [0, 8]);

      now = now.add(const Duration(seconds: 59));
      final reads = fileReads.length;
      expect(drive.read(1), isNotNull);
      await pump();
      // the sector is cached; only the read-ahead goes on
      expect(fileReads.skip(reads).every((r) => r.$1 > 1), true);

      now = now.add(const Duration(seconds: 2));
      expect(drive.read(2), isNull);
      await pump();
      expect(fileReads.any((r) => r.$1 == 2), true);
      expect(drive.read(2)![0], 2);
    });

    test('out of range read returns empty data', () {
      expect(drive.read(1000), isEmpty);
      expect(drive.read(-1), isEmpty);
    });

    test('seek status', () async {
      drive.seek(500);
      expect(drive.status.isSeeking, true);
      expect(drive.status.seekError, false);
      await pump();
      expect(drive.status.isSeeking, false);
      expect(drive.status.seekError, false);
      expect(drive.status.seekLba, 500);
      expect(drive.read(500)![0], 500 & 0xff);

      drive.seek(2000);
      expect(drive.status.isSeeking, false);
      expect(drive.status.seekError, true);
    });

    test('read error is reported', () async {
      bin.onRead = (_, __) => throw Exception("broken");
      drive.seek(0);
      expect(drive.read(0), isNull);
      await pump();
      expect(drive.status.seekError, true);
      expect(drive.read(0), isEmpty);
    });

    test('eject discards pending reads', () async {
      drive.read(0);
      drive.seek(0);
      await drive.eject();
      await pump();
      expect(drive.status.state, CdromDriveState.trayOpen);
      expect(drive.status.toc.isEmpty, true);
      expect(drive.status.isSeeking, false);
      expect(drive.cachedSectors, 0);
      expect(drive.read(0), isEmpty);
    });

    test('tray stays open until insert, which can close it without a disc',
        () async {
      await drive.eject();
      await pump();
      expect(drive.status.isTrayOpen, true);

      await drive.insert(); // closed, no disc
      expect(drive.status.state, CdromDriveState.empty);

      await drive.insert(memoryDisc("a.bin", {"a.bin": bin}));
      expect(drive.status.isReady, true);

      await drive.insert(); // a disc in the drive: the tray opens and closes
      expect(drive.status.state, CdromDriveState.empty);
    });

    test('broken cue is reported as error', () async {
      await drive.insert(memoryDisc("a.cue", {
        "a.cue": MemoryDiscFile(
            "a.cue", Uint8List.fromList('FILE "x.bin" BINARY\n'.codeUnits)),
      }));
      expect(drive.status.state, CdromDriveState.error);
      expect(drive.status.isReady, false);
    });

    test('pregap sectors are silence', () async {
      const cue = '''
FILE "a.bin" BINARY
  TRACK 01 MODE2/2352
    INDEX 01 00:00:00
  TRACK 02 AUDIO
    PREGAP 00:02:00
    INDEX 01 00:00:10
''';
      await drive.insert(memoryDisc("a.cue", {
        "a.cue": MemoryDiscFile("a.cue", Uint8List.fromList(cue.codeUnits)),
        "a.bin": MemoryDiscFile("a.bin", makeBin(20, id: 1)),
      }));
      drive.read(9);
      await pump();
      expect(drive.read(9)![0], 10);
      expect(drive.read(10)!.every((b) => b == 0), true);
      drive.read(160);
      await pump();
      expect(drive.read(160)![0], 11);
    });
  });
}

class _SubcodeBlockingFile extends DiscFile {
  _SubcodeBlockingFile(this.data, this.gate);
  final Uint8List data;
  final Future<void> gate;
  @override
  String get path => 'blocked.chd';
  @override
  Future<int> length() async => data.length;
  @override
  Future<Uint8List> read(int offset, int length) async {
    if (offset >= 9792) await gate;
    return Uint8List.fromList(
        data.sublist(offset, (offset + length).clamp(0, data.length)));
  }
}
