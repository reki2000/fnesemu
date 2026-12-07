import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'url_file.dart';

/// the content of [url]
Future<BytesReadFile> downloadFile(Uri url) async {
  final response = await web.window.fetch(url.toString().toJS).toDart;
  if (!response.ok) throw Exception('$url: status ${response.status}');
  final buffer = await response.arrayBuffer().toDart;
  return BytesReadFile(url.pathSegments.last, buffer.toDart.asUint8List());
}
