import 'dart:js_interop';
import 'dart:typed_data';

/// Allocates in JS so typed-array conversion unwraps the existing buffer.
Uint32List hostWords(int length) => JSUint32Array.withLength(length).toDart;
