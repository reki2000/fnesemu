import 'dart:typed_data';

import 'package:fnesemu_core/src/core/n64/n64.dart';
import 'package:test/test.dart';

import '../../tool/generate_triangle_fixture.dart';

void main() {
  test('triangle inputs vary sampling and target without changing the picture',
      () {
    Uint32List render(bool sample, int offset) {
      final core = N64();
      addTearDown(core.dispose);
      core.setRom(triangleFixture(3, textured: sample, offset: offset));
      core.reset();
      expect(core.runFrame(core.scanlinesInFrame).stopped, isFalse);
      expect(core.graphics.tasks, 1);
      expect(core.graphics.triangles, 3);
      expect(core.graphics.textureOn, sample);
      expect(core.graphics.colorImage, 0x100000 + offset);
      final image = core.imageBuffer();
      expect((image.width, image.height), (320, 240));
      expect(image.buffer.first, isNot(image.buffer.last));
      return Uint32List.fromList(image.buffer);
    }

    final reference = render(false, 0);
    expect(render(true, 0), reference);
    expect(render(false, 32), reference);
  });
}
