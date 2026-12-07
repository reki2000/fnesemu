import 'dart:typed_data';

/// The output module uses the ordinary growable list on native hosts.
List<int> moduleBytes() => <int>[];

Uint8List finishModuleBytes(List<int> bytes) => Uint8List.fromList(bytes);
