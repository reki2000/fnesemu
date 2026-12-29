/// The PS2 core written in Odin, as a module of fnesemu_core. It has the
/// functions of the core of fnesemu_core_silica, without a JIT and a GPU.
library;

import 'dart:ffi';

import 'package:fnesemu_core_silica/native.dart';

@Native<Pointer<CoreApi> Function(Uint32)>(symbol: 'fsc_core')
external Pointer<CoreApi> _coreApi(int core);

/// Has the app create the PS2 core of this package instead of that of
/// fnesemu_core. Returns false, and changes nothing, when the build has no
/// native code for this platform.
bool registerOdinCores() {
  final CoreApi api;
  try {
    api = _coreApi(0).ref;
  } on ArgumentError {
    return false;
  }
  return registerSilicaCores(api);
}
