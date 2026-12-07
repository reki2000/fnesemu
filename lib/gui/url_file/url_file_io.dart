import 'dart:io';
import 'dart:typed_data';

import 'url_file.dart';

/// the content of [url]
Future<BytesReadFile> downloadFile(Uri url) async {
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(url)).close();
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('status ${response.statusCode}', uri: url);
    }
    final builder = BytesBuilder(copy: false);
    await response.forEach(builder.add);
    return BytesReadFile(url.pathSegments.last, builder.takeBytes());
  } finally {
    client.close();
  }
}
