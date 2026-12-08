import 'package:fnesemu_core/src/core/ps/bus.dart';
import 'package:fnesemu_core/src/core/ps/gpu/gpu.dart';
import 'package:test/test.dart';

import '../../../support/aggregated_cases.dart';

void main() {
  final agg = AggregatedCases();


  for (final mode in [0, 1, 2, 3, 0x40]) {
    for (final interlaced in [false, true]) {
      agg.add('display mode $mode keeps 4:3 aspect (480i: $interlaced)', () {
        final gpu = Gpu(Bus());
        gpu.writeGp1(0x08000000 | mode | (interlaced ? 0x24 : 0));
        final image = gpu.imageBuffer;
        expect(image.width, mode == 0x40 ? 368 : [256, 320, 512, 640][mode]);
        expect(image.height, interlaced ? 480 : 240);
        expect(image.buffer.length, image.width * image.height);
        expect(image.displayWidth / (image.displayHeight ?? image.height),
            closeTo(4 / 3, 1e-10));
      });
    }
  }


  agg.run();
}
