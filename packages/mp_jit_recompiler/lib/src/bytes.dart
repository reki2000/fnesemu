import 'dart:typed_data';

/// Whether this is compiled for the Web.
const _web = bool.fromEnvironment('dart.library.js_interop');

extension BoundedBytesCopy on Uint8List {
  /// Copies [count] bytes of [src] from [srcStart] to [start] in this list.
  ///
  /// The source is limited to the copied range. Shared Wasm RAM would
  /// otherwise materialize the rest of [src] inside `setRange`. On the Web, a
  /// copy between a host list and shared RAM goes element by element through
  /// a slow path, so a longer copy between two lists goes a word at a time.
  void setBytes(int start, Uint8List src, int srcStart, int count) {
    if (_web && count >= 64 && !identical(this, src)) {
      final to = ByteData.sublistView(this, start, start + count);
      final from = ByteData.sublistView(src, srcStart, srcStart + count);
      final words = count & ~3;
      var i = 0;
      for (; i < words; i += 4) {
        to.setUint32(i, from.getUint32(i));
      }
      for (; i < count; i++) {
        to.setUint8(i, from.getUint8(i));
      }
      return;
    }
    setRange(
      start,
      start + count,
      Uint8List.sublistView(src, srcStart, srcStart + count),
    );
  }
}
