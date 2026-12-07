// Downloads a file by its URL into memory, for the benchmark that the Web
// build starts from its address.
import 'dart:typed_data';

import 'package:mp_bigfile_picker/mp_bigfile_picker.dart';

export 'url_file_io.dart' if (dart.library.js_interop) 'url_file_web.dart';

/// a downloaded file
class BytesReadFile extends RandomReadFile {
  BytesReadFile(this.name, this._bytes);

  @override
  final String name;
  final Uint8List _bytes;

  @override
  Future<int> length() async => _bytes.length;

  @override
  Future<Uint8List> read(int offset, int length) async {
    final end = (offset + length).clamp(offset, _bytes.length);
    return Uint8List.sublistView(_bytes, offset, end);
  }

  @override
  Future<void> close() async {}
}
