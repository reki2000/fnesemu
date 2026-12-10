// Converts a big-endian PowerPC ELF executable to a GameCube DOL file and
// optionally wraps the DOL into a minimal GameCube disc image.
//
// usage: dart run tool/gc_make_dol.dart in.elf out.dol [--disc out.iso]
//            [--code GFTE] [--name NAME]
//
// The DOL format: a header of 0x100 bytes of big-endian words, then the
// section contents, each aligned to 32 bytes in the file.
//
//   0x00  file offsets of the 7 text sections
//   0x1c  file offsets of the 11 data sections
//   0x48  load addresses of the 7 text sections
//   0x64  load addresses of the 11 data sections
//   0x90  sizes of the 7 text sections
//   0xac  sizes of the 11 data sections
//   0xd8  BSS address
//   0xdc  BSS size
//   0xe0  entry point
//   0xe4  unused up to 0x100
//
// An unused section has offset, address and size 0. Each loadable ELF
// program header with file contents becomes one section: a text section
// when it is executable, a data section otherwise. The BSS spans the parts
// of the segments past their file contents.
//
// The disc image (all words big-endian):
//
//   0x0000  boot.bin, 0x440 bytes
//           0x000  game code (4 ASCII bytes)
//           0x004  maker code (2 ASCII bytes), 0x006 disc number,
//                  0x007 version (all 0 here but the maker code "00")
//           0x01c  magic word 0xc2339f3d
//           0x020  game name, zero terminated, up to 0x3e0 bytes
//           0x420  file offset of the DOL
//           0x424  file offset of the FST
//           0x428  size of the FST
//           0x42c  maximum size of the FST
//   0x0440  bi2.bin, 0x2000 bytes of zeros
//   0x2440  apploader header of 0x20 bytes of zeros (no apploader)
//   0x2460  the DOL
//   after   the FST, 32-byte aligned: the root directory entry (flags 1,
//           name offset 0, parent 0, entry count 1) and an empty string
//           table, 16 bytes in all
//
// The image is padded with zeros to a multiple of 2048 bytes. Its layout
// follows the GameCube documentation of YAGCD.
import 'dart:io';
import 'dart:typed_data';

const _textSlots = 7, _dataSlots = 11;

void main(List<String> args) {
  final positional = <String>[];
  String? disc;
  var code = 'GFTE';
  String? name;
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if ((a == '--disc' || a == '--code' || a == '--name') &&
        i + 1 < args.length) {
      final v = args[++i];
      if (a == '--disc') {
        disc = v;
      } else if (a == '--code') {
        code = v;
      } else {
        name = v;
      }
    } else {
      positional.add(a);
    }
  }
  if (positional.length != 2 || code.length != 4) {
    stderr.writeln('usage: dart run tool/gc_make_dol.dart in.elf out.dol '
        '[--disc out.iso] [--code GFTE] [--name NAME]');
    exit(64);
  }
  final dol = elfToDol(File(positional[0]).readAsBytesSync());
  File(positional[1]).writeAsBytesSync(dol);
  if (disc != null) {
    name ??= positional[0].split('/').last.split('.').first;
    File(disc).writeAsBytesSync(dolToDisc(dol, code: code, name: name));
  }
}

int _align(int v, int a) => (v + a - 1) & -a;

class _Section {
  final int address;
  final Uint8List data;
  _Section(this.address, this.data);
}

/// Builds a DOL from the PT_LOAD program headers of an ELF32 big-endian
/// PowerPC executable.
Uint8List elfToDol(Uint8List elf) {
  final e = ByteData.sublistView(elf);
  if (elf.length < 52 ||
      e.getUint32(0) != 0x7f454c46 ||
      elf[4] != 1 || // ELFCLASS32
      elf[5] != 2 || // ELFDATA2MSB
      e.getUint16(16) != 2 || // ET_EXEC
      e.getUint16(18) != 20) {
    // EM_PPC
    throw const FormatException('not a big-endian PowerPC ELF executable');
  }
  final entry = e.getUint32(24);
  final phoff = e.getUint32(28);
  final phentsize = e.getUint16(42);
  final phnum = e.getUint16(44);

  final text = <_Section>[], data = <_Section>[];
  int? bssStart;
  var bssEnd = 0;
  for (var i = 0; i < phnum; i++) {
    final p = phoff + i * phentsize;
    if (e.getUint32(p) != 1) continue; // PT_LOAD
    final offset = e.getUint32(p + 4);
    final vaddr = e.getUint32(p + 8);
    final filesz = e.getUint32(p + 16);
    final memsz = e.getUint32(p + 20);
    final flags = e.getUint32(p + 24);
    if (filesz > 0) {
      final s =
          _Section(vaddr, Uint8List.sublistView(elf, offset, offset + filesz));
      (flags & 1 != 0 ? text : data).add(s);
    }
    if (memsz > filesz) {
      final start = vaddr + filesz;
      if (bssStart == null || start < bssStart) bssStart = start;
      if (vaddr + memsz > bssEnd) bssEnd = vaddr + memsz;
    }
  }
  if (text.length > _textSlots || data.length > _dataSlots) {
    throw FormatException('too many segments: ${text.length} text, '
        '${data.length} data');
  }

  final out = BytesBuilder()..add(Uint8List(0x100));
  final h = ByteData(0x100);
  // [offsets], [addresses] and [sizes] are the header tables of the kind
  void place(List<_Section> sections, int offsets, int addresses, int sizes) {
    for (var i = 0; i < sections.length; i++) {
      final s = sections[i];
      h.setUint32(offsets + i * 4, out.length);
      h.setUint32(addresses + i * 4, s.address);
      h.setUint32(sizes + i * 4, s.data.length);
      out.add(s.data);
      out.add(Uint8List(_align(out.length, 32) - out.length));
    }
  }

  place(text, 0x00, 0x48, 0x90);
  place(data, 0x1c, 0x64, 0xac);
  final dol = out.toBytes();
  if (bssStart != null) {
    h.setUint32(0xd8, bssStart);
    h.setUint32(0xdc, bssEnd - bssStart);
  }
  h.setUint32(0xe0, entry);
  dol.setRange(0, 0x100, h.buffer.asUint8List());
  return dol;
}

/// Wraps [dol] into a minimal disc image; see the layout at the top.
Uint8List dolToDisc(Uint8List dol, {required String code, String name = ''}) {
  const dolOffset = 0x2460;
  final fstOffset = _align(dolOffset + dol.length, 32);
  const fstSize = 16;
  final image = Uint8List(_align(fstOffset + fstSize, 2048));
  final v = ByteData.sublistView(image);
  image.setRange(0, 4, code.codeUnits);
  image.setRange(4, 6, '00'.codeUnits);
  v.setUint32(0x1c, 0xc2339f3d);
  final n = name.codeUnits.take(0x3df).toList();
  image.setRange(0x20, 0x20 + n.length, n);
  v.setUint32(0x420, dolOffset);
  v.setUint32(0x424, fstOffset);
  v.setUint32(0x428, fstSize);
  v.setUint32(0x42c, fstSize);
  image.setRange(dolOffset, dolOffset + dol.length, dol);
  // root directory: flags 1, name offset 0, parent 0, one entry in all
  image[fstOffset] = 1;
  v.setUint32(fstOffset + 8, 1);
  return image;
}
