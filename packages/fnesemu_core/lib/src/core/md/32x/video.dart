import 'dart:typed_data';

import '../../../util/int.dart';
import '../../../util/state.dart';
import '../../../util/uint8list.dart';

/// MD 32x double-buffered bitmap VDP. All bus storage is big-endian.
class ExpansionVideo {
  final frames = [Uint8List(0x20000), Uint8List(0x20000)];
  final palette = Uint16List(256);
  final output = Uint32List(320 * 224);
  int mode = 0, shift = 0, fillLength = 0, fillAddress = 0;
  int displayBank = 0, _requestedBank = 0, _fillClocks = 0;
  bool vblank = true, hblank = true;
  bool get busy => _fillClocks > 0;
  Uint8List get accessFrame => frames[displayBank ^ 1];

  /// Saves logical state while the owning core identifies external media.
  void saveState(StateWriter w) {
    w.section('32x-video');
    w.bytes(frames[0]);
    w.bytes(frames[1]);
    w.ints(palette);
    w.ints(output);
    w.int64(mode);
    w.int64(shift);
    w.int64(fillLength);
    w.int64(fillAddress);
    w.int64(displayBank);
    w.int64(_requestedBank);
    w.int64(_fillClocks);
    w.boolean(vblank);
    w.boolean(hblank);
  }

  /// Restores existing buffers and keeps callback and bus wiring.
  void loadState(StateReader s) {
    s.section('32x-video');
    s.bytesInto(frames[0]);
    s.bytesInto(frames[1]);
    s.intsInto(palette);
    s.intsInto(output);
    mode = s.int64();
    shift = s.int64();
    fillLength = s.int64();
    fillAddress = s.int64();
    displayBank = s.int64();
    _requestedBank = s.int64();
    _fillClocks = s.int64();
    vblank = s.boolean();
    hblank = s.boolean();
  }

  void reset() {
    mode = shift = fillLength =
        fillAddress = displayBank = _requestedBank = _fillClocks = 0;
    vblank = hblank = true;
    output.fillRange(0, output.length, 0xff000000);
  }

  int readRegister(int offset) => switch (offset & 0xe) {
        0 => mode | 0x8000, // NTSC
        2 => shift,
        4 => fillLength,
        6 => fillAddress,
        0xa => (vblank ? 0x8000 : 0) |
            (hblank ? 0x4000 : 0) |
            ((vblank || hblank) ? 0x2000 : 0) |
            (busy ? 2 : 0) |
            displayBank,
        _ => 0,
      };
  void writeRegister(int offset, int value) {
    switch (offset & 0xe) {
      case 0:
        mode = value & 0x83;
      case 2:
        shift = value.mask1;
      case 4:
        fillLength = value.mask8;
      case 6:
        fillAddress = value.mask16;
      case 8:
        final frame = accessFrame;
        final page = fillAddress & 0xff00;
        for (int i = 0; i <= fillLength; i++) {
          final address = (page | (fillAddress + i).mask8) * 2;
          frame[address] = value.shr8.mask8;
          frame[address + 1] = value.mask8;
        }
        fillAddress = page | (fillAddress + fillLength + 1).mask8;
        _fillClocks = (fillLength + 1) * 2;
      case 0xa:
        _requestedBank = value.mask1;
        if (vblank || mode.mask2 == 0) displayBank = _requestedBank;
    }
  }

  void tick(int cycles) =>
      _fillClocks = (_fillClocks - cycles).clamp(0, 0x7fffffff);
  void beginLine(int line) {
    hblank = false;
    vblank = line < 0 || line >= 224;
    if (vblank) displayBank = _requestedBank;
  }

  int readFrame8(int offset) => accessFrame[offset & 0x1ffff];
  void writeFrame8(int offset, int value, {bool overwrite = false}) {
    if (!overwrite || value.mask8 != 0) {
      accessFrame[offset & 0x1ffff] = value.mask8;
    }
  }

  static int color(int value) {
    int expand(int v) => v.shl3 | v.shr2;
    return 0xff000000 |
        expand(value.shr10.mask5).shl16 |
        expand(value.shr5.mask5).shl8 |
        expand(value.mask5);
  }

  void renderLine(
      int line, Uint32List mdPixels, Uint8List mdOpaque, int mdWidth) {
    if (line < 0 || line >= 224) return;
    final frame = frames[displayBank];
    final linePointer = (frame.getUint16BE(line * 2)) * 2;
    final bitmapMode = mode.mask2;
    int source = linePointer, run = 0, index = 0;
    for (int x = 0; x < 320; x++) {
      final mdOffset = line * mdWidth + x * mdWidth ~/ 320;
      int pixel = 0;
      bool visible = false;
      switch (bitmapMode) {
        case 1:
          index = frame[(linePointer + x + shift) & 0x1ffff];
          pixel = palette[index];
          visible = true;
        case 2:
          source = (linePointer + x * 2) & 0x1fffe;
          pixel = frame.getUint16BE(source);
          visible = true;
        case 3:
          if (run == 0) {
            run = frame[source & 0x1ffff] + 1;
            index = frame[(source + 1) & 0x1ffff];
            source += 2;
          }
          run--;
          pixel = palette[index];
          visible = true;
      }
      // The priority bit inverts the global plane priority for this pixel.
      final front = pixel.bit15 != mode.bit7;
      output[line * 320 + x] = visible && (front || mdOpaque[mdOffset] == 0)
          ? color(pixel)
          : mdPixels[mdOffset];
    }
  }
}
