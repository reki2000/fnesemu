import 'dart:typed_data';

import 'package:fnesemu_core/core_factory.dart';
import 'package:fnesemu_core/src/components/z80/z80.dart';
import 'package:fnesemu_core/src/core/ng/bus_z80.dart';
import 'package:fnesemu_core/src/core/ng/lspc.dart';
import 'package:fnesemu_core/src/core/ng/ng.dart';
import 'package:fnesemu_core/src/core/ng/pad.dart';
import 'package:fnesemu_core/src/core/ng/rom.dart';
import 'package:fnesemu_core/src/core/ng/ym2610.dart';
import 'package:fnesemu_core/src/pad_button.dart';
import 'package:fnesemu_core/src/pad_source.dart';
import 'package:fnesemu_core/src/sram.dart';
import 'package:fnesemu_core/src/state.dart';
import 'package:fnesemu_core/src/types.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

/// Builds a synthetic `.neo` container image with the given ROM regions.
Uint8List buildNeo({
  required Uint8List pRom,
  Uint8List? sRom,
  Uint8List? mRom,
  Uint8List? v1Rom,
  Uint8List? v2Rom,
  Uint8List? cRom,
  int year = 1995,
  int genre = 3,
  int catalogNumber = 42,
  String name = 'TEST GAME',
  String manufacturer = 'Sample Publisher',
}) {
  final s = sRom ?? Uint8List(0);
  final m = mRom ?? Uint8List(0);
  final v1 = v1Rom ?? Uint8List(0);
  final v2 = v2Rom ?? Uint8List(0);
  final c = cRom ?? Uint8List(0);

  final total = NgRom.headerSize +
      pRom.length +
      s.length +
      m.length +
      v1.length +
      v2.length +
      c.length;
  final out = Uint8List(total);
  final view = ByteData.sublistView(out);
  out.setAll(0, NgRom.containerSignature.codeUnits);
  out[3] = 0x01;
  view.setUint32(0x004, pRom.length, Endian.little);
  view.setUint32(0x008, s.length, Endian.little);
  view.setUint32(0x00c, m.length, Endian.little);
  view.setUint32(0x010, v1.length, Endian.little);
  view.setUint32(0x014, v2.length, Endian.little);
  view.setUint32(0x018, c.length, Endian.little);
  view.setUint32(0x01c, year, Endian.little);
  view.setUint32(0x020, genre, Endian.little);
  view.setUint32(0x028, catalogNumber, Endian.little);
  for (var i = 0; i < name.length && i < 32; i++) {
    out[0x02c + i] = name.codeUnitAt(i);
  }
  for (var i = 0; i < manufacturer.length && i < 16; i++) {
    out[0x04d + i] = manufacturer.codeUnitAt(i);
  }

  var off = NgRom.headerSize;
  for (final r in [pRom, s, m, v1, v2, c]) {
    out.setRange(off, off + r.length, r);
    off += r.length;
  }
  return out;
}

/// Builds a synthetic 128 KiB 68000 BIOS image (big-endian or word-swapped).
Uint8List buildBios({bool wordSwapped = false, int marker = 0x4e71}) {
  final bios = Uint8List(0x20000);
  final view = ByteData.sublistView(bios);
  view.setUint32(0x00, 0x0010f300, Endian.big); // SSP
  view.setUint32(0x04, 0x00c00100, Endian.big); // PC
  view.setUint16(0x100, marker, Endian.big); // BRA.S * or NOP
  view.setUint16(0x102, 0x60fe, Endian.big);
  if (wordSwapped) {
    NgRom.swap16InPlace(bios);
  }
  return bios;
}

/// Encodes a solid-color 8x8 fix tile (32 bytes, all pixels set to [color]).
Uint8List makeFixTile(int color) {
  final packed = (color & 0x0f) | ((color & 0x0f) << 4);
  return Uint8List(32)..fillRange(0, 32, packed);
}

/// Encodes a 16x16 sprite tile (128 bytes, interleaved `bp0, bp2, bp1, bp3`)
/// where every pixel equals [color] except optionally pixel (0,0) = [topLeftColor].
Uint8List makeSpriteTile(int color, {int? topLeftColor}) {
  final tile = Uint8List(128);
  void setPixel(int x, int y, int c) {
    final right = x >= 8;
    final bottom = y >= 8;
    final block = (right ? 0 : 2) + (bottom ? 1 : 0); // TR=0, BR=1, TL=2, BL=3
    final subX = x & 7;
    final subY = y & 7;
    final off = block * 32 + subY * 4;
    final bit = 1 << subX;
    if ((c & 1) != 0) tile[off] |= bit; // bp0
    if ((c & 4) != 0) tile[off + 1] |= bit; // bp2
    if ((c & 2) != 0) tile[off + 2] |= bit; // bp1
    if ((c & 8) != 0) tile[off + 3] |= bit; // bp3
  }

  for (var y = 0; y < 16; y++) {
    for (var x = 0; x < 16; x++) {
      final c = (x == 0 && y == 0 && topLeftColor != null) ? topLeftColor : color;
      setPixel(x, y, c);
    }
  }
  return tile;
}

/// Builds a minimal big-endian 68000 P-ROM that loops forever at [entry].
Uint8List buildBasicPRom({int size = 0x10000, int entry = 0x000200}) {
  final p = Uint8List(size);
  final view = ByteData.sublistView(p);
  view.setUint32(0x00, 0x0010f300, Endian.big); // SSP
  view.setUint32(0x04, entry, Endian.big); // PC
  view.setUint32(0x64, entry + 0x100, Endian.big); // VBlank IRQ1
  view.setUint32(0x68, entry + 0x100, Endian.big); // Timer IRQ2
  // 7-byte cartridge header signature at 0x100
  p.setAll(0x100, NgRom.programSignature.codeUnits);
  // Infinite loop: BRA.S -2
  view.setUint16(entry, 0x60fe, Endian.big);
  // IRQ handler: RTE
  view.setUint16(entry + 0x100, 0x4e73, Endian.big);
  return p;
}

void main() {
  group('NgModule & CoreFactory', () {
    test('registers ng core and identifies .neo images', () {
      final system = CoreFactory.system('ng');
      expect(system.id, 'ng');
      expect(system.extensions, contains('neo'));
      expect(system.biosRequired, isTrue);

      final image = buildNeo(pRom: buildBasicPRom());
      expect(CoreFactory.findRom('cart.neo', image)?.id, 'ng');
      expect(CoreFactory.findRom('cart.bin', image)?.id, isNot('ng'));
      expect(CoreFactory.findRom('cart.xyz', image), isNull);
      expect(CoreFactory.findRom('bad.neo', Uint8List(64)), isNull);

      final core = CoreFactory.of('ng');
      expect(core, isA<Ng>());
    });

    test('validates BIOS setup files', () {
      final setup = CoreFactory.biosSetups.firstWhere((s) => s.name == 'ng');
      final bios = buildBios(wordSwapped: true);
      final updates = setup.prepare([('system.bin', bios)]);
      expect(updates['ng']?.length, 1);

      expect(() => setup.prepare([]), throwsArgumentError);
      expect(
          () => setup.prepare([('bad.bin', Uint8List(0x20000))]),
          throwsFormatException);
    });
  });

  group('NgRom & NgBios', () {
    test('parses .neo header and all ROM regions', () {
      final p = buildBasicPRom();
      final s = makeFixTile(5);
      final m = Uint8List.fromList([0xf3, 0xc3, 0x00, 0x00]);
      final v1 = Uint8List.fromList([0x12, 0x34, 0x56, 0x78]);
      final v2 = Uint8List.fromList([0xaa, 0xbb]);
      final c = makeSpriteTile(3);

      final image = buildNeo(
        pRom: p,
        sRom: s,
        mRom: m,
        v1Rom: v1,
        v2Rom: v2,
        cRom: c,
        year: 1996,
        catalogNumber: 201,
        name: 'Sample Cartridge',
        manufacturer: 'NAZCA',
      );
      final rom = NgRom.fromNeo(image);
      expect(rom.year, 1996);
      expect(rom.catalogNumber, 201);
      expect(rom.name, 'Sample Cartridge');
      expect(rom.manufacturer, 'NAZCA');
      expect(rom.pRom, p);
      expect(rom.sRom, s);
      expect(rom.mRom, m);
      expect(rom.v1Rom, v1);
      expect(rom.v2Rom, v2);
      expect(rom.cRom, c);
      expect(rom.fixTileCount, 1);
      expect(rom.spriteTileCount, 1);
    });

    test('normalizes word-swapped P-ROM and 128 KiB BIOS', () {
      final p = buildBasicPRom();
      NgRom.swap16InPlace(p);
      final rom = NgRom.fromNeo(buildNeo(pRom: p));
      expect(
        rom.pRom.sublist(0x100, 0x107),
        [0x4e, 0x45, 0x4f, 0x2d, 0x47, 0x45, 0x4f],
      );

      final biosSwapped = buildBios(wordSwapped: true);
      final bios = NgBios.fromFiles([biosSwapped], names: ['system.bin']);
      expect(bios.mainBios[0], 0x00);
      expect(bios.mainBios[1], 0x10);
      expect(bios.mainBios[4], 0x00);
      expect(bios.mainBios[5], 0xc0);
    });

    test('classifies optional board ROMs in any order', () {
      final lo = Uint8List(0x10000)..fillRange(0, 0x10000, 0x55);
      final sfix = Uint8List(0x20000)..fillRange(0, 0x20000, 0xaa);
      final sm1 = Uint8List(0x20000)..fillRange(0, 0x20000, 0xcc);
      sm1[0] = 0xf3;
      final main = buildBios();

      final parsed = NgBios.fromFiles(
        [lo, sfix, sm1, main],
        names: ['lookup.lo', 'test-sfix.bin', 'test-sm1.bin', 'system.bin'],
      );
      expect(parsed.loRom, isNotNull);
      expect(parsed.sfix, isNotNull);
      expect(parsed.sm1, isNotNull);
      expect(parsed.mainBios[1], 0x10);
    });

    test('loads unnamed BIOS data after setup discards filenames', () {
      final main = buildBios(wordSwapped: true);
      final sfix = Uint8List(0x20000)..[0] = 0x11;
      final sm1 = Uint8List(0x20000)..[0] = 0xf3;
      final lo = Uint8List(0x20000);
      for (var row = 0; row < 256; row++) {
        lo[0xff00 + row] = row;
      }
      final parsed = NgBios.fromFiles([sfix, lo, sm1, main]);
      expect(parsed.mainBios, buildBios());
      expect(parsed.sfix, sfix);
      expect(parsed.sm1, sm1);
      expect(parsed.loRom, lo);
    });

    test('rejects invalid or truncated .neo files', () {
      expect(() => NgRom.fromNeo(Uint8List(10)), throwsFormatException);
      final bad = buildNeo(pRom: buildBasicPRom());
      bad[0] = 0x58;
      expect(() => NgRom.fromNeo(bad), throwsFormatException);

      final truncated = buildNeo(pRom: buildBasicPRom());
      expect(
          () => NgRom.fromNeo(truncated.sublist(0, truncated.length - 1)),
          throwsFormatException);
    });
  });

  group('M68K bus, latches, I/O, and banking', () {
    test('swaps BIOS/cart vectors, fix/Z80 ROMs, palette banks, and SRAM lock',
        () {
      final core = Ng(arcadeMode: true);
      final bios = buildBios(marker: 0x4e71);
      final pRom = Uint8List(0x200000);
      pRom[0x00] = 0xca;
      pRom[0x100000] = 0x11;
      pRom[0x100001] = 0x22;
      pRom[0x100002] = 0x33;

      core.setBios(NgBios(mainBios: bios));
      core.setRom(buildNeo(pRom: pRom));

      final bus = core.busM68;
      // BIOS vectors active initially after reset.
      expect(bus.read8(0x00), 0x00);
      bus.write8(0x3a0013, 0); // REG_SWPROM
      expect(bus.read8(0x00), 0xca);
      bus.write8(0x3a0003, 0); // REG_SWPBIOS
      expect(bus.read8(0x00), 0x00);

      // Fix / Z80 ROM source toggle.
      expect(core.lspc.useBoardFix, isTrue);
      expect(core.busZ80.useBoardRom, isTrue);
      bus.write8(0x3a001b, 0); // REG_CRTFIX
      expect(core.lspc.useBoardFix, isFalse);
      expect(core.busZ80.useBoardRom, isFalse);
      bus.write8(0x3a000b, 0); // REG_BRDFIX
      expect(core.lspc.useBoardFix, isTrue);
      expect(core.busZ80.useBoardRom, isTrue);

      // Palette bank switch.
      bus.write8(0x3a001f, 0); // REG_PALBANK0
      bus.write16(0x400000, 0x0f00);
      bus.write8(0x3a000f, 0); // REG_PALBANK1
      bus.write16(0x400000, 0x00f0);
      expect(bus.read16(0x400000), 0x00f0);
      bus.write8(0x3a001f, 0);
      expect(bus.read16(0x400000), 0x0f00);

      // Arcade backup SRAM write lock/unlock.
      bus.write8(0xd00000, 0xab);
      expect(bus.read8(0xd00000), 0x00); // locked
      bus.write8(0x3a001d, 0); // REG_SRAMUNLOCK
      bus.write8(0xd00000, 0xab);
      expect(bus.read8(0xd00000), 0xab);
      bus.write8(0x3a000d, 0); // REG_SRAMLOCK
      bus.write8(0xd00000, 0xcd);
      expect(bus.read8(0xd00000), 0xab);

      // Memory card odd-byte R/W.
      bus.write8(0x800001, 0x7e);
      expect(bus.read8(0x800001), 0x7e);
      expect(bus.read8(0x800000), 0xff);

      // P-ROM banking at $2FFFF0.
      bus.write8(0x2ffff0, 0);
      expect(bus.read8(0x200000), 0x11);
      expect(bus.read8(0x200001), 0x22);
    });

    test('maps active-low P1/P2 sticks, buttons, coins, and arcade mode flag', () {
      final core = Ng(arcadeMode: true);
      final pad = PadState()
        ..press(0, PadButton.up)
        ..press(0, NgPad.buttonA)
        ..press(0, NgPad.buttonStart)
        ..press(0, NgPad.buttonSelect)
        ..press(1, PadButton.right)
        ..press(1, NgPad.buttonD);
      core.input = pad;

      expect(core.busM68.read8(0x300000), 0xff & ~0x01 & ~0x10);
      expect(core.busM68.read8(0x340000), 0xff & ~0x08 & ~0x80);
      expect(core.busM68.read8(0x380000) & 0x80, 0x80); // arcade mode flag
      expect(core.busM68.read8(0x380000) & 0x03, 0x00); // P1 start+select
      expect(core.busM68.read8(0x320001) & 0x01, 0x00); // Coin 1
    });

    test('persists backup SRAM via Sram interface', () {
      final sram = Sram();
      final core = Ng(arcadeMode: true)..setSram(sram);
      core.setRom(buildNeo(pRom: buildBasicPRom()));
      core.busM68.write8(0x3a001d, 0);
      core.busM68.write8(0xd00010, 0x42);

      // Run one frame to flush persistent RAM.
      core.runFrame(core.scanlinesInFrame);
      expect(sram.read8(0x10), 0x42);

      final core2 = Ng(arcadeMode: true)..setSram(sram);
      core2.setRom(buildNeo(pRom: buildBasicPRom()));
      expect(core2.busM68.read8(0xd00010), 0x42);
    });
  });

  group('Z80 bus & bank switching', () {
    test('switches M1 windows using full 16-bit IN A,(C) address bus', () {
      final mRom = Uint8List(0x40000);
      // Fill each 2 KiB chunk with a distinct byte = chunk index & 0xff.
      for (var chunk = 0; chunk < mRom.length ~/ 0x800; chunk++) {
        mRom.fillRange(chunk * 0x800, (chunk + 1) * 0x800, chunk & 0xff);
      }

      // Program at $0000:
      //   LD B, 0x21; LD C, 0x08; IN A, (C)  -> bank 0 window ($F000-$F7FF) = chunk 0x21, NMI on
      //   LD B, 0x12; LD C, 0x09; IN A, (C)  -> bank 1 window ($E000-$EFFF) = 4K bank 0x12 (chunk 0x24)
      //   LD B, 0x05; LD C, 0x0A; IN A, (C)  -> bank 2 window ($C000-$DFFF) = 8K bank 0x05 (chunk 0x14)
      //   LD B, 0x03; LD C, 0x0B; IN A, (C)  -> bank 3 window ($8000-$BFFF) = 16K bank 0x03 (chunk 0x18)
      //   LD A, 0x5A; OUT (0x0C), A          -> reply to 68000
      //   HALT
      final code = [
        0x06, 0x21, 0x0e, 0x08, 0xed, 0x78,
        0x06, 0x12, 0x0e, 0x09, 0xed, 0x78,
        0x06, 0x05, 0x0e, 0x0a, 0xed, 0x78,
        0x06, 0x03, 0x0e, 0x0b, 0xed, 0x78,
        0x3e, 0x5a, 0xd3, 0x0c,
        0x76,
      ];
      mRom.setRange(0, code.length, code);

      final bus = NgZ80Bus()..cartMRom = mRom;
      final z80 = Z80(bus);
      bus.cpu = z80;
      bus.reset();
      z80.reset();

      for (var i = 0; i < 20; i++) {
        z80.exec();
      }

      expect(bus.nmiEnabled, isTrue);
      expect(bus.read(0xf000), 0x21);
      expect(bus.read(0xe000), 0x24);
      expect(bus.read(0xc000), 0x14);
      expect(bus.read(0x8000), 0x18);
      expect(bus.soundReply, 0x5a);

      // Disable NMI via port $18.
      bus.input(0x0018);
      expect(bus.nmiEnabled, isFalse);
    });
  });

  group('LSPC2 video renderer', () {
    test('renders backdrop, fix tile, and sticky sprite accurately', () {
      final lspc = Lspc();
      // Set backdrop (palette 0xFFF) to pure red ($0F00).
      lspc.writePalette16(0x1ffe, 0x0f00);
      // Set palette 1 color 2 to pure green ($00F0).
      lspc.writePalette16((1 * 16 + 2) * 2, 0x00f0);
      // Set palette 2 color 3 to pure blue ($000F), color 4 to white ($7FFF).
      lspc.writePalette16((2 * 16 + 3) * 2, 0x000f);
      lspc.writePalette16((2 * 16 + 4) * 2, 0x7fff);

      // Tile 0 = transparent (empty), Tile 1 = solid color 2.
      final sRom = Uint8List(64);
      sRom.setRange(32, 64, makeFixTile(2));
      lspc.sRom = sRom;
      lspc.cRom = makeSpriteTile(3, topLeftColor: 4);

      // Place fix tile 1 with palette 1 at column 0, visible row 2 (y=0..7).
      lspc.vramLow[0x7000 + 2] = (1 << 12) | 1;

      // Place sprite 0 at x=16, y=16 (rawY = 496 - 16 = 480), height=1, full size.
      lspc.vramLow[0] = 0; // tile 0
      lspc.vramLow[1] = 2 << 8; // palette 2
      lspc.vramHigh[0] = 0x0fff; // H-shrink=F, V-zoom=FF
      lspc.vramHigh[0x200] = ((496 - 32) << 7) | 1; // screenY = 32 -> y = 16
      lspc.vramHigh[0x400] = 16 << 7; // x = 16

      // Sticky sprite 1 chained immediately to the right of sprite 0 (x=32, y=16).
      lspc.vramLow[64] = 0;
      lspc.vramLow[65] = 2 << 8;
      lspc.vramHigh[1] = 0x0fff;
      lspc.vramHigh[0x201] = 0x0040; // sticky bit set
      lspc.vramHigh[0x401] = 0;

      // Render one full frame.
      for (var i = 0; i < Lspc.totalScanlines; i++) {
        lspc.renderLine();
      }

      final fb = lspc.framebuffer;
      int red(int px) => px & 0xff;
      int green(int px) => (px >> 8) & 0xff;
      int blue(int px) => (px >> 16) & 0xff;

      // (0,0) = fix tile green
      expect(green(fb[0]), greaterThan(200));
      expect(red(fb[0]), lessThan(20));

      // (100,100) = backdrop red
      final bg = fb[100 * Lspc.width + 100];
      expect(red(bg), greaterThan(200));
      expect(green(bg), lessThan(20));

      // (16,16) = sprite 0 top-left corner pixel (white)
      final s0Corner = fb[16 * Lspc.width + 16];
      expect(red(s0Corner), 255);
      expect(green(s0Corner), 255);
      expect(blue(s0Corner), 255);

      // (17,16) = sprite 0 interior pixel (blue)
      final s0Body = fb[16 * Lspc.width + 17];
      expect(blue(s0Body), greaterThan(200));
      expect(red(s0Body), lessThan(20));

      // (32,16) = sticky sprite 1 top-left corner pixel (white)
      final s1Corner = fb[16 * Lspc.width + 32];
      expect(red(s1Corner), 255);
      expect(green(s1Corner), 255);
      expect(blue(s1Corner), 255);
    });

    test('vertical shrinking samples tiles inside the full SCB3 window', () {
      final lspc = Lspc()
        ..cRom = Uint8List(256)
        ..scanline = Lspc.firstActiveLine;
      lspc.cRom.setRange(128, 256, makeSpriteTile(1));
      lspc.writePalette16(2, 0x0f00);

      // A one-tile window remains 16 lines tall at half vertical scale.
      // Output line 8 samples the first row of the next tile in SCB1.
      lspc.vramHigh[1] = 0x0f7f;
      lspc.vramHigh[0x201] = ((496 - 16) << 7) | 1;
      lspc.vramLow[64 + 2] = 1;
      for (var line = 0; line <= 16; line++) {
        lspc.renderLine();
      }

      final backdrop = lspc.framebuffer[0];
      expect(lspc.framebuffer[8 * Lspc.width], isNot(backdrop));
      expect(lspc.framebuffer[16 * Lspc.width], backdrop);
    });

    test('offscreen sprites still occupy slots in the scanline list', () {
      final lspc = Lspc()
        ..cRom = makeSpriteTile(1)
        ..scanline = Lspc.firstActiveLine;
      lspc.writePalette16(2, 0x0f00);
      for (var sprite = 1; sprite <= 97; sprite++) {
        lspc.vramHigh[sprite] = 0x0fff;
        lspc.vramHigh[0x200 + sprite] = ((496 - 16) << 7) | 1;
        lspc.vramHigh[0x400 + sprite] = sprite == 97 ? 0 : 400 << 7;
      }

      lspc.renderLine();
      final backdrop = lspc.framebuffer[16];
      expect(lspc.framebuffer[0], backdrop);
      lspc.vramHigh[0x201] = 0;
      lspc.renderLine();
      expect(lspc.framebuffer[Lspc.width], isNot(backdrop));
    });

    test('triggers VBlank IRQ1, Timer IRQ2, and tracks V-counter', () {
      final irqs = <int>[];
      final lspc = Lspc()..onIrq = irqs.add;

      // Enable timer + immediate reload on write to TIMERLOW + auto-reload.
      lspc.writeReg16(0x3c0006, 0x00b0);
      lspc.writeReg16(0x3c0008, 0x0000);
      lspc.writeReg16(0x3c000a, 0x0008);
      lspc.advanceTimer(40); // 20 pixel clocks -> overflows twice
      expect(irqs.where((l) => l == 2).length, greaterThanOrEqualTo(2));

      // Render a full frame and confirm VBlank IRQ1 fires once.
      irqs.clear();
      for (var i = 0; i < Lspc.totalScanlines; i++) {
        if (i == 0) expect((lspc.readLspcMode() >> 7) & 0x1ff, 0x0f8);
        if (i == 24) expect((lspc.readLspcMode() >> 7) & 0x1ff, 0x110);
        lspc.renderLine();
      }
      expect(irqs, contains(1));
    });
  });

  group('YM2610 audio chip', () {
    test('asserts and clears IRQ on Timer A overflow', () {
      final ym = Ym2610();
      var irq = false;
      ym.onIrq = (v) => irq = v;

      // Timer A value = 1020 (period = 4 FM samples).
      ym.write(0, 0x24);
      ym.write(1, 0xff); // upper 8 bits = 1020 >> 2
      ym.write(0, 0x25);
      ym.write(1, 0x00);
      // Load + enable Timer A IRQ (bits 0 and 2).
      ym.write(0, 0x27);
      ym.write(1, 0x05);

      ym.advance(144 * 6);
      expect(irq, isTrue);
      expect(ym.read(0) & 0x01, 0x01);

      // Reset Timer A flag (bit 4).
      ym.write(0, 0x27);
      ym.write(1, 0x15);
      expect(irq, isFalse);
      expect(ym.read(0) & 0x01, 0x00);
    });

    test('produces non-silent audio from SSG, ADPCM-A, and ADPCM-B', () {
      final ym = Ym2610();
      ym.v1Rom = Uint8List.fromList(List.filled(512, 0x77));
      ym.v2Rom = Uint8List.fromList(List.filled(512, 0x77));

      // SSG ch A tone, period 16, max volume.
      ym.write(0, 0x00);
      ym.write(1, 16);
      ym.write(0, 0x07);
      ym.write(1, 0x3e);
      ym.write(0, 0x08);
      ym.write(1, 0x0f);

      // ADPCM-A ch 0 pan L+R, max volume, play 0x000..0x1FF.
      ym.write(2, 0x01);
      ym.write(3, 0x3f);
      ym.write(2, 0x08);
      ym.write(3, 0xdf);
      ym.write(2, 0x10);
      ym.write(3, 0x00);
      ym.write(2, 0x18);
      ym.write(3, 0x00);
      ym.write(2, 0x20);
      ym.write(3, 0x01);
      ym.write(2, 0x28);
      ym.write(3, 0x00);
      ym.write(2, 0x00);
      ym.write(3, 0x01);

      // ADPCM-B pan L+R, fast delta-N, start 0x000..0x1FF.
      ym.write(0, 0x11);
      ym.write(1, 0xc0);
      ym.write(0, 0x12);
      ym.write(1, 0x00);
      ym.write(0, 0x13);
      ym.write(1, 0x00);
      ym.write(0, 0x14);
      ym.write(1, 0x01);
      ym.write(0, 0x15);
      ym.write(1, 0x00);
      ym.write(0, 0x19);
      ym.write(1, 0x00);
      ym.write(0, 0x1a);
      ym.write(1, 0x80);
      ym.write(0, 0x1b);
      ym.write(1, 0xff);
      ym.write(0, 0x10);
      ym.write(1, 0x80);

      ym.advance(80000);
      final samples = ym.takeSamples();
      expect(samples.length, greaterThan(100));
      expect(samples.any((s) => s.abs() > 0.05), isTrue);
    });
  });

  group('Ng core execution & save states', () {
    test('watchdog resets the system after eight frames without a kick', () {
      final core = Ng()..setRom(buildNeo(pRom: buildBasicPRom()));
      final bus = core.busM68;
      final timeout = 8 * core.scanlinesInFrame;
      bus.write8(0x3a001d, 0);
      bus.write16(0xd00000, 0x1234);

      core.runFrame(timeout - 1);
      expect(bus.sramLocked, isFalse);
      bus.write8(0x300001, 0);
      final before = core.runFrame(timeout - 1);
      expect(bus.sramLocked, isFalse);
      final after = core.runFrame(1);

      expect(after.elapsedClocks, greaterThan(before.elapsedClocks));
      expect(bus.sramLocked, isTrue);
      expect(bus.read16(0xd00000), 0x1234);
    });

    test('runs M68K and Z80 together, emits audio, and round-trips state', () {
      // M68K writes sound command 0x33 to $320000, sets backdrop $0F00, loops.
      final p = Uint8List(0x10000);
      final v = ByteData.sublistView(p);
      v.setUint32(0x00, 0x0010f300, Endian.big);
      v.setUint32(0x04, 0x00000200, Endian.big);
      v.setUint32(0x64, 0x00000300, Endian.big); // VBlank
      // At 0x200:
      //   MOVE.W #$0F00, $401FFE.L   (33 FC 0F 00 00 40 1F FE)
      //   MOVE.B #$33, $320000.L     (13 FC 00 33 00 32 00 00)
      //   BRA.S  -2                  (60 FE)
      final m68Code = [
        0x33, 0xfc, 0x0f, 0x00, 0x00, 0x40, 0x1f, 0xfe,
        0x13, 0xfc, 0x00, 0x33, 0x00, 0x32, 0x00, 0x00,
        0x60, 0xfe,
      ];
      p.setRange(0x200, 0x200 + m68Code.length, m68Code);
      // VBlank handler: ACK VBlank ($3C000C = 4), RTE
      final irqCode = [
        0x33, 0xfc, 0x00, 0x04, 0x00, 0x3c, 0x00, 0x0c,
        0x4e, 0x73,
      ];
      p.setRange(0x300, 0x300 + irqCode.length, irqCode);

      // Z80 reads command from port $00 and echoes (cmd + 1) to port $0C.
      final m = Uint8List(0x10000);
      m.setRange(0, 7, [
        0xdb, 0x00, // IN A, ($00)
        0x3c, // INC A
        0xd3, 0x0c, // OUT ($0C), A
        0x18, 0xf9, // JR -7
      ]);

      final rom = buildNeo(pRom: p, mRom: m);
      final core = Ng(arcadeMode: true);
      final audioChunks = <AudioBuffer>[];
      core.onAudio(audioChunks.add);
      core.setRom(rom);
      core.elapsedFrames = 5;

      final res = core.runFrame(core.scanlinesInFrame);
      expect(res.stopped, isFalse);
      // Both M68K and Z80 ran (verified by the Z80 replying 0x33 + 1 = 0x34).
      expect(core.busZ80.soundReply, 0x34);
      expect(audioChunks, isNotEmpty);

      // Framebuffer should contain the red backdrop.
      final px = core.imageBuffer().buffer[0];
      expect(px & 0xff, greaterThan(200));

      // Save state and restore into a fresh instance.
      final saved = core.saveState();
      expect(StateHeader.of(saved).core, 'ng');
      expect(StateHeader.of(saved).frame, 5);

      final restored = Ng(arcadeMode: true)..setRom(rom);
      restored.loadState(saved);
      expect(restored.elapsedFrames, 5);
      expect(restored.busZ80.soundReply, 0x34);

      core.runFrame(core.scanlinesInFrame);
      restored.runFrame(restored.scanlinesInFrame);
      expect(restored.imageBuffer().buffer, core.imageBuffer().buffer);
      expect(restored.cpuM68.pc, core.cpuM68.pc);
      expect(restored.cpuZ80.r.pc, core.cpuZ80.r.pc);

      // Loading into a different ROM must throw StateMismatch.
      final other = Ng(arcadeMode: true)
        ..setRom(buildNeo(pRom: buildBasicPRom()));
      expect(() => other.loadState(saved), throwsA(isA<StateMismatch>()));
    });
  });
}
