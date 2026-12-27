import 'dart:ffi';

/// The functions of a core, in the order of `CoreApi` in src/host.c.
final class CoreApi extends Struct {
  external Pointer<NativeFunction<Pointer<Void> Function(Pointer<Void>)>> create;
  external Pointer<NativeFunction<Void Function(Pointer<Void>)>> destroy;
  external Pointer<NativeFunction<Void Function(Pointer<Void>)>> reset;
  external Pointer<NativeFunction<Int32 Function(Pointer<Void>, Uint32)>> run;
  external Pointer<NativeFunction<Pointer<Void> Function(Pointer<Void>, Uint64)>>
      buffer;
  external Pointer<
      NativeFunction<Int32 Function(Pointer<Void>, Uint32, Uint64)>> load;
  external Pointer<NativeFunction<Uint64 Function(Pointer<Void>)>> save;
  external Pointer<NativeFunction<Int64 Function(Pointer<Void>, Uint32)>> get;
  external Pointer<NativeFunction<Void Function(Pointer<Void>, Uint32, Int64)>>
      set;
  external Pointer<NativeFunction<Pointer<Void> Function(Pointer<Void>, Uint32)>>
      data;
}

/// The cores in the order of the table in src/host.c.
enum SilicaCoreId { ps2 }

@Native<Pointer<CoreApi> Function(Uint32)>(symbol: 'fsc_core')
external Pointer<CoreApi> coreApi(int core);

/// Reads a raw sector, or returns -1 while the drive reads it.
typedef SectorFunction = Int32 Function(Uint32 lba, Pointer<Uint8> to);

// The numbers and the memories of silica/common/api.slc.

abstract final class CoreGet {
  static const clocks = 0, lines = 1, imageWidth = 2, imageHeight = 3;
  static const displayWidth = 4, displayHeight = 5, audio = 6;
  static const sramSize = 7, sramFrom = 8, sramTo = 9, discPending = 10;
}

abstract final class CoreSet {
  static const buttons = 0, axes = 1, unixSeconds = 2, deinterlace = 3;
  static const discData = 4, discSectors = 5, discReady = 6;
  static const stateVersion = 7, noGpu = 8;
}

abstract final class CoreData {
  static const image = 0, audio = 1, sram = 2, error = 3;
}

abstract final class CoreLoad {
  static const bios = 0, rom = 1, state = 2, gpu = 3;
}

/// The result of a run that stopped at an instruction that is not there.
const runStopped = 1;

/// The result of a run in which the GPU failed.
const runFailed = 2;
