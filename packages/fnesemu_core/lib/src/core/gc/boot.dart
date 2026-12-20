import 'dart:math' as math;
import 'dart:typed_data';

import 'bus.dart';
import 'cpu/gekko.dart';
import 'disc.dart';
import '../../util/bytedata.dart';

/// One section of a DOL executable.
class GcDolSection {
  final int offset, address, size;
  final bool text;
  const GcDolSection(this.offset, this.address, this.size, this.text);
}

/// The DOL executable format: a 0x100-byte header with seven text and
/// eleven data sections (file offsets at 0x00, load addresses at 0x48,
/// sizes at 0x90), the BSS address and size at 0xd8 and the entry point
/// at 0xe0.
class GcDol {
  final List<GcDolSection> sections;
  final int bssAddress, bssSize, entry;

  GcDol._(this.sections, this.bssAddress, this.bssSize, this.entry);

  static GcDol parse(Uint8List header) {
    final v = ByteData.sublistView(header);
    final sections = <GcDolSection>[];
    for (var i = 0; i < 18; i++) {
      final size = v.getUint32BE(0x90 + i * 4);
      if (size == 0) continue;
      sections.add(GcDolSection(v.getUint32BE(i * 4),
          v.getUint32BE(0x48 + i * 4), size, i < 7));
    }
    return GcDol._(sections, v.getUint32BE(0xd8), v.getUint32BE(0xdc),
        v.getUint32BE(0xe0));
  }

  /// The length of the file: the end of its last section.
  int get fileSize => sections.fold(
      0x100, (end, s) => math.max(end, s.offset + s.size));

  /// Copies the sections into memory and clears the BSS. [file] holds the
  /// file from its start.
  void load(GcBus bus, Uint8List file) {
    bus.ram.fillRange(_physical(bssAddress),
        math.min(_physical(bssAddress) + bssSize, GcBus.ramSize), 0);
    for (final s in sections) {
      final at = _physical(s.address);
      final n = math.min(s.size, GcBus.ramSize - at);
      bus.ram.setRange(at, at + n, file, s.offset);
    }
  }

  static int _physical(int address) => address & 0x01ffffff;
}

/// The high level boot: instead of the boot ROM and the apploader of the
/// disc, the core loads the executable itself and leaves memory and the
/// CPU as those leave them, following YAGCD chapter 4 (the low memory
/// globals) and chapter 13 (the disc layout).
abstract final class GcBoot {
  static const busClock = 162000000, cpuClock = 486000000;

  /// Boots the DOL [file] without a disc.
  static void dol(GcBus bus, Gekko cpu, Uint8List file) {
    final dol = GcDol.parse(file);
    dol.load(bus, file);
    _globals(bus, Uint8List(0x20), fst: GcBus.ramSize, fstMax: 0,
        bi2: 0, dolSize: dol.fileSize);
    _cpu(cpu, dol.entry);
  }

  /// Reads what the boot of [disc] needs: the disc header, the main
  /// executable (DOL), the second boot block (bi2) and the file system
  /// table (FST).
  static Future<GcDiscBoot> readDisc(GcDisc disc) async {
    final header = await disc.read(0, 0x440);
    final h = ByteData.sublistView(header);
    final dolOffset = h.getUint32BE(0x420);
    final dol = GcDol.parse(await disc.read(dolOffset, 0x100));
    return GcDiscBoot._(
        header,
        dol,
        await disc.read(dolOffset, dol.fileSize),
        await disc.read(0x440, 0x2000),
        await disc.read(h.getUint32BE(0x424), h.getUint32BE(0x428)),
        h.getUint32BE(0x42c));
  }

  /// Boots the main executable of a disc the way the apploader leaves it:
  /// the disc ID in low memory, the DOL loaded, the FST and bi2 at the top
  /// of memory.
  static void disc(GcBus bus, Gekko cpu, GcDiscBoot boot) {
    boot.dol.load(bus, boot.dolFile);
    final fst = (GcBus.ramSize - math.max<int>(boot.fst.length, boot.fstMax)) & ~31;
    bus.ram.setRange(fst, fst + boot.fst.length, boot.fst);
    final bi2 = (fst - 0x2000) & ~31;
    bus.ram.setRange(bi2, bi2 + boot.bi2.length, boot.bi2);
    _globals(bus, boot.header.sublist(0, 0x20),
        fst: fst, fstMax: boot.fstMax, bi2: bi2, dolSize: boot.dol.fileSize);
    _cpu(cpu, boot.dol.entry);
  }

  static void _globals(GcBus bus, Uint8List id,
      {required int fst,
      required int fstMax,
      required int bi2,
      required int dolSize}) {
    bus.ram.setRange(0, 0x20, id);
    void word(int at, int v) => bus.write32(at, v);
    word(0x1c, GcDisc.magic);
    word(0x20, 0x0d15ea5e); // normal boot
    word(0x24, 1); // version
    word(0x28, GcBus.ramSize); // physical memory size
    word(0x2c, 3); // console type: latest production board
    word(0x30, 0); // ArenaLo: set by the OS
    word(0x34, 0x80000000 | (bi2 != 0 ? bi2 : fst)); // ArenaHi
    word(0x38, 0x80000000 | fst); // FST location
    word(0x3c, fstMax);
    word(0xcc, 0); // TV mode: NTSC
    word(0xd0, 0x01000000); // ARAM size
    word(0xf0, GcBus.ramSize); // simulated memory size
    word(0xf4, bi2 != 0 ? 0x80000000 | bi2 : 0);
    word(0xf8, busClock);
    word(0xfc, cpuClock);
    word(0x30d4, dolSize);
  }

  /// The state the boot ROM hands over: the first 256 MiB of the physical
  /// space mapped cached at 0x80000000 and uncached at 0xc0000000 by the
  /// BATs, translation, floating point and machine checks on, and paired
  /// singles enabled in HID2.
  static void _cpu(Gekko cpu, int entry) {
    cpu.reset(entry);
    final bats = cpu.mmu.bats;
    bats[0] = 0x80001fff; // IBAT0U: 0x80000000, 256 MiB
    bats[1] = 0x00000002; // IBAT0L: physical 0, read/write
    bats[2] = 0xc0001fff; // IBAT1U
    bats[3] = 0x0000002a; // IBAT1L: cache inhibited, guarded
    bats[8] = 0x80001fff; // DBAT0U
    bats[9] = 0x00000002; // DBAT0L
    bats[10] = 0xc0001fff; // DBAT1U
    bats[11] = 0x0000002a; // DBAT1L
    cpu.spr[Gekko.hid2Spr] = 0xe0000000; // LSQE, WPE, PSE
    cpu.r[1] = 0x816ffff0; // a stack until the program sets its own
    cpu.setMsr(0x00003032); // FP, ME, IR, DR, RI
    cpu.mmu.update(cpu.msr);
  }
}

/// The parts of a disc that its boot copies into memory.
class GcDiscBoot {
  final Uint8List header, dolFile, bi2, fst;
  final GcDol dol;
  final int fstMax;
  GcDiscBoot._(
      this.header, this.dol, this.dolFile, this.bi2, this.fst, this.fstMax);
}
