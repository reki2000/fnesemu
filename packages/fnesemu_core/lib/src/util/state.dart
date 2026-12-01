import 'dart:convert';
import 'dart:typed_data';

/// A saved core state does not match the running core, its media or its
/// format version.
class StateMismatch implements Exception {
  final String message;
  const StateMismatch(this.message);
  @override
  String toString() => 'StateMismatch: $message';
}

/// The header of a saved state: the core that saved it, its format version
/// and the identity of the media it was saved with.
class StateHeader {
  final String core;
  final int version;
  final int media;

  const StateHeader(this.core, this.version, this.media);

  /// Reads the header of [state]; throws [StateMismatch] when it is not a
  /// state written by [StateWriter].
  factory StateHeader.of(Uint8List state) {
    final r = StateReader._header(state);
    if (r._tryString() != 'fnesemu-state') {
      throw const StateMismatch('not a fnesemu state');
    }
    return StateHeader(r.string(), r.int32(), r.int64());
  }
}

/// Writes the logical state of a core as typed little-endian values.
///
/// A state starts with a header naming the core, its format version and an
/// identity of the loaded media. Sections are tagged so that a reader detects
/// a component order or format mismatch instead of loading shifted data.
/// 64-bit integers use [ByteData.setInt64], which dart2js does not support.
class StateWriter {
  // the written bytes are [_buffer] up to [_length]; the buffer grows by
  // doubling, so a value is written in place without a per-value allocation
  var _buffer = Uint8List(4096);
  var _data = ByteData(0);
  int _length = 0;

  StateWriter(String core, int version, int media) {
    _data = ByteData.sublistView(_buffer);
    string('fnesemu-state');
    string(core);
    int32(version);
    int64(media);
  }

  // makes room for [bytes] more bytes
  void _reserve(int bytes) {
    final needed = _length + bytes;
    if (needed <= _buffer.length) return;
    var size = _buffer.length * 2;
    while (size < needed) {
      size *= 2;
    }
    _buffer = Uint8List(size)..setRange(0, _length, _buffer);
    _data = ByteData.sublistView(_buffer);
  }

  void section(String tag) => string(tag);

  void boolean(bool value) => int32(value ? 1 : 0);

  void int32(int value) {
    _reserve(4);
    _data.setInt32(_length, value.toSigned(32), Endian.little);
    _length += 4;
  }

  void int64(int value) {
    _reserve(8);
    _data.setInt64(_length, value, Endian.little);
    _length += 8;
  }

  void float64(double value) {
    _reserve(8);
    _data.setFloat64(_length, value, Endian.little);
    _length += 8;
  }

  void string(String value) => bytes(utf8.encode(value));

  void bytes(List<int> value) {
    final length = value.length;
    int32(length);
    _reserve(length);
    // a Uint8List keeps the low 8 bits of each value
    _buffer.setRange(_length, _length + length, value);
    _length += length;
  }

  void ints(List<int> values) {
    int32(values.length);
    for (final v in values) {
      int64(v);
    }
  }

  void floats(List<double> values) {
    int32(values.length);
    for (final v in values) {
      float64(v);
    }
  }

  /// Returns the written bytes and clears the writer.
  Uint8List take() {
    final out = _buffer.sublist(0, _length);
    _length = 0;
    return out;
  }
}

/// Reads a state written by [StateWriter], checking its header and tags.
class StateReader {
  final ByteData _data;
  int _at = 0;
  late final int version;

  /// Reads and validates the header; throws [StateMismatch] when the core,
  /// version or media identity differs. Versions from [minimumVersion] up to
  /// [currentVersion] are accepted, only [currentVersion] without it.
  StateReader(Uint8List state, String core, int currentVersion, int media,
      {int? minimumVersion})
      : _data = ByteData.sublistView(state) {
    if (_tryString() != 'fnesemu-state') {
      throw const StateMismatch('not a fnesemu state');
    }
    final savedCore = string();
    if (savedCore != core) {
      throw StateMismatch('state of $savedCore, not $core');
    }
    version = int32();
    if (version > currentVersion ||
        version < (minimumVersion ?? currentVersion)) {
      throw StateMismatch('format version $version, expected $currentVersion');
    }
    if (int64() != media) throw const StateMismatch('different media');
  }

  StateReader._header(Uint8List state) : _data = ByteData.sublistView(state);

  String? _tryString() {
    try {
      return string();
    } on StateMismatch {
      return null;
    } on FormatException {
      return null;
    }
  }

  void _need(int bytes) {
    if (_at + bytes > _data.lengthInBytes) {
      throw const StateMismatch('truncated state');
    }
  }

  void section(String tag) {
    final saved = string();
    if (saved != tag) throw StateMismatch('section $saved, expected $tag');
  }

  bool boolean() => int32() != 0;

  int int32() {
    _need(4);
    final v = _data.getInt32(_at, Endian.little);
    _at += 4;
    return v;
  }

  int int64() {
    _need(8);
    final v = _data.getInt64(_at, Endian.little);
    _at += 8;
    return v;
  }

  double float64() {
    _need(8);
    final v = _data.getFloat64(_at, Endian.little);
    _at += 8;
    return v;
  }

  String string() => utf8.decode(bytes());

  Uint8List bytes() {
    final length = int32();
    _need(length);
    final v = Uint8List.sublistView(_data, _at, _at + length);
    _at += length;
    return v;
  }

  /// Copies a byte array of exactly the length of [into].
  void bytesInto(List<int> into) {
    final v = bytes();
    if (v.length != into.length) {
      throw StateMismatch(
          'array of ${v.length} bytes, expected ${into.length}');
    }
    into.setAll(0, v);
  }

  List<int> ints() => List.generate(int32(), (_) => int64());

  /// Copies an integer array of exactly the length of [into].
  void intsInto(List<int> into) {
    final v = ints();
    if (v.length != into.length) {
      throw StateMismatch(
          'array of ${v.length} values, expected ${into.length}');
    }
    into.setAll(0, v);
  }

  List<double> floats() => List.generate(int32(), (_) => float64());

  /// Throws unless the whole state was read.
  void end() {
    if (_at != _data.lengthInBytes) {
      throw const StateMismatch('trailing data in state');
    }
  }
}

/// Continues an FNV-1a hash [h] over single integer [values], one step of
/// `(h ^ value) * prime` per value; the values are not masked, matching the
/// steps cores used to fold media fields such as TOC entries into a hash
/// started by [stateMediaHash].
int stateMediaHashAll(int h, Iterable<int> values) {
  for (final v in values) {
    h = (h ^ v) * 0x100000001b3;
  }
  return h;
}

/// FNV-1a over [bytes], used as the media identity of a state.
int stateMediaHash(List<int> bytes) {
  // Parse the signed offset so JavaScript fallback compilation has no inexact literal.
  final offset = BigInt.parse('cbf29ce484222325', radix: 16).toSigned(64);
  var h = offset.toInt();
  if (BigInt.from(h) != offset) {
    throw UnsupportedError('State media hashes require exact 64-bit integers');
  }
  return stateMediaHashAll(h, bytes);
}
