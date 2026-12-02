import 'dart:typed_data';

import 'bytes_copy.dart'
    if (dart.library.js_interop) 'bytes_copy_web.dart'
    as host;

extension BoundedBytesCopy on Uint8List {
  /// Copies [count] bytes of [src] from [srcStart] to [start] in this list.
  ///
  /// The source is limited to the copied range. Shared Wasm RAM would
  /// otherwise materialize the rest of [src] inside `setRange`.
  void setBytes(int start, Uint8List src, int srcStart, int count) =>
      host.copyBytes(this, start, src, srcStart, count);
}
