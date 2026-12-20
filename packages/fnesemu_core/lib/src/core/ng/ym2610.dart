import 'dart:math';
import 'dart:typed_data';

import '../../util/state.dart';

/// YM2610 (OPNB) sound chip.
///
/// Combines:
///   - 4 four-operator FM channels (port A: ch 0,1; port B: ch 2,3)
///   - 3 SSG tone channels + noise + envelope (AY-3-8910 / YM2149 compatible)
///   - 6 ADPCM-A channels at fixed ~18.518 kHz
///   - 1 ADPCM-B (Delta-T) channel at variable delta-N rate
///   - Timers A and B generating the Z80 maskable IRQ line
class Ym2610 {
  static const clockHz = 8000000;
  // Native FM output rate: 8,000,000 / 144 = 55,555.56 Hz.
  static const sampleHz = 55556;
  static const _fmClocksPerSample = 144;

  // YM2610 ADPCM-A 49-entry step size table (12-bit signed output).
  static const _adpcmASteps = <int>[
    16, 17, 19, 21, 23, 25, 28,
    31, 34, 37, 41, 45, 50, 55,
    60, 66, 73, 80, 88, 97, 107,
    118, 130, 143, 157, 173, 190, 209,
    230, 253, 279, 307, 337, 371, 408,
    449, 494, 544, 598, 658, 724, 796,
    876, 963, 1060, 1166, 1282, 1411, 1552,
  ];
  static const _adpcmAStepDelta = <int>[-1, -1, -1, -1, 2, 5, 7, 9];

  // YM2610 ADPCM-B (Delta-T) step multiplier table (scaled by /64).
  static const _adpcmBStepMul = <int>[57, 57, 57, 57, 77, 102, 128, 153];

  // OPN log-level to linear gain table for SSG 4-bit volumes (0..15).
  static final _ssgVolTable = Float64List.fromList([
    0.0,
    0.0078,
    0.0110,
    0.0156,
    0.0221,
    0.0312,
    0.0442,
    0.0625,
    0.0884,
    0.1250,
    0.1768,
    0.2500,
    0.3536,
    0.5000,
    0.7071,
    1.0,
  ]);

  // OPN key-on slot mapping -> internal 0..3 channel index.
  static const _keyOnChannelMap = <int, int>{
    0: 0, // port A, ch 1
    1: 1, // port A, ch 2
    4: 2, // port B, ch 4
    5: 3, // port B, ch 5
  };

  // YM2610 operator slot order in registers (S1, S3, S2, S4).
  static const _slotOrder = <int>[0, 2, 1, 3];

  // Detune magnitudes per (dt & 3) and key code (0..31).
  static const _detuneTable = <List<int>>[
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 5, 6, 6, 7, 8, 8, 8, 8],
    [1, 1, 1, 1, 2, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 5, 6, 6, 7, 8, 8, 9, 10, 11, 12, 13, 14, 16, 16, 16, 16],
    [2, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 5, 6, 6, 7, 8, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 20, 22, 22, 22, 22],
  ];

  // External sample ROMs attached by the core.
  Uint8List v1Rom = Uint8List(0);
  Uint8List v2Rom = Uint8List(0);

  // Register latches for port pair A ($04/$05) and B ($06/$07).
  int _addrA = 0;
  int _addrB = 0;

  // Raw register shadow tables (for SSG & readback).
  final _regsA = Uint8List(256);
  final _regsB = Uint8List(256);

  // Timers A & B
  int _timerAVal = 0;
  int _timerACounter = 0;
  int _timerBVal = 0;
  int _timerBCounter = 0;
  int _timerBSub = 0;
  int _timerCtrl = 0;
  int _status = 0; // bit 0 = timer A flag, bit 1 = timer B flag
  int _adpcmStatus = 0; // bits 0..5 = ADPCM-A end, bit 7 = ADPCM-B end
  int _adpcmFlagMask = 0;

  // Callback invoked whenever the IRQ line changes state.
  void Function(bool asserted)? onIrq;

  // SSG state
  final _ssgPeriod = Int32List(3);
  final _ssgCounter = Int32List(3);
  final _ssgOut = Uint8List(3);
  int _ssgNoisePeriod = 1;
  int _ssgNoiseCounter = 0;
  int _ssgLfsr = 1;
  int _ssgMixer = 0x3f;
  final _ssgVol = Uint8List(3);
  int _ssgEnvPeriod = 1;
  int _ssgEnvCounter = 0;
  int _ssgEnvShape = 0;
  int _ssgEnvStep = 0;
  bool _ssgEnvHolding = false;
  int _ssgClockAccum = 0;

  // FM state (4 channels x 4 operators)
  final _fm = List.generate(4, (_) => _FmChannel());
  int _fmLfoPhase = 0;
  int _fmLfoEnable = 0;
  int _fmLfoFreq = 0;

  // ADPCM-A state (6 channels)
  final _adpcmA = List.generate(6, (_) => _AdpcmAChannel());
  int _adpcmAMasterVol = 0x3f;
  int _adpcmADiv = 0;

  // ADPCM-B state (1 variable-pitch channel)
  final _adpcmB = _AdpcmBChannel();

  // Sample timing accumulator (driven by Z80/M68K clocks)
  int _sampleClocksAccum = 0;
  int elapsedSamples = 0;

  // Double-precision sine table (1024 entries) for FM operators.
  static final _sinTable = Float64List.fromList(
    List.generate(1024, (i) => sin(2.0 * pi * i / 1024.0)),
  );

  // Audio output buffer (interleaved stereo float32)
  Float32List _buffer = Float32List(1024 * 2);
  int _bufferedSamples = 0;

  void reset() {
    _addrA = 0;
    _addrB = 0;
    _regsA.fillRange(0, 256, 0);
    _regsB.fillRange(0, 256, 0);
    _timerAVal = 0;
    _timerACounter = 0;
    _timerBVal = 0;
    _timerBCounter = 0;
    _timerBSub = 0;
    _timerCtrl = 0;
    _status = 0;
    _adpcmStatus = 0;
    _adpcmFlagMask = 0;
    _ssgPeriod.fillRange(0, 3, 0);
    _ssgCounter.fillRange(0, 3, 0);
    _ssgOut.fillRange(0, 3, 0);
    _ssgNoisePeriod = 1;
    _ssgNoiseCounter = 0;
    _ssgLfsr = 1;
    _ssgMixer = 0x3f;
    _ssgVol.fillRange(0, 3, 0);
    _ssgEnvPeriod = 1;
    _ssgEnvCounter = 0;
    _ssgEnvShape = 0;
    _ssgEnvStep = 0;
    _ssgEnvHolding = false;
    _ssgClockAccum = 0;
    for (final ch in _fm) {
      ch.reset();
    }
    _fmLfoPhase = 0;
    _fmLfoEnable = 0;
    _fmLfoFreq = 0;
    for (final ch in _adpcmA) {
      ch.reset();
    }
    _adpcmAMasterVol = 0x3f;
    _adpcmADiv = 0;
    _adpcmB.reset();
    _sampleClocksAccum = 0;
    elapsedSamples = 0;
    _bufferedSamples = 0;
    onIrq?.call(false);
  }

  /// Reads YM2610 port `0..3`.
  int read(int port) {
    switch (port & 0x03) {
      case 0:
        return _status & 0x03;
      case 1:
        // Port A data read (SSG registers $00-$0F).
        if (_addrA < 0x10) {
          return _regsA[_addrA];
        }
        return 0xff;
      case 2:
        return _adpcmStatus & (~_adpcmFlagMask & 0xff);
      case 3:
      default:
        return 0xff;
    }
  }

  /// Writes YM2610 port `0..3`.
  void write(int port, int value) {
    final v = value & 0xff;
    switch (port & 0x03) {
      case 0:
        _addrA = v;
      case 1:
        _writePortA(_addrA, v);
      case 2:
        _addrB = v;
      case 3:
        _writePortB(_addrB, v);
    }
  }

  void _writePortA(int reg, int value) {
    _regsA[reg] = value;
    if (reg < 0x10) {
      _writeSsg(reg, value);
    } else if (reg < 0x1d) {
      _writeAdpcmB(reg, value);
    } else if (reg < 0x30) {
      _writeFmGlobal(reg, value);
    } else {
      _writeFmChannel(0, reg, value);
    }
  }

  void _writePortB(int reg, int value) {
    _regsB[reg] = value;
    if (reg < 0x30) {
      _writeAdpcmA(reg, value);
    } else {
      _writeFmChannel(2, reg, value);
    }
  }

  // ---- SSG (AY-3-8910 / YM2149) ----

  void _writeSsg(int reg, int value) {
    switch (reg) {
      case 0x00:
      case 0x02:
      case 0x04:
        final ch = reg >> 1;
        _ssgPeriod[ch] = (_ssgPeriod[ch] & 0xf00) | value;
      case 0x01:
      case 0x03:
      case 0x05:
        final ch = reg >> 1;
        _ssgPeriod[ch] = (_ssgPeriod[ch] & 0x0ff) | ((value & 0x0f) << 8);
      case 0x06:
        _ssgNoisePeriod = (value & 0x1f).clamp(1, 31);
      case 0x07:
        _ssgMixer = value;
      case 0x08:
      case 0x09:
      case 0x0a:
        _ssgVol[reg - 0x08] = value & 0x1f;
      case 0x0b:
        _ssgEnvPeriod = (_ssgEnvPeriod & 0xff00) | value;
      case 0x0c:
        _ssgEnvPeriod = (_ssgEnvPeriod & 0x00ff) | (value << 8);
      case 0x0d:
        _ssgEnvShape = value & 0x0f;
        _ssgEnvCounter = 0;
        _ssgEnvStep = (_ssgEnvShape & 0x04) != 0 ? 0 : 15;
        _ssgEnvHolding = false;
    }
  }

  // ---- FM global registers & timers ----

  void _writeFmGlobal(int reg, int value) {
    switch (reg) {
      case 0x22:
        _fmLfoEnable = (value >> 3) & 1;
        _fmLfoFreq = value & 0x07;
      case 0x24:
        _timerAVal = (_timerAVal & 0x03) | (value << 2);
      case 0x25:
        _timerAVal = (_timerAVal & 0x3fc) | (value & 0x03);
      case 0x26:
        _timerBVal = value;
      case 0x27:
        final prevLoadA = (_timerCtrl & 0x01) != 0;
        final prevLoadB = (_timerCtrl & 0x02) != 0;
        _timerCtrl = value;
        if ((value & 0x10) != 0) _status &= ~0x01;
        if ((value & 0x20) != 0) _status &= ~0x02;
        if (!prevLoadA && (value & 0x01) != 0) {
          _timerACounter = 1024 - _timerAVal;
        }
        if (!prevLoadB && (value & 0x02) != 0) {
          _timerBCounter = 256 - _timerBVal;
          _timerBSub = 0;
        }
        _updateIrq();
      case 0x28:
        final ch = _keyOnChannelMap[value & 0x07];
        if (ch != null) {
          final mask = (value >> 4) & 0x0f;
          _fm[ch].keyOn(mask);
        }
    }
  }

  void _writeFmChannel(int baseCh, int reg, int value) {
    final slotOff = reg & 0x03;
    if (slotOff == 3) return;
    // Only offsets 1 and 2 correspond to YM2610 channels (0 and 3 skipped on OPNB).
    final chIdx = slotOff == 1 ? baseCh : (slotOff == 2 ? baseCh + 1 : -1);
    if (chIdx < 0 || chIdx >= 4) return;
    final ch = _fm[chIdx];

    if (reg >= 0x30 && reg < 0xa0) {
      final op = _slotOrder[(reg >> 2) & 0x03];
      final o = ch.ops[op];
      switch (reg & 0xf0) {
        case 0x30:
          o.detune = (value >> 4) & 0x07;
          o.multiple = value & 0x0f;
        case 0x40:
          o.totalLevel = value & 0x7f;
        case 0x50:
          o.keyScale = (value >> 6) & 0x03;
          o.attackRate = value & 0x1f;
        case 0x60:
          o.amOn = (value & 0x80) != 0;
          o.decay1Rate = value & 0x1f;
        case 0x70:
          o.decay2Rate = value & 0x1f;
        case 0x80:
          o.sustainLevel = (value >> 4) & 0x0f;
          o.releaseRate = value & 0x0f;
        case 0x90:
          o.ssgEg = value & 0x0f;
      }
      return;
    }

    switch (reg & 0xfc) {
      case 0xa0:
        ch.fNum = (ch.fNum & 0x700) | value;
        ch.updatePhaseInc();
      case 0xa4:
        ch.block = (value >> 3) & 0x07;
        ch.fNum = (ch.fNum & 0x0ff) | ((value & 0x07) << 8);
        ch.updatePhaseInc();
      case 0xb0:
        ch.feedback = (value >> 3) & 0x07;
        ch.algorithm = value & 0x07;
      case 0xb4:
        ch.panL = (value & 0x80) != 0;
        ch.panR = (value & 0x40) != 0;
        ch.ams = (value >> 4) & 0x03;
        ch.pms = value & 0x07;
    }
  }

  // ---- ADPCM-A (6 fixed-pitch channels, port B) ----

  void _writeAdpcmA(int reg, int value) {
    if (reg == 0x00) {
      final dump = (value & 0x80) != 0;
      for (var i = 0; i < 6; i++) {
        if ((value & (1 << i)) != 0) {
          if (dump) {
            _adpcmA[i].playing = false;
          } else {
            _adpcmA[i].trigger();
            _adpcmStatus &= ~(1 << i);
          }
        }
      }
      return;
    }
    if (reg == 0x01) {
      _adpcmAMasterVol = value & 0x3f;
      return;
    }
    final ch = reg & 0x07;
    if (ch >= 6) return;
    switch (reg & 0xf8) {
      case 0x08:
        _adpcmA[ch].panL = (value & 0x80) != 0;
        _adpcmA[ch].panR = (value & 0x40) != 0;
        _adpcmA[ch].volume = value & 0x1f;
      case 0x10:
        _adpcmA[ch].startAddr =
            (_adpcmA[ch].startAddr & 0xff0000) | (value << 8);
      case 0x18:
        _adpcmA[ch].startAddr =
            (_adpcmA[ch].startAddr & 0x00ff00) | (value << 16);
      case 0x20:
        _adpcmA[ch].endAddr =
            (_adpcmA[ch].endAddr & 0xff00ff) | (value << 8) | 0xff;
      case 0x28:
        _adpcmA[ch].endAddr =
            (_adpcmA[ch].endAddr & 0x00ffff) | (value << 16) | 0xff;
    }
  }

  // ---- ADPCM-B (1 variable-pitch channel, port A $10-$1C) ----

  void _writeAdpcmB(int reg, int value) {
    final b = _adpcmB;
    switch (reg) {
      case 0x10:
        b.repeat = (value & 0x10) != 0;
        if ((value & 0x01) != 0) {
          b.playing = false;
          b.acc = 0;
          b.step = 127;
        }
        if ((value & 0x80) != 0) {
          b.trigger();
          _adpcmStatus &= ~0x80;
        }
      case 0x11:
        b.panL = (value & 0x80) != 0;
        b.panR = (value & 0x40) != 0;
      case 0x12:
        b.startAddr = (b.startAddr & 0xff0000) | (value << 8);
      case 0x13:
        b.startAddr = (b.startAddr & 0x00ff00) | (value << 16);
      case 0x14:
        b.endAddr = (b.endAddr & 0xff00ff) | (value << 8) | 0xff;
      case 0x15:
        b.endAddr = (b.endAddr & 0x00ffff) | (value << 16) | 0xff;
      case 0x19:
        b.deltaN = (b.deltaN & 0xff00) | value;
      case 0x1a:
        b.deltaN = (b.deltaN & 0x00ff) | (value << 8);
      case 0x1b:
        b.volume = value;
      case 0x1c:
        _adpcmFlagMask = value;
        if ((value & 0x80) != 0) _adpcmStatus = 0;
    }
  }

  void _updateIrq() {
    final asserted = ((_status & 0x01) != 0 && (_timerCtrl & 0x04) != 0) ||
        ((_status & 0x02) != 0 && (_timerCtrl & 0x08) != 0);
    onIrq?.call(asserted);
  }

  // ---- Clock stepping & rendering ----

  /// Advances timers and renders samples for [ymClocks] at 8 MHz.
  void advance(int ymClocks) {
    _sampleClocksAccum += ymClocks;
    while (_sampleClocksAccum >= _fmClocksPerSample) {
      _sampleClocksAccum -= _fmClocksPerSample;
      _tickTimers();
      _renderOneSample();
    }
  }

  /// Takes all rendered stereo samples since the last call.
  Float32List takeSamples() {
    if (_bufferedSamples == 0) return Float32List(0);
    final out = Float32List.fromList(_buffer.sublist(0, _bufferedSamples * 2));
    _bufferedSamples = 0;
    return out;
  }

  void _tickTimers() {
    if ((_timerCtrl & 0x01) != 0) {
      _timerACounter--;
      if (_timerACounter <= 0) {
        _timerACounter = 1024 - _timerAVal;
        if ((_timerCtrl & 0x04) != 0) {
          _status |= 0x01;
          _updateIrq();
        }
      }
    }
    if ((_timerCtrl & 0x02) != 0) {
      _timerBSub++;
      if (_timerBSub >= 16) {
        _timerBSub = 0;
        _timerBCounter--;
        if (_timerBCounter <= 0) {
          _timerBCounter = 256 - _timerBVal;
          if ((_timerCtrl & 0x08) != 0) {
            _status |= 0x02;
            _updateIrq();
          }
        }
      }
    }
  }

  void _renderOneSample() {
    elapsedSamples++;

    // Advance LFO phase
    if (_fmLfoEnable != 0) {
      _fmLfoPhase = (_fmLfoPhase + (_fmLfoFreq + 1)) & 0xfff;
    }

    // Mix FM (4 channels)
    var left = 0.0;
    var right = 0.0;
    for (var i = 0; i < 4; i++) {
      final sample = _fm[i].stepSample(_sinTable);
      if (_fm[i].panL) left += sample;
      if (_fm[i].panR) right += sample;
    }
    left *= 0.16;
    right *= 0.16;

    // Mix SSG (mono, clocked at ~250 kHz = ~4.5 ticks per FM sample)
    final ssg = _stepSsg() * 0.18;
    left += ssg;
    right += ssg;

    // Mix ADPCM-A (fixed ~18.518 kHz = 1 tick per 3 FM samples)
    _adpcmADiv++;
    if (_adpcmADiv >= 3) {
      _adpcmADiv = 0;
      for (var i = 0; i < 6; i++) {
        final ch = _adpcmA[i];
        if (ch.playing) {
          if (ch.step(v1Rom)) {
            _adpcmStatus |= 1 << i;
          }
        }
      }
    }
    final masterGain = _adpcmAMasterVol / 63.0;
    for (var i = 0; i < 6; i++) {
      final ch = _adpcmA[i];
      if (!ch.playing) continue;
      final gain = (ch.volume / 31.0) * masterGain * 0.25;
      final s = (ch.acc / 2048.0) * gain;
      if (ch.panL) left += s;
      if (ch.panR) right += s;
    }

    // Mix ADPCM-B (variable pitch via delta-N)
    final bRom = v2Rom.isNotEmpty ? v2Rom : v1Rom;
    if (_adpcmB.playing) {
      if (_adpcmB.stepSample(bRom)) {
        _adpcmStatus |= 0x80;
      }
      final gain = (_adpcmB.volume / 255.0) * 0.35;
      final s = (_adpcmB.acc / 32768.0) * gain;
      if (_adpcmB.panL) left += s;
      if (_adpcmB.panR) right += s;
    }

    // Ensure buffer capacity
    final needed = (_bufferedSamples + 1) * 2;
    if (needed > _buffer.length) {
      final next = Float32List(_buffer.length * 2);
      next.setRange(0, _bufferedSamples * 2, _buffer);
      _buffer = next;
    }
    _buffer[_bufferedSamples * 2] = left.clamp(-1.0, 1.0);
    _buffer[_bufferedSamples * 2 + 1] = right.clamp(-1.0, 1.0);
    _bufferedSamples++;
  }

  double _stepSsg() {
    // SSG ticks at 8 MHz / 64 = 125 kHz -> 2.25 ticks per 55.556 kHz sample.
    _ssgClockAccum += 9;
    final ticks = _ssgClockAccum >> 2;
    _ssgClockAccum &= 3;

    for (var t = 0; t < ticks; t++) {
      for (var ch = 0; ch < 3; ch++) {
        final period = _ssgPeriod[ch] == 0 ? 1 : _ssgPeriod[ch];
        _ssgCounter[ch]++;
        if (_ssgCounter[ch] >= period) {
          _ssgCounter[ch] = 0;
          _ssgOut[ch] ^= 1;
        }
      }

      _ssgNoiseCounter++;
      if (_ssgNoiseCounter >= _ssgNoisePeriod) {
        _ssgNoiseCounter = 0;
        final bit = ((_ssgLfsr & 1) ^ ((_ssgLfsr >> 3) & 1)) & 1;
        _ssgLfsr = (_ssgLfsr >> 1) | (bit << 16);
      }

      if (!_ssgEnvHolding) {
        final ep = _ssgEnvPeriod == 0 ? 1 : _ssgEnvPeriod;
        _ssgEnvCounter++;
        if (_ssgEnvCounter >= ep) {
          _ssgEnvCounter = 0;
          final cont = (_ssgEnvShape & 0x08) != 0;
          final att = (_ssgEnvShape & 0x04) != 0;
          final alt = (_ssgEnvShape & 0x02) != 0;
          final hold = (_ssgEnvShape & 0x01) != 0;
          _ssgEnvStep = att ? (_ssgEnvStep + 1) : (_ssgEnvStep - 1);
          if (_ssgEnvStep < 0 || _ssgEnvStep > 15) {
            if (!cont) {
              _ssgEnvStep = 0;
              _ssgEnvHolding = true;
            } else if (hold) {
              _ssgEnvStep = (att ^ alt) ? 15 : 0;
              _ssgEnvHolding = true;
            } else {
              if (alt) {
                _ssgEnvShape ^= 0x04;
              }
              _ssgEnvStep = (_ssgEnvShape & 0x04) != 0 ? 0 : 15;
            }
          }
        }
      }
    }

    var sum = 0.0;
    final noiseBit = _ssgLfsr & 1;
    for (var ch = 0; ch < 3; ch++) {
      final toneDisabled = (_ssgMixer & (1 << ch)) != 0;
      final noiseDisabled = (_ssgMixer & (8 << ch)) != 0;
      final gate = (toneDisabled || _ssgOut[ch] != 0) &&
          (noiseDisabled || noiseBit != 0);
      if (!gate) continue;
      final rawVol = _ssgVol[ch];
      final level = (rawVol & 0x10) != 0 ? _ssgEnvStep : (rawVol & 0x0f);
      sum += _ssgVolTable[level];
    }
    return sum / 3.0;
  }

  void saveState(StateWriter w) {
    w.section('ng.ym2610');
    w.int32(_addrA);
    w.int32(_addrB);
    w.bytes(_regsA);
    w.bytes(_regsB);
    w.int32(_timerAVal);
    w.int32(_timerACounter);
    w.int32(_timerBVal);
    w.int32(_timerBCounter);
    w.int32(_timerBSub);
    w.int32(_timerCtrl);
    w.int32(_status);
    w.int32(_adpcmStatus);
    w.int32(_adpcmFlagMask);
    w.ints(_ssgPeriod);
    w.ints(_ssgCounter);
    w.bytes(_ssgOut);
    w.int32(_ssgNoisePeriod);
    w.int32(_ssgNoiseCounter);
    w.int32(_ssgLfsr);
    w.int32(_ssgMixer);
    w.bytes(_ssgVol);
    w.int32(_ssgEnvPeriod);
    w.int32(_ssgEnvCounter);
    w.int32(_ssgEnvShape);
    w.int32(_ssgEnvStep);
    w.boolean(_ssgEnvHolding);
    w.int32(_ssgClockAccum);
    w.int32(_fmLfoPhase);
    w.int32(_fmLfoEnable);
    w.int32(_fmLfoFreq);
    w.int32(_adpcmAMasterVol);
    w.int32(_adpcmADiv);
    w.int32(_sampleClocksAccum);
    w.int64(elapsedSamples);
    for (final ch in _fm) {
      ch.saveState(w);
    }
    for (final ch in _adpcmA) {
      ch.saveState(w);
    }
    _adpcmB.saveState(w);
  }

  void loadState(StateReader s) {
    s.section('ng.ym2610');
    _addrA = s.int32();
    _addrB = s.int32();
    _regsA.setAll(0, s.bytes());
    _regsB.setAll(0, s.bytes());
    _timerAVal = s.int32();
    _timerACounter = s.int32();
    _timerBVal = s.int32();
    _timerBCounter = s.int32();
    _timerBSub = s.int32();
    _timerCtrl = s.int32();
    _status = s.int32();
    _adpcmStatus = s.int32();
    _adpcmFlagMask = s.int32();
    s.intsInto(_ssgPeriod);
    s.intsInto(_ssgCounter);
    _ssgOut.setAll(0, s.bytes());
    _ssgNoisePeriod = s.int32();
    _ssgNoiseCounter = s.int32();
    _ssgLfsr = s.int32();
    _ssgMixer = s.int32();
    _ssgVol.setAll(0, s.bytes());
    _ssgEnvPeriod = s.int32();
    _ssgEnvCounter = s.int32();
    _ssgEnvShape = s.int32();
    _ssgEnvStep = s.int32();
    _ssgEnvHolding = s.boolean();
    _ssgClockAccum = s.int32();
    _fmLfoPhase = s.int32();
    _fmLfoEnable = s.int32();
    _fmLfoFreq = s.int32();
    _adpcmAMasterVol = s.int32();
    _adpcmADiv = s.int32();
    _sampleClocksAccum = s.int32();
    elapsedSamples = s.int64();
    for (final ch in _fm) {
      ch.loadState(s);
    }
    for (final ch in _adpcmA) {
      ch.loadState(s);
    }
    _adpcmB.loadState(s);
    _bufferedSamples = 0;
  }
}

class _FmOperator {
  int detune = 0;
  int multiple = 0;
  int totalLevel = 0x7f;
  int keyScale = 0;
  int attackRate = 0;
  bool amOn = false;
  int decay1Rate = 0;
  int decay2Rate = 0;
  int sustainLevel = 0;
  int releaseRate = 0;
  int ssgEg = 0;

  // Envelope phases: 0 = off, 1 = attack, 2 = decay1, 3 = decay2, 4 = release
  int envState = 0;
  double envLevel = 1.0; // attenuation in 0.0 (max) .. 1.0 (silent)
  double phase = 0.0; // 0.0 .. 1024.0
  double phaseInc = 0.0;
  double lastOut = 0.0;

  void reset() {
    detune = 0;
    multiple = 0;
    totalLevel = 0x7f;
    keyScale = 0;
    attackRate = 0;
    amOn = false;
    decay1Rate = 0;
    decay2Rate = 0;
    sustainLevel = 0;
    releaseRate = 0;
    ssgEg = 0;
    envState = 0;
    envLevel = 1.0;
    phase = 0.0;
    phaseInc = 0.0;
    lastOut = 0.0;
  }

  void keyOn() {
    if (envState == 0 || envState == 4) {
      envState = 1;
      phase = 0.0;
    }
  }

  void keyOff() {
    if (envState != 0) {
      envState = 4;
    }
  }

  void stepEnvelope() {
    switch (envState) {
      case 1: // Attack
        final rate = attackRate;
        if (rate >= 31) {
          envLevel = 0.0;
          envState = 2;
        } else if (rate > 0) {
          envLevel -= (1 << (rate >> 2)) * 0.0005;
          if (envLevel <= 0.0) {
            envLevel = 0.0;
            envState = 2;
          }
        }
      case 2: // Decay 1
        final target = sustainLevel == 15 ? 1.0 : sustainLevel / 15.0;
        if (decay1Rate > 0) {
          envLevel += (1 << (decay1Rate >> 2)) * 0.00008;
        }
        if (envLevel >= target) {
          envLevel = target;
          envState = 3;
        }
      case 3: // Decay 2 (sustain)
        if (decay2Rate > 0) {
          envLevel += (1 << (decay2Rate >> 2)) * 0.00004;
          if (envLevel >= 1.0) {
            envLevel = 1.0;
            envState = 0;
          }
        }
      case 4: // Release
        envLevel += (1 << (releaseRate >> 1)) * 0.00025;
        if (envLevel >= 1.0) {
          envLevel = 1.0;
          envState = 0;
        }
    }
  }

  double sample(Float64List sinTable, double modulation) {
    stepEnvelope();
    phase += phaseInc;
    if (phase >= 1024.0) phase -= 1024.0;
    if (envState == 0) return 0.0;

    final tlGain = pow(10.0, -totalLevel * 0.75 / 20.0);
    final envGain = (1.0 - envLevel) * tlGain;
    final idx = ((phase + modulation * 128.0).floor()) & 1023;
    final out = sinTable[idx] * envGain;
    lastOut = out;
    return out;
  }

  void saveState(StateWriter w) {
    w.int32(detune);
    w.int32(multiple);
    w.int32(totalLevel);
    w.int32(keyScale);
    w.int32(attackRate);
    w.boolean(amOn);
    w.int32(decay1Rate);
    w.int32(decay2Rate);
    w.int32(sustainLevel);
    w.int32(releaseRate);
    w.int32(ssgEg);
    w.int32(envState);
    w.float64(envLevel);
    w.float64(phase);
    w.float64(phaseInc);
    w.float64(lastOut);
  }

  void loadState(StateReader s) {
    detune = s.int32();
    multiple = s.int32();
    totalLevel = s.int32();
    keyScale = s.int32();
    attackRate = s.int32();
    amOn = s.boolean();
    decay1Rate = s.int32();
    decay2Rate = s.int32();
    sustainLevel = s.int32();
    releaseRate = s.int32();
    ssgEg = s.int32();
    envState = s.int32();
    envLevel = s.float64();
    phase = s.float64();
    phaseInc = s.float64();
    lastOut = s.float64();
  }
}

class _FmChannel {
  final ops = List.generate(4, (_) => _FmOperator());
  int fNum = 0;
  int block = 0;
  int feedback = 0;
  int algorithm = 0;
  bool panL = true;
  bool panR = true;
  int ams = 0;
  int pms = 0;
  double _fbPrev = 0.0;

  void reset() {
    for (final op in ops) {
      op.reset();
    }
    fNum = 0;
    block = 0;
    feedback = 0;
    algorithm = 0;
    panL = true;
    panR = true;
    ams = 0;
    pms = 0;
    _fbPrev = 0.0;
  }

  void keyOn(int mask) {
    for (var i = 0; i < 4; i++) {
      if ((mask & (1 << i)) != 0) {
        ops[i].keyOn();
      } else {
        ops[i].keyOff();
      }
    }
  }

  void updatePhaseInc() {
    final keyCode = (block << 2) | ((fNum >> 9) & 0x03);
    final baseFreq = (fNum << block) / 2048.0; // scaled to 1024-entry table
    for (final op in ops) {
      final dtMag = Ym2610._detuneTable[op.detune & 3][keyCode & 31];
      final dt = (op.detune & 4) != 0 ? -dtMag : dtMag;
      final mul = op.multiple == 0 ? 0.5 : op.multiple.toDouble();
      final inc = (baseFreq + dt * 0.02) * mul * 2.0;
      op.phaseInc = inc < 0 ? 0 : inc;
    }
  }

  double stepSample(Float64List sinTable) {
    final fb = feedback == 0 ? 0.0 : (_fbPrev + ops[0].lastOut) / (1 << (8 - feedback));
    _fbPrev = ops[0].lastOut;

    final o1 = ops[0].sample(sinTable, fb);
    switch (algorithm) {
      case 0:
        final o2 = ops[1].sample(sinTable, o1);
        final o3 = ops[2].sample(sinTable, o2);
        return ops[3].sample(sinTable, o3);
      case 1:
        final o2 = ops[1].sample(sinTable, 0.0);
        final o3 = ops[2].sample(sinTable, o1 + o2);
        return ops[3].sample(sinTable, o3);
      case 2:
        final o2 = ops[1].sample(sinTable, 0.0);
        final o3 = ops[2].sample(sinTable, o2);
        return ops[3].sample(sinTable, o1 + o3);
      case 3:
        final o2 = ops[1].sample(sinTable, o1);
        final o3 = ops[2].sample(sinTable, 0.0);
        return ops[3].sample(sinTable, o2 + o3);
      case 4:
        final o2 = ops[1].sample(sinTable, o1);
        final o3 = ops[2].sample(sinTable, 0.0);
        final o4 = ops[3].sample(sinTable, o3);
        return (o2 + o4) * 0.5;
      case 5:
        final o2 = ops[1].sample(sinTable, o1);
        final o3 = ops[2].sample(sinTable, o1);
        final o4 = ops[3].sample(sinTable, o1);
        return (o2 + o3 + o4) / 3.0;
      case 6:
        final o2 = ops[1].sample(sinTable, o1);
        final o3 = ops[2].sample(sinTable, 0.0);
        final o4 = ops[3].sample(sinTable, 0.0);
        return (o2 + o3 + o4) / 3.0;
      case 7:
      default:
        final o2 = ops[1].sample(sinTable, 0.0);
        final o3 = ops[2].sample(sinTable, 0.0);
        final o4 = ops[3].sample(sinTable, 0.0);
        return (o1 + o2 + o3 + o4) * 0.25;
    }
  }

  void saveState(StateWriter w) {
    for (final op in ops) {
      op.saveState(w);
    }
    w.int32(fNum);
    w.int32(block);
    w.int32(feedback);
    w.int32(algorithm);
    w.boolean(panL);
    w.boolean(panR);
    w.int32(ams);
    w.int32(pms);
    w.float64(_fbPrev);
  }

  void loadState(StateReader s) {
    for (final op in ops) {
      op.loadState(s);
    }
    fNum = s.int32();
    block = s.int32();
    feedback = s.int32();
    algorithm = s.int32();
    panL = s.boolean();
    panR = s.boolean();
    ams = s.int32();
    pms = s.int32();
    _fbPrev = s.float64();
  }
}

class _AdpcmAChannel {
  bool playing = false;
  bool panL = true;
  bool panR = true;
  int volume = 0x1f;
  int startAddr = 0;
  int endAddr = 0xff;
  int curAddr = 0;
  bool highNibble = true;
  int acc = 0;
  int stepIdx = 0;

  void reset() {
    playing = false;
    panL = true;
    panR = true;
    volume = 0x1f;
    startAddr = 0;
    endAddr = 0xff;
    curAddr = 0;
    highNibble = true;
    acc = 0;
    stepIdx = 0;
  }

  void trigger() {
    playing = true;
    curAddr = startAddr;
    highNibble = true;
    acc = 0;
    stepIdx = 0;
  }

  /// Steps one nibble; returns true when playback finishes at [endAddr].
  bool step(Uint8List rom) {
    if (rom.isEmpty) {
      playing = false;
      return true;
    }
    if (curAddr > endAddr || curAddr >= rom.length) {
      playing = false;
      return true;
    }
    final byte = rom[curAddr];
    final nibble = highNibble ? (byte >> 4) : (byte & 0x0f);
    highNibble = !highNibble;
    if (highNibble) curAddr++;

    final step = Ym2610._adpcmASteps[stepIdx];
    var delta = step >> 3;
    if ((nibble & 1) != 0) delta += step >> 2;
    if ((nibble & 2) != 0) delta += step >> 1;
    if ((nibble & 4) != 0) delta += step;
    if ((nibble & 8) != 0) delta = -delta;

    acc = (acc + delta).clamp(-2048, 2047);
    stepIdx = (stepIdx + Ym2610._adpcmAStepDelta[nibble & 7]).clamp(0, 48);
    return false;
  }

  void saveState(StateWriter w) {
    w.boolean(playing);
    w.boolean(panL);
    w.boolean(panR);
    w.int32(volume);
    w.int32(startAddr);
    w.int32(endAddr);
    w.int32(curAddr);
    w.boolean(highNibble);
    w.int32(acc);
    w.int32(stepIdx);
  }

  void loadState(StateReader s) {
    playing = s.boolean();
    panL = s.boolean();
    panR = s.boolean();
    volume = s.int32();
    startAddr = s.int32();
    endAddr = s.int32();
    curAddr = s.int32();
    highNibble = s.boolean();
    acc = s.int32();
    stepIdx = s.int32();
  }
}

class _AdpcmBChannel {
  bool playing = false;
  bool repeat = false;
  bool panL = true;
  bool panR = true;
  int volume = 0xff;
  int startAddr = 0;
  int endAddr = 0xff;
  int curAddr = 0;
  bool highNibble = true;
  int deltaN = 0;
  int deltaAccum = 0;
  int acc = 0;
  int step = 127;

  void reset() {
    playing = false;
    repeat = false;
    panL = true;
    panR = true;
    volume = 0xff;
    startAddr = 0;
    endAddr = 0xff;
    curAddr = 0;
    highNibble = true;
    deltaN = 0;
    deltaAccum = 0;
    acc = 0;
    step = 127;
  }

  void trigger() {
    playing = true;
    curAddr = startAddr;
    highNibble = true;
    deltaAccum = 0;
    acc = 0;
    step = 127;
  }

  /// Advances by one FM sample clock; returns true when playback ends.
  bool stepSample(Uint8List rom) {
    if (rom.isEmpty) {
      playing = false;
      return true;
    }
    deltaAccum += deltaN;
    while (deltaAccum >= 65536) {
      deltaAccum -= 65536;
      if (curAddr > endAddr || curAddr >= rom.length) {
        if (repeat) {
          curAddr = startAddr;
          highNibble = true;
          acc = 0;
          step = 127;
          continue;
        }
        playing = false;
        return true;
      }
      final byte = rom[curAddr];
      final nibble = highNibble ? (byte >> 4) : (byte & 0x0f);
      highNibble = !highNibble;
      if (highNibble) curAddr++;

      var delta = ((nibble & 7) * 2 + 1) * step ~/ 8;
      if ((nibble & 8) != 0) delta = -delta;
      acc = (acc + delta).clamp(-32768, 32767);
      step = (step * Ym2610._adpcmBStepMul[nibble & 7] ~/ 64).clamp(127, 24576);
    }
    return false;
  }

  void saveState(StateWriter w) {
    w.boolean(playing);
    w.boolean(repeat);
    w.boolean(panL);
    w.boolean(panR);
    w.int32(volume);
    w.int32(startAddr);
    w.int32(endAddr);
    w.int32(curAddr);
    w.boolean(highNibble);
    w.int32(deltaN);
    w.int32(deltaAccum);
    w.int32(acc);
    w.int32(step);
  }

  void loadState(StateReader s) {
    playing = s.boolean();
    repeat = s.boolean();
    panL = s.boolean();
    panR = s.boolean();
    volume = s.int32();
    startAddr = s.int32();
    endAddr = s.int32();
    curAddr = s.int32();
    highNibble = s.boolean();
    deltaN = s.int32();
    deltaAccum = s.int32();
    acc = s.int32();
    step = s.int32();
  }
}
