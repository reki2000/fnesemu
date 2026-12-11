import 'dart:typed_data';

import '../../../types.dart';
import '../../../util/state.dart';
import '../bus.dart';
import 'dsp.dart';
import 'pi.dart';

// The audio interface at 0x0c006c00.
//
// Source: YAGCD chapter 5.10 and the local register digest.
// AICR: 6 DSP sample rate (0 = 48 kHz, 1 = 32 kHz), 5 SCRESET (write 1 to
// clear AISCNT), 4 AIINTVLD (0 = the AIIT match sets AIINT, 1 = AIINT
// holds its value), 3 AIINT (write 1 to clear; set whatever the mask),
// 2 AIINTMSK (1 = the PI interrupt is enabled), 1 AFR (streaming sample
// rate, 0 = 32 kHz, 1 = 48 kHz), 0 PSTAT (1 = the streaming sample clock
// runs). AIVR holds the streaming volume (bits 8-15 right, 0-7 left).
// AISCNT counts the stereo streaming samples, AIIT is the value at which
// AIINT is raised.
//
// The digest lists bit 6 as the DSP rate and bit 1 as AFR, so the audio
// DMA rate comes from bit 6 and the streaming clock from bit 1. The
// polarity of bit 6 (0 = 48 kHz) is not verified. The polarity of AFR
// follows the disc software: its audio setup sets AFR, times one AISCNT
// step with the time base and retries while the step is near a 32 kHz
// period, accepting a step shorter than that, which a 48 kHz clock gives.
//
// Assumptions: AIVR scales the streaming (disc) audio only, so it is not
// applied to the DMA audio emitted here; disc streaming audio itself is
// not produced by this class.

class GcAi extends GcWordDevice {
  static const cpuClock = 486000000;

  static const _pstat = 1 << 0,
      _afr = 1 << 1,
      _mask = 1 << 2,
      _aiInt = 1 << 3,
      _intValid = 1 << 4,
      _scReset = 1 << 5,
      _dspRate = 1 << 6;

  final GcPi pi;
  final GcDsp dsp;

  /// The CPU clock, when the owner gives one. AISCNT is then brought up to
  /// it when it is read, so that software timing one sample step with the
  /// time base sees it step at its rate, not at the granularity of [tick].
  final int Function()? clock;

  /// The clocks given to [tick], the clock without [clock].
  int _ticked = 0;

  /// The clock up to which the streaming counter has run.
  int _streamClock = 0;

  /// Receives the DMA audio in blocks of 1/60 s, stereo.
  void Function(AudioBuffer)? onAudio;

  int _control = 0, _volume = 0, _count = 0, _timing = 0;
  int _dmaPhase = 0, _streamPhase = 0;

  Float32List _block = Float32List(0);
  int _filled = 0, _blockRate = 0;

  GcAi(this.pi, this.dsp, [this.clock]);

  int get _now => clock?.call() ?? _ticked;

  void reset() {
    _control = _volume = _count = _timing = 0;
    _dmaPhase = _streamPhase = 0;
    _filled = 0;
    _blockRate = 0;
    _streamClock = _now;
    pi.set(GcIrq.ai, false);
  }

  void save(StateWriter s) {
    s.section('gc-ai');
    s.ints([
      _control,
      _volume,
      _count,
      _timing,
      _dmaPhase,
      _streamPhase,
      _streamClock,
      _ticked,
    ]);
  }

  void load(StateReader s) {
    s.section('gc-ai');
    final f = s.fields(8, 'gc-ai');
    _control = f[0];
    _volume = f[1];
    _count = f[2];
    _timing = f[3];
    _dmaPhase = f[4];
    _streamPhase = f[5];
    _streamClock = f[6];
    _ticked = f[7];
    _filled = 0;
    _blockRate = 0;
    _update();
  }

  /// The audio DMA sample rate.
  int get dmaRate => _control & _dspRate != 0 ? 32000 : 48000;

  /// The streaming sample rate.
  int get streamRate => _control & _afr != 0 ? 48000 : 32000;

  void _update() =>
      pi.set(GcIrq.ai, _control & _aiInt != 0 && _control & _mask != 0);

  /// Advances the DMA and the streaming clocks by [cpuClocks].
  void tick(int cpuClocks) {
    final rate = dmaRate;
    _dmaPhase += cpuClocks * rate;
    while (_dmaPhase >= cpuClock) {
      _dmaPhase -= cpuClock;
      _output(dsp.pullFrame(), rate);
    }
    _ticked += cpuClocks;
    _runStream();
  }

  /// Runs the streaming sample counter up to the clock.
  void _runStream() {
    final now = _now;
    if (now < _streamClock) _streamClock = now;
    final cpuClocks = now - _streamClock;
    _streamClock = now;
    if (_control & _pstat != 0) {
      _streamPhase += cpuClocks * streamRate;
      if (_streamPhase >= cpuClock) {
        final n = _streamPhase ~/ cpuClock;
        _streamPhase -= n * cpuClock;
        final distance = (_timing - _count) & 0xffffffff;
        _count = (_count + n) & 0xffffffff;
        if (distance >= 1 && distance <= n && _control & _intValid == 0) {
          _control |= _aiInt;
          _update();
        }
      }
    }
  }

  void _output(int frame, int rate) {
    final sink = onAudio;
    if (sink == null) return;
    if (rate != _blockRate) {
      _flush();
      _blockRate = rate;
      _block = Float32List(rate ~/ 60 * 2);
    }
    final b = _block;
    // The first halfword is the right sample (see dsp.dart).
    b[_filled] = frame.toSigned(16) / 32768;
    b[_filled + 1] = (frame >> 16).toSigned(16) / 32768;
    _filled += 2;
    if (_filled == b.length) _flush();
  }

  void _flush() {
    final sink = onAudio;
    if (_filled > 0 && sink != null) {
      sink(AudioBuffer(
          _blockRate, 2, Float32List.sublistView(_block, 0, _filled)));
      _block = Float32List(_block.length);
    }
    _filled = 0;
  }

  @override
  int readWord(int offset) {
    switch (offset & 0x1c) {
      case 0x00:
        return _control;
      case 0x04:
        return _volume;
      case 0x08:
        _runStream();
        return _count;
      case 0x0c:
        return _timing;
      default:
        return 0;
    }
  }

  @override
  void writeWord(int offset, int value) {
    switch (offset & 0x1c) {
      case 0x00:
        _runStream();
        if (value & _scReset != 0) _count = 0;
        const kept = _pstat | _afr | _mask | _intValid | _dspRate;
        _control = _control & _aiInt & ~(value & _aiInt) | value & kept;
        _update();
      case 0x04:
        _volume = value & 0xffff;
      case 0x0c:
        _timing = value & 0xffffffff;
    }
  }
}
