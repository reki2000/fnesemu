import 'dart:typed_data';

import '../../../components/spu/adpcm.dart';
import '../../../components/spu/noise.dart';
import '../../../components/spu/reverb_fir.dart';
import '../../../util/int.dart';
import '../state.dart';

/// SPU2 has two cores of 24 voices sharing 2 MiB of sound RAM. Voices use
/// 16-byte ADPCM blocks with 28 samples, ADSR envelopes and four-point
/// Gaussian interpolation. Registers follow the libsd header and ps2tek
/// AutoDMA page. A voice with its NON bit set plays the noise generator of
/// its core, clocked by ATTR bits 8 to 13 as on the PS1 SPU. Voice and
/// master volumes sweep as described for the PS1 SPU. A core with ATTR bit
/// 7 set runs the PS1 reverb on the voices of VMIXEL/VMIXER in its work
/// area ESA..EEA. The MMIX switches route the voices, the AutoDMA input and
/// the core input (the output of core 0 for core 1, scaled by AVOL) to the
/// dry and wet mixes. IRQINFO read effects and the STATX bit order remain
/// unverified.
class Spu2 {
  static const base = 0x1f900000, end = 0x1f900800;
  static const sampleHz = 48000;

  /// IOP clocks per output sample: 36.864MHz / 48kHz
  static const clocksPerSample = 768;

  static bool handles(int address) => address >= base && address < end;

  /// sound memory in halfwords; the registers address it in halfwords
  final ram = Uint16List(0x100000);
  final cores = [Spu2Core(0), Spu2Core(1)];

  /// called when a core reaches its interrupt address
  void Function()? onInterrupt;

  /// called with the stereo samples when [output] is full
  void Function(Float32List)? onAudio;

  final output = Float32List(1024 * 2);
  int _outputIndex = 0;
  int _clocks = 0;

  /// bit 2 + core: the core reached its interrupt address
  int irqInfo = 0;
  final _common = Uint16List(0x50);

  void saveState(StateWriter w) {
    w.section('spu2');
    w.typed(ram);
    w.typed(_common);
    w.typed(output);
    w.ints([irqInfo, _outputIndex, _clocks]);
    for (final c in cores) {
      c.saveState(w);
    }
  }

  void loadState(StateReader s) {
    s.section('spu2');
    s.typed(ram);
    s.typed(_common);
    s.typed(output);
    final v = s.fields(3, 'spu2');
    irqInfo = v[0];
    _outputIndex = v[1];
    _clocks = v[2];
    for (final c in cores) {
      c.loadState(s);
      _deriveCommon(c);
    }
  }

  /// sets the values that the common area of [c] holds
  void _deriveCommon(Spu2Core c) {
    final at = c.index * 0x14;
    for (var r = 0; r < 0x14; r++) {
      _writeCommon(c, r << 1, _common[at + r]);
    }
  }

  /// a write to the common area of [c] at offset [r] other than MVOLL and
  /// MVOLR
  void _writeCommon(Spu2Core c, int r, int value) {
    final v = value.rel16;
    switch (r) {
      case 4:
        c.evolL = v;
      case 6:
        c.evolR = v;
      case 8:
        c.avolL = v;
      case 0xa:
        c.avolR = v;
      default:
        if (r >= 0x14) c.reverb.coef[(r - 0x14) >> 1] = v;
    }
  }

  void reset() {
    ram.fillRange(0, ram.length, 0);
    for (final c in cores) {
      c.reset();
    }
    irqInfo = 0;
    _common.fillRange(0, _common.length, 0);
    _outputIndex = _clocks = 0;
  }

  // ---- registers ----

  int read(int address, int size) {
    if (size == 4) return read16(address) | read16(address + 2) << 16;
    return read16(address & ~1);
  }

  void write(int address, int size, int value) {
    if (size == 4) {
      write16(address, value.mask16);
      write16(address + 2, (value >> 16).mask16);
    } else {
      write16(address & ~1, value.mask16);
    }
  }

  int read16(int address) {
    final o = address - base;
    if (o >= 0x760) {
      if (o == 0x7c2) return irqInfo;
      if (o < 0x7b0) {
        final c = cores[(o - 0x760) ~/ 0x28];
        final r = (o - 0x760) % 0x28;
        if (r == 0x10) return c.mvolL.level.mask16;
        if (r == 0x12) return c.mvolR.level.mask16;
      }
      return _common[(o - 0x760) >> 1];
    }
    final core = cores[o >> 10];
    final r = o.mask10;
    if (r < 0x180) return core.voices[r >> 4].read((r >> 1).mask3);
    if (r >= 0x1c0 && r < 0x2e0) {
      final v = core.voices[(r - 0x1c0) ~/ 12];
      final addr = switch (((r - 0x1c0) % 12) >> 2) {
        0 => v.ssa,
        1 => v.lsa,
        _ => v.nax,
      };
      return !r.bit1 ? addr >> 16 : addr.mask16;
    }
    switch (r) {
      case 0x19a:
        return core.attr;
      case 0x19c:
        return core.irqa >> 16;
      case 0x19e:
        return core.irqa.mask16;
      case 0x1a8:
        return core.tsa >> 16;
      case 0x1aa:
        return core.tsa.mask16;
      case 0x1ac:
        final v = _readRam(core.tsa);
        core.tsa = (core.tsa + 1) & 0xfffff;
        return v;
      case 0x1b0:
        return core.admaCtrl;
      case 0x340:
        return core.endx.mask16;
      case 0x342:
        return core.endx >> 16;
      case 0x344:
        // STATX: bit 7 reports that the core takes data (observed from BIOS
        // polling; unverified)
        return 0x80;
    }
    return core.regs[r >> 1];
  }

  void write16(int address, int value) {
    final o = address - base;
    if (o >= 0x760) {
      _common[(o - 0x760) >> 1] = value;
      if (o < 0x7b0) {
        final c = cores[(o - 0x760) ~/ 0x28];
        final r = (o - 0x760) % 0x28;
        if (r == 0) c.mvolL.write(value);
        if (r == 2) c.mvolR.write(value);
        _writeCommon(c, r, value);
      }
      return;
    }
    final core = cores[o >> 10];
    final r = o.mask10;
    core.regs[r >> 1] = value;
    if (r < 0x180) {
      core.voices[r >> 4].write((r >> 1).mask3, value);
      return;
    }
    if (r >= 0x1c0 && r < 0x2e0) {
      final v = core.voices[(r - 0x1c0) ~/ 12];
      int set(int old) => !r.bit1
          ? (value.mask4) << 16 | (old.mask16)
          : (old & 0xf0000) | value;
      switch (((r - 0x1c0) % 12) >> 2) {
        case 0:
          v.ssa = set(v.ssa);
        case 1:
          v.lsa = set(v.lsa);
          v.lsaSet = true;
        case 2:
          v.nax = set(v.nax);
      }
      return;
    }
    switch (r) {
      case 0x180:
        core.pmon = (core.pmon & 0xff0000) | value;
      case 0x182:
        core.pmon = (core.pmon.mask16) | (value.mask8) << 16;
      case 0x184:
        core.non = (core.non & 0xff0000) | value;
      case 0x186:
        core.non = (core.non.mask16) | (value.mask8) << 16;
      case 0x188:
        core.vmixl = (core.vmixl & 0xff0000) | value;
      case 0x18a:
        core.vmixl = (core.vmixl.mask16) | (value.mask8) << 16;
      case 0x18c:
        core.vmixel = (core.vmixel & 0xff0000) | value;
      case 0x18e:
        core.vmixel = (core.vmixel.mask16) | (value.mask8) << 16;
      case 0x190:
        core.vmixr = (core.vmixr & 0xff0000) | value;
      case 0x192:
        core.vmixr = (core.vmixr.mask16) | (value.mask8) << 16;
      case 0x194:
        core.vmixer = (core.vmixer & 0xff0000) | value;
      case 0x196:
        core.vmixer = (core.vmixer.mask16) | (value.mask8) << 16;
      case 0x198:
        core.mmix = value;
      case 0x19a:
        core.attr = value;
        // clearing the interrupt enable acknowledges the interrupt
        if (!value.bit6) irqInfo &= ~(4 << core.index);
      case 0x19c:
        core.irqa = (value.mask4) << 16 | (core.irqa.mask16);
      case 0x19e:
        core.irqa = (core.irqa & 0xf0000) | value;
      case 0x1a0:
        _keyOn(core, value);
      case 0x1a2:
        _keyOn(core, (value.mask8) << 16);
      case 0x1a4:
        core.keyOff(value);
      case 0x1a6:
        core.keyOff((value.mask8) << 16);
      case 0x1a8:
        core.tsa = (value.mask4) << 16 | (core.tsa.mask16);
      case 0x1aa:
        core.tsa = (core.tsa & 0xf0000) | value;
      case 0x1ac:
        writeTransfer(core.index, value);
      case 0x1b0:
        core.setAdmaCtrl(value);
      case 0x340:
      case 0x342:
        core.endx = 0; // unverified
      default:
        if (r >= 0x2e0 && r < 0x340) {
          core.reverb.writeRegister(r, core.regs);
          // the work areas may have met before the change
          cores[core.index ^ 1].reverb.wake();
        }
    }
  }

  void _keyOn(Spu2Core core, int bits) {
    for (var i = 0; i < 24; i++) {
      final bit = 1 << i;
      if (bits & bit != 0) {
        core.voices[i].keyOn();
        core.activeMask |= bit;
        core.voicesIdle = false;
        core.endx &= ~bit;
      }
    }
  }

  // ---- transfers ----

  /// true when DMA to [core] goes to the AutoDMA input buffer
  bool autoDma(int core) => cores[core].admaActive;

  /// true when the AutoDMA input of [core] has room for a block
  bool admaWants(int core) => cores[core].admaFree > 0;

  /// IOP clocks until the next AutoDMA block request or sample with an
  /// enabled SPU2 interrupt.
  int get nextEventClocks {
    final anyIrq = (cores[0].attr.bit6) || (cores[1].attr.bit6);
    final anyActive = !cores[0].voicesIdle ||
        cores[0].admaActive ||
        !cores[1].voicesIdle ||
        cores[1].admaActive;
    var soonest = 1 << 40;
    if (anyIrq && anyActive) {
      soonest = clocksPerSample - _clocks;
    }
    for (final c in cores) {
      if (c.admaActive) {
        if (c.admaFree > 0) return 1;
        final s = (256 - c.admaPos) * clocksPerSample - _clocks;
        if (s < soonest) soonest = s;
      }
    }
    return soonest < 1 ? 1 : soonest;
  }

  /// stores an AutoDMA block of 256 left samples and 256 right samples
  void admaBlock(int core, List<int> halfwords) {
    final c = cores[core];
    final at = 0x2000 + core * 0x400 + c.admaWriteHalf * 0x100;
    for (var i = 0; i < 256; i++) {
      ram[at + i] = halfwords[i];
      ram[at + 0x200 + i] = halfwords[256 + i];
    }
    cores[0].reverb.wakeFor(at, at + 0x300);
    cores[1].reverb.wakeFor(at, at + 0x300);
    c.admaWriteHalf ^= 1;
    c.admaFree--;
  }

  /// writes a halfword at the transfer address of [core]
  void writeTransfer(int core, int value) {
    final c = cores[core];
    _checkIrq(c.tsa, 1);
    ram[c.tsa] = value;
    if (value != 0) {
      cores[0].reverb.wakeFor(c.tsa, c.tsa + 1);
      cores[1].reverb.wakeFor(c.tsa, c.tsa + 1);
    }
    c.tsa = (c.tsa + 1) & 0xfffff;
  }

  /// reads a halfword at the transfer address of [core]
  int readTransfer(int core) {
    final c = cores[core];
    final v = _readRam(c.tsa);
    c.tsa = (c.tsa + 1) & 0xfffff;
    return v;
  }

  int _readRam(int address) {
    _checkIrq(address, 1);
    return ram[address];
  }

  /// raises the interrupt of a core whose address is in [address] ..
  /// [address] + [length]
  void _checkIrq(int address, int length) {
    final c0 = cores[0], c1 = cores[1];
    if (!(c0.attr | c1.attr).bit6) return;
    if (c0.attr.bit6 &&
        c0.irqa >= address &&
        c0.irqa < address + length &&
        !irqInfo.bit2) {
      irqInfo |= 4;
      onInterrupt?.call();
    }
    if (c1.attr.bit6 &&
        c1.irqa >= address &&
        c1.irqa < address + length &&
        !irqInfo.bit3) {
      irqInfo |= 8;
      onInterrupt?.call();
    }
  }

  // ---- output ----

  /// advances by [clocks] IOP clocks
  void advance(int clocks) {
    _clocks += clocks;
    while (_clocks >= clocksPerSample) {
      _clocks -= clocksPerSample;
      _sample();
    }
  }

  void _sample() {
    var left = 0, right = 0;
    for (var ci = 0; ci < 2; ci++) {
      final c = cores[ci];
      // the core input: core 1 takes the output of core 0
      final inL = left * c.avolL >> 15, inR = right * c.avolR >> 15;
      final mmix = c.mmix;
      var l = mmix & Spu2Core.sinL != 0 ? inL : 0;
      var r = mmix & Spu2Core.sinR != 0 ? inR : 0;
      left = right = 0;
      final mvolL = c.mvolL, mvolR = c.mvolR;
      if (mvolL.sweeping) mvolL.clock();
      if (mvolR.sweeping) mvolR.clock();
      final effect = c.attr.bit7;
      if (c.voicesIdle && !c.admaActive && !effect) {
        left = l * mvolL.level >> 15;
        right = r * mvolR.level >> 15;
        continue;
      }
      // the inputs of the reverb
      var el = 0, er = 0;
      if (effect) {
        if (mmix & Spu2Core.sinEL != 0) el = inL;
        if (mmix & Spu2Core.sinER != 0) er = inR;
      }
      if (!c.voicesIdle) {
        var prev = 0;
        var m = c.activeMask;
        final voices = c.voices;
        final pmon = c.pmon;
        final non = c.non;
        // the noise runs while the core has voices playing; its phase is
        // not audible otherwise
        final noise = c.noise;
        final attr = c.attr;
        noise.clock((attr >> 10).mask4, (attr >> 8).mask2);
        final noiseLevel = noise.level.rel16;
        final vmixl = mmix & Spu2Core.msndL != 0 ? c.vmixl : 0;
        final vmixr = mmix & Spu2Core.msndR != 0 ? c.vmixr : 0;
        final vmixel = effect && mmix & Spu2Core.msndEL != 0 ? c.vmixel : 0;
        final vmixer = effect && mmix & Spu2Core.msndER != 0 ? c.vmixer : 0;
        for (var i = 0; m != 0; i++) {
          final bit = 1 << i;
          if (m & bit == 0) {
            prev = 0;
            continue;
          }
          m &= ~bit;
          final v = voices[i];
          // the next voice may take the sample for its pitch
          final silent = v.left.level == 0 &&
              v.right.level == 0 &&
              pmon & (bit << 1) == 0;
          final s = v.clock(this, pmon & bit != 0 && i > 0, prev,
              non & bit != 0, noiseLevel, silent);
          if (v.phase == Spu2Voice.off) c.activeMask &= ~bit;
          if (v.endReached) {
            v.endReached = false;
            c.endx |= bit;
          }
          prev = s;
          final volL = v.left, volR = v.right;
          final sl = s * volL.level >> 15, sr = s * volR.level >> 15;
          if (vmixl & bit != 0) l += sl;
          if (vmixr & bit != 0) r += sr;
          if (vmixel & bit != 0) el += sl;
          if (vmixer & bit != 0) er += sr;
          if (volL.sweeping) volL.clock();
          if (volR.sweeping) volR.clock();
        }
        if (c.activeMask == 0) c.voicesIdle = true;
      }
      if (c.admaActive) {
        final at = 0x2000 + c.index * 0x400 + c.admaPlayHalf * 0x100;
        final al = ram[at + c.admaPos].rel16;
        final ar = ram[at + 0x200 + c.admaPos].rel16;
        if (mmix & Spu2Core.minL != 0) l += al;
        if (mmix & Spu2Core.minR != 0) r += ar;
        if (effect) {
          if (mmix & Spu2Core.minEL != 0) el += al;
          if (mmix & Spu2Core.minER != 0) er += ar;
        }
        if (++c.admaPos == 0x100) {
          c.admaPos = 0;
          c.admaPlayHalf ^= 1;
          if (c.admaFree < 2) c.admaFree++;
        }
      }
      left = l * mvolL.level >> 15;
      right = r * mvolR.level >> 15;
      if (effect) {
        // the wet output comes after the master volume as on the PS1 SPU;
        // whether MVOL also scales it on the SPU2 is unverified
        final rv = c.reverb;
        if (el | er == 0 && rv.asleep(cores[ci ^ 1].reverb)) {
          rv.skip();
        } else {
          rv.render(ram, _clip(el), _clip(er));
          left += rv.outLeft * c.evolL >> 15;
          right += rv.outRight * c.evolR >> 15;
        }
      }
    }
    final out = output;
    out[_outputIndex] = _clip(left) / 0x8000;
    out[_outputIndex + 1] = _clip(right) / 0x8000;
    _outputIndex += 2;
    if (_outputIndex == out.length) {
      _outputIndex = 0;
      onAudio?.call(Float32List.fromList(out));
    }
  }

  static int _clip(int v) => v < -0x8000 ? -0x8000 : (v > 0x7fff ? 0x7fff : v);
}

/// A core of the SPU2.
class Spu2Core {
  final int index;
  final voices = List.generate(24, (_) => Spu2Voice());

  /// the other registers of the core read back as written
  final regs = Uint16List(0x200);
  int attr = 0, irqa = 0, tsa = 0, admaCtrl = 0, endx = 0;
  int pmon = 0, non = 0, vmixl = 0, vmixr = 0, vmixel = 0, vmixer = 0;

  /// EVOLL and EVOLR, plain signed volumes of the reverb output
  int evolL = 0, evolR = 0;

  /// AVOLL and AVOLR, plain signed volumes of the core input. BVOLL and
  /// BVOLR are not used: libsd sets them to 0 at its start-up, before
  /// AutoDMA streams play, so they are not taken as the AutoDMA volume, and
  /// what they scale is unknown.
  int avolL = 0, avolR = 0;

  /// The MMIX switches. The bit order follows the values libsd writes (0xff0
  /// for core 0, 0xffc for core 1, and bits 6 and 7 cleared when AutoDMA
  /// stops); the left/right order within each pair is unverified.
  int mmix = 0;
  static const sinER = 1 << 0, sinEL = 1 << 1, sinR = 1 << 2, sinL = 1 << 3;
  static const minER = 1 << 4, minEL = 1 << 5, minR = 1 << 6, minL = 1 << 7;
  static const msndER = 1 << 8, msndEL = 1 << 9, msndR = 1 << 10;
  static const msndL = 1 << 11;
  final reverb = Spu2Reverb();

  /// MVOLL and MVOLR; MVOLXL and MVOLXR read their levels
  final mvolL = Spu2Volume(), mvolR = Spu2Volume();

  /// the noise generator of the core
  final noise = SpuNoise();

  /// whether every voice is off, kept by the key-on path and by the
  /// sample loop, so an idle core costs only its master volume scaling
  bool voicesIdle = true;

  /// bitmask of voices whose phase is not [Spu2Voice.off]
  int activeMask = 0;

  // the AutoDMA input: two halves of 256 samples per side, one plays while
  // the DMA fills the other
  bool admaActive = false;
  int admaPos = 0, admaPlayHalf = 0, admaWriteHalf = 0, admaFree = 0;

  Spu2Core(this.index);

  void saveState(StateWriter w) {
    w.typed(regs);
    w.ints([
      attr, irqa, tsa, admaCtrl, endx, pmon, vmixl, vmixr, mvolL.level, //
      mvolR.level, admaPos, admaPlayHalf, admaWriteHalf, admaFree
    ]);
    w.boolean(admaActive);
    for (final v in voices) {
      v.saveState(w);
    }
    // since state version 5
    w.ints([noise.level, noise.timer]);
    mvolL.saveState(w);
    mvolR.saveState(w);
    for (final v in voices) {
      v.left.saveState(w);
      v.right.saveState(w);
    }
    reverb.saveState(w);
  }

  void loadState(StateReader s) {
    s.typed(regs);
    final v = s.fields(14, 'spu2 core');
    attr = v[0];
    irqa = v[1];
    tsa = v[2];
    admaCtrl = v[3];
    endx = v[4];
    pmon = v[5];
    vmixl = v[6];
    vmixr = v[7];
    mvolL.level = v[8];
    mvolR.level = v[9];
    admaPos = v[10];
    admaPlayHalf = v[11];
    admaWriteHalf = v[12];
    admaFree = v[13];
    admaActive = s.boolean();
    var mask = 0;
    for (var i = 0; i < 24; i++) {
      voices[i].loadState(s);
      if (voices[i].phase != Spu2Voice.off) mask |= 1 << i;
    }
    activeMask = mask;
    voicesIdle = mask == 0;
    // the masks and the reverb registers follow the register mirror
    non = regs[0x184 >> 1] | (regs[0x186 >> 1].mask8) << 16;
    mmix = regs[0x198 >> 1];
    vmixel = regs[0x18c >> 1] | (regs[0x18e >> 1].mask8) << 16;
    vmixer = regs[0x194 >> 1] | (regs[0x196 >> 1].mask8) << 16;
    for (var r = 0x2e0; r < 0x340; r += 2) {
      reverb.writeRegister(r, regs);
    }
    if (s.version >= 5) {
      final x = s.fields(2, 'spu2 noise');
      noise.level = x[0];
      noise.timer = x[1];
      mvolL.loadState(s);
      mvolR.loadState(s);
      for (final v in voices) {
        v.left.loadState(s);
        v.right.loadState(s);
      }
      reverb.loadState(s);
    } else {
      // a version 4 state has no noise, sweep or reverb state; its sweeps
      // jumped to their end values
      noise.reset();
      mvolL.stop();
      mvolR.stop();
      for (final v in voices) {
        v.left.stop();
        v.right.stop();
      }
      reverb.clearHistory();
    }
  }

  void reset() {
    for (final v in voices) {
      v.reset();
    }
    regs.fillRange(0, regs.length, 0);
    attr = irqa = tsa = admaCtrl = endx = 0;
    pmon = non = vmixl = vmixr = vmixel = vmixer = evolL = evolR = 0;
    avolL = avolR = mmix = 0;
    reverb.reset();
    mvolL.reset();
    mvolR.reset();
    noise.reset();
    activeMask = 0;
    voicesIdle = true;
    setAdmaCtrl(0);
  }

  /// bit 0 starts the AutoDMA of core 0 and bit 1 that of core 1
  void setAdmaCtrl(int value) {
    final active = value & (1 << index) != 0;
    if (active && !admaActive) {
      admaPos = admaPlayHalf = admaWriteHalf = 0;
      admaFree = 2;
    }
    admaCtrl = value;
    admaActive = active;
  }

  void keyOff(int bits) {
    for (var i = 0; i < 24; i++) {
      if (bits & (1 << i) != 0) voices[i].keyOff();
    }
  }
}

/// A voice of a SPU2 core. Addresses are in halfwords.
class Spu2Voice {
  static const off = 0, attack = 1, decay = 2, sustain = 3, release = 4;

  /// VOLL and VOLR; VOLXL and VOLXR read their levels
  final left = Spu2Volume(), right = Spu2Volume();
  int pitch = 0, adsr1 = 0, adsr2 = 0, envx = 0;
  int ssa = 0, lsa = 0, nax = 0;

  /// LSA was written after the key on, so the start flags do not set it
  bool lsaSet = false;
  int phase = off;

  /// set when the voice passed a block with the end flag
  bool endReached = false;

  int _envCycles = 0;

  /// The envelope is full and each step would leave it so. A change of the
  /// phase, the ADSR registers or the level ends this.
  bool _envFull = false;
  int _counter = 0, _index = 0;
  int _hist1 = 0, _hist2 = 0;

  // 4 samples of the previous block, then the 28 samples of this block
  final _samples = Int32List(32);

  void saveState(StateWriter w) {
    w.ints([
      left.reg, right.reg, pitch, adsr1, adsr2, envx, left.level, //
      right.level, ssa, lsa,
      nax, phase, _envCycles, _counter, _index, _hist1, _hist2, _flags
    ]);
    for (final b in [lsaSet, endReached, _pendingDecode]) {
      w.boolean(b);
    }
    w.typed(_samples);
  }

  void loadState(StateReader s) {
    final v = s.fields(18, 'spu2 voice');
    left.reg = v[0];
    right.reg = v[1];
    pitch = v[2];
    adsr1 = v[3];
    adsr2 = v[4];
    envx = v[5];
    left.level = v[6];
    right.level = v[7];
    ssa = v[8];
    lsa = v[9];
    nax = v[10];
    phase = v[11];
    _envFull = false;
    _envCycles = v[12];
    _counter = v[13];
    _index = v[14];
    _hist1 = v[15];
    _hist2 = v[16];
    _flags = v[17];
    lsaSet = s.boolean();
    endReached = s.boolean();
    _pendingDecode = s.boolean();
    s.typed(_samples);
  }

  void reset() {
    left.reset();
    right.reset();
    pitch = adsr1 = adsr2 = envx = 0;
    ssa = lsa = nax = 0;
    lsaSet = false;
    phase = off;
    _envFull = false;
    endReached = false;
    _envCycles = _counter = _index = _hist1 = _hist2 = 0;
    _samples.fillRange(0, 32, 0);
  }

  @pragma('vm:prefer-inline')
  int read(int reg) => switch (reg) {
        0 => left.reg,
        1 => right.reg,
        2 => pitch,
        3 => adsr1,
        4 => adsr2,
        5 => envx,
        6 => left.level.mask16,
        _ => right.level.mask16,
      };

  void write(int reg, int value) {
    _envFull = false;
    switch (reg) {
      case 0:
        left.write(value);
      case 1:
        right.write(value);
      case 2:
        pitch = value;
      case 3:
        adsr1 = value;
      case 4:
        adsr2 = value;
      case 5:
        envx = value.mask15;
      case 6:
        left.level = value.rel16;
      case 7:
        right.level = value.rel16;
    }
  }

  void keyOn() {
    nax = ssa;
    lsaSet = false;
    _counter = _index = _hist1 = _hist2 = 0;
    _samples.fillRange(0, 32, 0);
    envx = 0;
    _envCycles = 0;
    phase = attack;
    _envFull = false;
    endReached = false;
    _pendingDecode = true;
  }

  void keyOff() {
    if (phase != off) phase = release;
    _envFull = false;
  }

  bool _pendingDecode = false;

  /// The next sample before the volume. With [noise] set the voice plays
  /// [noiseLevel] in place of its ADPCM samples, which still advance. A
  /// [silent] voice advances and returns 0.
  int clock(Spu2 spu, bool modulated, int previous, bool noise, int noiseLevel,
      bool silent) {
    if (_pendingDecode) {
      _pendingDecode = false;
      _decode(spu);
    }
    var step = pitch;
    if (modulated) {
      step = ((step.toSigned(16) * (previous + 0x8000)) >> 15).mask16;
    }
    if (step > 0x3fff) step = 0x3fff;
    _counter += step;
    _index += _counter >> 12;
    _counter &= 0xfff;
    while (_index >= 28) {
      _index -= 28;
      _endBlock();
      _decode(spu);
    }
    if (!_envFull) _envelope();
    if (silent || envx == 0) return 0;
    final int s;
    if (noise) {
      s = noiseLevel;
    } else {
      final i = _index + 4;
      final g = (_counter >> 4).mask8;
      s = spuGaussian(
          _samples[i], _samples[i - 1], _samples[i - 2], _samples[i - 3], g);
    }
    return s * envx >> 15;
  }

  void _decode(Spu2 spu) {
    final ram = spu.ram;
    spu._checkIrq(nax, 8);
    final header = ram[nax];
    final flags = header >> 8;
    if (flags.bit2 && !lsaSet) lsa = nax;
    var shift = header.mask4;
    if (shift > 12) shift = 9;
    final f = (header >> 4).mask3;
    final c1 = spuAdpcmFilter1[f > 4 ? 4 : f], c2 = spuAdpcmFilter2[f > 4 ? 4 : f];
    final samples = _samples;
    for (var i = 0; i < 4; i++) {
      samples[i] = samples[28 + i];
    }
    var h1 = _hist1, h2 = _hist2;
    var addr = nax;
    var out = 4;
    for (var w = 0; w < 7; w++) {
      addr = (addr + 1) & 0xfffff;
      var word = ram[addr];
      for (var k = 0; k < 4; k++) {
        final nibble = word.rel4;
        word >>= 4;
        var v = (nibble << 12 >> shift) + ((c1 * h1 + c2 * h2 + 32) >> 6);
        v = v < -0x8000 ? -0x8000 : (v > 0x7fff ? 0x7fff : v);
        samples[out++] = v;
        h2 = h1;
        h1 = v;
      }
    }
    _hist1 = h1;
    _hist2 = h2;
    nax = (nax + 8) & 0xfffff;
    _flags = flags;
  }

  // the flags of the playing block
  int _flags = 0;

  /// The end flag of a block takes effect after its samples: the voice goes
  /// on at the loop address, and without the repeat flag it goes silent.
  void _endBlock() {
    if (!_flags.bit0) return;
    endReached = true;
    nax = lsa;
    if (!_flags.bit1) {
      phase = release;
      envx = 0;
      _envFull = false;
    }
  }

  void _envelope() {
    switch (phase) {
      case attack:
        _step((adsr1 >> 8).mask7, false, adsr1.bit15);
        if (envx >= 0x7fff) {
          envx = 0x7fff;
          phase = decay;
        }
      case decay:
        _step(((adsr1 >> 4).mask4) << 2, true, true);
        final level = ((adsr1.mask4) + 1) << 11;
        if (envx <= level) phase = sustain;
      case sustain:
        final rate = (adsr2 >> 6).mask7;
        _step(rate, adsr2.bit14, adsr2.bit15);
        // a linear increase with a step on every sample
        _envFull = envx == 0x7fff && !adsr2.bit14 && !adsr2.bit15 && rate < 48;
      case release:
        _step((adsr2.mask5) << 2, true, adsr2.bit5);
        if (envx == 0) phase = off;
    }
  }

  /// one envelope clock at [rate] as described for the PS1 SPU ADSR
  void _step(int rate, bool decrease, bool exponential) {
    final shift = rate >> 2;
    var cycles = shift > 11 ? 1 << (shift - 11) : 1;
    if (exponential && !decrease && envx > 0x6000) cycles <<= 2;
    if (++_envCycles < cycles) return;
    _envCycles = 0;
    var step = decrease ? -8 + (rate.mask2) : 7 - (rate.mask2);
    if (shift < 11) step <<= 11 - shift;
    if (exponential && decrease) step = step * envx >> 15;
    var v = envx + step;
    if (v < 0) v = 0;
    if (v > 0x7fff) v = 0x7fff;
    envx = v;
  }

}

/// A volume register with its current level. A write with bit 15 clear
/// sets a fixed level of 15 bits; one with bit 15 set starts a sweep from
/// the current level, stepped once per sample like the ADSR envelope:
/// bit 14 exponential, bit 13 decrease, bit 12 negative phase, bits 0 to 6
/// the rate. An increase goes to 0x7fff, or to -0x8000 with the negative
/// phase; a decrease goes to 0. The direction of a negative phase follows
/// the PS1 SPU notes, which leave it partly unverified.
class Spu2Volume {
  /// the written register value
  int reg = 0;

  /// the current signed level
  int level = 0;

  /// true while a sweep has not reached its end value
  bool sweeping = false;
  int _cycles = 0;

  void reset() {
    reg = level = _cycles = 0;
    sweeping = false;
  }

  /// leaves the level where it is
  void stop() {
    sweeping = false;
    _cycles = 0;
  }

  void saveState(StateWriter w) =>
      w.ints([reg, level, _cycles, sweeping ? 1 : 0]);

  void loadState(StateReader s) {
    final v = s.fields(4, 'spu2 volume');
    reg = v[0];
    level = v[1];
    _cycles = v[2];
    sweeping = v[3] != 0;
  }

  void write(int value) {
    reg = value;
    _cycles = 0;
    if (!value.bit15) {
      level = (value << 1).rel16;
      sweeping = false;
    } else {
      sweeping = true;
    }
  }

  /// one sweep step for a sample
  void clock() {
    final v = reg;
    final rate = v.mask7;
    final exponential = v.bit14;
    final decrease = v.bit13;
    final negative = v.bit12;
    final shift = rate >> 2;
    var cycles = shift > 11 ? 1 << (shift - 11) : 1;
    var l = level;
    if (exponential && !decrease && (l > 0x6000 || l < -0x6000)) {
      cycles <<= 2;
    }
    if (++_cycles < cycles) return;
    _cycles = 0;
    int step;
    if (exponential && decrease) {
      // the phase does not matter: the level decays toward 0
      step = (-8 + (rate.mask2)) << (shift < 11 ? 11 - shift : 0);
      step = step * l >> 15;
      if (step == 0) step = l > 0 ? -1 : (l < 0 ? 1 : 0);
    } else {
      step = 7 - (rate.mask2);
      if (decrease != negative) step = ~step;
      if (shift < 11) step <<= 11 - shift;
    }
    final before = l;
    l += step;
    if (l > 0x7fff) l = 0x7fff;
    if (l < -0x8000) l = -0x8000;
    if (decrease && ((before >= 0 && l <= 0) || (before <= 0 && l >= 0))) {
      l = 0;
      sweeping = false;
    } else if (l == 0x7fff || l == -0x8000) {
      sweeping = false;
    }
    level = l;
  }
}

/// The reverb of a SPU2 core: the PS1 SPU reverb with 20-bit halfword
/// addresses. The address registers hold offsets from the buffer address,
/// which steps by a halfword every two samples within ESA..EEA. As on the
/// PS1 SPU, the unit computes the left side and the right side on
/// alternate samples between two half-band filters. Reverb memory accesses
/// do not raise the interrupt here; whether they do on the SPU2 is
/// unverified.
class Spu2Reverb {
  // the address registers 0x2e4..0x338 in register order
  static const _apf1Size = 0, _apf2Size = 1, _sameDst = 2, _comb1 = 4;
  static const _comb2 = 6, _sameSrc = 8, _diffDst = 10, _comb3 = 12;
  static const _comb4 = 14, _diffSrc = 16, _apf1Dst = 18, _apf2Dst = 20;

  // the coefficients in the common area from 0x14 in register order
  static const _iir = 0, _wall = 5, _apf1Vol = 6, _apf2Vol = 7, _inL = 8;

  /// the address registers as halfword offsets
  final addr = Int32List(22);

  /// IIR, COMB1..4, WALL, APF1, APF2 and IN_COEF_L/R volumes, signed
  final coef = Int32List(10);

  /// the work area in halfwords, and the buffer address within it
  int esa = 0, eea = 0xffff, work = 0;
  bool _renderL = false;

  final _firIn = [FirFilter(), FirFilter()];
  final _firOut = [FirFilter(), FirFilter()];

  /// output of [render]
  int outLeft = 0, outRight = 0;

  /// The samples in a row for which [render] took and wrote only zeros. After
  /// a turn of the buffer address through the work area, all of the area is
  /// 0, and the reverb stays silent until an input or a write from outside.
  int _silentSamples = 0;

  /// Whether [render] would give 0 for an input of 0 and change nothing but
  /// the buffer address. The [other] reverb may write to a common area.
  bool asleep(Spu2Reverb other) =>
      eea >= esa &&
      _silentSamples > (eea - esa + 1) * 2 + FirFilter.bufferSize &&
      (other.esa > eea ||
          other.eea < esa ||
          other._silentSamples > (other.eea - other.esa + 1) * 2);

  /// Takes a sample of silence while [asleep].
  void skip() {
    if (!_renderL && eea >= esa) work = _wrap(1);
    _renderL = !_renderL;
  }

  void wake() => _silentSamples = 0;

  /// Notes a write to the halfwords from [start] to [end] of the sound RAM.
  void wakeFor(int start, int end) {
    if (start <= eea && end > esa) _silentSamples = 0;
  }

  void reset() {
    addr.fillRange(0, addr.length, 0);
    coef.fillRange(0, coef.length, 0);
    esa = work = 0;
    eea = 0xffff;
    clearHistory();
  }

  /// clears the filters and restarts with the left side
  void clearHistory() {
    _renderL = false;
    outLeft = outRight = _silentSamples = 0;
    for (final f in [..._firIn, ..._firOut]) {
      f.clear();
    }
  }

  void saveState(StateWriter w) {
    w.ints([work, _renderL ? 1 : 0]);
    for (final f in [..._firIn, ..._firOut]) {
      f.saveState(w);
    }
  }

  void loadState(StateReader s) {
    final v = s.fields(2, 'spu2 reverb');
    work = v[0];
    _renderL = v[1] != 0;
    _silentSamples = 0;
    for (final f in [..._firIn, ..._firOut]) {
      f.loadState(s);
    }
  }

  /// takes the value of the core register at [r] (0x2e0..0x33e) from
  /// [regs]
  void writeRegister(int r, Uint16List regs) {
    final pair = (regs[r >> 1 & ~1].mask4) << 16 | regs[r >> 1 | 1];
    wake();
    if (r < 0x2e4) {
      // a write to ESA also sets the buffer address, as on the PS1 SPU
      esa = work = pair;
    } else if (r < 0x33c) {
      addr[(r - 0x2e4) >> 2] = pair;
    } else if (r == 0x33c) {
      // EEA holds the upper 4 bits of the last halfword of the work area
      eea = (regs[r >> 1].mask4) << 16 | 0xffff;
    }
  }

  int _wrap(int offset) {
    final size = eea - esa + 1;
    var at = work + offset - esa;
    if (at >= size) at -= size;
    // an offset beyond the work area, or a buffer address outside it
    if (at < 0 || at >= size) at %= size;
    return esa + at;
  }

  int _read(Uint16List ram, int offset) => ram[_wrap(offset)].rel16;

  void _write(Uint16List ram, int offset, int value) {
    if (value != 0) _silentSamples = 0;
    ram[_wrap(offset)] =
        (value < -0x8000 ? -0x8000 : (value > 0x7fff ? 0x7fff : value)).mask16;
  }

  /// Renders a sample into [outLeft] and [outRight] from the inputs
  /// [inL] and [inR].
  void render(Uint16List ram, int inL, int inR) {
    _silentSamples = inL | inR == 0 ? _silentSamples + 1 : 0;
    final left = _renderL;
    final firInL = _firIn[0], firInR = _firIn[1];
    firInL.push(inL);
    firInR.push(inR);
    var l = 0, r = 0;
    // a work area that ends before it starts holds no samples
    if (eea >= esa) {
      if (_renderL) {
        l = _apply(ram, 0, firInL.apply());
      } else {
        r = _apply(ram, 1, firInR.apply());
        work = _wrap(1);
      }
    }
    _renderL = !_renderL;
    final firOutL = _firOut[0], firOutR = _firOut[1];
    firOutL.push(l);
    firOutR.push(r);
    // the side that took no sample now holds one only at each odd distance
    outLeft = (left ? firOutL.apply() : firOutL.applyCenter()) << 1;
    outRight = (left ? firOutR.applyCenter() : firOutR.apply()) << 1;
  }

  /// the reverb of side [ch] for the filtered input [value]
  int _apply(Uint16List ram, int ch, int value) {
    final a = addr, k = coef;
    final input = value * k[_inL + ch] >> 15;
    final vIir = k[_iir], vWall = k[_wall];

    final sameDst = a[_sameDst + ch];
    final mSame2 = _read(ram, sameDst - 1);
    _write(
        ram,
        sameDst,
        ((input + (_read(ram, a[_sameSrc + ch]) * vWall >> 15) - mSame2) *
                    vIir >>
                15) +
            mSame2);

    final diffDst = a[_diffDst + ch];
    final mDiff2 = _read(ram, diffDst - 1);
    _write(
        ram,
        diffDst,
        ((input + (_read(ram, a[_diffSrc + 1 - ch]) * vWall >> 15) - mDiff2) *
                    vIir >>
                15) +
            mDiff2);

    var out = (_read(ram, a[_comb1 + ch]) * k[1] >> 15) +
        (_read(ram, a[_comb2 + ch]) * k[2] >> 15) +
        (_read(ram, a[_comb3 + ch]) * k[3] >> 15) +
        (_read(ram, a[_comb4 + ch]) * k[4] >> 15);

    final apf1 = a[_apf1Dst + ch], vApf1 = k[_apf1Vol];
    final mApf1 = _read(ram, apf1 - a[_apf1Size]);
    out -= mApf1 * vApf1 >> 15;
    _write(ram, apf1, out);
    out = (out * vApf1 >> 15) + mApf1;

    final apf2 = a[_apf2Dst + ch], vApf2 = k[_apf2Vol];
    final mApf2 = _read(ram, apf2 - a[_apf2Size]);
    out -= mApf2 * vApf2 >> 15;
    _write(ram, apf2, out);
    return (out * vApf2 >> 15) + mApf2;
  }
}
