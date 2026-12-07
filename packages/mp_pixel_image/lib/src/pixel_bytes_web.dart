import 'dart:js_interop';
import 'dart:typed_data';

/// Returns the bytes of [pixels] backed by a JS typed array.
///
/// JS-backed pixels unwrap without cloning and their byte view stays shared.
/// Other pixel buffers require an element copy at this boundary.
Uint8List pixelBytes(Uint32List pixels) {
  final js = pixels.toJS.toDart;
  return js.buffer.asUint8List(js.offsetInBytes, js.lengthInBytes);
}
