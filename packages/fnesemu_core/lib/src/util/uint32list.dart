import 'dart:typed_data';

extension Uint32ListFill on Uint32List {
  /// [fillRange] by doubling block copies, which run as memory moves
  /// instead of one checked store per element.
  void fill(int start, int end, int value) {
    final length = end - start;
    if (length < 16) {
      for (var i = start; i < end; i++) {
        this[i] = value;
      }
      return;
    }
    for (var i = start; i < start + 16; i++) {
      this[i] = value;
    }
    for (var done = 16; done < length; done *= 2) {
      final count = done < length - done ? done : length - done;
      setRange(start + done, start + done + count, this, start);
    }
  }
}

/// Endian-explicit accessors on a [Uint32List] using aligned byte offsets,
/// matching [Uint8ListEx] and [ByteDataEx] on little-endian hosts.
extension Uint32ListEx on Uint32List {
  @pragma('vm:prefer-inline')
  int getUint16LE(int byteOffset) =>
      (this[byteOffset >> 2] >> ((byteOffset & 2) << 3)) & 0xffff;

  @pragma('vm:prefer-inline')
  int getUint32LE(int byteOffset) => this[byteOffset >> 2];

  @pragma('vm:prefer-inline')
  int getUint16BE(int byteOffset) {
    final v = (this[byteOffset >> 2] >> ((byteOffset & 2) << 3)) & 0xffff;
    return ((v & 0xff) << 8) | (v >> 8);
  }

  @pragma('vm:prefer-inline')
  int getUint32BE(int byteOffset) {
    final v = this[byteOffset >> 2];
    return ((v & 0xff) << 24) |
        ((v & 0xff00) << 8) |
        ((v >> 8) & 0xff00) |
        ((v >> 24) & 0xff);
  }

  @pragma('vm:prefer-inline')
  void setUint16LE(int byteOffset, int value) {
    final i = byteOffset >> 2;
    final shift = (byteOffset & 2) << 3;
    this[i] = (this[i] & ~(0xffff << shift)) | ((value & 0xffff) << shift);
  }

  @pragma('vm:prefer-inline')
  void setUint32LE(int byteOffset, int value) {
    this[byteOffset >> 2] = value;
  }

  @pragma('vm:prefer-inline')
  void setUint16BE(int byteOffset, int value) {
    final i = byteOffset >> 2;
    final shift = (byteOffset & 2) << 3;
    final swapped = ((value & 0xff) << 8) | ((value >> 8) & 0xff);
    this[i] = (this[i] & ~(0xffff << shift)) | (swapped << shift);
  }

  @pragma('vm:prefer-inline')
  void setUint32BE(int byteOffset, int value) {
    this[byteOffset >> 2] = ((value & 0xff) << 24) |
        ((value & 0xff00) << 8) |
        ((value >> 8) & 0xff00) |
        ((value >> 24) & 0xff);
  }
}
