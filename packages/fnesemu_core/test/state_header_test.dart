import 'dart:typed_data';

import 'package:fnesemu_core/app_api.dart';
import 'package:fnesemu_core/src/core/nes/nes.dart';
import 'package:fnesemu_core/src/util/state.dart'
    show StateReader, StateWriter;
import 'package:test/test.dart';

Uint8List _nrom(int fill) {
  final bytes = Uint8List(16 + 0x8000 + 0x2000)
    ..fillRange(16, 16 + 0x7ff0, fill);
  bytes.setAll(0, [0x4e, 0x45, 0x53, 0x1a, 2, 1, 0, 0]);
  bytes.setAll(16 + 0x7ffc, [0x00, 0x80]);
  return bytes;
}

void main() {
  test('reads the core, version and media of a state', () {
    final w = StateWriter('test', 3, 0x123456789a)..int32(7);
    final header = StateHeader.of(w.take());
    expect(header.core, 'test');
    expect(header.version, 3);
    expect(header.media, 0x123456789a);
  });

  test('rejects bytes that are not a state', () {
    expect(() => StateHeader.of(Uint8List.fromList([1, 2, 3])),
        throwsA(isA<StateMismatch>()));
  });

  test('stateMedia is the media of a saved state and differs by ROM', () {
    final nes = Nes()..setRom(_nrom(0xea));
    final other = Nes()..setRom(_nrom(0x00));
    expect(StateHeader.of(nes.saveState()).media, nes.stateMedia);
    expect(StateHeader.of(nes.saveState()).core, 'nes');
    expect(other.stateMedia, isNot(nes.stateMedia));
  });

  test('keeps the frame count of the core', () {
    final w = StateWriter('test', 1, 5, frame: 1234)..int32(7);
    final bytes = w.take();
    expect(StateHeader.of(bytes).frame, 1234);
    final r = StateReader(bytes, 'test', 1, 5);
    expect(r.frame, 1234);
    expect(r.int32(), 7);

    final nes = Nes()..setRom(_nrom(0xea));
    nes.elapsedFrames = 99;
    expect(StateHeader.of(nes.saveState()).frame, 99);
  });

  test('reads the header without a frame count as frame 0', () {
    // the earlier header: magic, core, version and media
    final b = BytesBuilder();
    void string(String v) {
      b.add((ByteData(4)..setInt32(0, v.length, Endian.little))
          .buffer
          .asUint8List());
      b.add(v.codeUnits);
    }

    string('fnesemu-state');
    string('test');
    b.add((ByteData(4)..setInt32(0, 1, Endian.little)).buffer.asUint8List());
    b.add((ByteData(8)..setInt64(0, 5, Endian.little)).buffer.asUint8List());
    b.add((ByteData(4)..setInt32(0, 7, Endian.little)).buffer.asUint8List());
    final bytes = b.toBytes();
    expect(StateHeader.of(bytes).frame, 0);
    final r = StateReader(bytes, 'test', 1, 5);
    expect(r.frame, 0);
    expect(r.int32(), 7);
  });
}
