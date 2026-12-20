import 'dart:typed_data';

extension Uint8ListEx on Uint8List {
  List<Uint8List> split(int size) {
    return List.generate(
        length ~/ size, (i) => sublist(i * size, (i + 1) * size));
  }

  static Uint8List join(List<Uint8List> list) {
    return Uint8List.fromList(
        list.fold(List<int>.empty(growable: true), (acm, l) => acm..addAll(l)));
  }

  static List<Uint8List> ofEmptyList(int count, int size) {
    return List.generate(count, (_) => Uint8List(size));
  }

  @pragma('vm:prefer-inline')
  int getUint16BE(int index) {
    return (this[index] << 8) | this[index + 1];
  }

  @pragma('vm:prefer-inline')
  int getUint32BE(int index) {
    return (this[index] << 24) |
        (this[index + 1] << 16) |
        (this[index + 2] << 8) |
        this[index + 3];
  }

  @pragma('vm:prefer-inline')
  int getUint16LE(int index) {
    return (this[index + 1] << 8) | this[index];
  }

  @pragma('vm:prefer-inline')
  int getUint32LE(int index) {
    return (this[index + 3] << 24) |
        (this[index + 2] << 16) |
        (this[index + 1] << 8) |
        this[index];
  }

  @pragma('vm:prefer-inline')
  void setUint16BE(int index, int value) {
    this[index] = (value >> 8) & 0xff;
    this[index + 1] = value & 0xff;
  }

  @pragma('vm:prefer-inline')
  void setUint32BE(int index, int value) {
    this[index] = (value >> 24) & 0xff;
    this[index + 1] = (value >> 16) & 0xff;
    this[index + 2] = (value >> 8) & 0xff;
    this[index + 3] = value & 0xff;
  }

  @pragma('vm:prefer-inline')
  void setUint16LE(int index, int value) {
    this[index] = value & 0xff;
    this[index + 1] = (value >> 8) & 0xff;
  }

  @pragma('vm:prefer-inline')
  void setUint32LE(int index, int value) {
    this[index] = value & 0xff;
    this[index + 1] = (value >> 8) & 0xff;
    this[index + 2] = (value >> 16) & 0xff;
    this[index + 3] = (value >> 24) & 0xff;
  }
}
