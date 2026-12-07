/// Host task queue for cooperative frame yields.
library;

export 'frame_yield_native.dart'
    if (dart.library.js_interop) 'frame_yield_web.dart';
