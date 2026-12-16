import 'dart:math';
import 'dart:typed_data';

import 'package:fnesemu_core/src/core/ps/bus.dart';
import 'package:fnesemu_core/src/core/ps/gpu/gpu.dart';
import 'package:fnesemu_core/src/core/ps/interrupt.dart';
import 'package:fnesemu_core/src/core/ps/r3000/r3000.dart';
import 'package:fnesemu_core/src/core/ps/timer.dart';
import 'package:fnesemu_core/src/field_output.dart';
import 'package:fnesemu_core/src/util/int.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:test/test.dart';

/// The raw picture as the scanout wrote it before it went through the output
/// of the fields: one list that the display mode resizes, and the scanline
/// that fills a row of it.
class _Legacy {
  Uint32List buffer = Uint32List(320 * 240);

  void resize(Gpu gpu) {
    if (buffer.length != gpu.width * gpu.height) {
      buffer = Uint32List(gpu.width * gpu.height);
    }
  }

  void scanline(Gpu gpu) {
    if (gpu.scanline >= 240) return;
    final width = gpu.width, height = gpu.height;
    final line = height == 240
        ? gpu.scanline
        : gpu.scanline * 2 + (gpu.isOddFrame ? 1 : 0);
    var index = width * line;
    final top = gpu.isPal ? 0 : gpu.displayY1 - 16;
    final rel = gpu.scanline - top;
    final fbY = (gpu.startDisplayY +
            (height == 240 ? rel : rel * 2 + (gpu.isOddFrame ? 1 : 0)))
        .mask9;
    const alpha = 0xff000000;
    if (gpu.status.bit23 || rel < 0 || rel >= gpu.displayY2 - gpu.displayY1) {
      buffer.fillRange(index, index + width, alpha);
    } else if (gpu.isRgb24) {
      final fbIndex = 2048 * fbY;
      var x8 = gpu.startDisplayX.shl1;
      for (var x = 0; x < width; x++) {
        buffer[index++] = alpha |
            gpu.frameBuffer[fbIndex + x8.mask11] |
            gpu.frameBuffer[fbIndex + (x8 + 1).mask11].shl8 |
            gpu.frameBuffer[fbIndex + (x8 + 2).mask11].shl16;
        x8 += 3;
      }
    } else {
      final fbIndex = 1024 * fbY;
      for (var x = 0; x < width; x++) {
        buffer[index++] = GpuRenderer.c15ToAbgr32[
            gpu.frameBuffer16[fbIndex + (gpu.startDisplayX + x).mask10].mask15];
      }
    }
  }
}

Bus _bus() {
  final bus = Bus();
  bus.timer = TimerController(bus);
  final cpu = R3000(bus);
  bus.cpu = cpu;
  bus.interrupt = InterruptController()..cpu = cpu;
  return bus;
}

Uint8List _save(Gpu gpu) {
  final w = StateWriter('t', 1, 0);
  gpu.saveState(w);
  return w.take();
}

void _load(Gpu gpu, Uint8List state) =>
    gpu.loadState(StateReader(state, 't', 1, 0));

Uint32List _tail(Uint8List state, int words) => Uint32List.sublistView(
    Uint8List.fromList(state.sublist(state.length - words * 4)));

void main() {
  const sizes = [0, 1, 2, 3, 0x40];
  // the same length in 320x480 and 640x240 is on purpose
  for (final seed in List.generate(5, (i) => i)) {
    test('the scanout writes the bytes of the plain buffer, seed $seed', () {
      final random = Random(seed);
      final video = createFieldOutput(fill: 0);
      final video2 = createFieldOutput(fill: 0);
      var gpu = Gpu(_bus(), video: video.producer);
      var gpu2 = Gpu(_bus(), video: video2.producer);
      var ref = _Legacy();
      void both(void Function(Gpu) f) {
        f(gpu);
        f(gpu2);
      }

      // the picture is the raw one in the weave mode, and the state holds the
      // picture; a mode that filters shows other rows, and the raw rows come
      // back when the weave does
      var weave = true;
      for (var step = 0; step < 500; step++) {
        final r = random.nextInt(100);
        if (r < 2) {
          final v = 0x08000000 |
              sizes[random.nextInt(sizes.length)] |
              (random.nextBool() ? 0x24 : 0) |
              (random.nextInt(8) == 0 ? 0x10 : 0);
          both((g) => g.writeGp1(v));
          ref.resize(gpu);
        } else if (r < 4) {
          // between two frames, so that the mode shows at once
          while (gpu.scanline != 0) {
            ref.scanline(gpu);
            gpu.renderScanline();
            gpu2.renderScanline();
          }
          final mode = Deinterlace.values[random.nextInt(3)];
          video.config.mode = mode;
          video2.config.mode = mode;
          weave = mode == Deinterlace.weave;
        } else if (r < 6) {
          final v = (random.nextInt(60) << 10) | random.nextInt(100);
          both((g) => g.writeGp1(0x05000000 | v));
        } else if (r < 7) {
          final v = 16 + random.nextInt(30) | ((200 + random.nextInt(40)) << 10);
          both((g) => g.writeGp1(0x07000000 | v));
        } else if (r < 8) {
          final off = random.nextInt(3) == 0 ? 1 : 0;
          both((g) => g.writeGp1(0x03000000 | off));
        } else if (r < 10) {
          final base = random.nextInt(1024 * 400);
          for (var i = 0; i < 4000; i++) {
            final v = random.nextInt(65536);
            gpu.frameBuffer16[base + i] = v;
            gpu2.frameBuffer16[base + i] = v;
          }
        } else if (r < 12 && weave) {
          // a state goes into the second gpu, which then continues
          final state = _save(gpu);
          expect(_tail(state, ref.buffer.length), ref.buffer);
          _load(gpu2, state);
        } else if (r < 13 && weave) {
          // a state of the second gpu goes into the first one: a load into a
          // running core, in the mode that it has
          final state = _save(gpu2);
          _load(gpu, state);
          ref.buffer = Uint32List.fromList(_tail(state, gpu.width * gpu.height));
        }
        // a few lines of the frame
        for (var i = random.nextInt(40); i > 0; i--) {
          ref.scanline(gpu);
          gpu.renderScanline();
          gpu2.renderScanline();
        }
        if (weave || gpu.height == 240) {
          expect(video.producer.picture!.buffer, ref.buffer,
              reason: 'step $step');
          expect(video2.producer.picture!.buffer, ref.buffer,
              reason: 'step $step');
        }
      }
    });
  }
}
