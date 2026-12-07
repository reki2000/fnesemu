import 'dart:collection';
import 'dart:js_interop';
import 'dart:typed_data';

/// Assemble the final module in JS storage so instantiation does not clone it.
List<int> moduleBytes() => _ModuleBytes();

Uint8List finishModuleBytes(List<int> bytes) => (bytes as _ModuleBytes).view;

class _ModuleBytes extends ListBase<int> {
  Uint8List _data = JSUint8Array.withLength(256).toDart;
  int _length = 0;

  Uint8List get view => Uint8List.sublistView(_data, 0, _length);

  void _reserve(int size) {
    if (size <= _data.length) return;
    final capacity = size > _data.length * 2 ? size : _data.length * 2;
    final next = JSUint8Array.withLength(capacity).toDart;
    next.setRange(0, _length, _data);
    _data = next;
  }

  @override
  int get length => _length;

  @override
  set length(int value) {
    RangeError.checkNotNegative(value, 'length');
    _reserve(value);
    if (value > _length) _data.fillRange(_length, value, 0);
    _length = value;
  }

  @override
  int operator [](int index) {
    RangeError.checkValidIndex(index, this, 'index', _length);
    return _data[index];
  }

  @override
  void operator []=(int index, int value) {
    RangeError.checkValidIndex(index, this, 'index', _length);
    _data[index] = value;
  }

  @override
  void add(int value) {
    _reserve(_length + 1);
    _data[_length++] = value;
  }

  @override
  void addAll(Iterable<int> values) {
    if (values is List<int>) {
      final end = _length + values.length;
      _reserve(end);
      _data.setRange(_length, end, values);
      _length = end;
    } else {
      for (final value in values) {
        add(value);
      }
    }
  }
}
