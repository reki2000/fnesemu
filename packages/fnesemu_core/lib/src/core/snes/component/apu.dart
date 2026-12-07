import 'dart:typed_data';

import '../../../util/state.dart';
import 'dsp.dart';
import 'spc700.dart';

/// drives the SPC700 + DSP from the main 65816's clock. Not cycle-locked to
/// the main CPU (real hardware runs them from independent-but-related
/// oscillators); this cross-multiplies elapsed main-CPU cycles into SPC700
/// cycles so the two stay in proportion without accumulating drift.
class Apu {
  Apu() : this._(Dsp());

  Apu._(this.dsp) : spc = Spc700(dsp);

  final Dsp dsp;
  final Spc700 spc;

  static const spcClockHz = 1024000; // ~1.024MHz SPC700/DSP clock
  static const dspSampleHz = 32000; // native DSP output rate
  static const _spcCyclesPerSample = spcClockHz ~/ dspSampleHz; // 32

  int _spcCycleBudget = 0; // in units of (spc-cycles * mainCpuClockHz)
  int _dspCycleAccum = 0; // real spc-cycles toward the next output sample

  // the samples not yet flushed. Float64List keeps the values of the DSP
  // unrounded until the flush, as the saved state holds them.
  var _bufL = Float64List(256);
  var _bufR = Float64List(256);
  int _bufLength = 0;

  /// Saves the SPC700 and DSP state, the clock cross-multiplication accumulators and the samples not yet flushed.
  void saveState(StateWriter w) {
    w.section('snes-apu');
    w.ints([_spcCycleBudget, _dspCycleAccum]);
    w.floats(Float64List.sublistView(_bufL, 0, _bufLength));
    w.floats(Float64List.sublistView(_bufR, 0, _bufLength));
    spc.saveState(w);
  }

  /// Restores the state written by [saveState].
  void loadState(StateReader s) {
    s.section('snes-apu');
    final v = s.ints();
    if (v.length != 2) throw const StateMismatch('snes apu state layout');
    _spcCycleBudget = v[0];
    _dspCycleAccum = v[1];
    final left = s.floats();
    final right = s.floats();
    if (left.length != right.length) {
      throw const StateMismatch('snes apu sample buffers');
    }
    while (_bufL.length < left.length) {
      _grow();
    }
    _bufL.setAll(0, left);
    _bufR.setAll(0, right);
    _bufLength = left.length;
    spc.loadState(s);
  }

  void reset() {
    spc.reset();
    dsp.reset();
    _spcCycleBudget = 0;
    _dspCycleAccum = 0;
    _bufLength = 0;
  }

  void _grow() {
    final n = _bufL.length * 2;
    _bufL = Float64List(n)..setAll(0, _bufL);
    _bufR = Float64List(n)..setAll(0, _bufR);
  }

  /// call from the main bus when the 65816 writes $2140-2143.
  void mainCpuWrite(int port, int val) => spc.mainCpuWrite(port, val);

  /// call from the main bus when the 65816 reads $2140-2143.
  int mainCpuRead(int port) => spc.mainCpuRead(port);

  /// advances the APU by [mainCycles] main-CPU cycles (clocked at
  /// [mainCpuClockHz]).
  void exec(int mainCycles, int mainCpuClockHz) {
    _spcCycleBudget += mainCycles * spcClockHz;
    while (_spcCycleBudget >= mainCpuClockHz) {
      final before = spc.cycle;
      if (!spc.exec()) {
        // unimplemented opcode: drop the remaining budget so it doesn't
        // grow without bound across subsequent calls
        _spcCycleBudget = 0;
        break;
      }
      final spent = spc.cycle - before;
      _spcCycleBudget -= spent * mainCpuClockHz;
      _tickDsp(spent);
    }
  }

  void _tickDsp(int spcCycles) {
    _dspCycleAccum += spcCycles;
    while (_dspCycleAccum >= _spcCyclesPerSample) {
      _dspCycleAccum -= _spcCyclesPerSample;
      dsp.mixSampleInto();
      if (_bufLength == _bufL.length) _grow();
      _bufL[_bufLength] = dsp.mixL;
      _bufR[_bufLength] = dsp.mixR;
      _bufLength++;
    }
  }

  /// returns accumulated samples as an interleaved stereo Float32List and
  /// clears the internal buffer. empty if nothing has accumulated yet.
  Float32List flush() {
    final n = _bufLength;
    final out = Float32List(n * 2);
    final bufL = _bufL, bufR = _bufR;
    for (int i = 0; i < n; i++) {
      out[i * 2] = bufL[i];
      out[i * 2 + 1] = bufR[i];
    }
    _bufLength = 0;
    return out;
  }
}
