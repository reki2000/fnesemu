import 'dart:typed_data';

import 'package:fnesemu_core/src/core/n64/bus.dart';
import 'package:fnesemu_core/src/field_output.dart';
import 'package:test/test.dart';

/// a bus that scans out 8 x 8 pixels of 32 bits as interlaced fields, each
/// row of the frame buffer one gray level
N64Bus _bus([FieldOutput? output]) {
  final bus = N64Bus(video: output);
  for (var y = 0; y < 8; y++) {
    for (var x = 0; x < 8; x++) {
      // 32-bit pixels are read as little-endian words
      bus.ramData.setUint32((y * 8 + x) * 4, (y * 30) * 0x010101, Endian.little);
    }
  }
  bus.vi[0] = 0x40 | 3;
  bus.vi[1] = 0;
  bus.vi[2] = 8;
  bus.vi[9] = 8;
  bus.vi[10] = 16; // 8 rows of two fields
  bus.vi[12] = 0x400;
  bus.vi[13] = 0x800; // a field reads every other row
  return bus;
}

void main() {
  test('the picture is the raw one in weave mode and without a field', () {
    final bus = _bus();
    expect(identical(bus.picture(), bus.picture()), isTrue);
    bus.finishVideoField();
    final twin = _bus(FieldOutput());
    twin.finishVideoField();
    expect(bus.picture().buffer, twin.picture().buffer);
  });

  test('a completed field is filtered, the raw scanout is not', () {
    final output = FieldOutput()..mode = Deinterlace.bob;
    final bus = _bus(output);
    bus.finishVideoField();
    final weave = _bus(FieldOutput());
    weave.finishVideoField();
    final raw = weave.picture(), shown = bus.picture();
    expect(shown.buffer, isNot(raw.buffer));
    // the field of parity 0 holds the rows 0, 2, 4, 6 of the frame buffer
    expect(raw.buffer[0], 0xff000000);
    expect(raw.buffer[8], 0xff000000); // the missing row of the weave
    expect(shown.buffer[0], 0xff000000);
    // the missing row 1 is the average of the rows 0 and 2 (gray 0 and 60)
    expect(shown.buffer[8] & 0xff, 30);
    output.mode = Deinterlace.weave;
    expect(bus.picture().buffer, raw.buffer);
  });

  test('a read before a field completes is raw and keeps no history', () {
    final output = FieldOutput()..mode = Deinterlace.bob;
    final bus = _bus(output);
    final raw = bus.picture();
    expect(raw.buffer[8], 0xff000000);
    expect(identical(bus.picture(), raw), isTrue);
    bus.finishVideoField();
    expect(bus.picture().buffer[8] & 0xff, 30);
  });

  test('a picture that is not interlaced is never filtered', () {
    final output = FieldOutput()..mode = Deinterlace.adaptive;
    final bus = _bus(output);
    bus.finishVideoField();
    bus.vi[0] = 3;
    bus.vi[10] = 8;
    bus.vi[13] = 0x400;
    bus.finishVideoField();
    final image = bus.picture();
    expect(image.buffer[0], 0xff000000);
    expect(image.height, 4);
  });
}
