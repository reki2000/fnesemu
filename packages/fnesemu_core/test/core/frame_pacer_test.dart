import 'package:fnesemu_core/src/internal/frame_pacer.dart';
import 'package:test/test.dart';

void main() {
  test('fractional microseconds accumulate without long-term drift', () {
    final pacer = FramePacer();
    const clocksPerFrame = 70224, clockHz = 4194304;
    for (var frame = 1; frame <= 10000; frame++) {
      expect(
          pacer.advance(
              clocksPerFrame: clocksPerFrame,
              clockHz: clockHz,
              minimumDeadlineUs: 0),
          frame * clocksPerFrame * 1000000 ~/ clockHz);
    }
  });

  group('a stall', () {
    // 1000 clocks at 60 kHz: a frame of 16666 us, with the fraction kept
    int advance(FramePacer pacer, int nowUs) => pacer.advance(
        clocksPerFrame: 1000, clockHz: 60000, minimumDeadlineUs: nowUs);

    test('shorter than the lag keeps the deadlines, which catch up', () {
      final pacer = FramePacer(maxLagUs: 50000);
      expect(advance(pacer, 0), 16666);
      // the second frame ends 40 ms late: its deadline has passed but is kept
      expect(advance(pacer, 73333), 33333);
      // the next frames run at once until the deadlines pass the time again
      expect(advance(pacer, 74000), 50000);
      expect(advance(pacer, 75000), 66666);
      expect(advance(pacer, 76000), 83333);
    });

    test('longer than the lag drops the time behind', () {
      final pacer = FramePacer(maxLagUs: 50000);
      expect(advance(pacer, 0), 16666);
      expect(advance(pacer, 100000), 100000);
      expect(advance(pacer, 101000), 116666);
    });

    test('without a lag drops any time behind', () {
      final pacer = FramePacer();
      expect(advance(pacer, 0), 16666);
      expect(advance(pacer, 34000), 34000);
    });
  });
}
