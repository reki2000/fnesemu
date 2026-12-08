import 'dart:convert';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/ps2/iso9660.dart';
import 'package:test/test.dart';

import '../../support/aggregated_cases.dart';

void main() {
  final agg = AggregatedCases();


  agg.add('finds and reads a file in the root directory', () async {
    final sectors = <int, Uint8List>{};
    final pvd = Uint8List(2048);
    pvd.setRange(1, 6, ascii.encode('CD001'));
    pvd[156] = 34;
    pvd[156 + 25] = 2;
    pvd[156 + 32] = 1;
    ByteData.sublistView(pvd)
      ..setUint32(80, 40, Endian.little)
      ..setUint32(156 + 2, 20, Endian.little)
      ..setUint32(156 + 10, 2048, Endian.little);
    pvd[156] = 34; // the root record, with a 1-byte name
    pvd[156 + 32] = 1;
    sectors[16] = pvd;
    final dir = Uint8List(2048);
    const name = 'SYSTEM.CNF;1';
    dir[0] = 33 + name.length;
    ByteData.sublistView(dir)
      ..setUint32(2, 30, Endian.little)
      ..setUint32(10, 5, Endian.little);
    dir[32] = name.length;
    dir.setRange(33, 33 + name.length, ascii.encode(name));
    sectors[20] = dir;
    sectors[30] = Uint8List(2048)..setRange(0, 5, ascii.encode('BOOT2'));

    final iso = Iso9660((lba) async => sectors[lba] ?? Uint8List(0));
    final file = await iso.findRootFile('system.cnf');
    expect(file, (lba: 30, size: 5));
    expect(ascii.decode((await iso.readFile(file!))!), 'BOOT2');
    expect(await iso.findRootFile('MISSING'), isNull);
    sectors.remove(30);
    expect(await iso.readFile(file), isNull);
    dir[32] = 255;
    final malformed = Iso9660((lba) async => sectors[lba] ?? Uint8List(0));
    expect(await malformed.findRootFile('system.cnf'), isNull);
  });

  agg.add('takes the BOOT2 file name from SYSTEM.CNF', () {
    expect(bootFileName('BOOT2 = cdrom0:\\ABCD_123.45;1\r\nVER = 1.00\r\n'),
        'ABCD_123.45');
    expect(bootFileName('VMODE = NTSC\n'), isNull);
  });


  agg.run();
}
