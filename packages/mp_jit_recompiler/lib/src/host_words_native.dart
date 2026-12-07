import 'dart:typed_data';

/// Allocates zeroed words in host storage.
Uint32List hostWords(int length) => Uint32List(length);
