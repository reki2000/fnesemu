import 'dart:typed_data';

/// Copies [count] bytes of [src] from [srcStart] to [start] in [dst].
void copyBytes(
  Uint8List dst,
  int start,
  Uint8List src,
  int srcStart,
  int count,
) {
  dst.setRange(
    start,
    start + count,
    Uint8List.sublistView(src, srcStart, srcStart + count),
  );
}
