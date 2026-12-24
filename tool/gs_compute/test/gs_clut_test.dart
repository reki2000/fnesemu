import 'dart:math';

import 'package:fnesemu_core/src/core/ps2/gs/gs.dart';
import 'package:test/test.dart';

import '../../../packages/fnesemu_core/tool/headless/gpu_sink.dart';

void main() {
  final gpu = WgpuComputeSink.open();
  if (gpu == null) {
    test('GS CLUT loads', () {}, skip: 'no adapter');
    return;
  }
  tearDownAll(gpu.device.close);

  test('the compute GS loads the CLUT entries of the software raster', () {
    final random = Random(3);
    final software = Gs();
    for (var i = 0; i < software.mem.words.length; i++) {
      software.mem.words[i] = random.nextInt(1 << 32);
    }
    final compute = Gs()..mem.words.setAll(0, software.mem.words);
    compute.computeSink = gpu;
    addTearDown(() => compute.computeSink = null);

    void write(int register, int value) {
      software.writeRegister(register, value);
      compute.writeRegister(register, value);
    }

    for (final psm in [0x13, 0x14]) {
      for (final cpsm in [0, 1, 2, 0xa]) {
        for (final csm in [0, 1]) {
          for (var trial = 0; trial < 12; trial++) {
            // the last block and the largest TEXCLUT fields wrap the memory
            final last = trial == 0;
            final cbp = last ? 0x3fff : random.nextInt(0x4000);
            final csa = random.nextInt(32);
            write(0x1c, last ? 0x3fffff : random.nextInt(0x400000));
            write(
                0x06,
                psm << 20 |
                    cbp << 37 |
                    cpsm << 51 |
                    csm << 55 |
                    csa << 56 |
                    1 << 61);
            compute.compute!.sync();
            expect(compute.raster.residentClut, software.raster.residentClut,
                reason: 'psm $psm cpsm $cpsm csm $csm cbp $cbp csa $csa');
          }
        }
      }
    }
  });
}
