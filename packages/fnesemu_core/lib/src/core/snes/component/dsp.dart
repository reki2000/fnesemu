import 'dart:typed_data';

import '../../../util/int.dart';
import '../../../util/state.dart';

import 'spc700.dart';

enum EnvMode { attack, decay, sustain, release, off }

class Voice {
  int volL = 0, volR = 0; // signed 8-bit
  int pitch = 0; // 14-bit, 0x1000 = normal speed
  int srcn = 0;
  int adsr1 = 0, adsr2 = 0;
  int gain = 0;
  int envx = 0; // 0-0x7ff, last envelope value (for $x8 readback)
  int outx = 0; // last output sample >>8 (for $x9 readback)

  // playback state
  bool keyOn = false;
  int brrAddr = 0; // current BRR block address
  int nibbleIndex = 16; // 0-15; 16 means "need to decode next block"
  int pitchCounter = 0; // 15-bit fractional sample position
  int hist1 = 0, hist2 = 0; // BRR decode history (t-1, t-2)
  final decoded = Int16List(16); // current block's decoded samples
  bool blockEnd = false; // current block has BRR "end" flag set
  bool blockLoop = false; // current block has BRR "loop" flag set

  EnvMode envMode = EnvMode.off;
  int env = 0; // 0-0x7ff current envelope level
  int envTick = 0; // sub-counter toward the next envelope rate step
}

/// The S-DSP mixes eight BRR voices with ADSR and direct GAIN envelopes,
/// voice and main stereo volumes, KON, KOFF, ENDX and noise through NON.
/// Pitch uses linear interpolation rather than the hardware's four-tap
/// Gaussian filter. Echo uses delay and feedback but writes the raw mix
/// without the hardware's eight-tap FIR. Pitch modulation and FIR
/// coefficients are not implemented.
class Dsp {
  late final Spc700 spc; // set by Spc700's constructor

  final voices = List.generate(8, (_) => Voice());

  int mainVolL = 0, mainVolR = 0;
  int dir = 0; // source directory page (DIR << 8)
  int flg = 0xe0; // FLG: bit7=reset,bit6=mute,bit5=echo-write-disable
  int endx = 0; // per-voice "reached loop/end" flags (read, write clears)
  int nonMask = 0; // $3D: per-voice noise-instead-of-BRR enable
  int eonMask = 0; // $4D: per-voice echo-send enable
  int efb = 0; // $0D: echo feedback (signed 8-bit)
  int evolL = 0, evolR = 0; // $2C/$3D: echo volume L/R (signed 8-bit)
  int esa = 0; // $6D: echo buffer start page
  int edl = 0; // $7D: echo delay, 0-15 (each unit = 2KB = ~32ms buffer)

  int _noiseLfsr = 0x4000; // 15-bit, must stay non-zero
  int _noiseTick = 0;
  int _noiseSampleValue = 0;

  /// Saves the global registers, the noise generator and echo position, the unimplemented-register scratch and every voice's playback and envelope state.
  void saveState(StateWriter w) {
    w.section('snes-dsp');
    w.ints([
      mainVolL, mainVolR, dir, flg, endx, nonMask, eonMask, efb, evolL, evolR,
      esa, edl, _noiseLfsr, _noiseTick, _noiseSampleValue, _echoPos,
    ]);
    w.ints(_scratch);
    for (final v in voices) {
      w.ints([
        v.volL, v.volR, v.pitch, v.srcn, v.adsr1, v.adsr2, v.gain, v.envx,
        v.outx, v.brrAddr, v.nibbleIndex, v.pitchCounter, v.hist1, v.hist2,
        v.env, v.envTick, v.envMode.index, ...v.decoded,
      ]);
      w.boolean(v.keyOn);
      w.boolean(v.blockEnd);
      w.boolean(v.blockLoop);
    }
  }

  /// Restores the state written by [saveState].
  void loadState(StateReader s) {
    s.section('snes-dsp');
    final g = s.ints();
    if (g.length != 16) throw const StateMismatch('snes dsp state layout');
    mainVolL = g[0];
    mainVolR = g[1];
    dir = g[2];
    flg = g[3];
    endx = g[4];
    nonMask = g[5];
    eonMask = g[6];
    efb = g[7];
    evolL = g[8];
    evolR = g[9];
    esa = g[10];
    edl = g[11];
    _noiseLfsr = g[12];
    _noiseTick = g[13];
    _noiseSampleValue = g[14];
    _echoPos = g[15];
    final scratch = s.ints();
    if (scratch.length != _scratch.length) {
      throw const StateMismatch('snes dsp state layout');
    }
    _scratch.setAll(0, scratch);
    for (final v in voices) {
      final t = s.ints();
      if (t.length != 33) throw const StateMismatch('snes dsp state layout');
      v.volL = t[0];
      v.volR = t[1];
      v.pitch = t[2];
      v.srcn = t[3];
      v.adsr1 = t[4];
      v.adsr2 = t[5];
      v.gain = t[6];
      v.envx = t[7];
      v.outx = t[8];
      v.brrAddr = t[9];
      v.nibbleIndex = t[10];
      v.pitchCounter = t[11];
      v.hist1 = t[12];
      v.hist2 = t[13];
      v.env = t[14];
      v.envTick = t[15];
      v.envMode = EnvMode.values[t[16]];
      v.decoded.setAll(0, t.sublist(17));
      v.keyOn = s.boolean();
      v.blockEnd = s.boolean();
      v.blockLoop = s.boolean();
    }
  }

  int _echoPos = 0; // byte offset within the echo buffer

  // raw scratch for PMON/FIR registers we don't implement, so reads
  // return the last-written value.
  final _scratch = Uint8List(0x80);

  final _rateToSamples = Int32List.fromList(const [
    0x7fffffff, 2048, 1536, 1280, 1024, 768, 640, 512, //
    384, 320, 256, 192, 160, 128, 96, 80, //
    64, 48, 40, 32, 24, 20, 16, 12, //
    10, 8, 6, 5, 4, 3, 2, 1, //
  ]);

  void reset() {
    for (final v in voices) {
      v.volL = 0;
      v.volR = 0;
      v.pitch = 0;
      v.srcn = 0;
      v.adsr1 = 0;
      v.adsr2 = 0;
      v.gain = 0;
      v.envx = 0;
      v.outx = 0;
      v.keyOn = false;
      v.brrAddr = 0;
      v.nibbleIndex = 16;
      v.pitchCounter = 0;
      v.hist1 = 0;
      v.hist2 = 0;
      v.envMode = EnvMode.off;
      v.env = 0;
    }
    mainVolL = 0;
    mainVolR = 0;
    dir = 0;
    flg = 0xe0;
    endx = 0;
    nonMask = 0;
    eonMask = 0;
    efb = 0;
    evolL = 0;
    evolR = 0;
    esa = 0;
    edl = 0;
    _noiseLfsr = 0x4000;
    _noiseTick = 0;
    _noiseSampleValue = 0;
    _echoPos = 0;
    _scratch.fillRange(0, _scratch.length, 0);
  }

  // -------------------------------------------------------------- ports
  int read(int addr) {
    addr &= 0x7f;
    final voiceIdx = addr.shr4;
    final reg = addr.mask4;
    if (voiceIdx < 8) {
      final v = voices[voiceIdx];
      switch (reg) {
        case 0x0:
          return v.volL.mask8;
        case 0x1:
          return v.volR.mask8;
        case 0x2:
          return v.pitch.mask8;
        case 0x3:
          return v.pitch.shr8.mask8;
        case 0x4:
          return v.srcn;
        case 0x5:
          return v.adsr1;
        case 0x6:
          return v.adsr2;
        case 0x7:
          return v.gain;
        case 0x8:
          return v.envx.shr4.mask7;
        case 0x9:
          return v.outx.shr8.mask8;
      }
    }
    switch (addr) {
      case 0x0c:
        return mainVolL.mask8;
      case 0x1c:
        return mainVolR.mask8;
      case 0x2c:
        return evolL.mask8;
      case 0x3c:
        return evolR.mask8;
      case 0x0d:
        return efb.mask8;
      case 0x3d:
        return nonMask;
      case 0x4d:
        return eonMask;
      case 0x5d:
        return dir.shr8.mask8;
      case 0x6d:
        return esa;
      case 0x7d:
        return edl;
      case 0x6c:
        return flg;
      case 0x7c:
        return endx;
      default:
        return _scratch[addr];
    }
  }

  void write(int addr, int val) {
    addr &= 0x7f;
    val &= 0xff;
    _scratch[addr] = val;
    final voiceIdx = addr.shr4;
    final reg = addr.mask4;
    if (voiceIdx < 8) {
      final v = voices[voiceIdx];
      switch (reg) {
        case 0x0:
          v.volL = val;
          return;
        case 0x1:
          v.volR = val;
          return;
        case 0x2:
          v.pitch = v.pitch.setL8(val);
          return;
        case 0x3:
          v.pitch = v.pitch.mask8 | val.mask6.shl8;
          return;
        case 0x4:
          v.srcn = val;
          return;
        case 0x5:
          v.adsr1 = val;
          return;
        case 0x6:
          v.adsr2 = val;
          return;
        case 0x7:
          v.gain = val;
          return;
        case 0x8:
        case 0x9:
          return; // ENVX/OUTX are read-only
      }
    }
    switch (addr) {
      case 0x0c:
        mainVolL = val;
        break;
      case 0x1c:
        mainVolR = val;
        break;
      case 0x2c:
        evolL = val;
        break;
      case 0x3c:
        evolR = val;
        break;
      case 0x0d:
        efb = val;
        break;
      case 0x3d:
        nonMask = val;
        break;
      case 0x4d:
        eonMask = val;
        break;
      case 0x4c: // KON
        for (int i = 0; i < 8; i++) {
          if (val.bit(i)) {
            _keyOn(voices[i]);
            endx &= ~(1 << i);
          }
        }
        break;
      case 0x5c: // KOFF
        for (int i = 0; i < 8; i++) {
          if (val.bit(i)) voices[i].envMode = EnvMode.release;
        }
        break;
      case 0x5d:
        dir = (val).shl8;
        break;
      case 0x6d:
        esa = val;
        break;
      case 0x7d:
        edl = val.mask4;
        _echoPos = 0;
        break;
      case 0x6c:
        flg = val;
        if (val.bit7) {
          // soft reset: silence all voices and clear ENDX. does NOT wipe
          // the register file (volumes, DIR, etc. survive on real hardware)
          for (final v in voices) {
            v.envMode = EnvMode.off;
            v.env = 0;
            v.keyOn = false;
          }
          endx = 0;
        }
        break;
      case 0x7c:
        endx = 0; // any write clears ENDX
        break;
      default:
        break; // echo/noise/PMON/FIR: stored above, not applied
    }
  }

  void _keyOn(Voice v) {
    v.keyOn = true;
    v.nibbleIndex = 16; // force a fresh block decode
    v.pitchCounter = 0;
    v.hist1 = 0;
    v.hist2 = 0;
    v.env = 0;
    v.envMode = EnvMode.attack;
    // source directory entry: 4 bytes per source at dir + srcn*4:
    // [startL,startH, loopL,loopH]
    v.brrAddr = _dirEntry(v, 0);
  }

  /// reads the source directory entry for [v]: 4 bytes per source at
  /// dir + srcn*4 = [startL,startH, loopL,loopH]. [offset] 0=start, 2=loop.
  int _dirEntry(Voice v, int offset) {
    final entry = (dir + v.srcn * 4 + offset).mask16;
    return _ram(entry) | _ram(entry + 1).shl8;
  }

  int _ram(int addr) => spc.ram[addr.mask16];

  // ------------------------------------------------------------- envelope
  void _stepEnvelope(Voice v) {
    if (v.envMode == EnvMode.off) return;

    if (v.envMode == EnvMode.release) {
      // release (KOFF) ignores ADSR/GAIN and decreases by 8 every sample
      v.env -= 8;
      if (v.env <= 0) {
        v.env = 0;
        v.envMode = EnvMode.off;
      }
      return;
    }

    if (!v.adsr1.bit7) {
      // direct GAIN mode - only the simple "fixed value" form (bit7=0 of
      // GAIN) is implemented; the increase/decrease/bent-line curve modes
      // (bit7=1) are treated the same as fixed, a documented approximation.
      v.env = v.gain.mask7.shl4;
      return;
    }

    int rate;
    switch (v.envMode) {
      case EnvMode.attack:
        rate = v.adsr1.mask4 * 2 + 1;
        break;
      case EnvMode.decay:
        rate = v.adsr1.shr4.mask3 * 2 + 16;
        break;
      case EnvMode.sustain:
        rate = v.adsr2.mask5;
        break;
      case EnvMode.release:
      case EnvMode.off:
        return;
    }

    final period = _rateToSamples[rate];
    if (period == 0x7fffffff) return; // rate 0: never advances
    v.envTick = (v.envTick + 1);
    if (v.envTick < period) return;
    v.envTick = 0;

    switch (v.envMode) {
      case EnvMode.attack:
        v.env += 32;
        if (v.env >= 0x7ff) {
          v.env = 0x7ff;
          v.envMode = EnvMode.decay;
        }
        break;
      case EnvMode.decay:
        {
          final sustainLevel = (v.adsr2.shr5.mask3 + 1) * 0x100;
          v.env -= (v.env - 1).shr8 + 1;
          if (v.env < 0) v.env = 0;
          if (v.env <= sustainLevel) v.envMode = EnvMode.sustain;
        }
        break;
      case EnvMode.sustain:
        v.env -= (v.env - 1).shr8 + 1;
        if (v.env < 0) v.env = 0;
        break;
      case EnvMode.release:
      case EnvMode.off:
        break;
    }
  }

  // ---------------------------------------------------------------- BRR
  int _clamp16(int v) {
    if (v > 32767) return 32767;
    if (v < -32768) return -32768;
    return v;
  }

  void _decodeNextBlock(Voice v) {
    final header = _ram(v.brrAddr);
    final shift = header.shr4.mask4;
    final filter = header.shr2.mask2;
    final loop = header.bit1;
    final end = header.bit0;

    final samples = v.decoded;
    for (int i = 0; i < 8; i++) {
      final byte = _ram(v.brrAddr + 1 + i);
      for (int j = 0; j < 2; j++) {
        var n = j == 0 ? byte.shr4.mask4 : byte.mask4;
        if (n >= 8) n -= 16; // sign-extend 4-bit
        int raw = shift <= 12 ? n.shl(shift).shr1 : (n < 0 ? -2048 : 0);

        int pred;
        switch (filter) {
          case 0:
            pred = 0;
            break;
          case 1:
            pred = v.hist1 + (-v.hist1).shr4;
            break;
          case 2:
            pred = v.hist1 * 2 + (-(v.hist1 * 3)).shr5 - v.hist2 + v.hist2.shr4;
            break;
          default:
            pred = v.hist1 * 2 +
                (-(v.hist1 * 13)).shr6 -
                v.hist2 +
                (v.hist2 * 3).shr4;
        }

        final s = _clamp16(raw + pred);
        v.hist2 = v.hist1;
        v.hist1 = s;
        samples[i * 2 + j] = s;
      }
    }
    v.nibbleIndex = 0;

    v.blockEnd = end;
    v.blockLoop = end && loop;
    // an end block continues from the source's loop address (read from the
    // directory at this point, like hardware does)
    v.brrAddr = end ? _dirEntry(v, 2) : (v.brrAddr + 9).mask16;
  }

  /// a non-looping end block keys the voice off with its envelope at zero.
  void _silence(Voice v) {
    v.envMode = EnvMode.off;
    v.env = 0;
    v.keyOn = false;
  }

  /// advances the noise LFSR by one step (15-bit, feedback = bit0 XOR bit1
  /// fed back into bit14 - the commonly documented SNES noise polynomial).
  void _updateNoise() {
    final feedback = _noiseLfsr.mask1 ^ _noiseLfsr.shr1.mask1;
    _noiseLfsr = _noiseLfsr.shr1 | feedback.shl14;
    _noiseSampleValue = _noiseLfsr.bit14 ? (_noiseLfsr - 0x8000) : _noiseLfsr;
  }

  double mixL = 0.0;
  double mixR = 0.0;

  static const _inv4096 = 1.0 / 4096.0;
  static const _inv128 = 1.0 / 128.0;
  static const _inv32768 = 1.0 / 32768.0;

  /// advances all voices by one output sample (called at the DSP's native
  /// 32000Hz rate) and returns (left, right) as floats in roughly [-1, 1].
  (double, double) mixSample() {
    mixSampleInto();
    return (mixL, mixR);
  }

  /// Allocation-free variant of [mixSample]; writes results to [mixL]/[mixR].
  void mixSampleInto() {
    // noise LFSR ticks at a rate selected by FLG bits0-4 (same period table
    // used by the envelope rates).
    final noisePeriod = _rateToSamples[flg.mask5];
    if (noisePeriod != 0x7fffffff) {
      _noiseTick++;
      if (_noiseTick >= noisePeriod) {
        _noiseTick = 0;
        _updateNoise();
      }
    }

    double left = 0.0, right = 0.0;
    double echoInL = 0.0, echoInR = 0.0;

    for (int i = 0; i < 8; i++) {
      final v = voices[i];
      if (v.envMode == EnvMode.off) continue;

      if (v.nibbleIndex >= 16) {
        _decodeNextBlock(v);
        if (v.blockEnd) {
          endx |= 1 << i;
          if (!v.blockLoop) _silence(v);
        }
      }

      int sample;
      if (nonMask.bit(i)) {
        sample = _noiseSampleValue;
      } else {
        // linear interpolation toward the next decoded sample (real
        // hardware uses a 4-tap Gaussian filter - documented
        // simplification). at a block boundary we skip interpolation
        // rather than look ahead into the next (not yet decoded) block.
        final s0 = v.decoded[v.nibbleIndex];
        final next = v.nibbleIndex + 1;
        final s1 = next < 16 ? v.decoded[next] : s0;
        final frac = v.pitchCounter * _inv4096;
        sample = (s0 + (s1 - s0) * frac).round();
      }
      _stepEnvelope(v);

      final amp = sample * v.env ~/ 0x800;
      v.outx = amp;
      v.envx = v.env;

      final ampL = amp * (v.volL.rel8) * _inv128;
      final ampR = amp * (v.volR.rel8) * _inv128;
      left += ampL * _inv32768;
      right += ampR * _inv32768;
      if (eonMask.bit(i)) {
        echoInL += ampL;
        echoInR += ampR;
      }

      // advance pitch counter; step to the next nibble once we've
      // consumed a full sample period
      v.pitchCounter += v.pitch == 0 ? 0x1000 : v.pitch;
      while (v.pitchCounter >= 0x1000) {
        v.pitchCounter -= 0x1000;
        v.nibbleIndex++;
        if (v.nibbleIndex >= 16) {
          if (v.envMode == EnvMode.off) break;
          _decodeNextBlock(v);
          if (v.blockEnd) {
            endx |= 1 << i;
            if (!v.blockLoop) {
              _silence(v);
              break;
            }
          }
        }
      }
    }

    // echo: simplified delay+feedback line in APU RAM (no FIR filter - see
    // class doc). buffer holds 4 bytes/sample (L16,R16) starting at ESA.
    {
      final bufBytes = edl == 0 ? 4 : edl * 0x800;
      final addr = (esa.shl8 + _echoPos).mask16;
      final echoOutL = (_ram(addr) | _ram(addr + 1).shl8).rel16;
      final echoOutR = (_ram(addr + 2) | _ram(addr + 3).shl8).rel16;

      left += echoOutL * _inv32768 * (evolL.rel8) * _inv128;
      right += echoOutR * _inv32768 * (evolR.rel8) * _inv128;

      if (!flg.bit5) {
        final newL = _clamp16(echoInL.round() + (echoOutL * (efb.rel8)) ~/ 128);
        final newR = _clamp16(echoInR.round() + (echoOutR * (efb.rel8)) ~/ 128);
        spc.ram[addr] = newL.mask8;
        spc.ram[(addr + 1).mask16] = newL.shr8.mask8;
        spc.ram[(addr + 2).mask16] = newR.mask8;
        spc.ram[(addr + 3).mask16] = newR.shr8.mask8;
      }
      _echoPos = (_echoPos + 4) % bufBytes;
    }

    if (flg.bit6) {
      mixL = 0.0;
      mixR = 0.0;
      return; // FLG mute
    }

    left *= (mainVolL.rel8) * _inv128;
    right *= (mainVolR.rel8) * _inv128;
    mixL = left < -1.0 ? -1.0 : (left > 1.0 ? 1.0 : left);
    mixR = right < -1.0 ? -1.0 : (right > 1.0 ? 1.0 : right);
  }
}
