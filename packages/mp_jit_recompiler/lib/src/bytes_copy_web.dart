import 'dart:typed_data';

/// Copies [count] bytes of [src] from [srcStart] to [start] in [dst].
///
/// A copy between a host list and shared RAM goes element by element
/// through a slow path on the Web, so a longer copy between two lists goes
/// a word at a time.
void copyBytes(
  Uint8List dst,
  int start,
  Uint8List src,
  int srcStart,
  int count,
) {
  if (count < 64 || identical(dst, src)) {
    dst.setRange(
      start,
      start + count,
      Uint8List.sublistView(src, srcStart, srcStart + count),
    );
    return;
  }
  final to = ByteData.sublistView(dst, start, start + count);
  final from = ByteData.sublistView(src, srcStart, srcStart + count);
  final words = count & ~3;
  var i = 0;
  for (; i < words; i += 4) {
    to.setUint32(i, from.getUint32(i));
  }
  for (; i < count; i++) {
    to.setUint8(i, from.getUint8(i));
  }
}
