import 'dart:typed_data';

import '../../state.dart';

export '../../state.dart';

/// Typed arrays are saved as their raw bytes, in host byte order.
extension Ps2StateWriter on StateWriter {
  void typed(TypedData data) =>
      bytes(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
}

extension Ps2StateReader on StateReader {
  void typed(TypedData data) => bytesInto(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
}
