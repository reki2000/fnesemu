import 'dart:typed_data';

import 'package:mp_audio_stream/mp_audio_stream.dart';

class SoundPlayer {
  static const _outputSampleRate = 44100;
  static const _channels = 2;
  static const _bufferMilliSec = 200;

  final AudioStream _audioStream;
  bool _initialized = false;

  SoundPlayer({AudioStream? audioStream})
      : _audioStream = audioStream ?? getAudioStream();

  static const _bufferLength = 1024 * _channels;
  final _buf = Float32List(_bufferLength);
  int _bufIndex = 0;

  // The input position of the next output sample, in input frames from the
  // start of the next push. It keeps the fraction between pushes so that the
  // output follows the input rate exactly. It lies in [-1, 0) when the next
  // output falls between the last frame of the previous push, [_lastL] and
  // [_lastR], and the first frame of the next push.
  double _phase = 0.0;
  double _lastL = 0.0, _lastR = 0.0;
  int _inputSampleRate = 0, _inputChannels = 0;

  Future<void> resume() async {
    if (!_initialized) {
      final result = _audioStream.init(
          bufferMilliSec: _bufferMilliSec,
          sampleRate: _outputSampleRate,
          channels: _channels,
          fadeOnExhaust: true);
      if (result != 0) throw StateError('Audio initialization failed: $result');
      _initialized = true;
    }
    _audioStream.resume();
  }

  // The stream API has no suspend/flush operation. Closing it stops buffered
  // sound immediately; resume opens a fresh stream at the same sample rate.
  void pause() {
    if (_initialized) _audioStream.uninit();
    _initialized = false;
    _bufIndex = 0;
    _phase = 0.0;
  }

  void dispose() => pause();

  // Resamples the input (Float32, 1 or 2 channels) to 44.1kHz with linear
  // interpolation. An output sample between two input frames needs the later
  // one, so the last output of a push waits for the next push.
  void push(Float32List input, int inputSampleRate, int inputChannels) {
    if (!_initialized || input.isEmpty) {
      return;
    }

    if (inputSampleRate != _inputSampleRate ||
        inputChannels != _inputChannels) {
      _inputSampleRate = inputSampleRate;
      _inputChannels = inputChannels;
      _phase = 0.0;
    }

    final stereo = inputChannels == 2;
    final frames = stereo ? input.length >> 1 : input.length;
    if (inputSampleRate == _outputSampleRate) {
      _copy(input, stereo, frames);
      return;
    }
    final skip = inputSampleRate / _outputSampleRate;
    var index = _phase;

    while (index < frames - 1) {
      final i = index.floor();
      final f = index - i;
      double l0, r0, l1, r1;
      if (stereo) {
        if (i < 0) {
          l0 = _lastL;
          r0 = _lastR;
        } else {
          l0 = input[i * 2];
          r0 = input[i * 2 + 1];
        }
        l1 = input[i * 2 + 2];
        r1 = input[i * 2 + 3];
      } else {
        l0 = r0 = i < 0 ? _lastL : input[i];
        l1 = r1 = input[i + 1];
      }
      _buf[_bufIndex++] = l0 + (l1 - l0) * f;
      _buf[_bufIndex++] = r0 + (r1 - r0) * f;

      if (_bufIndex == _buf.length) {
        _bufIndex = 0;
        _audioStream.push(_buf);
      }
      index += skip;
    }

    if (stereo) {
      _lastL = input[input.length - 2];
      _lastR = input[input.length - 1];
    } else {
      _lastL = input[input.length - 1];
    }
    _phase = index - frames;
  }

  // passes input at the output rate through without interpolation
  void _copy(Float32List input, bool stereo, int frames) {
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
    _phase = 0.0;
  }
}
