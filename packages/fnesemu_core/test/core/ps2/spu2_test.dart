import 'package:fnesemu_core/src/core/ps2/iop/spu2.dart';
import 'package:fnesemu_core/src/core/ps2/state.dart';
import 'package:test/test.dart';

import '../../support/aggregated_cases.dart';

const _core1 = 0x400;

void _w(Spu2 s, int offset, int value) => s.write(Spu2.base + offset, 2, value);
int _r(Spu2 s, int offset) => s.read(Spu2.base + offset, 2);

/// writes an ADPCM block of 28 samples of [nibble] with [flags] at [at]
void _block(Spu2 s, int at, int flags, int nibble) {
  s.ram[at] = flags << 8; // shift 0, filter 0
  for (var i = 1; i < 8; i++) {
    s.ram[at + i] = nibble * 0x1111;
  }
}

/// routes the voices and AutoDMA of both cores, and core 0 into core 1, as
/// libsd does at its start-up
void _route(Spu2 s) {
  _w(s, 0x198, 0xff0); // core 0 MMIX
  _w(s, _core1 + 0x198, 0xffc); // core 1 MMIX
  _w(s, 0x790, 0x7fff); // core 1 AVOLL
  _w(s, 0x792, 0x7fff); // core 1 AVOLR
}

/// plays voice 0 of core 0 from a looping block at 0x5000 at full volume
/// through both cores
Spu2 _playing(int nibble, {int attr = 0x8000, int non = 0}) {
  final s = Spu2();
  _block(s, 0x5000, 7, nibble); // loop start, end and repeat
  _route(s);
  _w(s, 0x19a, attr);
  _w(s, 0x760, 0x3fff);
  _w(s, 0x762, 0x3fff);
  _w(s, 0x788, 0x3fff);
  _w(s, 0x78a, 0x3fff);
  _w(s, 0x184, non);
  _w(s, 0x188, 1);
  _w(s, 0x190, 1);
  _w(s, 0x000, 0x3fff);
  _w(s, 0x002, 0x3fff);
  _w(s, 0x004, 0x1000);
  _w(s, 0x006, 0x00ff);
  _w(s, 0x008, 0x0000);
  _w(s, 0x1c0, 0);
  _w(s, 0x1c2, 0x5000);
  _w(s, 0x1a0, 1);
  return s;
}

/// Sets a reverb on core 0 that echoes its input 256 samples later: the
/// IIR passes the input to SAME at +0x100 halfwords, and COMB1 reads it
/// back at +0x80 after the buffer address moved by 0x80. ESA is
/// [esa] and the work area ends at 0x1ffff.
void _echo(Spu2 s, {int esa = 0x10000, bool enable = true}) {
  _w(s, 0x18c, 1); // VMIXEL voice 0
  _w(s, 0x194, 1); // VMIXER voice 0
  _w(s, 0x2e0, esa >> 16);
  _w(s, 0x2e2, esa & 0xffff);
  _w(s, 0x33c, 1); // EEA
  _w(s, 0x2ec + 2, 0x100); // SAME L dst
  _w(s, 0x2f0 + 2, 0x200); // SAME R dst
  _w(s, 0x2f4 + 2, 0x80); // COMB1 L src
  _w(s, 0x2f8 + 2, 0x180); // COMB1 R src
  for (final (offset, value) in [
    (0x774, 0x7fff), // IIR
    (0x776, 0x7fff), // COMB1
    (0x784, 0x7fff), // IN_COEF_L
    (0x786, 0x7fff), // IN_COEF_R
    (0x764, 0x7fff), // EVOLL
    (0x766, 0x7fff), // EVOLR
  ]) {
    _w(s, offset, value);
  }
  if (enable) _w(s, 0x19a, s.cores[0].attr | 0x80);
}

/// the left samples of the output buffer from [from] to [to]
List<double> _left(Spu2 s, int from, int to) =>
    [for (var i = from; i < to; i++) s.output[2 * i]];

void main() {
  final agg = AggregatedCases();


  agg.add('the transfer port writes sound memory at TSA', () {
    final s = Spu2();
    _w(s, 0x1a8, 0x1);
    _w(s, 0x1aa, 0x2345);
    _w(s, 0x1ac, 0xabcd);
    _w(s, 0x1ac, 0x1234);
    expect(s.ram[0x12345], 0xabcd);
    expect(s.ram[0x12346], 0x1234);
    expect(_r(s, 0x1aa), 0x2347);
  });

  agg.add('a voice plays a block, sets ENDX and stops without repeat', () {
    final s = Spu2();
    _block(s, 0x5000, 1, 3); // end, no repeat
    _route(s);
    _w(s, 0x760, 0x3fff); // core 0 MVOLL
    _w(s, 0x762, 0x3fff); // core 0 MVOLR
    _w(s, 0x788, 0x3fff); // core 1 MVOLL: core 0 mixes into core 1
    _w(s, 0x78a, 0x3fff); // core 1 MVOLR
    _w(s, 0x188, 1); // VMIXL voice 0
    _w(s, 0x190, 1); // VMIXR voice 0
    _w(s, 0x000, 0x3fff); // VOLL
    _w(s, 0x002, 0x3fff); // VOLR
    _w(s, 0x004, 0x1000); // pitch 1.0
    _w(s, 0x006, 0x00ff); // attack as fast as possible, sustain level max
    _w(s, 0x008, 0x0000);
    _w(s, 0x1c0, 0); // SSA
    _w(s, 0x1c2, 0x5000);
    _w(s, 0x1a0, 1); // KON voice 0
    s.advance(Spu2.clocksPerSample * 10);
    expect(_r(s, 0x00a), greaterThan(0), reason: 'ENVX');
    expect(s.output[2 * 9], greaterThan(0));
    s.advance(Spu2.clocksPerSample * 40);
    expect(_r(s, 0x340) & 1, 1, reason: 'ENDX');
    expect(s.cores[0].voices[0].phase, Spu2Voice.off);
  });

  agg.add('ADPCM residuals 8 to 15 decode as negative values', () {
    for (final (nibble, positive) in [
      (1, true),
      (7, true),
      (8, false),
      (0xf, false),
    ]) {
      final s = Spu2();
      _block(s, 0x5000, 3, nibble); // end and repeat: the block loops
      _route(s);
      _w(s, 0x760, 0x3fff);
      _w(s, 0x762, 0x3fff);
      _w(s, 0x788, 0x3fff);
      _w(s, 0x78a, 0x3fff);
      _w(s, 0x188, 1);
      _w(s, 0x190, 1);
      _w(s, 0x000, 0x3fff);
      _w(s, 0x002, 0x3fff);
      _w(s, 0x004, 0x1000);
      _w(s, 0x006, 0x00ff);
      _w(s, 0x008, 0x0000);
      _w(s, 0x1c0, 0);
      _w(s, 0x1c2, 0x5000);
      _w(s, 0x1a0, 1);
      s.advance(Spu2.clocksPerSample * 10);
      final left = s.output[2 * 9];
      expect(left > 0, positive, reason: 'nibble $nibble gave $left');
    }
  });

  agg.add('a full envelope still follows its registers and the key off', () {
    void run(Spu2 s) => s.advance(Spu2.clocksPerSample * 100);
    const envx = 0x00a;
    final s = _playing(4);
    run(s);
    expect(_r(s, envx), 0x7fff);
    _w(s, 0x008, 0x4000); // sustain: a fast linear decrease
    run(s);
    expect(_r(s, envx), 0);
    _w(s, 0x008, 0x0000);
    run(s);
    expect(_r(s, envx), 0x7fff);
    _w(s, 0x1a4, 1); // key off with a fast linear release
    run(s);
    expect(_r(s, envx), 0);

    // a level from outside rises again
    final level = _playing(4);
    run(level);
    _w(level, envx, 0x1000);
    run(level);
    expect(_r(level, envx), 0x7fff);

    // the end of the sound without repeat
    final end = _playing(4);
    run(end);
    _block(end, 0x5000, 1, 4);
    run(end);
    expect(_r(end, envx), 0);
  });

  agg.add('a voice with NON plays the noise of its core', () {
    // the fastest noise clock: shift 15, step 3
    final s = _playing(0, attr: 0xbf00, non: 1);
    s.advance(Spu2.clocksPerSample * 200);
    final noisy = _left(s, 100, 200);
    expect(noisy.any((x) => x > 0), isTrue);
    expect(noisy.any((x) => x < 0), isTrue);
    expect(_r(s, 0x184), 1);

    final quiet = _playing(0, attr: 0xbf00);
    quiet.advance(Spu2.clocksPerSample * 200);
    expect(_left(quiet, 100, 200).every((x) => x == 0), isTrue);
  });

  agg.add('a slow noise clock holds the noise level longer', () {
    int changes(int attr) {
      final s = _playing(0, attr: attr, non: 1);
      s.advance(Spu2.clocksPerSample * 400);
      final l = _left(s, 100, 400);
      var n = 0;
      for (var i = 1; i < l.length; i++) {
        if (l[i] != l[i - 1]) n++;
      }
      return n;
    }

    // shift 15 changes the level every sample, shift 8 every 128/7 samples
    // or so; the envelope is at its sustain level by then
    expect(changes(0xbf00), greaterThan(changes(0xa300) * 4));
  });

  agg.add('a voice volume sweep rises linearly to its end value', () {
    final s = _playing(1);
    _w(s, 0x000, 0);
    _w(s, 0x000, 0x8000 | 8 << 2); // linear increase, shift 8: 56 a sample
    expect(_r(s, 0x000), 0x8000 | 8 << 2, reason: 'VOLL reads as written');
    expect(_r(s, 0x00c), 0, reason: 'VOLXL starts at the old level');
    s.advance(Spu2.clocksPerSample * 100);
    expect(_r(s, 0x00c), 56 * 100);
    s.advance(Spu2.clocksPerSample * 600);
    expect(_r(s, 0x00c), 0x7fff);
    expect(_r(s, 0x00e), 0x7ffe, reason: 'VOLR stays fixed');
  });

  agg.add('a decreasing voice sweep stops at 0', () {
    for (final exponential in [false, true]) {
      final s = _playing(1);
      _w(s, 0x000, (exponential ? 0xe000 : 0xa000) | 8 << 2);
      s.advance(Spu2.clocksPerSample * 100);
      final mid = _r(s, 0x00c);
      expect(mid, lessThan(0x7ffe));
      expect(mid, greaterThan(0));
      s.advance(Spu2.clocksPerSample * 100000);
      expect(_r(s, 0x00c), 0, reason: 'exponential $exponential');
      expect(s.cores[0].voices[0].left.sweeping, isFalse);
    }
  });

  agg.add('an exponential decrease slows down as the level falls', () {
    final s = _playing(1);
    _w(s, 0x000, 0xe000 | 8 << 2);
    s.advance(Spu2.clocksPerSample * 50);
    final first = 0x7ffe - _r(s, 0x00c);
    final at = _r(s, 0x00c);
    s.advance(Spu2.clocksPerSample * 50);
    final second = at - _r(s, 0x00c);
    expect(second, lessThan(first));
  });

  agg.add('a negative phase increase sweeps to -0x8000', () {
    final s = _playing(1);
    _w(s, 0x000, 0x0000);
    _w(s, 0x000, 0x9000); // linear increase, negative phase, fastest rate
    s.advance(Spu2.clocksPerSample * 10);
    expect(_r(s, 0x00c), 0x8000);
  });

  agg.add('a master volume sweep shows in MVOLX', () {
    final s = Spu2();
    _w(s, 0x788, 0x8000 | 8 << 2); // core 1 MVOLL: linear increase
    _w(s, 0x78a, 0x1000); // core 1 MVOLR: fixed
    expect(_r(s, 0x788), 0x8000 | 8 << 2);
    s.advance(Spu2.clocksPerSample * 10);
    expect(_r(s, 0x798), 560, reason: 'MVOLXL');
    expect(_r(s, 0x79a), 0x2000, reason: 'MVOLXR');
  });

  agg.add('the reverb registers map to the work area and the filter', () {
    final s = Spu2();
    _echo(s, esa: 0x12345);
    final rv = s.cores[0].reverb;
    expect(rv.esa, 0x12345);
    expect(rv.work, 0x12345);
    expect(rv.eea, 0x1ffff);
    expect(rv.addr[2], 0x100);
    expect(rv.addr[4], 0x80);
    expect(rv.coef[0], 0x7fff);
    expect(s.cores[0].evolL, 0x7fff);
    expect(_r(s, 0x2e0), 1);
    expect(_r(s, 0x2e2), 0x2345);
    expect(_r(s, 0x33c), 1);
    expect(_r(s, 0x774), 0x7fff);
  });

  agg.add('a reverb that sleeps in silence sounds as one that runs', () {
    Spu2 start() {
      final s = _playing(3);
      _echo(s, esa: 0x1ff00); // a work area of 256 halfwords
      _w(s, _core1 + 0x19a, 0x8000);
      _w(s, 0x1a4, 1); // key off before the first sample
      return s;
    }

    final sleeping = start(), awake = start();
    var slept = 0;
    for (var step = 0; step < 60; step++) {
      for (final s in [sleeping, awake]) {
        if (step == 40) _w(s, 0x1a0, 1); // key on
        if (step == 44) _w(s, 0x1a4, 1);
        if (step == 30) {
          _w(s, 0x1a8, 1);
          _w(s, 0x1aa, 0xff90);
          _w(s, 0x1ac, 0x4000); // a write to the work area
        }
        s.advance(Spu2.clocksPerSample * 100);
      }
      if (sleeping.cores[0].reverb.asleep(sleeping.cores[1].reverb)) slept++;
      expect(awake.cores[0].reverb.asleep(awake.cores[1].reverb), isFalse);
      expect(sleeping.output, awake.output, reason: 'step $step');
      expect(sleeping.cores[0].reverb.work, awake.cores[0].reverb.work);
      // a loaded state renders again until its work area is known to be 0
      final writer = StateWriter('t', 5, 0);
      awake.saveState(writer);
      awake.loadState(StateReader(writer.take(), 't', 5, 0));
    }
    expect(slept, greaterThan(20));
    expect(slept, lessThan(50));
  });

  agg.add('a reverb does not sleep while its filters still sound', () {
    final s = _playing(3);
    _echo(s, esa: 0x1ff00);
    s.advance(Spu2.clocksPerSample * 700);
    _w(s, 0x2e0, 2); // ESA above EEA
    _w(s, 0x188, 0);
    _w(s, 0x18c, 0); // no input
    expect(s.cores[0].reverb.asleep(s.cores[1].reverb), isFalse);
    // new addresses of one core also wake the other
    final idle = Spu2();
    _echo(idle, esa: 0x1ff00);
    idle.advance(Spu2.clocksPerSample * 700);
    expect(idle.cores[0].reverb.asleep(idle.cores[1].reverb), isTrue);
    _w(idle, _core1 + 0x33c, 2);
    expect(idle.cores[0].reverb.asleep(idle.cores[1].reverb), isFalse);
  });

  agg.add('a voice at volume 0 keeps its position and its pitch modulation',
      () {
    Spu2 start(int volume) {
      final s = _playing(3);
      _block(s, 0x5000, 6, 3);
      _block(s, 0x5008, 3, 5);
      _w(s, 0x000, volume);
      _w(s, 0x002, volume);
      return s;
    }

    final muted = start(0), loud = start(0x3fff);
    for (final s in [muted, loud]) {
      s.advance(Spu2.clocksPerSample * 333);
      _w(s, 0x000, 0x3fff);
      _w(s, 0x002, 0x3fff);
      s.advance(Spu2.clocksPerSample * 200);
    }
    expect(_left(muted, 0, 333), everyElement(0));
    expect(_left(muted, 334, 530), _left(loud, 334, 530));
    expect(_left(muted, 334, 530).toSet().length, greaterThan(1));

    List<double> modulated(int volume) {
      final s = start(volume);
      _w(s, 0x180, 2); // PMON voice 1
      _w(s, 0x188, 2); // only voice 1 is heard
      _w(s, 0x190, 2);
      for (final (offset, value) in [
        (0x010, 0x3fff), (0x012, 0x3fff), (0x014, 0x1000), //
        (0x016, 0x00ff), (0x018, 0), (0x1ce, 0x5000), (0x1a0, 2)
      ]) {
        _w(s, offset, value);
      }
      s.advance(Spu2.clocksPerSample * 500);
      return _left(s, 0, 500);
    }

    expect(modulated(0), modulated(0x3fff));
  });

  agg.add('the reverb echoes a sound after it ends', () {
    List<double> run(bool enable) {
      final s = Spu2();
      _block(s, 0x5000, 1, 3); // ends without repeat
      _route(s);
      _w(s, 0x19a, 0x8000);
      _echo(s, enable: enable);
      _w(s, 0x760, 0x3fff);
      _w(s, 0x762, 0x3fff);
      _w(s, 0x788, 0x3fff);
      _w(s, 0x78a, 0x3fff);
      _w(s, 0x188, 1);
      _w(s, 0x190, 1);
      _w(s, 0x000, 0x3fff);
      _w(s, 0x002, 0x3fff);
      _w(s, 0x004, 0x1000);
      _w(s, 0x006, 0x00ff);
      _w(s, 0x1c2, 0x5000);
      _w(s, 0x1a0, 1);
      s.advance(Spu2.clocksPerSample * 600);
      if (enable) {
        final rv = s.cores[0].reverb;
        expect(rv.work, 0x10000 + 300);
        expect(s.ram.sublist(0x10000, 0x20000).any((x) => x != 0), isTrue);
      }
      return [for (var i = 0; i < 600; i++) s.output[2 * i]];
    }

    final dry = run(false), wet = run(true);
    expect(dry.sublist(100).every((x) => x == 0), isTrue);
    expect(wet.sublist(100, 240).every((x) => x == 0), isTrue);
    expect(wet.sublist(240, 400).any((x) => x > 0), isTrue);
  });

  agg.add('the reverb buffer address wraps from EEA to ESA', () {
    final s = Spu2();
    _echo(s, esa: 0x1ff00);
    final rv = s.cores[0].reverb;
    s.ram[0x1ff00 - 1] = 0x1234;
    s.advance(Spu2.clocksPerSample * 2 * 0x180);
    expect(rv.work, 0x1ff80);
    expect(s.ram[0x1ff00 - 1], 0x1234);
    expect(s.ram[0x20000], 0);
  });

  agg.add('MMIX switches route the voices and the core input', () {
    double level(void Function(Spu2) setup) {
      final s = _playing(1);
      setup(s);
      s.advance(Spu2.clocksPerSample * 100);
      return s.output[2 * 99];
    }

    final full = level((_) {});
    expect(full, greaterThan(0));
    // core 0 without its voice dry switches
    expect(level((s) => _w(s, 0x198, 0x3f0)), 0);
    // core 1 without the core input dry switches
    expect(level((s) => _w(s, _core1 + 0x198, 0xff0)), 0);
    // the input volume of core 1 scales the output of core 0
    expect(level((s) => _w(s, 0x790, 0x4000)), closeTo(full / 2, 0.001));
    // the right side follows its own switch
    final s = _playing(1);
    _w(s, 0x198, 0x7f0); // MSNDL off
    s.advance(Spu2.clocksPerSample * 100);
    expect(s.output[2 * 99], 0);
    expect(s.output[2 * 99 + 1], greaterThan(0));
  });

  agg.add('MMIX switches route the AutoDMA input', () {
    double level(int mmix) {
      final s = Spu2();
      _route(s);
      _w(s, _core1 + 0x198, mmix);
      _w(s, 0x788, 0x3fff);
      _w(s, 0x78a, 0x3fff);
      _w(s, _core1 + 0x1b0, 2);
      s.admaBlock(1, List.filled(512, 0x1000));
      s.advance(Spu2.clocksPerSample * 10);
      return s.output[2 * 9];
    }

    expect(level(0xffc), greaterThan(0));
    expect(level(0xf3c), 0);
  });

  agg.add('the AutoDMA input feeds the reverb through MMIX', () {
    double tail(int mmix) {
      final s = Spu2();
      _route(s);
      _w(s, 0x198, mmix);
      _echo(s);
      _w(s, 0x760, 0x3fff);
      _w(s, 0x762, 0x3fff);
      _w(s, 0x788, 0x3fff);
      _w(s, 0x78a, 0x3fff);
      _w(s, 0x1b0, 1);
      s.admaBlock(0, List.filled(512, 0x1000));
      s.advance(Spu2.clocksPerSample * 10);
      _w(s, 0x1b0, 0); // the input stops; only the echo goes on
      s.advance(Spu2.clocksPerSample * 290);
      return s.output[2 * 299];
    }

    expect(tail(0xff0), greaterThan(0));
    expect(tail(0xfc0), 0, reason: 'MINEL and MINER clear');
  });

  agg.add('a saved state resumes noise, sweeps and the reverb', () {
    Spu2 start() {
      final s = _playing(2, attr: 0xbf00, non: 2);
      _echo(s);
      _w(s, 0x184, 0); // voice 0 plays ADPCM
      _w(s, 0x000, 0);
      _w(s, 0x000, 0x8000 | 0x30); // a slow linear increase
      _w(s, 0x760, 0x8000 | 0x30);
      // voice 1 plays the noise
      _w(s, 0x184, 2);
      _w(s, 0x188, 3);
      _w(s, 0x190, 3);
      _w(s, 0x18c, 3);
      _w(s, 0x194, 3);
      _w(s, 0x010, 0x1000);
      _w(s, 0x012, 0x1000);
      _w(s, 0x014, 0x1000);
      _w(s, 0x016, 0x00ff);
      _w(s, 0x1c4, 0);
      _w(s, 0x1c6, 0x5000);
      _w(s, 0x1a0, 2);
      return s;
    }

    final a = start();
    a.advance(Spu2.clocksPerSample * 333);
    final w = StateWriter('ps2', 5, 0);
    a.saveState(w);
    final b = Spu2();
    b.loadState(StateReader(w.take(), 'ps2', 5, 0));
    a.advance(Spu2.clocksPerSample * 500);
    b.advance(Spu2.clocksPerSample * 500);
    expect(b.output, a.output);
    expect(a.output.any((x) => x != 0), isTrue);
  });

  agg.add('a voice read at the interrupt address raises the interrupt', () {
    final s = Spu2();
    var raised = 0;
    s.onInterrupt = () => raised++;
    _block(s, 0x6000, 3, 1);
    _w(s, _core1 + 0x19c, 0);
    _w(s, _core1 + 0x19e, 0x6004);
    _w(s, _core1 + 0x19a, 0x8040); // interrupt enable
    _w(s, 0x1c2, 0x6000);
    _w(s, 0x004, 0x1000);
    _w(s, 0x1a0, 1);
    s.advance(Spu2.clocksPerSample);
    expect(raised, 1);
    expect(_r(s, 0x7c2), 8);
    _w(s, _core1 + 0x19a, 0x8000);
    expect(_r(s, 0x7c2), 0);
  });

  agg.add('AutoDMA takes a block for every 256 samples played', () {
    final s = Spu2();
    _w(s, 0x1b0, 1);
    expect(s.autoDma(0), isTrue);
    s.admaBlock(0, List.filled(512, 0x100));
    s.admaBlock(0, List.filled(512, 0x200));
    expect(s.admaWants(0), isFalse);
    s.advance(Spu2.clocksPerSample * 256);
    expect(s.admaWants(0), isTrue);
    expect(s.ram[0x2000], 0x100);
    expect(s.ram[0x2300], 0x200);
  });

  agg.run();
}
