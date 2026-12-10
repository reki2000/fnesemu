import 'dart:typed_data';

import '../bus.dart';

/// The work of a voice mixing microcode that runs command lists (the task
/// of CRC32 0x8a7a05e2), done at a high level.
///
/// Everything here is read from the uploaded microcode: its command
/// dispatch, the DMA it does for each command and the fields of the voice
/// blocks it loads into the sample accelerator registers. The
/// accelerator's decoding (ADPCM frames, the loop at the end address)
/// follows YAGCD and hobbyist hardware notes.
///
/// The microcode keeps nine mixing buffers of 160 32-bit samples (5 ms at
/// 32 kHz) in its data memory: three of the main mix at 0x0000, 0x0140 and
/// 0x0280, three of the first auxiliary mix at 0x0400 and three of the
/// second at 0x07c0. Here they are the channels 0 to 8 of [_mix]. A
/// command list is a sequence of 16-bit words: a command number followed
/// by its arguments, 32-bit addresses as two words:
///
/// - 0x00 addr: fills each buffer with a ramp from a table of nine
///   (value high, value low, step) triples;
/// - 0x02 addr: the first voice block; 0x03 mixes the chain of blocks;
/// - 0x04 up down: writes the first auxiliary buffers to `up` and adds
///   the three buffers at `down` to the main mix; 0x05 the same for the
///   second;
/// - 0x06 addr: writes the main buffers to memory; 0x09 addr adds the
///   three buffers at `addr` to the main mix;
/// - 0x07 addr: sets the main channels 0 and 1 to the buffer at `addr`
///   and clears channel 2; 0x11 addr sets channel 0 to its negation;
/// - 0x0d addr length: continues with the list at `addr`;
/// - 0x0e up out: writes main channel 2 to `up` and the final 16-bit
///   stereo samples to `out`;
/// - 0x10 up down: writes the second auxiliary channels 0 and 1 to `up`,
///   adds the first buffer at `down` to main channel 0 and subtracts the
///   second from main channel 1;
/// - 0x0f ends the list.
///
/// Command 0x01 (five words) and 0x08 (four words) are skipped. Commands
/// 0x0a to 0x0c do nothing.
///
/// The output frame holds main channel 1, then channel 0: the microcode
/// stores the buffer at 0x0140 first. The surround commands 0x07/0x11
/// subtract from channel 0 and add to channel 1, so channel 0 is taken as
/// left; the first halfword of a frame is then the right sample.
///
/// A voice block of 0x62 words holds (word offsets):
///
/// - 0x00 the next block address, 0x02 its own address (written back);
/// - 0x04 the resampler (0, 1 filtered, 2 none), 0x06 the mix routing,
///   0x07 1 while the voice plays, 0x08 1 for a stream (the loop keeps the
///   ADPCM history);
/// - 0x09.. volume and step pairs: main 0 (0x09), main 1 (0x0b), aux A 0
///   (0x0d), aux A 1 (0x0f), aux B 0 (0x11), aux B 1 (0x13), main 2
///   (0x17), aux A 2 (0x19); the last mixed samples go to 0x29..0x30;
/// - 0x22..0x26 the number of parameter updates for each millisecond,
///   0x27 the address of the (offset, value) update pairs;
/// - 0x32 the voice volume and 0x33 its step per sample;
/// - 0x37 1 to loop, 0x38 the accelerator format, 0x39 the loop address,
///   0x3b the end address, 0x3d the current address, 0x3f 16 ADPCM
///   coefficients, 0x4f gain, 0x50 the ADPCM header, 0x51/0x52 the ADPCM
///   history;
/// - 0x53 the resampling ratio (16.16), 0x55 its fraction, 0x56..0x59 the
///   last four input samples;
/// - 0x5a..0x5c the ADPCM header and history loaded at the loop.
///
/// The routing word 0x06: bits 0-3 main (channel 0, 1, 2, volume steps),
/// bits 4-8 aux A (channel 0, 1, steps of 0/1, channel 2, steps of 2),
/// bits 9-11 aux B (channel 0, 1, steps).
///
/// Not modelled: the resampling filter tables of the boot ROM (linear
/// interpolation is used), the delay lines of block word 0x1b, the
/// low-pass filter of word 0x5d, the volume ramps of command 0x00 and the
/// timing of the work (it is done when the list arrives).
class GcDspListMixer {
  static const samples = 160, _ms = 32, _blockWords = 0x62;

  final GcBus bus;
  final Uint8List aram;

  final _mix = Int32List(9 * samples);
  final _pb = Uint16List(_blockWords);
  final _voice = Int32List(_ms);
  int _pbAddress = 0;

  GcDspListMixer(this.bus, this.aram);

  int _read16(int a) {
    final pa = a & 0x01fffffe;
    return pa < GcBus.ramSize - 1 ? bus.ram[pa] << 8 | bus.ram[pa + 1] : 0;
  }

  int _read32(int a) => _read16(a) << 16 | _read16(a + 2);

  void _write16(int a, int v) {
    final pa = a & 0x01fffffe;
    if (pa >= GcBus.ramSize - 1) return;
    bus.ram[pa] = v >> 8 & 0xff;
    bus.ram[pa + 1] = v & 0xff;
  }

  void _write32(int a, int v) {
    _write16(a, v >> 16);
    _write16(a + 2, v);
  }

  /// Runs the command list of [length] bytes at [address].
  void run(int address, int length) {
    var a = address;
    var end = address + length;
    int word() {
      final v = _read16(a);
      a += 2;
      return v;
    }

    int addr() => word() << 16 | word();
    // A bound on the commands, against a list that never ends.
    for (var n = 0; n < 256 && a < end; n++) {
      switch (word()) {
        case 0x00:
          _init(addr());
        case 0x01:
          a += 10;
        case 0x02:
          _pbAddress = addr();
        case 0x03:
          _voices();
        case 0x04:
          _upload(addr(), 3, 3);
          _addMain(addr(), 3, 1);
        case 0x05:
          _upload(addr(), 6, 3);
          _addMain(addr(), 3, 1);
        case 0x06:
          _upload(addr(), 0, 3);
        case 0x07:
          _setMain(addr(), 1);
        case 0x08:
          a += 8;
        case 0x09:
          _addMain(addr(), 3, 1);
        case 0x0a || 0x0b || 0x0c:
          break;
        case 0x0d:
          final to = addr();
          final bytes = word() + 3 & 0xfff0;
          a = to;
          end = to + bytes;
        case 0x0e:
          _upload(addr(), 2, 1);
          _output(addr());
        case 0x10:
          _upload(addr(), 6, 2);
          _addMain(addr(), 2, -1);
        case 0x11:
          _setMain(addr(), -1);
        default:
          return;
      }
    }
  }

  void _init(int address) {
    for (var c = 0; c < 9; c++) {
      final v = _read32(address + c * 6).toSigned(32);
      final step = _read16(address + c * 6 + 4).toSigned(16);
      for (var i = 0; i < samples; i++) {
        _mix[c * samples + i] = v + i * step;
      }
    }
  }

  /// Writes [count] channels from [first] as big-endian 32-bit samples.
  void _upload(int address, int first, int count) {
    for (var i = 0; i < count * samples; i++) {
      _write32(address + i * 4, _mix[first * samples + i]);
    }
  }

  /// Adds the [count] buffers at [address] to the main channels; with
  /// [sign] -1 the second channel subtracts.
  void _addMain(int address, int count, int sign) {
    for (var i = 0; i < count * samples; i++) {
      final v = _read32(address + i * 4).toSigned(32);
      _mix[i] += i >= samples && i < 2 * samples ? v * sign : v;
    }
  }

  /// Sets main channel 1 to the buffer at [address], channel 0 to it times
  /// [sign] and clears channel 2.
  void _setMain(int address, int sign) {
    for (var i = 0; i < samples; i++) {
      final v = _read32(address + i * 4).toSigned(32);
      _mix[i] = v * sign;
      _mix[samples + i] = v;
      _mix[2 * samples + i] = 0;
    }
  }

  static int _clamp(int v) => v < -0x8000
      ? 0x8000
      : v > 0x7fff
          ? 0x7fff
          : v & 0xffff;

  void _output(int address) {
    for (var i = 0; i < samples; i++) {
      _write16(address + i * 4, _clamp(_mix[samples + i]));
      _write16(address + i * 4 + 2, _clamp(_mix[i]));
    }
  }

  void _voices() {
    var block = _pbAddress;
    // A bound on the chain, against a loop of blocks.
    for (var n = 0; n < 256 && block != 0; n++) {
      for (var i = 0; i < _blockWords; i++) {
        _pb[i] = _read16(block + i * 2);
      }
      _voiceFrame();
      final self = _pb[2] << 16 | _pb[3];
      for (var i = 0; i < _blockWords; i++) {
        _write16(self + i * 2, _pb[i]);
      }
      block = _pb[0] << 16 | _pb[1];
    }
  }

  void _voiceFrame() {
    final pb = _pb;
    var updates = pb[0x27] << 16 | pb[0x28];
    for (var ms = 0; ms < 5; ms++) {
      for (var k = pb[0x22 + ms]; k > 0; k--) {
        final offset = _read16(updates);
        final value = _read16(updates + 2);
        updates += 4;
        if (offset < _blockWords) pb[offset] = value;
      }
      if (pb[7] != 1) continue;
      _resample();
      var vol = pb[0x32].toSigned(16);
      final step = pb[0x33].toSigned(16);
      for (var i = 0; i < _ms; i++) {
        _voice[i] = _voice[i] * vol >> 15;
        vol += step;
      }
      pb[0x32] = vol & 0xffff;
      final base = ms * _ms;
      final route = pb[6];
      final main = route & 0xf, auxA = route >> 4 & 0x1f, auxB = route >> 9;
      final mainRamp = main & 8 != 0;
      if (main & 1 != 0) _mixInto(0, base, 0x09, mainRamp, 0x29);
      if (main & 2 != 0) _mixInto(1, base, 0x0b, mainRamp, 0x2c);
      if (main & 4 != 0) _mixInto(2, base, 0x17, mainRamp, 0x2f);
      if (auxA & 1 != 0) _mixInto(3, base, 0x0d, auxA & 4 != 0, 0x2a);
      if (auxA & 2 != 0) _mixInto(4, base, 0x0f, auxA & 4 != 0, 0x2d);
      if (auxA & 8 != 0) _mixInto(5, base, 0x19, auxA & 0x10 != 0, 0x30);
      if (auxB & 1 != 0) _mixInto(6, base, 0x11, auxB & 4 != 0, 0x2b);
      if (auxB & 2 != 0) _mixInto(7, base, 0x13, auxB & 4 != 0, 0x2e);
    }
  }

  void _mixInto(int channel, int base, int field, bool ramp, int last) {
    final pb = _pb;
    var vol = pb[field].toSigned(16);
    final step = ramp ? pb[field + 1].toSigned(16) : 0;
    final o = channel * samples + base;
    var v = 0;
    for (var i = 0; i < _ms; i++) {
      v = _voice[i] * vol >> 15;
      _mix[o + i] += v;
      vol += step;
    }
    if (ramp) pb[field] = vol & 0xffff;
    pb[last] = v & 0xffff;
  }

  /// Fills [_voice] with the next 32 samples of the voice.
  void _resample() {
    final pb = _pb;
    if (pb[4] == 2) {
      for (var i = 0; i < _ms; i++) {
        _voice[i] = _sample();
      }
      for (var i = 0; i < 4; i++) {
        pb[0x56 + i] = _voice[_ms - 4 + i] & 0xffff;
      }
      pb[0x55] = 0;
      return;
    }
    final ratio = pb[0x53] << 16 | pb[0x54];
    var frac = pb[0x55];
    var h0 = pb[0x58].toSigned(16), h1 = pb[0x59].toSigned(16);
    for (var i = 0; i < _ms; i++) {
      _voice[i] = h0 + ((h1 - h0) * frac >> 16);
      frac += ratio;
      for (var k = frac >> 16; k > 0; k--) {
        pb[0x56] = pb[0x57];
        pb[0x57] = h0 & 0xffff;
        h0 = h1;
        h1 = _sample();
      }
      frac &= 0xffff;
    }
    pb[0x55] = frac;
    pb[0x58] = h0 & 0xffff;
    pb[0x59] = h1 & 0xffff;
  }

  /// The next sample of the accelerator, which steps the current address
  /// of the block and loops at the end address.
  int _sample() {
    final pb = _pb;
    if (pb[7] != 1) return 0;
    final format = pb[0x38];
    var cur = pb[0x3d] << 16 | pb[0x3e];
    int s;
    if (format == 0) {
      if (cur & 15 == 0) {
        pb[0x50] = aram[cur >> 1 & 0xffffff];
        cur += 2;
      }
      final byte = aram[cur >> 1 & 0xffffff];
      final nibble = (cur & 1 == 0 ? byte >> 4 : byte & 15) << 28 >> 28;
      final header = pb[0x50];
      final c = 0x3f + (header >> 4 & 7) * 2;
      final yn1 = pb[0x51].toSigned(16), yn2 = pb[0x52].toSigned(16);
      s = ((nibble << (header & 15)) << 11) +
              pb[c].toSigned(16) * yn1 +
              pb[c + 1].toSigned(16) * yn2 +
              1024 >>
          11;
      s = s < -0x8000
          ? -0x8000
          : s > 0x7fff
              ? 0x7fff
              : s;
      pb[0x52] = pb[0x51];
      pb[0x51] = s & 0xffff;
    } else if (format & 3 == 1) {
      s = aram[cur & 0xffffff].toSigned(8) << 8;
    } else {
      final b = cur * 2 & 0xfffffe;
      s = (aram[b] << 8 | aram[b + 1]).toSigned(16);
    }
    final end = pb[0x3b] << 16 | pb[0x3c];
    if (cur == end) {
      cur = pb[0x39] << 16 | pb[0x3a];
      if (pb[0x37] != 1) {
        pb[7] = 0;
      } else if (format == 0) {
        pb[0x50] = pb[0x5a];
        if (pb[8] != 1) {
          pb[0x51] = pb[0x5b];
          pb[0x52] = pb[0x5c];
        }
      }
    } else {
      cur++;
    }
    pb[0x3d] = cur >> 16 & 0xffff;
    pb[0x3e] = cur & 0xffff;
    return s;
  }
}
