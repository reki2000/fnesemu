import 'dart:typed_data';

import 'package:mp_audio_stream/mp_audio_stream.dart';

import 'audio_resampler.dart';

/// Plays the audio of the cores.
///
/// The stream opens at the first push after [resume], at the rate of that
/// push, so the system mixer, which resamples well, converts the rate of the
/// core. A rate above [maxStreamRate] (the clock-rate output of the NES and
/// PCE sound chips) opens the stream at [highRateStreamRate] instead. The
/// stream is not reopened while it plays: a push at another rate, such as a
/// game that changes its rate, is converted to the rate of the stream by an
/// [AudioResampler].
class SoundPlayer {
  static const maxStreamRate = 96000;
  static const highRateStreamRate = 48000;
  static const _channels = 2;
  static const _bufferMilliSec = 200;

  final AudioStream _audioStream;

  /// between [resume] and [pause]
  bool _active = false;

  /// the rate of the open stream, 0 while it is closed
  int _streamRate = 0;

  SoundPlayer({AudioStream? audioStream})
      : _audioStream = audioStream ?? getAudioStream();

  /// the rate of the open stream, 0 while it is closed
  int get streamRate => _streamRate;

  static const _bufferLength = 1024 * _channels;
  final _buf = Float32List(_bufferLength);
  int _bufIndex = 0;

  AudioResampler? _resampler;

  Future<void> resume() async {
    _active = true;
    if (_streamRate != 0) _audioStream.resume();
  }

  void _open(int inputRate) {
    final rate = inputRate > maxStreamRate ? highRateStreamRate : inputRate;
    final result = _audioStream.init(
        bufferMilliSec: _bufferMilliSec,
        sampleRate: rate,
        channels: _channels,
        fadeOnExhaust: true);
    if (result != 0) throw StateError('Audio initialization failed: $result');
    _streamRate = rate;
    _audioStream.resume();
  }

  // The stream API has no suspend/flush operation. Closing it stops buffered
  // sound immediately; the next push after resume opens a fresh stream.
  void pause() {
    if (_streamRate != 0) _audioStream.uninit();
    _active = false;
    _streamRate = 0;
    _bufIndex = 0;
    _resampler = null;
  }

  void dispose() => pause();

  /// Plays [input] (Float32, 1 or 2 channels interleaved) at
  /// [inputSampleRate].
  void push(Float32List input, int inputSampleRate, int inputChannels) {
    if (!_active || input.isEmpty) {
      return;
    }
    if (_streamRate == 0) _open(inputSampleRate);

    if (inputSampleRate == _streamRate) {
      _resampler = null;
      _copy(input, inputChannels == 2);
      return;
    }

    var resampler = _resampler;
    if (resampler == null ||
        resampler.inputRate != inputSampleRate ||
        resampler.channels != inputChannels) {
      resampler = _resampler =
          AudioResampler(inputSampleRate, _streamRate, inputChannels);
    }
    final frames = resampler.process(input);
    _copy(resampler.output, true, frames);
  }

  // passes [frames] frames of input at the stream rate through, all of the
  // input when [frames] is null
  void _copy(Float32List input, bool stereo, [int? frames]) {
    frames ??= stereo ? input.length >> 1 : input.length;
    for (var i = 0; i < frames; i++) {
      if (stereo) {
        _buf[_bufIndex++] = input[i * 2];
        _buf[_bufIndex++] = input[i * 2 + 1];
      } else {
        _buf[_bufIndex++] = input[i];
        _buf[_bufIndex++] = input[i];
      }
      if (_bufIndex == _buf.length) {
        _bufIndex = 0;
        _audioStream.push(_buf);
      }
    }
  }
}
