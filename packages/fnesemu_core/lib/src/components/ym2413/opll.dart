import 'dart:math';
import 'dart:typed_data';

import '../../util/state.dart';

/// The chips built around an OPLL.
enum OpllVariant {
  /// YM2413: 9 melody channels, or 6 and 5 rhythm sounds
  ym2413,

  /// Konami VRC7: 6 melody channels with its own built-in instruments and
  /// no rhythm sounds
  vrc7,
}

/// The FM synthesis of the YM2413 (OPLL) family: 2-operator channels that
/// play built-in instruments or one user instrument.
///
/// The operators work in the log domain: a quarter sine table of -log2
/// values and an exponent table, with attenuations in EG units of 0.375dB
/// (16 units are 6dB, a factor of 2). The chip makes a sample every 72 input
/// clocks. Every table is computed once; a sample uses integer arithmetic
/// only. Register layout, multiples, key scale levels and LFO rates follow
/// the YM2413 datasheet and its application manual and the VRC7 audio page
/// of the nesdev wiki.
final class Opll {
  final OpllVariant variant;

  /// the input clocks of the chip per output sample of [renderTo]
  final int clocksPerSample;

  Opll(this.variant, {required this.clocksPerSample})
      : _channels = List.generate(
            variant == OpllVariant.vrc7 ? 6 : 9, (_) => _Channel()),
        _patches = [
          _Patch(Uint8List(8)),
          for (final r in variant == OpllVariant.vrc7 ? _vrc7Rom : _ym2413Rom)
            _Patch(r),
        ],
        _gain = variant == OpllVariant.vrc7
            // a VRC7 channel at full volume is about as loud as an APU
            // square wave
            ? 0.25 / 4096
            : 1 / (4096 * 9) {
    for (var n = 0; n < _channels.length; n++) {
      _update(n);
    }
  }

  final List<_Channel> _channels;

  // the user instrument and the built-in instruments 1-15, then the rhythm
  // instruments of the YM2413: bass drum, high hat/snare drum and tom-tom/
  // top cymbal
  final List<_Patch> _patches;

  // the output for the sum of the operator outputs
  final double _gain;

  bool get _hasRhythm => variant == OpllVariant.ym2413;

  // the tables, read through fields in the sample loop
  final _logSinTable = _logSin;
  final _expTable = _exp;
  final _amTable = _am;
  final _pmTable = _pm;

  // the user instrument registers 0-7
  final _user = Uint8List(8);

  int _address = 0;

  // the rhythm register 0x0e
  int _rhythmRegister = 0;

  /// silences the output while the chip keeps running (VRC7 $E000 bit 6)
  bool muted = false;

  int _amCounter = 0;
  int _pmCounter = 0;
  int _noise = 1;

  // the input clocks left before the next chip sample
  int _clocks = 0;

  // the last chip sample, with the output gain
  double _last = 0;

  bool get _rhythm => _hasRhythm && _rhythmRegister & 0x20 != 0;

  /// Clears the registers and the sound.
  void reset() {
    _user.fillRange(0, 8, 0);
    _patches[0].set(_user);
    _address = 0;
    _rhythmRegister = 0;
    _amCounter = _pmCounter = 0;
    _noise = 1;
    _clocks = 0;
    _last = 0;
    for (final c in _channels) {
      c.reset();
    }
    for (var n = 0; n < _channels.length; n++) {
      _update(n);
    }
  }

  /// Ends every sound and keeps the registers.
  void silence() {
    for (final c in _channels) {
      c.key = false;
      c.mod.state = _EgState.finished;
      c.car.state = _EgState.finished;
    }
  }

  /// Saves the user instrument, the registers, the LFO counters and every
  /// channel; the built-in instruments are constant.
  void saveState(StateWriter w) {
    w.section(variant == OpllVariant.vrc7 ? 'vrc7-apu' : 'opll');
    w.bytes(_user);
    w.ints([_address, _amCounter, _pmCounter, _clocks]);
    w.boolean(muted);
    w.float64(_last);
    for (final c in _channels) {
      c.saveState(w);
    }
    if (_hasRhythm) w.ints([_rhythmRegister, _noise]);
  }

  /// Restores the state written by [saveState].
  void loadState(StateReader s) {
    s.section(variant == OpllVariant.vrc7 ? 'vrc7-apu' : 'opll');
    s.bytesInto(_user);
    _patches[0].set(_user);
    final v = s.ints();
    if (v.length != 4) throw const StateMismatch('opll state layout');
    _address = v[0];
    _amCounter = v[1];
    _pmCounter = v[2];
    _clocks = v[3];
    muted = s.boolean();
    _last = s.float64();
    for (final c in _channels) {
      c.loadState(s);
    }
    if (_hasRhythm) {
      final r = s.ints();
      if (r.length != 2) throw const StateMismatch('opll rhythm layout');
      _rhythmRegister = r[0];
      _noise = r[1];
    }
    if (_amCounter < 0 ||
        _amCounter >= _amPeriod ||
        _pmCounter < 0 ||
        _pmCounter >= _pmPeriod) {
      throw const StateMismatch('opll lfo');
    }
    for (var n = 0; n < _channels.length; n++) {
      _update(n);
    }
  }

  void writeAddress(int value) => _address = value & 0xff;

  void writeData(int value) {
    final reg = _address;
    value &= 0xff;

    if (reg < 0x08) {
      _user[reg] = value;
      _patches[0].set(_user);
      for (var n = 0; n < _channels.length; n++) {
        if (_channels[n].inst == 0) _update(n);
      }
      return;
    }

    if (reg == 0x0e) {
      if (_hasRhythm) _writeRhythm(value);
      return;
    }

    final n = reg & 0x0f;
    if (n >= _channels.length) return;
    final c = _channels[n];

    switch (reg & 0xf0) {
      case 0x10:
        c.fnum = c.fnum & 0x100 | value;
      case 0x20:
        c.fnum = (value & 1) << 8 | c.fnum & 0xff;
        c.block = value >> 1 & 7;
        c.susOn = value & 0x20 != 0;
        final key = value & 0x10 != 0;
        if (key && !c.key) {
          final p = _patchOf(n);
          c.mod.keyOn(p.mod);
          c.car.keyOn(p.car);
        } else if (!key && c.key) {
          c.car.keyOff();
        }
        c.key = key;
      case 0x30:
        c.inst = value >> 4;
        c.vol = value & 15;
      default:
        return;
    }
    _update(n);
  }

  // the rhythm keys: bass drum (bit 4), snare drum (3), tom-tom (2), top
  // cymbal (1) and high hat (0)
  void _writeRhythm(int value) {
    final old = _rhythmRegister;
    _rhythmRegister = value & 0x3f;
    if ((old ^ value) & 0x20 != 0) {
      for (var n = 6; n < 9; n++) {
        _update(n);
      }
    }
    void key(_Slot slot, _OpParam p, int bit) {
      final on = value >> bit & 1 != 0, was = old >> bit & 1 != 0;
      if (on && !was) slot.keyOn(p);
      if (!on && was) slot.keyOff();
    }

    final bd = _patches[16], hhSd = _patches[17], tomCym = _patches[18];
    key(_channels[6].mod, bd.mod, 4);
    key(_channels[6].car, bd.car, 4);
    key(_channels[7].car, hhSd.car, 3);
    key(_channels[8].mod, tomCym.mod, 2);
    key(_channels[8].car, tomCym.car, 1);
    key(_channels[7].mod, hhSd.mod, 0);
  }

  _Patch _patchOf(int n) =>
      n >= 6 && _rhythm ? _patches[10 + n] : _patches[_channels[n].inst];

  // Computes the values of channel [n] that change only with its registers
  // or its instrument.
  void _update(int n) {
    final c = _channels[n];
    final p = _patchOf(n);
    c.patch = p;
    final ks = c.block << 1 | c.fnum >> 8;
    c.modRks = p.mod.ksr ? ks : ks >> 2;
    c.carRks = p.car.ksr ? ks : ks >> 2;
    c.modInc = (c.fnum * _mul2[p.mod.mul] << c.block) >> 1;
    c.carInc = (c.fnum * _mul2[p.car.mul] << c.block) >> 1;
    // the high hat and the tom-tom take the upper volume nibble
    final modLevel = n >= 7 && _rhythm ? c.inst * 8 : p.mod.tl * 2;
    c.modAtt = modLevel + _ksl(p.mod.ksl, c.fnum, c.block);
    c.carAtt = c.vol * 8 + _ksl(p.car.ksl, c.fnum, c.block);
  }

  /// Renders [samples] samples into [out] from [offset].
  void renderTo(Float32List out, int offset, int samples) {
    final step = clocksPerSample;
    var clocks = _clocks;
    var last = _last;
    for (var i = 0; i < samples; i++) {
      clocks -= step;
      while (clocks < 0) {
        last = _sample() * _gain;
        clocks += 72;
      }
      out[offset + i] = muted ? 0 : last;
    }
    _clocks = clocks;
    _last = last;
  }

  // one sample of the chip
  int _sample() {
    var amCounter = _amCounter + 1;
    if (amCounter == _amPeriod) amCounter = 0;
    _amCounter = amCounter;
    final pmCounter = (_pmCounter + 1) & (_pmPeriod - 1);
    _pmCounter = pmCounter;
    final am = _amTable[amCounter];
    final pm = _pmTable[pmCounter];

    final rhythm = _rhythm;
    final channels = _channels;
    final count = rhythm ? 6 : channels.length;
    var sum = 0;
    for (var n = 0; n < count; n++) {
      sum += _melody(channels[n], am, pm);
    }
    if (rhythm) {
      final noise = _noise;
      _noise = noise >> 1 | ((noise ^ noise >> 14) & 1) << 22;
      sum += _rhythmSounds(am, pm, noise & 1 != 0 ? 1 : -1) * 2;
    }
    return sum;
  }

  @pragma('vm:prefer-inline')
  static int _withPm(int inc, bool on, int pm) =>
      on ? inc + (inc * pm >> 16) : inc;

  int _melody(_Channel c, int am, int pm) {
    final p = c.patch;

    final mp = p.mod;
    final modEg = c.mod.calcEg(mp, c.modRks, false);
    c.mod.phase = (c.mod.phase + _withPm(c.modInc, mp.pm, pm)) & 0x7ffff;
    var modOut = 0;
    if (modEg < _egMute) {
      final fb = p.fb == 0 ? 0 : (c.fb1 + c.fb2) >> (9 - p.fb);
      final att = modEg + c.modAtt + (mp.am ? am : 0);
      modOut = _wave((c.mod.phase >> 9) + fb, att, mp.rectify);
    }
    c.fb2 = c.fb1;
    c.fb1 = modOut;

    final cp = p.car;
    final carEg = c.car.calcEg(cp, c.carRks, c.susOn);
    c.car.phase = (c.car.phase + _withPm(c.carInc, cp.pm, pm)) & 0x7ffff;
    var out = 0;
    if (carEg < _egMute) {
      final att = carEg + c.carAtt + (cp.am ? am : 0);
      out = _wave((c.car.phase >> 9) + modOut, att, cp.rectify);
    }
    c.output = out;
    return out;
  }

  // The rhythm sounds on the channels 6-8. The high hat, the snare drum and
  // the top cymbal mix a square wave of their phase with the noise; the
  // datasheet does not describe how the chip builds them.
  int _rhythmSounds(int am, int pm, int noise) {
    final c6 = _channels[6], c7 = _channels[7], c8 = _channels[8];
    final hhSd = c7.patch, tomCym = c8.patch;
    var sum = _melody(c6, am, pm);
    sum += _noiseSlot(c7.mod, hhSd.mod, c7.modRks, c7.modInc, c7.modAtt,
        c7.susOn, am, pm, noise, 3);
    sum += _noiseSlot(c7.car, hhSd.car, c7.carRks, c7.carInc, c7.carAtt,
        c7.susOn, am, pm, noise, 2);
    sum += _toneSlot(
        c8.mod, tomCym.mod, c8.modRks, c8.modInc, c8.modAtt, c8.susOn, am, pm);
    sum += _noiseSlot(c8.car, tomCym.car, c8.carRks, c8.carInc, c8.carAtt,
        c8.susOn, am, pm, noise, 1);
    return sum;
  }

  // a single operator sound without modulation
  int _toneSlot(_Slot s, _OpParam p, int rks, int inc, int att, bool susOn,
      int am, int pm) {
    final eg = s.calcEg(p, rks, susOn);
    s.phase = (s.phase + _withPm(inc, p.pm, pm)) & 0x7ffff;
    if (eg >= _egMute) return 0;
    return _wave(s.phase >> 9, eg + att + (p.am ? am : 0), p.rectify);
  }

  // a square wave of the phase mixed with the noise: [tone] quarters of the
  // square and the rest of the noise
  int _noiseSlot(_Slot s, _OpParam p, int rks, int inc, int att, bool susOn,
      int am, int pm, int noise, int tone) {
    final eg = s.calcEg(p, rks, susOn);
    s.phase = (s.phase + _withPm(inc, p.pm, pm)) & 0x7ffff;
    if (eg >= _egMute) return 0;
    final level = (eg + att + (p.am ? am : 0)) * 16;
    final shift = level >> 8;
    if (shift >= 13) return 0;
    final amplitude = _expTable[level & 0xff] >> shift;
    final square = s.phase & 0x40000 != 0 ? -1 : 1;
    return amplitude * (square * tone + noise * (4 - tone)) >> 2;
  }

  // the output of an operator in -4096..4096 at the wave [index] (10 bits)
  // and the attenuation [att] in EG units
  @pragma('vm:prefer-inline')
  int _wave(int index, int att, bool rectify) {
    final i = index & 0x3ff;
    final negative = i & 0x200 != 0;
    if (negative && rectify) return 0;
    final q = i & 0x100 != 0 ? 0xff - (i & 0xff) : i & 0xff;
    final level = _logSinTable[q] + att * 16;
    final shift = level >> 8;
    if (shift >= 13) return 0;
    final out = _expTable[level & 0xff] >> shift;
    return negative ? -out : out;
  }

  static int _ksl(int ksl, int fnum, int block) {
    if (ksl == 0) return 0;
    final base = _kslBase[fnum >> 5] - 16 * (7 - block);
    if (base <= 0) return 0;
    return base >> (3 - ksl);
  }

  String dump() => _channels
      .map((c) => "${c.inst.toRadixString(16)}${c.key ? '*' : '-'}"
          "${c.block}:${c.fnum.toRadixString(16).padLeft(3, '0')}"
          "v${c.vol.toRadixString(16)}${c.car.state.name[0]}")
      .join(" ");

  // the built-in instruments of the YM2413 1-15 and its rhythm instruments,
  // in the layout of the user instrument registers 0-7: the values measured
  // by a public YM2413 reverse engineering project (ym2413-instr.ods)
  static final _ym2413Rom = _parse(const [
    '61 61 1e 17 f0 7f 00 17', // violin
    '13 41 16 0e fd f4 23 23', // guitar
    '03 01 9a 04 f3 f3 13 f3', // piano
    '11 61 0e 07 fa 64 70 17', // flute
    '22 21 1e 06 f0 76 00 28', // clarinet
    '21 22 16 05 f0 71 00 18', // oboe
    '21 61 1d 07 82 80 17 17', // trumpet
    '23 21 2d 16 90 90 00 07', // organ
    '21 21 1b 06 64 65 10 17', // horn
    '21 21 0b 1a 85 a0 70 07', // synthesizer
    '23 01 83 10 ff b4 10 f4', // harpsichord
    '97 c1 20 07 ff f4 22 22', // vibraphone
    '61 00 0c 05 c2 f6 40 44', // synthesizer bass
    '01 01 56 03 94 c2 03 12', // acoustic bass
    '21 01 89 03 f1 e4 f0 23', // electric guitar
    '07 21 14 00 ee f8 ff f8', // bass drum
    '01 31 00 00 f8 f7 f8 f7', // high hat, snare drum
    '25 11 00 00 f8 fa f8 55', // tom-tom, top cymbal
  ]);

  // the built-in instruments of the VRC7 1-15: the instrument ROM of the
  // chip as the nesdev wiki VRC7 audio page publishes it from die analysis
  static final _vrc7Rom = _parse(const [
    '03 21 05 06 e8 81 42 27', // buzzy bell
    '13 41 14 0d d8 f6 23 12', // guitar
    '11 11 08 08 fa b2 20 12', // wurly
    '31 61 0c 07 a8 64 61 27', // flute
    '32 21 1e 06 e1 76 01 28', // clarinet
    '02 01 06 00 a3 e2 f4 f4', // synth
    '21 61 1d 07 82 81 11 07', // trumpet
    '23 21 22 17 a2 72 01 17', // organ
    '35 11 25 00 40 73 72 01', // bells
    'b5 01 0f 0f a8 a5 51 02', // vibes
    '17 c1 24 07 f8 f8 22 12', // vibraphone
    '71 23 11 06 65 74 18 16', // tutti
    '01 02 d3 05 c9 95 03 02', // fretless
    '61 63 0c 00 94 c0 33 f6', // synth bass
    '21 72 0d 00 c1 d5 56 06', // sweep
  ]);

  static List<Uint8List> _parse(List<String> rows) => [
        for (final row in rows)
          Uint8List.fromList(
              [for (final b in row.split(' ')) int.parse(b, radix: 16)]),
      ];
}

// the multiple x2 (0 means 0.5)
const _mul2 = [1, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 20, 24, 24, 30, 30];

// the key scale level at 6dB/octave in EG units for the upper 4 bits of the
// F-number at block 7
const _kslBase = [
  0, 48, 64, 74, 80, 86, 90, 94, 96, 100, 102, 104, 106, 108, 110, 112 //
];

// a quarter wave of -log2(sin) * 256
final _logSin = Int32List.fromList(List.generate(
    256, (i) => (-log(sin((i + 0.5) * pi / 512)) / ln2 * 256).round()));

// 2^(-i/256) * 4096
final _exp = Int32List.fromList(
    List.generate(256, (i) => (pow(2, -i / 256) * 4096).round()));

const _egBits = 7;
const _egDpBits = 22;
const _egDpShift = _egDpBits - _egBits;
const _egDpMax = 1 << _egDpBits;
const _egMute = 1 << _egBits;

// the exponential attack curve: phase 0-127 to attenuation 127-0
final _attackCurve = Int32List.fromList(List.generate(
    _egMute,
    (i) => i == 0
        ? _egMute - 1
        : max(0, (_egMute - 1 - _egMute * log(i) / log(_egMute)).round())));

// the LFOs in chip samples (49716Hz): AM 3.625Hz with a 4.875dB depth, PM
// 6.07Hz with a 13.75 cent depth
const _amPeriod = 13716;
const _amDepth = 13; // EG units
const _pmPeriod = 8192;
const _pmDepth = 0.00797;

// the AM attenuation in EG units, a triangle over the period
final _am = Uint8List.fromList(List.generate(_amPeriod, (i) {
  final triangle = i < _amPeriod ~/ 2 ? i : _amPeriod - i;
  return triangle * _amDepth * 2 ~/ _amPeriod;
}));

// the PM factor - 1 in 1/65536 units, a sine over the period
final _pm = Int32List.fromList(List.generate(_pmPeriod,
    (i) => (sin(2 * pi * i / _pmPeriod) * _pmDepth * 65536).round()));

final class _OpParam {
  bool am = false;
  bool pm = false;
  bool egSustained = false;
  bool ksr = false;
  int mul = 0;
  int ksl = 0;
  int tl = 0; // modulator only
  bool rectify = false;
  int ar = 0;
  int dr = 0;
  int sl = 0;
  int rr = 0;
}

final class _Patch {
  final mod = _OpParam();
  final car = _OpParam();
  int fb = 0;

  _Patch(List<int> r) {
    set(r);
  }

  void set(List<int> r) {
    for (final (op, i) in [(mod, 0), (car, 1)]) {
      op.am = r[i] & 0x80 != 0;
      op.pm = r[i] & 0x40 != 0;
      op.egSustained = r[i] & 0x20 != 0;
      op.ksr = r[i] & 0x10 != 0;
      op.mul = r[i] & 15;
      op.ksl = r[2 + i] >> 6;
      op.ar = r[4 + i] >> 4;
      op.dr = r[4 + i] & 15;
      op.sl = r[6 + i] >> 4;
      op.rr = r[6 + i] & 15;
    }
    mod.tl = r[2] & 0x3f;
    car.rectify = r[3] & 0x10 != 0;
    mod.rectify = r[3] & 0x08 != 0;
    fb = r[3] & 7;
  }
}

// the instrument of a channel before its first update
final _noPatch = _Patch(const [0, 0, 0, 0, 0, 0, 0, 0]);

enum _EgState { attack, decay, sustainHold, sustain, release, finished }

final class _Slot {
  int phase = 0; // 19 bits, the upper 10 bits are the wave index
  _EgState state = _EgState.finished;
  int egPhase = _egDpMax;

  void reset() {
    phase = 0;
    state = _EgState.finished;
    egPhase = _egDpMax;
  }

  void saveState(StateWriter w) {
    w.ints([phase, state.index, egPhase]);
  }

  void loadState(StateReader s) {
    final v = s.ints();
    if (v.length != 3 || v[1] < 0 || v[1] >= _EgState.values.length) {
      throw const StateMismatch('opll slot state layout');
    }
    phase = v[0];
    state = _EgState.values[v[1]];
    egPhase = v[2];
  }

  void keyOn(_OpParam p) {
    phase = 0;
    egPhase = 0;
    state = p.ar == 15 ? _EgState.decay : _EgState.attack;
  }

  void keyOff() {
    if (state != _EgState.finished) {
      if (state == _EgState.attack) {
        egPhase = _attackCurve[egPhase >> _egDpShift] << _egDpShift;
      }
      state = _EgState.release;
    }
  }

  static int _decayInc(int rate, int rks) {
    if (rate == 0) return 0;
    final rm = min(15, rate + (rks >> 2));
    return ((rks & 3) + 4) << (rm - 1);
  }

  static int _attackInc(int rate, int rks) {
    if (rate == 0) return 0;
    final rm = min(15, rate + (rks >> 2));
    return (3 * ((rks & 3) + 4)) << (rm + 1);
  }

  /// advances the envelope and returns its attenuation in EG units
  int calcEg(_OpParam p, int rks, bool susOn) {
    switch (state) {
      case _EgState.attack:
        egPhase += _attackInc(p.ar, rks);
        if (egPhase >= _egDpMax) {
          egPhase = 0;
          state = _EgState.decay;
        } else {
          return _attackCurve[egPhase >> _egDpShift];
        }
      case _EgState.decay:
        egPhase += _decayInc(p.dr, rks);
        final sl = (p.sl * 8) << _egDpShift; // 3dB steps
        if (egPhase >= sl) {
          egPhase = sl;
          state = p.egSustained ? _EgState.sustainHold : _EgState.sustain;
        }
      case _EgState.sustainHold:
        break;
      case _EgState.sustain:
        egPhase += _decayInc(p.rr, rks);
      case _EgState.release:
        final rate = susOn ? 5 : (p.egSustained ? p.rr : 7);
        egPhase += _decayInc(rate, rks);
      case _EgState.finished:
        return _egMute;
    }

    if (egPhase >= _egDpMax) {
      egPhase = _egDpMax;
      state = _EgState.finished;
      return _egMute;
    }
    return egPhase >> _egDpShift;
  }
}

final class _Channel {
  int fnum = 0; // 9 bits
  int block = 0; // 3 bits
  bool key = false;
  bool susOn = false;
  int inst = 0;
  int vol = 0;

  final mod = _Slot();
  final car = _Slot();

  // the last two modulator outputs for the feedback
  int fb1 = 0;
  int fb2 = 0;

  int output = 0;

  // the values computed from the registers and the instrument
  _Patch patch = _noPatch;
  int modRks = 0, carRks = 0;
  int modInc = 0, carInc = 0;
  int modAtt = 0, carAtt = 0;

  void reset() {
    fnum = block = inst = vol = fb1 = fb2 = output = 0;
    key = susOn = false;
    mod.reset();
    car.reset();
  }

  void saveState(StateWriter w) {
    w.ints([fnum, block, inst, vol, fb1, fb2, output]);
    w.boolean(key);
    w.boolean(susOn);
    mod.saveState(w);
    car.saveState(w);
  }

  void loadState(StateReader s) {
    final v = s.ints();
    if (v.length != 7) throw const StateMismatch('opll channel state layout');
    fnum = v[0] & 0x1ff;
    block = v[1] & 7;
    inst = v[2] & 15;
    vol = v[3] & 15;
    fb1 = v[4];
    fb2 = v[5];
    output = v[6];
    key = s.boolean();
    susOn = s.boolean();
    mod.loadState(s);
    car.loadState(s);
  }
}
