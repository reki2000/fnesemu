import 'package:fnesemu_core/src/core.dart';
import 'package:fnesemu_core/src/types.dart';
import 'package:test/test.dart';

/// Checks that [Core.runFrame] of a core made by [create] matches
/// instruction stepping of one made by [createReference] across partial
/// frames: the state, the image, the audio and the clocks.
void testFrameRunner(Core Function() create,
    {Core Function()? createReference}) {
  test('frame execution matches instruction stepping across partial frames',
      () {
    final reference = (createReference ?? create)(), batched = create();
    final expectedAudio = <double>[], actualAudio = <double>[];
    reference.onAudio((b) => expectedAudio.addAll(b.buffer));
    batched.onAudio((b) => actualAudio.addAll(b.buffer));
    final frame = reference.scanlinesInFrame;
    for (final count in [0, 1, 17, frame - 18, frame, 3, frame + 5]) {
      var expected = ExecResult(0, false, false);
      var lines = 0;
      while (lines < count) {
        expected = reference.exec(false);
        expect(expected.stopped, isFalse);
        if (expected.scanlineRendered) lines++;
      }
      final actual = batched.runFrame(count);
      expect(actual.stopped, isFalse);
      expect(actual.scanlineRendered, count > 0);
      if (count > 0) expect(actual.elapsedClocks, expected.elapsedClocks);
      expect(batched.dump(), reference.dump());
      expect(batched.imageBuffer().buffer, reference.imageBuffer().buffer);
      expect(actualAudio, expectedAudio);
      for (var i = 0; i < 11; i++) {
        final a = batched.exec(true), b = reference.exec(true);
        expect(a.elapsedClocks, b.elapsedClocks);
        expect(a.scanlineRendered, b.scanlineRendered);
      }
    }
    reference.reset();
    batched.reset();
    var lines = 0;
    while (lines < reference.scanlinesInFrame) {
      if (reference.exec(false).scanlineRendered) lines++;
    }
    batched.runFrame(batched.scanlinesInFrame);
    expect(batched.dump(), reference.dump());
    expect(actualAudio, expectedAudio);
  });
}
