import 'dart:typed_data';

import '../bus.dart';
import 'dsp.dart';

/// The work of the commands of a [GcDspCommandTaskProgram].
abstract class GcDspCommandWork {
  /// A command of [words] 32-bit mails.
  void command(GcDspHost host, List<int> words);

  /// A sync message of two mails; [pass] is the pass it starts, or 0 when
  /// no command runs passes.
  void sync(GcDspHost host, int a, int b, int pass);

  /// The state, saved with the program's own fields.
  List<int> get fields;
  set fields(List<int> f);
}

/// The voice engine of the DSP task of CRC32 0xafbd7e95, done at a high
/// level.
///
/// Read from the uploaded microcode (its command handlers, the per-voice
/// loop of command 0x82 and the routines it calls) and from the voice
/// blocks the CPU side keeps in memory:
///
/// - command 0x81 (the low half of its first word is the number of
///   voices) gives four addresses: the voice blocks, a resampling filter
///   table, 16 ADPCM coefficient pairs and the effect units;
/// - command 0x82NN (the low half of its first word is the output volume)
///   gives two output addresses and runs NN passes. Each pass waits for a
///   sync, whose two mails are a mask of the voices to run (voice n is bit
///   15 - n % 16 of halfword n / 16, the first mail high half first), mixes
///   80 samples of each voice into the buffers its sends name, and writes
///   two buffers of 80 16-bit samples to the output addresses, which then
///   advance by 160 bytes.
///
/// A voice block of 0x180 bytes holds (halfword offsets): 0x00 nonzero to
/// play, 0x01 set when the voice has ended, 0x02 the pitch (4.12), 0x04
/// set by the CPU at a key on, 0x06 nonzero for a source that is not
/// modelled, 0x08 six sends of four halfwords (DSP buffer address, volume,
/// target volume, delay), 0x2c nonzero for a path that is not modelled,
/// 0x30 the pitch fraction, 0x34 the sample position (32 bits), 0x3c the
/// last four input samples, 0x66/0x67 the ADPCM history, 0x80 the format
/// (9: 4-bit ADPCM in 9-byte frames of 16 samples, 5: 2-bit ADPCM in
/// 5-byte frames), 0x81 nonzero to loop, 0x82/0x83 the history at the
/// loop, 0x85 nonzero to end the voice when all target volumes are 0,
/// 0x88 the loop position, 0x8a the end position, 0x8c the ARAM address
/// of the samples. The DSP writes back the first 0x100 bytes.
///
/// An ADPCM frame starts with a byte whose low nibble selects the
/// coefficient pair and whose high nibble is the scale. The prediction is
/// truncated, not rounded: the decoding loop of the microcode adds no
/// rounding constant, and with rounding the decoded sound drifts (its
/// energy below 20 Hz rose from 5 % to 16 % in a gameplay recording). The 2-bit samples
/// are placed two bits higher than the 4-bit ones before the same shift.
///
/// Output buffers: the sends to 0x0d00 and 0x0d60 go to the first and the
/// second output, 0x09a0 to both at 0x5a82/0x8000, 0x0ca0 (40 samples) to
/// the second half of the first output at 0xb820/0x8000 and of the second
/// at 0x7fff/0x8000, and 0x0fa0 is subtracted from the second output. The
/// outputs are scaled by the output volume / 0x1000.
///
/// Assumptions and gaps: the fixed-point scales (send volume / 0x10000,
/// ADPCM coefficients / 0x800) follow the multiplier mode the microcode
/// sets; linear interpolation replaces the 4-tap filter table; the effect
/// units (their buffers 0x0dc0 and 0x0e20 and the returns), the send
/// delays, the per-voice filters and the PCM formats are not modelled.
class GcDspVoiceEngine implements GcDspCommandWork {
  static const samples = 80;

  final _dram = Int32List(0x1000);
  final _v = Uint16List(0xc0);
  final _in = Int32List(4 + 0x200);
  final _src = Int32List(samples);

  int _voices = 0, _voiceBase = 0, _coefs = 0;
  int _out0 = 0, _out1 = 0, _volume = 0;

  @override
  void command(GcDspHost host, List<int> words) {
    if (words.isEmpty) return;
    switch (words[0] >>> 24) {
      case 0x81 when words.length >= 5:
        _voices = (words[0] & 0xffff).clamp(0, 64);
        _voiceBase = words[1];
        _coefs = words[3];
      case 0x82 when words.length >= 3:
        _volume = words[0] & 0xffff;
        _out0 = words[1];
        _out1 = words[2];
    }
  }

  @override
  void sync(GcDspHost host, int a, int b, int pass) {
    if (pass == 0) return;
    final bus = host.bus;
    for (var n = 0; n < _voices; n++) {
      final mask = n < 32 ? a : b;
      if (mask >>> (31 - (n & 31)) & 1 != 0) _voice(bus, host.aram, n);
    }
    _output(bus);
  }

  int _read16(GcBus bus, int a) {
    final pa = a & 0x01fffffe;
    return pa < GcBus.ramSize - 1 ? bus.ram[pa] << 8 | bus.ram[pa + 1] : 0;
  }

  void _write16(GcBus bus, int a, int v) {
    final pa = a & 0x01fffffe;
    if (pa >= GcBus.ramSize - 1) return;
    bus.ram[pa] = v >> 8 & 0xff;
    bus.ram[pa + 1] = v & 0xff;
  }

  static int _clamp(int v) => v < -0x8000
      ? -0x8000
      : v > 0x7fff
          ? 0x7fff
          : v;

  void _voice(GcBus bus, Uint8List aram, int n) {
    final block = _voiceBase + n * 0x180;
    final v = _v;
    for (var i = 0; i < v.length; i++) {
      v[i] = _read16(bus, block + i * 2);
    }
    if (v[0] == 0 || v[1] != 0 || v[6] != 0) return;
    final format = v[0x80];
    if (format == 5 || format == 9) {
      _resample(bus, aram);
      if (v[0x2c] == 0) _sends();
    }
    v[4] = 0;
    for (var i = 0; i < 0x80; i++) {
      _write16(bus, block + i * 2, v[i]);
    }
  }

  void _resample(GcBus bus, Uint8List aram) {
    final v = _v;
    final pitch = v[2];
    var p = v[0x30] & 0xfff;
    final needed = (p + pitch * samples) >> 12;
    final input = _in;
    for (var i = 0; i < 4; i++) {
      input[i] = v[0x3c + i].toSigned(16);
    }
    for (var i = 0; i < needed && i < input.length - 4; i++) {
      input[4 + i] = _sample(bus, aram);
    }
    for (var k = 0; k < samples; k++) {
      final i = p >> 12, f = p & 0xfff;
      final a = input[i + 1], b = input[i + 2];
      _src[k] = a + ((b - a) * f >> 12);
      p += pitch;
    }
    final end = p >> 12;
    for (var i = 0; i < 4; i++) {
      v[0x3c + i] = input[end + i] & 0xffff;
    }
    v[0x30] = p & 0xfff;
  }

  /// The next ADPCM sample of the voice.
  int _sample(GcBus bus, Uint8List aram) {
    final v = _v;
    var pos = v[0x34] << 16 | v[0x35];
    final end = v[0x8a] << 16 | v[0x8b];
    if (pos >= end) {
      if (v[0x81] == 0) {
        v[1] = 1;
        return 0;
      }
      pos = v[0x88] << 16 | v[0x89];
      v[0x67] = v[0x82];
      v[0x66] = v[0x83];
    }
    final frameBytes = v[0x80];
    final frame = (v[0x8c] << 16 | v[0x8d]) + (pos >> 4) * frameBytes;
    final header = aram[frame & 0xffffff];
    final i = pos & 15;
    int nibble;
    var shift = header >> 4;
    if (frameBytes == 9) {
      final byte = aram[frame + 1 + (i >> 1) & 0xffffff];
      nibble = (i & 1 == 0 ? byte >> 4 : byte & 15).toSigned(4);
    } else {
      final byte = aram[frame + 1 + (i >> 2) & 0xffffff];
      nibble = (byte >> (6 - (i & 3) * 2) & 3).toSigned(2);
      shift += 2;
    }
    final c = _coefs + (header & 15) * 4;
    final c1 = _read16(bus, c).toSigned(16),
        c2 = _read16(bus, c + 2).toSigned(16);
    final yn1 = v[0x67].toSigned(16), yn2 = v[0x66].toSigned(16);
    final s = _clamp((nibble << shift) + ((c1 * yn1 + c2 * yn2) >> 11));
    v[0x66] = v[0x67];
    v[0x67] = s & 0xffff;
    pos++;
    v[0x34] = pos >> 16 & 0xffff;
    v[0x35] = pos & 0xffff;
    return s;
  }

  void _sends() {
    final v = _v;
    var anyTarget = false;
    for (var e = 0; e < 6; e++) {
      final o = 0x08 + e * 4;
      final dest = v[o];
      final from = v[o + 1].toSigned(16), to = v[o + 2].toSigned(16);
      if (to != 0) anyTarget = true;
      v[o + 1] = v[o + 2];
      if (dest == 0 || dest + samples > _dram.length) continue;
      if (from == 0 && to == 0) continue;
      for (var i = 0; i < samples; i++) {
        final vol = from + (to - from) * i ~/ samples;
        _dram[dest + i] += _src[i] * vol >> 16;
      }
    }
    if (v[0x85] != 0 && !anyTarget) v[1] = 1;
  }

  void _output(GcBus bus) {
    final d = _dram;
    for (var i = 0; i < samples; i++) {
      final center = d[0x09a0 + i] * 0x5a82 >> 15;
      var a = d[0x0d00 + i] + center, b = d[0x0d60 + i] + center;
      if (i >= 40) {
        final s = d[0x0ca0 + i - 40];
        a += s * -0x47e0 >> 15;
        b += s * 0x7fff >> 15;
      }
      b -= d[0x0fa0 + i];
      _write16(bus, _out0 + i * 2, _clamp(a * _volume >> 12) & 0xffff);
      _write16(bus, _out1 + i * 2, _clamp(b * _volume >> 12) & 0xffff);
    }
    _out0 += samples * 2;
    _out1 += samples * 2;
    d.fillRange(0, d.length, 0);
  }

  @override
  List<int> get fields => [_voices, _voiceBase, _coefs, _out0, _out1, _volume];

  @override
  set fields(List<int> f) {
    if (f.length < 6) return;
    _voices = f[0];
    _voiceBase = f[1];
    _coefs = f[2];
    _out0 = f[3];
    _out1 = f[4];
    _volume = f[5];
  }
}
