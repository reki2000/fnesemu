import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:fnesemu/gui/sound_player.dart';
import 'package:mp_audio_stream/mp_audio_stream.dart';

class FakeAudioStream implements AudioStream {
  int starts = 0, closes = 0, resumes = 0;
  final rates = <int>[];
  final samples = <Float32List>[];
  @override
  int init(
      {int bufferMilliSec = 3000,
      int waitingBufferMilliSec = 100,
      int channels = 1,
      int sampleRate = 44100,
      bool fadeOnExhaust = false}) {
    starts++;
    rates.add(sampleRate);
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
  test('the stream opens at the rate of the first push after resume',
      () async {
    final stream = FakeAudioStream();
    final player = SoundPlayer(audioStream: stream);
    player.push(Float32List(2048), 44100, 2);
    expect(stream.starts, 0);
    await player.resume();
    expect(stream.starts, 0);
    player.push(Float32List(2048)..fillRange(0, 2048, 0.25), 32000, 2);
    expect(stream.rates, [32000]);
    expect(player.streamRate, 32000);
    // passed through at the rate of the stream
    expect(stream.samples.single.every((v) => v == 0.25), isTrue);

    player.pause();
    expect(stream.closes, 1);
    player.push(Float32List(2048), 32000, 2);
    expect(stream.samples.length, 1);

    // another core after a pause opens the stream at its rate
    await player.resume();
    player.push(Float32List(2048), 48000, 2);
    expect(stream.rates, [32000, 48000]);
    player.dispose();
    expect(stream.closes, 2);
  });

  test('a rate above the stream limit opens the stream at 48kHz', () async {
    final stream = FakeAudioStream();
    final player = SoundPlayer(audioStream: stream);
    await player.resume();
    // a second of the NES APU clock, mono
    for (var i = 0; i < 60; i++) {
      player.push(Float32List(894886 ~/ 60), 894886, 1);
    }
    expect(stream.rates, [48000]);
    final frames = stream.samples.length * 1024;
    expect(frames, inInclusiveRange(48000 - 2048, 48000));
    player.dispose();
  });

  test('a change of the rate is converted without reopening the stream',
      () async {
    final stream = FakeAudioStream();
    final player = SoundPlayer(audioStream: stream);
    await player.resume();
    for (var i = 0; i < 100; i++) {
      player.push(Float32List(441 * 2), 44100, 2);
    }
    // a second at 32kHz becomes a second at 44.1kHz
    for (var i = 0; i < 100; i++) {
      player.push(Float32List(320 * 2), 32000, 2);
    }
    expect(stream.starts, 1);
    expect(stream.rates, [44100]);
    final frames = stream.samples.length * 1024;
    expect(frames, inInclusiveRange(88200 - 2048, 88200));
    player.dispose();
  });

  test('mono input is copied to both channels', () async {
    final stream = FakeAudioStream();
    final player = SoundPlayer(audioStream: stream);
    await player.resume();
    final input = Float32List(4096);
    for (var i = 0; i < input.length; i++) {
      input[i] = (i % 100) / 100;
    }
    player.push(input, 22050, 1);
    final out = [for (final b in stream.samples) ...b];
    expect(out.length, 8192);
    for (var j = 0; j < out.length; j += 2) {
      expect(out[j], out[j + 1]);
      expect(out[j], input[j ~/ 2]);
    }
    player.dispose();
  });
}
