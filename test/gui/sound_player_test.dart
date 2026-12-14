import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:fnesemu/gui/sound_player.dart';
import 'package:mp_audio_stream/mp_audio_stream.dart';

class FakeAudioStream implements AudioStream {
  int starts = 0, closes = 0, resumes = 0;
  final samples = <Float32List>[];
  @override
  int init(
      {int bufferMilliSec = 3000,
      int waitingBufferMilliSec = 100,
      int channels = 1,
      int sampleRate = 44100,
      bool fadeOnExhaust = false}) {
    starts++;
    return 0;
  }

  @override
  void uninit() => closes++;
  @override
  void resume() => resumes++;
  @override
  int push(Float32List buffer) {
    samples.add(Float32List.fromList(buffer));
    return 0;
  }

  @override
  AudioStreamStat stat() => AudioStreamStat.empty();
  @override
  void resetStat() {}
}

void main() {
  test(
      'pause stops the stream, drops pending audio, and resume restarts cleanly',
      () async {
    final stream = FakeAudioStream();
    final player = SoundPlayer(audioStream: stream);
    player.push(Float32List(2048), 44100, 2);
    expect(stream.samples, isEmpty);
    await player.resume();
    player.push(Float32List(1024)..fillRange(0, 1024, 0.5), 44100, 2);
    player.pause();
    player.push(Float32List(2048), 44100, 2);
    expect(stream.closes, 1);
    expect(stream.samples, isEmpty);
    await player.resume();
    player.push(Float32List(2048)..fillRange(0, 2048, 0.25), 44100, 2);
    expect(stream.starts, 2);
    expect(stream.samples.single.every((v) => v == 0.25), isTrue);
    player.dispose();
    expect(stream.closes, 2);
  });

  test('the output rate follows the input rate across short pushes', () async {
    final stream = FakeAudioStream();
    final player = SoundPlayer(audioStream: stream);
    await player.resume();
    // 10 seconds of 48kHz stereo in pushes of 100 frames: 441000 output
    // frames fill 430 buffers of 1024 frames. Restarting the position at
    // each push would emit 92 frames per push and fill 431.
    for (var i = 0; i < 4800; i++) {
      player.push(Float32List(200), 48000, 2);
    }
    expect(stream.samples.length, 430);
    player.dispose();
  });

  Future<List<double>> play(Float32List input, int rate, int channels,
      List<int> pushFrames) async {
    final stream = FakeAudioStream();
    final player = SoundPlayer(audioStream: stream);
    await player.resume();
    var at = 0;
    for (var k = 0; at < input.length; k++) {
      final n = pushFrames[k % pushFrames.length] * channels;
      final end = at + n < input.length ? at + n : input.length;
      player.push(Float32List.sublistView(input, at, end), rate, channels);
      at = end;
    }
    player.dispose();
    return [for (final b in stream.samples) ...b];
  }

  test('48kHz input is interpolated linearly at the output positions',
      () async {
    // a ramp of 48000 frames: the left value of frame i is i / 48000, the
    // right value its negation
    const n = 48000;
    final input = Float32List(n * 2);
    for (var i = 0; i < n; i++) {
      input[i * 2] = i / n;
      input[i * 2 + 1] = -i / n;
    }
    final out = await play(input, 48000, 2, [1000]);
    expect(out.length, greaterThan(40000 * 2));
    for (var j = 0; j < out.length ~/ 2; j++) {
      final expected = j * 48000 / 44100 / n;
      expect(out[j * 2], closeTo(expected, 1e-5), reason: 'left $j');
      expect(out[j * 2 + 1], closeTo(-expected, 1e-5), reason: 'right $j');
    }
  });

  test('the output does not depend on how the input is split into pushes',
      () async {
    const n = 32000;
    final input = Float32List(n * 2);
    for (var i = 0; i < input.length; i++) {
      input[i] = ((i * 7919) % 2001 - 1000) / 1000;
    }
    final whole = await play(input, 32000, 2, [n]);
    final split = await play(input, 32000, 2, [1, 7, 533, 2, 1024]);
    expect(split.length, whole.length);
    for (var i = 0; i < whole.length; i++) {
      expect(split[i], closeTo(whole[i], 1e-6), reason: 'sample $i');
    }
  });

  test('mono input is copied to both channels', () async {
    final input = Float32List(4000);
    for (var i = 0; i < input.length; i++) {
      input[i] = (i % 100) / 100;
    }
    final out = await play(input, 22050, 1, [300]);
    expect(out, isNotEmpty);
    for (var j = 0; j < out.length; j += 2) {
      expect(out[j], out[j + 1]);
    }
    // 22.05kHz is half the output rate: every other output is a midpoint
    expect(out[2], closeTo((input[0] + input[1]) / 2, 1e-6));
  });
}
