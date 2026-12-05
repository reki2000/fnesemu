import 'dart:typed_data';

import '../../../util/int.dart';
import '../../../util/state.dart';

import 'vdc.dart';
import 'vdc_render.dart'; // rgba (512-entry VCE->RGBA table)

/// HuC6202 converts VDC1 palette indices through the shared VCE table. SGX
/// mode also composes VDC1 in front of VDC2 using the priority registers.
/// That mode latches on the first VPC access at $08 through $0E or VDC2
/// access at $10 through $17 (see [Bus]).
class Vpc {
  bool enabled = false;

  // Each priority nibble describes a window region. Regions 0 through 3 use
  // $08's low and high nibbles, then $09's low and high nibbles. A region
  // index has bit 0 set outside window 1 and bit 1 set outside window 2.
  // Nibble bits 0 and 1 enable VDC1 and VDC2; bits 2 and 3 select the
  // priority mode used by _mix.
  int priority0 = 0x11; // $08
  int priority1 = 0x11; // $09

  int window1 = 0; // $0A-$0B (10bit)
  int window2 = 0; // $0C-$0D (10bit)

  int vdcSelect = 0; // $0E bit0 : target VDC for ST0/1/2

  Uint32List frameBuffer = Uint32List(0);

  // VCE colour table converted to RGBA, rebuilt per frame
  final _palette = Uint32List(0x200);

  void reset() {
    enabled = false;
    priority0 = 0x11;
    priority1 = 0x11;
    window1 = 0;
    window2 = 0;
    vdcSelect = 0;
    frameBuffer = Uint32List(0);
  }

  /// Saves the priority and window registers and the ST port select; the frame buffer and the converted palette are rebuilt by [render].
  void saveState(StateWriter w) {
    w.section('pce-vpc');
    w.ints([priority0, priority1, window1, window2, vdcSelect]);
    w.boolean(enabled);
  }

  /// Restores the state written by [saveState].
  void loadState(StateReader s) {
    s.section('pce-vpc');
    final v = s.ints();
    if (v.length != 5) throw const StateMismatch('vpc state layout');
    priority0 = v[0];
    priority1 = v[1];
    window1 = v[2];
    window2 = v[3];
    vdcSelect = v[4];
    enabled = s.boolean();
  }

  int read(int reg) {
    enabled = true;
    return switch (reg.mask4) {
      0x08 => priority0,
      0x09 => priority1,
      0x0a => window1.mask8,
      0x0b => window1.shr8.mask2,
      0x0c => window2.mask8,
      0x0d => window2.shr8.mask2,
      0x0e => vdcSelect,
      _ => 0,
    };
  }

  void write(int reg, int data) {
    enabled = true;
    switch (reg.mask4) {
      case 0x08:
        priority0 = data;
        break;
      case 0x09:
        priority1 = data;
        break;
      case 0x0a:
        window1 = window1.setL8(data);
        break;
      case 0x0b:
        window1 = window1.setH8(data.mask2);
        break;
      case 0x0c:
        window2 = window2.setL8(data);
        break;
      case 0x0d:
        window2 = window2.setH8(data.mask2);
        break;
      case 0x0e:
        vdcSelect = data.mask1;
        break;
    }
  }

  /// Build the RGBA frame from the VDC line buffers.
  void render(Vdc vdc1, Vdc vdc2) =>
      enabled ? _renderSgx(vdc1, vdc2) : _renderSingle(vdc1);

  void _renderSingle(Vdc vdc) {
    final buf = vdc.indexBuffer;
    final n = buf.length;
    if (frameBuffer.length != n) frameBuffer = Uint32List(n);
    final ct = vdc.colorTable;
    final pal = _palette;
    for (int i = 0; i < 0x200; i++) {
      pal[i] = rgba[ct[i]];
    }

    final fb = frameBuffer;
    for (int i = 0; i < n; i++) {
      final idx = buf[i];
      fb[i] = idx == 0xffff ? 0xffffffff : pal[idx];
    }
  }

  void _renderSgx(Vdc vdc1, Vdc vdc2) {
    final width = vdc1.hSize;
    final n = vdc1.indexBuffer.length;
    if (frameBuffer.length != n) frameBuffer = Uint32List(n);

    final b1 = vdc1.indexBuffer;
    final b2 = vdc2.indexBuffer;
    final width2 = vdc2.hSize;
    final ct = vdc1.colorTable; // VCE is shared; VDC1 owns the palette

    // per-x priority nibble. window value $40 = leftmost pixel; values
    // below $40 disable the window (no pixel is inside it).
    final regions = [
      priority0.mask4,
      priority0.shr4.mask4,
      priority1.mask4,
      priority1.shr4.mask4,
    ];
    final nibbles = Uint8List(width);
    for (int x = 0; x < width; x++) {
      final inW1 = window1 >= 0x40 && x <= window1 - 0x40;
      final inW2 = window2 >= 0x40 && x <= window2 - 0x40;
      nibbles[x] = regions[(inW1 ? 0 : 1) | (inW2 ? 0 : 2)];
    }

    for (int y = 0, i = 0; i < n; y++) {
      final row2 = y * width2;
      for (int x = 0; x < width; x++, i++) {
        final c1 = b1[i];
        if (c1 == 0xffff) {
          frameBuffer[i] = 0xffffffff; // debug overlay
          continue;
        }
        final i2 = row2 + x;
        final c2 = x < width2 && i2 < b2.length ? b2[i2] : 0;
        final index = _mix(nibbles[x], c1, c2);
        frameBuffer[i] = index == 0xffff ? 0xffffffff : rgba[ct[index]];
      }
    }
  }

  // one pixel of priority mixing (HuC6202). c1/c2 are the 9-bit VCE indices
  // from VDC1/VDC2: bit8 set = sprite pixel, low nibble 0 = transparent.
  int _mix(int nibble, int c1, int c2) {
    final en1 = nibble.bit0;
    final en2 = nibble.bit1;

    if (!en1) return en2 ? c2 : 0;
    if (!en2) return c1;

    final op1 = c1.mask4 != 0;
    final op2 = c2.mask4 != 0;
    if (!op1) return op2 ? c2 : 0;
    if (!op2) return c1;
    final sp1 = c1.bit8;
    final sp2 = c2.bit8;

    return switch (nibble.shr2.mask2) {
      // mode 1: SP1 > SP2 > BG1 > BG2 (sprites of both VDCs in front)
      1 => sp2 && !sp1 ? c2 : c1,
      // mode 2: SP1+SP2->SP1, BG1+SP2->BG1, SP1+BG2->BG2, BG1+BG2->BG1
      // (VDC1 sprites hide behind VDC2 BG, VDC2 sprites behind VDC1 BG)
      2 => sp1 && !sp2 ? c2 : c1,
      // modes 0/3: everything of VDC1 in front of VDC2
      _ => c1,
    };
  }
}
