import 'dart:ffi';
import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:mp_ps2_silica/mp_ps2_silica.dart';

import '../../cdrom_drive.dart';
import '../../util/int.dart';
import 'gs/gs.dart';
import 'iop/memory_card.dart';
import 'iop/pad.dart';
import 'state.dart';

/// The numbers of the native machine, see src/ps2/host.slc.
abstract final class MachineField {
  static const clocks = 0, pc = 1, iopPc = 2, vu0Pc = 3, vu1Pc = 4;
  static const nextLine = 5, lastDevice = 6, nextDevice = 7, busRest = 8;
  static const iopRest = 9, line = 10, rendered = 11, badPc = 12;
  static const badWord = 13, scanChanges = 14, resets = 15, field = 16;
  static const interrupts = 17, heldQ = 18, held = 19, audio = 20;
  static const cardDirty = 21, iopClocks = 22, biosLoaded = 23, sync = 24;
  static const vblankReady = 25, disc = 26, layer0 = 27, sectors = 28;
  static const discLetters = 29, discNumber = 30, hostClock = 31;
  static const buttons = 32, sticks = 33;
  static const priv = 64, privCount = 19;
}

/// Why the native machine stopped.
enum MachineStop { done, stopped, sync, vblank }

/// The memories of the native machine and their sizes in bytes.
enum MachineMemory {
  ram(0x2000000),
  scratch(0x4000),
  iopRam(0x200000),
  iopRegisters(128),
  gpr(512),
  multiply(32),
  cop0(128),
  fpr(128),
  fpuControl(8),
  shiftAmount(4),
  vu0Code(4096),
  vu0Data(4096),
  vu0Vf(512),
  vu0Acc(16),
  vu0Vi(32),
  vu0Scalars(32),
  vu0Ready(1024),
  vu1Code(16384),
  vu1Data(16384),
  vu1Vf(512),
  vu1Acc(16),
  vu1Vi(32),
  vu1Scalars(32),
  vu1Ready(1024),
  bios(0x400000),
  card(Ps2MemoryCard.size),
  held(0),
  /// a mark for each page of [ram] with compiled code
  codePages(2048);

  const MachineMemory(this.size);
  final int size;
}

/// The processors with compiled code, in the order of src/ps2/jit.slc.
enum MachineJit { ee, iop, vu0, vu1 }

/// The whole PS2 but for the display, in the native code of mp_ps2_silica.
final class SilicaMachine {
  SilicaMachine() {
    _onPending = NativeCallable.isolateLocal(() => gs.drainNative())
      ..keepIsolateAlive = false;
    _onVblank = NativeCallable.isolateLocal(() => gs.nativeVblank(this))
      ..keepIsolateAlive = false;
    _onSector = NativeCallable.isolateLocal(_sector, exceptionalReturn: 0)
      ..keepIsolateAlive = false;
    _onBlock = NativeCallable.isolateLocal(_block, exceptionalReturn: 0)
      ..keepIsolateAlive = false;
    _host = hostCreate(_onPending.nativeFunction, _onVblank.nativeFunction,
        _onSector.nativeFunction, _onBlock.nativeFunction);
    _m = machineCreate(_host);
    if (_m == nullptr) throw StateError('out of native memory');
  }

  late final NativeCallable<Void Function()> _onPending, _onVblank;
  late final NativeCallable<Int32 Function(Uint32, Pointer<Uint8>)> _onSector;
  late final NativeCallable<Uint32 Function(Uint32, Uint32, Uint32, Uint32)>
      _onBlock;
  late final Pointer<Void> _host;
  late final Pointer<NativeMachine> _m;

  /// the GS whose native part the machine writes to
  late Gs gs;

  CdromDrive? drive;

  void dispose() {
    machineDestroy(_m);
    hostDestroy(_host);
    _onPending.close();
    _onVblank.close();
    _onSector.close();
    _onBlock.close();
  }

  int operator [](int field) => machineGet(_m, field);
  void operator []=(int field, int value) => machineSet(_m, field, value);

  Uint8List memory(MachineMemory which) =>
      machineMemory(_m, which.index).asTypedList(which.size);

  /// Has the machine use [data], which must be native memory that outlives it.
  void share(MachineMemory which, TypedData data) => machineSetMemory(
      _m,
      which.index,
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes).address);

  void reset(Gs gs, int? entry) {
    this.gs = gs;
    machineReset(_m, gs.nativePart);
    if (entry != null) machineJump(_m, entry);
  }

  MachineStop run(int lines) => MachineStop.values[machineRun(_m, lines)];

  // ---- compiled code ----

  /// The address of helper [which] of src/host.c for compiled code.
  static int helper(int which) => hostHelper(which);

  final _drivers = List<JitDriver?>.filled(MachineJit.values.length, null);
  void Function(int address)? _noteWrite;
  final _noteStoreExit =
      List<void Function(int)?>.filled(MachineJit.values.length, null);

  /// Has the machine run the code of [driver] for [which].
  void attachJit(MachineJit which, JitDriver driver,
      {void Function(int)? noteWrite, void Function(int)? noteStoreExit}) {
    final entry = driver.rt.nativeEntry;
    if (entry == null) return;
    _drivers[which.index] = driver;
    _noteStoreExit[which.index] = noteStoreExit;
    if (noteWrite != null) _noteWrite = noteWrite;
    final forget = driver.onClear;
    driver.onClear = () {
      forget?.call();
      machineJitForget(_m, which.index);
    };
    machineJit(_m, which.index, entry.enter, entry.context, entry.table,
        entry.epoch);
  }

  void suspendJit(bool value) {
    for (final which in MachineJit.values) {
      machineJitSuspend(_m, which.index, value);
    }
  }

  /// The clocks that compiled code of [which] ran, and how often it was
  /// entered.
  (int, int) jitCounts(MachineJit which) => (
        machineJitCount(_m, which.index, true),
        machineJitCount(_m, which.index, false)
      );

  static const _tellStoreExit = 100, _tellWrite = 101;
  static const _cold = 0, _ready = 1, _refused = 2;

  int _block(int which, int what, int pc, int tag) {
    if (what == _tellWrite) {
      _noteWrite?.call(pc);
    } else if (what == _tellStoreExit) {
      _noteStoreExit[which]?.call(pc);
    } else {
      final driver = _drivers[which]!;
      if (driver.resolve(what, pc, tag)) return _ready;
      if (driver.isFallback(pc, tag)) return _refused;
    }
    return _cold;
  }

  // ---- the devices that the host has ----

  int _sector(int lba, Pointer<Uint8> to) {
    final raw = drive?.read(lba);
    if (raw == null) return -1;
    final n = raw.length < 2352 ? raw.length : 2352;
    to.asTypedList(n).setRange(0, n, raw);
    return raw.length;
  }

  void setDisc({required bool dvd, required int layer0, String? id}) {
    final status = drive?.status;
    this[MachineField.disc] =
        status == null || !status.isReady ? 0 : (dvd ? 2 : 1);
    this[MachineField.layer0] = layer0;
    this[MachineField.sectors] = status?.toc.totalSectors ?? 0;
    final match =
        id == null ? null : RegExp(r'^([A-Z]{4})_(\d{3})\.(\d{2})').firstMatch(id);
    var letters = 0;
    if (match != null) {
      for (final (i, c) in match[1]!.codeUnits.indexed) {
        letters |= c << (i * 8);
      }
      this[MachineField.discNumber] = int.parse('${match[2]}${match[3]}');
    }
    this[MachineField.discLetters] = letters;
  }

  void setPad(Ps2Pad pad) {
    this[MachineField.buttons] = pad.value;
    final (rx, ry, lx, ly) = pad.sticks;
    this[MachineField.sticks] = rx | ry << 8 | lx << 16 | ly << 24;
  }

  // the card as the machine and the store of the host last agreed on it
  Uint8List? _card;

  void insertCard(Ps2MemoryCard card) {
    final memory = this.memory(MachineMemory.card);
    for (var i = 0; i < memory.length; i++) {
      memory[i] = card.read8(i);
    }
    _card = Uint8List.fromList(memory);
    this[MachineField.cardDirty] = 2;
  }

  /// Writes what the machine changed on the card to [card].
  void storeCard(Ps2MemoryCard card) {
    if (this[MachineField.cardDirty] == 0) return;
    this[MachineField.cardDirty] = 0;
    final memory = this.memory(MachineMemory.card), known = _card!;
    for (var i = 0; i < memory.length; i++) {
      if (memory[i] == known[i]) continue;
      known[i] = memory[i];
      card.write8(i, memory[i]);
    }
  }

  final _samples = Float32List(65536);

  /// The stereo samples since the last call, or null.
  Float32List? takeAudio() {
    if (this[MachineField.audio] == 0) return null;
    final n = machineAudio(_m, _samples.address);
    return Float32List.fromList(Float32List.sublistView(_samples, 0, n));
  }

  // ---- the privileged registers of the GS ----

  List<int> get privileged => [
        for (var i = 0; i < MachineField.privCount; i++)
          this[MachineField.priv + i]
      ];

  /// The writes that wait for the CPU to clear SIGNAL, three numbers for each.
  List<int> get held {
    final range = this[MachineField.held];
    final at = range >>> 32, end = range.mask32;
    if (at == end) return const [];
    return machineMemory(_m, MachineMemory.held.index)
        .cast<Int64>()
        .asTypedList(end)
        .sublist(at);
  }

  void setGs(List<int> privileged, int field, int interrupts, int heldQ,
      List<int> held) {
    for (final (i, v) in privileged.indexed) {
      this[MachineField.priv + i] = v;
    }
    this[MachineField.field] = field;
    this[MachineField.interrupts] = interrupts;
    final triples = Uint64List.fromList(held);
    machineHold(_m, heldQ, triples.address, triples.length);
  }

  // ---- the saved states ----

  static const _stateRoom = 24 << 20;

  /// Writes part [part] of a state: 0 before that of the GS, 1 after it.
  void saveState(int part, StateWriter w) {
    final buffer = Uint8List(_stateRoom);
    final n = machineState(_m, part, buffer.address, buffer.length, false, false);
    if (n < 0) throw StateError('no room for the native state');
    w.raw(Uint8List.sublistView(buffer, 0, n));
  }

  void loadState(int part, StateReader s) {
    final rest = Uint8List.fromList(s.rest);
    final n = machineState(
        _m, part, rest.address, rest.length, true, s.version == 4);
    if (n < 0) throw StateMismatch('native part $part at byte ${~n}');
    s.skip(n);
  }

  void stateLoaded() => machineStateLoaded(_m);
}
