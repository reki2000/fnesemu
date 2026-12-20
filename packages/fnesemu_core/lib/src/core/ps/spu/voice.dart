import '../../../components/spu/adpcm.dart';
import '../../../util/debug.dart';
import '../../../util/int.dart';
import '../../../util/uint8list.dart';
import '../state.dart';
import 'spu.dart';

part 'adpcm.dart';

final _log = DebugLog('ps.spu.voice');

class Envelope {
  static const counterMax = 0x400000;

  final bool enabled;
  final int step;
  final int shift;
  final bool exponential;
  final bool decreasing;
  final bool negativePhase;
  final int couterDecrement;

  int counter = counterMax;

  Envelope(this.enabled, this.step, this.shift, this.exponential,
      this.decreasing, this.negativePhase, this.couterDecrement);

  factory Envelope.of(
      int step_, int shift_, bool exponential_, bool decreasing_,
      {bool negativePhase_ = false}) {
    final rawStep = 7 - step_;
    final baseStep = decreasing_ ^ negativePhase_
        ? ~rawStep
        : rawStep; // +7,+6,+5,+4 => -8,-7,-6,-5
    final step = baseStep << (11 - shift_).max(0);
    final counterDecrement = 0x400000 >> (shift_ - 11).max(0);

    return Envelope(
      true,
      step,
      shift_,
      exponential_,
      decreasing_,
      false,
      counterDecrement,
    );
  }

  factory Envelope.none() => Envelope(false, 0, 0, false, false, false, 0);

  void saveState(StateWriter w) {
    w.ints([step, shift, couterDecrement, counter]);
    for (final b in [enabled, exponential, decreasing, negativePhase]) {
      w.boolean(b);
    }
  }

  /// Reads an envelope saved by [saveState] as a new envelope, because the defining fields of an envelope are final.
  static Envelope restore(StateReader s) {
    final v = s.fields(4, 'ps spu envelope');
    final flags = [for (var i = 0; i < 4; i++) s.boolean()];
    return Envelope(flags[0], v[0], v[1], flags[1], flags[2], flags[3], v[2])
      ..counter = v[3];
  }

  int apply(int current) {
    if (!enabled) return current;

    final dec = couterDecrement >>
        ((!decreasing && exponential && current > 0x6000) ? 2 : 0);

    counter = (counter - dec).max(0);

    if (counter > 0) {
      return current;
    }

    counter = counterMax;
    final applyStep =
        (decreasing && exponential) ? (step * current).shr15 : step;
    final vol = (current + applyStep);

    return !decreasing
        ? vol.clip(-0x8000, 0x7fff)
        : negativePhase
            ? vol.clip(-0x8000, 0)
            : vol.max(0);
  }
}

class Voice {
  final int no;
  final Spu spu;
  Voice(this.spu, this.no);

  bool noise = false;
  bool pitchModulation = false;

  // Volume control

  final _volReg = List<int>.filled(2, 0);
  final _vol = List<int>.filled(2, 0); // current volume
  final _volSweep =
      List<Envelope>.generate(2, (_) => Envelope.none(), growable: false);

  int volume(int lr) => _volReg[lr];

  setVolume(int lr, int val) {
    _volReg[lr] = val;

    if (!val.bit15) {
      _vol[lr] = val.shl1.rel16;
      _volSweep[lr] = Envelope.none();
    } else {
      _volSweep[lr] = Envelope.of(
          val.shr8.mask2, val.shr2.mask5, val.bit14, val.bit13,
          negativePhase_: val.bit6);
    }
  }

  // ADSR envelope control

  int adsr = 0;
  int adsrVolume = 0;

  Envelope envelope = Envelope.none();
  int sustainLevel = 0;
  int _adsrPhase = 0;

  void setAttackDecay(int v) => adsr = adsr.setL16(v);
  void setSustainRelease(int v) => adsr = adsr.setH16(v);

  // ADPCM decode control

  int startAddr = 0;
  int _repeatAddr = 0;

  bool _repeatAddrSet = false;
  int get repeatAddr => _repeatAddr;
  set repeatAddr(int value) {
    _repeatAddrSet = true;
    _repeatAddr = value;
  }

  int pitch = 0;

  int _addr = 0;
  bool endx = true;

  static const blockSize = 28;
  static const blockOldSize = 4;
  final _block = List<int>.filled(blockSize + blockOldSize, 0, growable: false);
  int _blockIndex = 0;

  int _counter = 0;

  int logCounter = 0;

  void reset() {
    _block.fillRange(0, _block.length, 0);
    _blockIndex = 0;
    _counter = 0;
    endx = false;
    envelope = Envelope.none();
    adsrVolume = 0;
    _adsrPhase = 0;
    repeatAddr = 0;
    _repeatAddrSet = false;
    _volSweep[0] = Envelope.none();
    _volSweep[1] = Envelope.none();
  }

  /// output of [clock]: left, right and the sample before the volume
  int outLeft = 0, outRight = 0, outSample = 0;

  /// proceed to next sample, the output is in [outLeft], [outRight] and
  /// [outSample]
  void clock(int prevSample) {
    int step = pitch;
    if (pitchModulation && no > 0) {
      // modulated by the output of the previous voice
      step = (step.rel16 * (prevSample + 0x8000)).shr15.mask16;
    }
    _counter += step.min(0x4000);

    _blockIndex += _counter.shr12;
    _counter &= 0xfff;

    if (_blockIndex >= blockSize) {
      decodeBlock();
      _blockIndex -= blockSize;
    }

    final i = _blockIndex + blockOldSize;
    final val = noise
        ? spu.noiseLevel.rel16
        : spuGaussian(_block[i], _block[i - 1], _block[i - 2], _block[i - 3],
            _counter.shr4.mask8);

    adsrVolume = envelope.apply(adsrVolume);

    switch (_adsrPhase) {
      case 1:
        if (adsrVolume == 0x7fff) {
          envelope = Envelope.of(0, adsr.shr4.mask4, true, true); // decay
          _adsrPhase = 2;
        }
      case 2:
        if (adsrVolume <= sustainLevel) {
          envelope = Envelope.of(adsr.shr22.mask2, adsr.shr24.mask5, adsr.bit31,
              adsr.bit30); // sustain
          _adsrPhase = 3;
        }
    }

    final adsrVal = val * adsrVolume ~/ 0x8000;

    final vol0 = _vol[0] = _volSweep[0].apply(_vol[0]);
    final vol1 = _vol[1] = _volSweep[1].apply(_vol[1]);

    outLeft = adsrVal * vol0 ~/ 0x8000;
    outRight = adsrVal * vol1 ~/ 0x8000;
    outSample = adsrVal;
  }

  void keyOn() {
    // _log.debugc(() =>
    //     "keyOn  ch:$no addr:${startAddr.x6} pitch:${pitch.x6} vol:${_volReg[0].x4},${_volReg[1].x4} e:${adsr.x8}");
    _addr = startAddr;
    if (!_repeatAddrSet) {
      repeatAddr = startAddr;
    }

    decodeBlock();

    _blockIndex = 0;
    _counter = 0;

    envelope = Envelope.of(
        adsr.shr8.mask2, adsr.shr10.mask5, adsr.bit15, false); // attack
    sustainLevel = (adsr.mask4 + 1).shl11;
    adsrVolume = 0;
    _adsrPhase = 1;

    endx = false;
  }

  void keyOff() {
    _adsrPhase = 4;
    envelope = Envelope.of(0, adsr.shr16.mask5, adsr.bit21, true); // release

    // _log.debugc(() =>
    //     "keyOff ch:$no addr:${startAddr.x6} pitch:${pitch.x6} vol:${_volReg[0].x4},${_volReg[1].x4} e:${adsr.x8}");
  }

  void saveState(StateWriter w) {
    w.ints([
      adsr, adsrVolume, sustainLevel, _adsrPhase, startAddr, _repeatAddr, //
      pitch, _addr, _blockIndex, _counter, logCounter, outLeft, outRight, outSample,
    ]);
    w.ints(_volReg);
    w.ints(_vol);
    w.ints(_block);
    for (final b in [noise, pitchModulation, _repeatAddrSet, endx]) {
      w.boolean(b);
    }
    envelope.saveState(w);
    _volSweep[0].saveState(w);
    _volSweep[1].saveState(w);
  }

  void loadState(StateReader s) {
    final v = s.fields(14, 'ps spu voice');
    adsr = v[0];
    adsrVolume = v[1];
    sustainLevel = v[2];
    _adsrPhase = v[3];
    startAddr = v[4];
    _repeatAddr = v[5];
    pitch = v[6];
    _addr = v[7];
    _blockIndex = v[8];
    _counter = v[9];
    logCounter = v[10];
    outLeft = v[11];
    outRight = v[12];
    outSample = v[13];
    s.intsInto(_volReg);
    s.intsInto(_vol);
    s.intsInto(_block);
    noise = s.boolean();
    pitchModulation = s.boolean();
    _repeatAddrSet = s.boolean();
    endx = s.boolean();
    envelope = Envelope.restore(s);
    _volSweep[0] = Envelope.restore(s);
    _volSweep[1] = Envelope.restore(s);
  }

  String dump() => "${no.d2}${endx ? "E" : "R"}:"
      "${_volReg[1].x4}${_volReg[0].x4}-"
      "${startAddr.shr3.x4}${pitch.x4}-"
      "${adsr.x8}-"
      "${_addr.shr3.x4}${adsrVolume.x4}";
}
