import 'dart:typed_data';

import '../../cdrom.dart';
import '../../util/iso9660.dart';
import '../../util/bytedata.dart';

/// A GC disc in the drive the app gives the core, read by byte
/// offset. The image is a plain sequence of 2048-byte sectors (an ISO or a
/// CHD of one), starting at the first data track.
class GcDisc {
  static const magic = 0xc2339f3d;
  static const sectorSize = 2048;

  final CdromDrive drive;
  final int baseLba;
  final int _discId;

  GcDisc._(this.drive, this.baseLba, this._discId);

  /// The disc in [drive], or null when it does not carry the GC
  /// magic at offset 0x1c of its header.
  static Future<GcDisc?> open(CdromDrive drive) async {
    final base = drive.firstDataLba;
    if (base == null) return null;
    final disc = GcDisc._(drive, base, drive.status.discId);
    final header = await disc.read(0, 0x20);
    if (header.length < 0x20) return null;
    final view = ByteData.sublistView(header);
    return view.getUint32BE(0x1c) == magic ? disc : null;
  }

  bool get present => drive.status.discId == _discId && drive.status.isReady;

  /// The bytes from [offset], waiting for the drive.
  Future<Uint8List> read(int offset, int length) async {
    final out = Uint8List(length);
    var done = 0;
    while (done < length) {
      final position = offset + done;
      final raw = await drive.readWhenReady(baseLba + position ~/ sectorSize);
      if (raw.isEmpty) return out.sublist(0, done);
      final sector = userData(raw);
      final start = position % sectorSize;
      final n = (sectorSize - start).clamp(0, length - done);
      out.setRange(done, done + n, sector, start);
      done += n;
    }
    return out;
  }

  /// Copies [length] bytes from [offset] into [into] at [at], or returns
  /// false (copying nothing that matters) when the drive has not read one
  /// of the sectors yet; the caller retries later. Bytes past the end of
  /// the disc read as zero.
  bool readInto(int offset, int length, Uint8List into, int at) {
    final first = offset ~/ sectorSize,
        last = (offset + length - 1) ~/ sectorSize;
    for (var s = first; s <= last; s++) {
      if (drive.read(baseLba + s) == null) return false;
    }
    var done = 0;
    while (done < length) {
      final position = offset + done;
      final raw = drive.read(baseLba + position ~/ sectorSize)!;
      final start = position % sectorSize;
      final n = (sectorSize - start).clamp(0, length - done);
      if (raw.isEmpty) {
        into.fillRange(at + done, at + done + n, 0);
      } else {
        into.setRange(at + done, at + done + n, userData(raw), start);
      }
      done += n;
    }
    return true;
  }
}
