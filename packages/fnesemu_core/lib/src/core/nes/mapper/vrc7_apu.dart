import 'dart:typed_data';

import '../../../components/ym2413/opll.dart';
import '../../../util/state.dart';

/// VRC7 audio: the OPLL of the chip at 3.58MHz, which makes a sample every
/// 36 CPU cycles, 18 samples of the APU output buffer (CPU clock / 2).
class Vrc7Apu {
  final _opll = Opll(OpllVariant.vrc7, clocksPerSample: 4);

  set mute(bool value) => _opll.muted = value;

  /// Ends every sound and keeps the registers.
  void reset() => _opll.silence();

  /// Saves the user instrument, the registers, the LFO counters and every
  /// channel.
  void saveState(StateWriter w) => _opll.saveState(w);

  /// Restores the state written by [saveState].
  void loadState(StateReader s) => _opll.loadState(s);

  void selectReg(int val) => _opll.writeAddress(val);

  void write(int val) => _opll.writeData(val);

  var buffer = Float32List(0);

  /// Generates output for the specified CPU cycles at the APU sample rate
  Float32List exec(int cpuCycles) {
    final cycles = cpuCycles ~/ 2;
    if (buffer.length != cycles) buffer = Float32List(cycles);
    _opll.renderTo(buffer, 0, cycles);
    return buffer;
  }

  String dump() => _opll.dump();
}
