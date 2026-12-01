import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../state.dart';
import '../../util/int.dart';

import 'bus.dart';

/// Scalar audio command interpreter for the original and extended ABIs.
class N64Audio {
  final N64Bus bus;
  final memory = Uint8List(65536);
  final book = Int16List(256);
  final segments = List<int>.filled(16, 0);
  int input = 0, output = 0, count = 0, loop = 0, tasks = 0;
  int wetLeft = 0, wetRight = 0, dryRight = 0;
  int leftVol = 0, rightVol = 0, dryVol = 32767, wetVol = 0;
  int leftTarget = 0, rightTarget = 0, leftRate = 0, rightRate = 0;
  int reverb = 0, reverbRamp = 0, leftRamp = 0, rightRamp = 0;
  bool extendedAbi = false;
  final _filterCoefficients = Int16List(8);
  int _filterCount = 0;
  N64Audio(this.bus);

  List<int> get _scalars => [
        input, output, count, loop, tasks, wetLeft, wetRight, dryRight, //
        leftVol, rightVol, dryVol, wetVol, leftTarget, rightTarget, //
        leftRate, rightRate, reverb, reverbRamp, leftRamp, rightRamp
      ];

  void saveState(StateWriter w) {
    w.section('audio');
    w.bytes(memory);
    w.ints(book);
    w.ints(segments);
    w.ints(_scalars);
    w.boolean(extendedAbi);
    w.ints(_filterCoefficients);
    w.int32(_filterCount);
  }

  void loadState(StateReader s) {
    s.section('audio');
    s.bytesInto(memory);
    s.intsInto(book);
    s.intsInto(segments);
    final v = s.ints();
    if (v.length != _scalars.length) {
      throw const StateMismatch('audio state layout');
    }
    var i = 0;
    input = v[i++];
    output = v[i++];
    count = v[i++];
    loop = v[i++];
    tasks = v[i++];
    wetLeft = v[i++];
    wetRight = v[i++];
    dryRight = v[i++];
    leftVol = v[i++];
    rightVol = v[i++];
    dryVol = v[i++];
    wetVol = v[i++];
    leftTarget = v[i++];
    rightTarget = v[i++];
    leftRate = v[i++];
    rightRate = v[i++];
    reverb = v[i++];
    reverbRamp = v[i++];
    leftRamp = v[i++];
    rightRamp = v[i++];
    extendedAbi = s.boolean();
    s.intsInto(_filterCoefficients);
    _filterCount = s.int32();
  }

  void reset() {
    memory.fillRange(0, memory.length, 0);
    _filterCoefficients.fillRange(0, 8, 0);
    _filterCount = 0;
    extendedAbi = false;
    book.fillRange(0, book.length, 0);
    tasks = 0;
    input = output = count = loop = 0;
    segments.fillRange(0, segments.length, 0);
    wetLeft = wetRight = dryRight = leftVol = rightVol = wetVol = 0;
    dryVol = 32767;
    leftTarget = rightTarget =
        leftRate = rightRate = reverb = reverbRamp = leftRamp = rightRamp = 0;
  }

  int read(int a) => (memory[a.mask16].shl8 | memory[(a + 1).mask16]).rel16;
  void write(int a, int v) {
    v = v.clamp(-32768, 32767);
    memory[a.mask16] = v.shr8;
    memory[(a + 1).mask16] = v;
  }

  int addr(int value) =>
      (value.mask24 + segments[value.shr24.mask4]) & 0x7fffff;
  void dma(int ram, int dmem, int bytes, bool load) {
    if (ram + bytes > bus.ram.length || dmem + bytes > memory.length) {
      throw StateError('Audio DMA out of bounds');
    }
    bus.touchRdram(ram, bytes);
    if (load) {
      memory.setBytes(dmem, bus.ram, ram, bytes);
    } else {
      bus.ram.setBytes(ram, memory, dmem, bytes);
      bus.decodedCode?.write(ram, bytes);
    }
  }

  void task(int start, int length, {bool newer = false, int? ucodeData}) {
    // The extended microcode starts with vector constants 1, 0x2ffff.
    // Cartridge revision bytes do not identify the RSP audio command ABI.
    extendedAbi = newer ||
        (ucodeData != null &&
            bus.ramRead(ucodeData, 4) == 1 &&
            bus.ramRead(ucodeData + 4, 4) == 0x0002ffff);
    tasks++;
    for (var at = start; at < start + length; at += 8) {
      final w0 = bus.ramRead(at, 4),
          w1 = bus.ramRead(at + 4, 4),
          op = w0.shr24,
          flags = w0.shr16.mask8;
      final high = w1.shr16.mask16, low = w1.mask16;
      switch (op) {
        case 0:
          break;
        case 1:
          decode(w0, w1, false);
        case 2:
          final start = w0.mask16, end = start + w1.mask16;
          if (end > memory.length) {
            throw StateError('Audio clear buffer out of bounds');
          }
          memory.fillRange(start, end, 0);
        case 3:
          if (extendedAbi) throw UnsupportedError('Extended audio opcode 3');
          for (var i = 0; i < count; i += 2) {
            final s = read(input + i),
                l = s * leftVol ~/ 32768,
                r = s * rightVol ~/ 32768;
            write(output + i, read(output + i) + l * dryVol ~/ 32768);
            write(dryRight + i, read(dryRight + i) + r * dryVol ~/ 32768);
            if (flags.bit3) {
              write(wetLeft + i, read(wetLeft + i) + l * wetVol ~/ 32768);
              write(wetRight + i, read(wetRight + i) + r * wetVol ~/ 32768);
            }
          }
          // Persist mixer state; ramp rates use Q16 fixed point.
          for (var i = 0; i < 40; i++) {
            bus.ramWrite(addr(w1) + i * 2, 0, 2);
          }
        case 4:
          if (!extendedAbi) {
            dma(addr(w1), input, count, true);
          } else {
            mix(high, low, flags * 16, 32767);
          }
        case 5:
          resample(w0, w1, false);
        case 6:
          if (!extendedAbi) {
            dma(addr(w1), output, count, false);
          } else {
            resample(w0, w1, true);
          }
        case 7:
          if (extendedAbi) {
            filter(w0, w1);
          } else {
            segments[w1.shr24.mask4] = w1.mask24;
          }
        case 8:
          if (!flags.bit3 || extendedAbi) {
            input = w0.mask16;
            output = high;
            count = low;
          } else {
            dryRight = w0.mask16;
            wetLeft = high;
            wetRight = low;
          }
        case 9:
          if (extendedAbi) {
            duplicate(w0, w1);
          } else if (flags.bit3) {
            dryVol = w0.rel16;
            wetVol = low.rel16;
          } else if (flags.bit2) {
            if (flags.bit1) {
              leftVol = w0.rel16;
            } else {
              rightVol = w0.rel16;
            }
          } else if (flags.bit1) {
            leftTarget = w0.rel16;
            leftRate = w1.rel32;
          } else {
            rightTarget = w0.rel16;
            rightRate = w1.rel32;
          }
        case 10:
          final source = w0.mask16, bytes = (low + 15) & ~15;
          memory.setRange(high, high + bytes,
              Uint8List.fromList(memory.sublist(source, source + bytes)));
        case 11:
          final n = w0.mask16 ~/ 2;
          if (n > book.length) {
            throw StateError('ADPCM predictor table overflow');
          }
          for (var i = 0; i < n; i++) {
            book[i] = bus.ramRead(addr(w1) + i * 2, 2).rel16;
          }
        case 12:
          mix(high, low, extendedAbi ? flags * 16 : count, w0.rel16);
        case 13:
          final dest = extendedAbi ? w0.mask16 : output,
              bytes = extendedAbi ? flags * 16 : count;
          for (var i = 0; i < bytes; i += 2) {
            write(dest + i * 2, read(high + i));
            write(dest + i * 2 + 2, read(low + i));
          }
        case 14:
          // pole (low pass) filter: not modelled, the signal is passed through
          if (input != output && output + count <= memory.length) {
            memory.setRange(output, output + count,
                Uint8List.fromList(memory.sublist(input, input + count)));
          }
        case 15:
          loop = addr(w1);
        case 16:
          final source = w0.mask16, bytes = ((low + 31) & ~31) * flags;
          memory.setRange(high, high + bytes,
              Uint8List.fromList(memory.sublist(source, source + bytes)));
        case 17:
          for (var i = 0; i < (w0.mask16 + 7) & ~7; i++) {
            write(low + i * 2, read(high + i * 4));
          }
        case 18:
          reverb = flags.shl8;
          reverbRamp = w0.rel16;
          leftRamp = high.rel16;
          rightRamp = low.rel16;
        case 19:
          final source = flags.shl4, n = (w0.shr8.mask8 + 7) & ~7;
          final dl = w1.shr24.mask8.shl4,
              dr = w1.shr16.mask8.shl4,
              wl = w1.shr8.mask8.shl4,
              wr = w1.mask8.shl4;
          for (var i = 0; i < n; i++) {
            final sample = read(source + i * 2);
            final l = (sample * leftVol).shr16, r = (sample * rightVol).shr16;
            var wetL = (l * reverb).shr16, wetR = (r * reverb).shr16;
            if (w0.bit4) {
              final swap = wetL;
              wetL = wetR;
              wetR = swap;
            }
            write(dl + i * 2, read(dl + i * 2) + (w0.bit3 ? ~l : l));
            write(dr + i * 2, read(dr + i * 2) + (w0.bit2 ? ~r : r));
            write(wl + i * 2, read(wl + i * 2) + (w0.bit1 ? ~wetL : wetL));
            write(wr + i * 2, read(wr + i * 2) + (w0.bit0 ? ~wetR : wetR));
            if (i % 8 == 7) {
              leftVol = (leftVol + leftRamp).mask16;
              rightVol = (rightVol + rightRamp).mask16;
              reverb = (reverb + reverbRamp).mask16;
            }
          }
        case 20:
          dma(addr(w1), w0.mask16, flags * 16, true);
        case 21:
          dma(addr(w1), w0.mask16, flags * 16, false);
        case 22:
          leftVol = high;
          rightVol = low;
        case 23:
          decode(w0, w1, true);
        case 24:
          for (var i = 0; i < (w0.mask16 + 31) & ~31; i += 2) {
            write(high + i, (read(high + i) * flags).shr4);
          }
        case 26:
          duplicate(w0, w1);
        default:
          throw UnsupportedError('Audio command opcode $op');
      }
    }
  }

  void duplicate(int w0, int w1) {
    final source = w0.mask16, dest = w1.shr16.mask16;
    final block = Uint8List.fromList(memory.sublist(source, source + 128));
    for (var i = 0; i < w0.shr16.mask8; i++) {
      memory.setRange(dest + i * 128, dest + (i + 1) * 128, block);
    }
  }

  // Eight-tap signed Q15 FIR. The task supplies a target coefficient vector;
  // each application averages it with the coefficients in its saved state.
  void filter(int w0, int w1) {
    final flags = w0.shr16.mask8, state = addr(w1);
    if (flags > 1) {
      _filterCount = w0.mask16;
      for (var i = 0; i < 8; i++) {
        _filterCoefficients[i] = bus.ramRead(state + i * 2, 2).rel16;
      }
      return;
    }
    final history = List<int>.generate(
        8, (i) => flags.bit0 ? 0 : bus.ramRead(state + i * 2, 2).rel16);
    for (var i = 0; i < 8; i++) {
      final old = flags.bit0 ? 0 : bus.ramRead(state + 16 + i * 2, 2).rel16;
      _filterCoefficients[i] = (_filterCoefficients[i] + old + 1) >> 1;
      bus.ramWrite(state + 16 + i * 2, _filterCoefficients[i], 2);
    }
    final buffer = w0.mask16;
    for (var i = 0; i < _filterCount; i += 2) {
      final sample = read(buffer + i);
      history.removeAt(0);
      history.add(sample);
      var sum = 0x4000;
      for (var k = 0; k < 8; k++) {
        sum += history[7 - k] * _filterCoefficients[k];
      }
      write(buffer + i, sum >> 15);
    }
    for (var i = 0; i < 8; i++) {
      bus.ramWrite(state + i * 2, history[i], 2);
    }
  }

  void mix(int source, int dest, int bytes, int gain) {
    for (var i = 0; i < bytes; i += 2) {
      write(dest + i, read(dest + i) + (read(source + i) * gain).shr15);
    }
  }

  void decode(int w0, int w1, bool signed8) {
    final flags = w0.shr16.mask8, state = addr(w1);
    final history = List<int>.filled(16, 0);
    if (!flags.bit0) {
      for (var i = 0; i < 16; i++) {
        history[i] = bus.ramRead((flags.bit1 ? loop : state) + i * 2, 2).rel16;
      }
    }
    for (var i = 0; i < 16; i++) {
      write(output + i * 2, history[i]);
    }
    var src = input, dst = output + 32;
    for (var block = 0; block < (count + 31) ~/ 32; block++) {
      if (signed8) {
        for (var i = 0; i < 16; i++) {
          history[i] = memory[src++].rel8.shl8;
          write(dst, history[i]);
          dst += 2;
        }
        continue;
      }
      final header = memory[src++],
          scale = header.shr4,
          predictor = header.mask4 * 16;
      if (predictor + 16 > book.length) {
        throw StateError('ADPCM predictor out of bounds');
      }
      final bits = extendedAbi && flags.bit2 ? 2 : 4;
      final samplesPerByte = 8 ~/ bits;
      final residual = List<int>.generate(16, (i) {
        final packed = memory[src + i ~/ samplesPerByte];
        final shift = 8 - bits * (i % samplesPerByte + 1);
        return ((packed >> shift) & ((1 << bits) - 1))
            .toSigned(bits)
            .shl(scale.clamp(0, 16 - bits));
      });
      src += bits * 2;
      for (var group = 0; group < 2; group++) {
        final prev1 = history[15],
            prev2 = history[14],
            samples = List<int>.filled(8, 0);
        for (var i = 0; i < 8; i++) {
          var prediction =
              book[predictor + i] * prev2 + book[predictor + 8 + i] * prev1;
          for (var j = 0; j < i; j++) {
            prediction +=
                book[predictor + 8 + i - j - 1] * residual[group * 8 + j];
          }
          samples[i] =
              (residual[group * 8 + i] + prediction.shr11).clamp(-32768, 32767);
          write(dst, samples[i]);
          dst += 2;
        }
        history.setRange(0, 8, history, 8);
        history.setRange(8, 16, samples);
      }
    }
    for (var i = 0; i < 16; i++) {
      bus.ramWrite(state + i * 2, history[i], 2);
    }
  }

  void resample(int w0, int w1, bool nearest) {
    final flags = w0.shr16.mask8, pitch = w0.mask16 * 2, state = addr(w1);
    var fraction =
        nearest ? w1.mask16 : (flags.bit0 ? 0 : bus.ramRead(state + 8, 2));
    final base = input - 8;
    if (!nearest) {
      for (var i = 0; i < 4; i++) {
        write(
            base + i * 2, flags.bit0 ? 0 : bus.ramRead(state + i * 2, 2).rel16);
      }
    }
    var pos = nearest ? input : base;
    for (var i = 0; i < ((count + 7) & ~7); i += 2) {
      // Linear interpolation; the hardware's four-tap filter remains approximate.
      final a = read(pos), b = read(pos + 2);
      write(output + i, nearest ? a : a + ((b - a) * fraction).shr16);
      fraction += pitch;
      pos += fraction.shr16 * 2;
      fraction &= 65535;
    }
    if (!nearest) {
      for (var i = 0; i < 4; i++) {
        bus.ramWrite(state + i * 2, read(pos + i * 2), 2);
      }
      bus.ramWrite(state + 8, fraction, 2);
    }
  }
}
