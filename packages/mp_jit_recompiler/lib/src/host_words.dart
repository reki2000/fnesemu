/// Word buffers shared with host APIs without a Web interop copy.
library;

export 'host_words_native.dart'
    if (dart.library.js_interop) 'host_words_web.dart';
