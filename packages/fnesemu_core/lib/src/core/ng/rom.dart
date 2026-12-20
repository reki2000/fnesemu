import 'dart:typed_data';

/// Parsed NG cartridge image loaded from the `.neo` container format.
///
/// All ROM regions are mapped as unencrypted data.
class NgRom {
  static const headerSize = 0x1000;
  static const containerSignature = '\x4e\x45\x4f';
  static const programSignature = '\x4e\x45\x4f\x2d\x47\x45\x4f';

  final Uint8List pRom;
  final Uint8List sRom;
  final Uint8List mRom;
  final Uint8List v1Rom;
  final Uint8List v2Rom;
  final Uint8List cRom;

  final int year;
  final int genre;
  final int screenshot;
  final int catalogNumber;
  final String name;
  final String manufacturer;

  /// Combined tile count (16x16, 128 bytes per tile) in [cRom].
  final int spriteTileCount;

  /// Combined fix tile count (8x8, 32 bytes per tile) in [sRom].
  final int fixTileCount;

  /// Deterministic 64-bit identity hash for save state validation.
  final int mediaHash;

  NgRom({
    required this.pRom,
    required this.sRom,
    required this.mRom,
    required this.v1Rom,
    required this.v2Rom,
    required this.cRom,
    this.year = 0,
    this.genre = 0,
    this.screenshot = 0,
    this.catalogNumber = 0,
    this.name = '',
    this.manufacturer = '',
  })  : spriteTileCount = cRom.length ~/ 128,
        fixTileCount = sRom.length ~/ 32,
        mediaHash = _computeHash([pRom, sRom, mRom, v1Rom, v2Rom, cRom]);

  /// Returns true when [body] starts with a `.neo` container header.
  static bool isNeoContainer(Uint8List body) =>
      body.length >= headerSize &&
      body[0] == containerSignature.codeUnitAt(0) &&
      body[1] == containerSignature.codeUnitAt(1) &&
      body[2] == containerSignature.codeUnitAt(2);

  /// Parses a `.neo` image into its ROM regions.
  factory NgRom.fromNeo(Uint8List body) {
    if (body.length < headerSize) {
      throw FormatException(
          'Invalid .neo file: too small (${body.length} bytes)');
    }
    if (!isNeoContainer(body)) {
      throw const FormatException('Invalid .neo file: bad magic header');
    }

    final view = ByteData.sublistView(body, 0, headerSize);
    final pSize = view.getUint32(0x004, Endian.little);
    final sSize = view.getUint32(0x008, Endian.little);
    final mSize = view.getUint32(0x00c, Endian.little);
    final v1Size = view.getUint32(0x010, Endian.little);
    final v2Size = view.getUint32(0x014, Endian.little);
    final cSize = view.getUint32(0x018, Endian.little);
    final year = view.getUint32(0x01c, Endian.little);
    final genre = view.getUint32(0x020, Endian.little);
    final screenshot = view.getUint32(0x024, Endian.little);
    final catalogNumber = view.getUint32(0x028, Endian.little);

    final totalNeeded =
        headerSize + pSize + sSize + mSize + v1Size + v2Size + cSize;
    if (pSize == 0 || totalNeeded > body.length) {
      throw FormatException(
          'Invalid .neo file: expected $totalNeeded bytes, got ${body.length}');
    }

    var offset = headerSize;
    Uint8List slice(int length) {
      final out = Uint8List.fromList(body.sublist(offset, offset + length));
      offset += length;
      return out;
    }

    final pRom = slice(pSize);
    final sRom = slice(sSize);
    final mRom = slice(mSize);
    final v1Rom = slice(v1Size);
    final v2Rom = slice(v2Size);
    final cRom = slice(cSize);

    _normalizePRomEndian(pRom);

    return NgRom(
      pRom: pRom,
      sRom: sRom,
      mRom: mRom,
      v1Rom: v1Rom,
      v2Rom: v2Rom,
      cRom: cRom,
      year: year,
      genre: genre,
      screenshot: screenshot,
      catalogNumber: catalogNumber,
      name: _readNullTerminatedLatin1(body, 0x02c, 33),
      manufacturer: _readNullTerminatedLatin1(body, 0x04d, 17),
    );
  }

  /// Normalizes a word-swapped 68000 P-ROM (e.g. from raw dumps) into
  /// native big-endian byte order when the 7-byte header signature is swapped.
  static void _normalizePRomEndian(Uint8List pRom) {
    if (pRom.length < 0x108) return;
    // Word-swapped layout reverses each 16-bit pair of the 0x100 header signature.
    for (var i = 0; i < (programSignature.length & ~1); i++) {
      if (pRom[0x100 + i] != programSignature.codeUnitAt(i ^ 1)) return;
    }
    swap16InPlace(pRom);
  }

  /// Normalizes a 68000 system BIOS image into big-endian byte order.
  static Uint8List normalizeBios(Uint8List raw) {
    final out = Uint8List.fromList(raw);
    if (out.length >= 8) {
      // Big-endian BIOS reset vector points into 0x00C0xxxx with SSP in 0x0010xxxx.
      // Word-swapped dumps store 0xC000xxxx at offset 4 and 0x1000xxxx at offset 0.
      final resetSwapped = out[4] == 0xc0 && out[5] == 0x00;
      final sspSwapped = out[0] == 0x10 && out[1] == 0x00;
      if (resetSwapped && sspSwapped) {
        swap16InPlace(out);
      }
    }
    return out;
  }

  /// Swaps adjacent bytes in every 16-bit word in [data].
  static void swap16InPlace(Uint8List data) {
    for (var i = 0; i + 1 < data.length; i += 2) {
      final tmp = data[i];
      data[i] = data[i + 1];
      data[i + 1] = tmp;
    }
  }

  /// Returns true if [data] looks like a valid 128 KiB 68000 system BIOS.
  static bool looksLikeSystemBios(Uint8List data) {
    if (data.length != 0x20000) return false;
    final native = data[0] == 0x00 &&
        data[1] == 0x10 &&
        data[4] == 0x00 &&
        data[5] == 0xc0;
    final swapped = data[0] == 0x10 &&
        data[1] == 0x00 &&
        data[4] == 0xc0 &&
        data[5] == 0x00;
    return native || swapped;
  }

  static String _readNullTerminatedLatin1(
      Uint8List bytes, int start, int maxLen) {
    final end = (start + maxLen).clamp(0, bytes.length);
    final codes = <int>[];
    for (var i = start; i < end; i++) {
      final c = bytes[i];
      if (c == 0) break;
      codes.add(c);
    }
    return String.fromCharCodes(codes);
  }

  static int _computeHash(List<Uint8List> regions) {
    // FNV-1a 64-bit sampled hash (fast even for large C-ROMs).
    var h = 0xcbf29ce484222325;
    const prime = 0x100000001b3;
    for (final region in regions) {
      final len = region.length;
      h = (h ^ len) * prime;
      // Sample evenly when a region is very large.
      final step = len > 0x10000 ? len ~/ 0x4000 : 1;
      for (var i = 0; i < len; i += step) {
        h = (h ^ region[i]) * prime;
      }
    }
    return h;
  }
}

/// Optional BIOS bundle containing the 68000 system ROM plus optional
/// board fix ROM (SFIX), board Z80 ROM (SM1), and vertical shrink ROM (L0).
class NgBios {
  final Uint8List mainBios;
  final Uint8List? sfix;
  final Uint8List? sm1;
  final Uint8List? loRom;

  const NgBios({
    required this.mainBios,
    this.sfix,
    this.sm1,
    this.loRom,
  });

  /// Builds an [NgBios] from user-supplied files in any order.
  /// Files are classified by size and signature/filename hints.
  factory NgBios.fromFiles(List<Uint8List> files,
      {List<String> names = const []}) {
    Uint8List? main;
    Uint8List? sfix;
    Uint8List? sm1;
    Uint8List? lo;

    for (var i = 0; i < files.length; i++) {
      final data = files[i];
      final lower = i < names.length ? names[i].toLowerCase() : '';

      if (NgRom.looksLikeSystemBios(data)) {
        main ??= NgRom.normalizeBios(data);
      } else if (lower.contains('sfix') && data.length == 0x20000) {
        sfix = Uint8List.fromList(data);
      } else if (lower.contains('sm1') && data.length == 0x20000) {
        sm1 = Uint8List.fromList(data);
      } else if (data.length == 0x10000 ||
          (data.length == 0x20000 &&
              (lower.endsWith('.lo') || _looksLikeLoRom(data)))) {
        lo = Uint8List.fromList(data);
      } else if (data.length == 0x20000) {
        if (data[0] == 0xf3) {
          // Z80 ROMs typically start with DI (0xF3).
          sm1 ??= Uint8List.fromList(data);
        } else {
          sfix ??= Uint8List.fromList(data);
        }
      }
    }

    if (main == null) {
      throw const FormatException(
          'ng requires a 128 KiB 68000 system BIOS ROM');
    }

    return NgBios(mainBios: main, sfix: sfix, sm1: sm1, loRom: lo);
  }

  static bool _looksLikeLoRom(Uint8List data) {
    // The full-height lookup is an identity map in the first 64 KiB.
    for (var row = 0; row < 256; row++) {
      if (data[0xff00 + row] != row) return false;
    }
    return true;
  }
}
