import 'dart:ffi';
import 'dart:typed_data';

import 'arm64/backend.dart';
import 'int_map.dart';
import 'ir.dart';
import 'native_env.dart';
import 'native_memory.dart';
import 'optimizer.dart';
import 'runtime.dart';
import 'x64/backend.dart';

/// Native publication includes instruction-cache synchronization and keeps
/// per-thread JIT write protection inside the native helper.
final class _Os {
  final bool win64;
  final bool arm64;
  _Os({this.win64 = false, this.arm64 = false});
  static final _Os? current = switch (Abi.current()) {
    Abi.linuxX64 || Abi.androidX64 => _Os(),
    Abi.windowsX64 => _Os(win64: true),
    Abi.linuxArm64 || Abi.androidArm64 || Abi.macosArm64 => _Os(arm64: true),
    Abi.windowsArm64 => _Os(arm64: true),
    _ => null,
  };
  static const featureAvx2 = 1, featureFma = 2;
  int get pageSize => nativePageSize();
  late final int cpuFeatures = arm64 ? 0 : nativeCpuFeatures();
  bool get avx2 => (cpuFeatures & featureAvx2) != 0;
  bool get fma => (cpuFeatures & featureFma) != 0;
  int alloc(int size, {bool code = false}) =>
      nativeAlloc(size, code ? 1 : 0).address;
  void free(int address, int size) =>
      nativeFree(Pointer<Uint8>.fromAddress(address), size);
}

bool get supported => _Os.current != null;

JitRuntime? create(
  int ctxWords,
  int addrMask,
  JitRead read,
  JitWrite write,
  int pageShift, {
  bool avx2 = true,
  bool fma = true,
  bool singleVectors = false,
}) {
  final os = _Os.current;
  return os == null
      ? null
      : _NativeRuntime(os, ctxWords, addrMask, read, write, pageShift,
          avx2: avx2 && os.avx2,
          fma: fma && os.fma,
          singleVectors: singleVectors);
}

/// Native runtimes own their memory; there is no shared pool to reset.
void resetPool() {}

typedef _HelperC = Uint32 Function(Uint32, Uint32, Uint32);
typedef _EnterC = Uint32 Function(IntPtr);
typedef _Enter = int Function(int);

final class _NativeRuntime extends JitRuntime
    with CompiledRuntimeHelpers
    implements NativeEnv {
  final _Os _os;
  final bool _avx2, _fma, _single;
  final _allocs = <(int, int)>[];
  final _hostAddr = Map<Uint8List, int>.identity();

  static const _codeSize = 64 << 20;
  static const _maxSlots = 1 << 19;

  late final int _ctxAddr, _readTable, _writeTable, _slots, _dyn, _code;
  late final Uint32List _ctx;
  late final Uint64List _readTableView, _writeTableView, _slotView, _dynView;
  late final _Enter _enter;
  late final int _codeStart;
  int _codeEnd = 0;
  bool _disposed = false;
  bool _failed = false;
  @override
  int blockEntryFn = 0;

  @override
  void enableBlockProfiling() {
    _checkAlive();
    if (_blocks.isNotEmpty) throw StateError('Clear blocks before profiling');
    if (blockEntryFn != 0) return;
    blockEntryFn = _callable((_, __, ___) {
      beginProfileBlock();
      return 0;
    });
  }

  final _callables = <NativeCallable<_HelperC>>[];
  final _helperAddrs = <int>[];
  late final int _readFn, _writeFn;

  /// installed entries by key
  final _blocks = IntMap();

  /// the link slots of each target key
  final _slotsOf = <int, List<int>>{};

  /// the code guards of each installed block that has some
  final _guardsOf = <int, List<IrGuard>>{};

  /// older versions of blocks by key, newest last: the entry and the guards.
  /// Their code stays in the code buffer until [clear].
  final _retired = <int, List<(int, List<IrGuard>)>>{};
  static const _retiredVersions = 4;
  int _slotCount = 0;

  @override
  late final int exitStub;

  _NativeRuntime(
    this._os,
    int ctxWords,
    super.addrMask,
    super.read,
    super.write,
    super.pageShift, {
    required bool avx2,
    required bool fma,
    required bool singleVectors,
  })  : _avx2 = avx2,
        _fma = fma,
        _single = singleVectors && avx2 && fma {
    try {
      final pages = (addrMask >>> pageShift) + 1;
      // One allocation lets x86-64 address the tables from the context.
      final parts = [
        ctxWords * 4,
        pages * 8,
        pages * 8,
        _maxSlots * 8,
        X64Backend.dynEntries << X64Backend.dynEntryBits,
      ];
      final offsets = <int>[];
      var size = 0;
      for (final part in parts) {
        offsets.add(size);
        size += (part + 4095) & ~4095;
      }
      final tables = _alloc(size);
      _ctxAddr = tables;
      _ctx = Pointer<Uint32>.fromAddress(_ctxAddr).asTypedList(ctxWords);
      _readTable = tables + offsets[1];
      _writeTable = tables + offsets[2];
      _readTableView = Pointer<Uint64>.fromAddress(
        _readTable,
      ).asTypedList(pages);
      _writeTableView = Pointer<Uint64>.fromAddress(
        _writeTable,
      ).asTypedList(pages);
      _slots = tables + offsets[3];
      _slotView = Pointer<Uint64>.fromAddress(_slots).asTypedList(_maxSlots);
      _dyn = tables + offsets[4];
      _dynView = Pointer<Uint64>.fromAddress(
        _dyn,
      ).asTypedList(X64Backend.dynEntries * 2);
      _code = _alloc(_codeSize, code: true);

      _readFn = _callable((a, b, c) => read(a, b));
      _writeFn = _callable((a, b, c) {
        write(a, c, c == 4 ? b : b & ((1 << (c * 8)) - 1));
        return 0;
      });

      final (bytes, exitOffset) = _os.arm64
          ? Arm64Backend.trampoline(
              win64: _os.win64, ctx: _ctxAddr, readTable: _readTable,
              writeTable: _writeTable, slots: _slots, dyn: _dyn)
          : X64Backend.trampoline(
              win64: _os.win64, ctx: _ctxAddr, avx2: _avx2, single: _single);
      _write(_code, bytes);
      exitStub = _code + exitOffset;
      _codeStart = (bytes.length + 63) & ~63;
      _codeEnd = _codeStart;
      _enter = Pointer<NativeFunction<_EnterC>>.fromAddress(
        _code,
      ).asFunction<_Enter>();
    } catch (_) {
      dispose();
      rethrow;
    }
  }

  int _alloc(int size, {bool code = false}) {
    final page = _os.pageSize;
    size = (size + page - 1) & ~(page - 1);
    final p = _os.alloc(size, code: code);
    if (p == 0) throw StateError('cannot allocate $size bytes');
    _allocs.add((p, size));
    return p;
  }

  int _callable(JitHelper f) {
    final c = NativeCallable<_HelperC>.isolateLocal(f, exceptionalReturn: 0)
      ..keepIsolateAlive = false;
    _callables.add(c);
    return c.nativeFunction.address;
  }

  /// staging area for the bytes of a block, kept for the next install
  static const _stagingSize = 64 << 10;
  int _staging = 0;

  /// publishes [bytes] as code at the native address [target]
  void _write(int target, List<int> bytes) {
    final shared = bytes.length <= _stagingSize;
    if (shared && _staging == 0) _staging = _alloc(_stagingSize);
    final buffer = shared ? _staging : _os.alloc(bytes.length);
    if (buffer == 0) throw StateError('cannot allocate code staging buffer');
    try {
      Pointer<Uint8>.fromAddress(
        buffer,
      ).asTypedList(bytes.length).setAll(0, bytes);
      if (nativeWrite(
            Pointer<Uint8>.fromAddress(target),
            Pointer<Uint8>.fromAddress(buffer),
            bytes.length,
          ) ==
          0) {
        throw StateError('cannot publish JIT code');
      }
    } finally {
      if (!shared) _os.free(buffer, bytes.length);
    }
  }

  @override
  Uint32List get ctx => _ctx;

  /// about 0.5ms to translate and install a block
  @override
  int get compileThreshold => 4;

  @override
  bool get vectors => true;

  @override
  bool get singleVectors => _single;

  @override
  bool get supportsDeferredExitStores => !_os.arm64;

  @override
  Uint8List alloc(int size) {
    final p = _alloc(size);
    final view = Pointer<Uint8>.fromAddress(p).asTypedList(size);
    _hostAddr[view] = p;
    return view;
  }

  @override
  void shareBuffer(JitRuntime owner, Uint8List buffer) {
    if (owner is! _NativeRuntime || !owner._hostAddr.containsKey(buffer)) {
      throw ArgumentError('buffer must belong to a live native runtime');
    }
    owner._checkAlive();
    _hostAddr[buffer] = owner._hostAddr[buffer]!;
  }

  @override
  void setPage(bool write, int page, (Uint8List, int)? host) {
    super.setPage(write, page, host);
    final entry = host == null ? 0 : _hostAddr[host.$1]! + host.$2;
    (write ? _writeTableView : _readTableView)[page] = entry;
  }

  final _translationAddrs = <int>[];
  final _translationViews = <Uint64List>[];
  Uint8List? _lastHostBuf;
  int _lastHostAddr = 0;

  @override
  void createTranslationTable(int table) {
    _checkAlive();
    final slots = translationTables[table].slots;
    final address = _alloc(slots * 16);
    _translationAddrs.add(address);
    _translationViews.add(
      Pointer<Uint64>.fromAddress(address).asTypedList(slots * 2),
    );
  }

  @override
  void writeTranslationSlot(
    int table,
    int slot,
    int key,
    (Uint8List, int)? host,
  ) {
    final view = _translationViews[table];
    view[slot * 2] = key;
    if (host == null) {
      view[slot * 2 + 1] = 0;
      return;
    }
    final buf = host.$1;
    if (!identical(buf, _lastHostBuf)) {
      _lastHostBuf = buf;
      _lastHostAddr = _hostAddr[buf]!;
    }
    view[slot * 2 + 1] = _lastHostAddr + host.$2;
  }

  @override
  JitTranslationTable translationTable(int id) => translationTables[id];

  @override
  int translationAddress(int id) => _translationAddrs[id];

  @override
  int addHelper(JitHelper f) {
    _helperAddrs.add(_callable(f));
    return _helperAddrs.length - 1;
  }

  @override
  int addNativeHelper(int address) {
    _helperAddrs.add(address);
    return _helperAddrs.length - 1;
  }

  @override
  ({int enter, int context, int table, int epoch}) get nativeEntry =>
      (enter: _code, context: _ctxAddr, table: _dyn, epoch: _epochAddr);

  late final int _epochAddr = _alloc(8);
  late final Uint64List _epoch =
      Pointer<Uint64>.fromAddress(_epochAddr).asTypedList(1);

  @override
  bool publish(int pc, int tag) {
    final entry = _blocks.get(jitKey(pc, tag));
    if (entry == IntMap.absent) return false;
    _writeDyn(pc, tag, pc | tag << 32, entry);
    return true;
  }

  /// the code of the functions, apart from the blocks, which [clear] drops
  static const _functionCodeSize = 1 << 20;
  int _functionCode = 0, _functionCodeEnd = 0;

  (int, int)? get _localAddress {
    final bytes = localMemory;
    return bytes == null ? null : (_hostAddr[bytes]!, bytes.length - 1);
  }

  List<int> _compileX64(IrBlock block, int at, {bool function = false}) =>
      X64Backend.compile(block, at, this, function: function,
          localMemory: _localAddress, avx2: _avx2, fma: _fma, single: _single);

  @override
  int addFunction(IrBlock function, JitHelper fallback) {
    _checkAlive();
    checkBlock(function);
    function = optimizeIrBlock(function);
    if (_functionCode == 0) {
      _functionCode = _alloc(_functionCodeSize, code: true);
    }
    final at = _functionCode + _functionCodeEnd;
    final bytes = _os.arm64
        ? Arm64Backend.compile(function, at, this,
            function: true, localMemory: _localAddress)
        : _compileX64(function, at, function: true);
    // a full area leaves the further functions to their fallbacks
    if (_functionCodeEnd + bytes.length > _functionCodeSize) {
      return addHelper(fallback);
    }
    try {
      _write(at, bytes);
    } catch (_) {
      _failed = true;
      rethrow;
    }
    _functionCodeEnd = (_functionCodeEnd + bytes.length + 15) & ~15;
    _helperAddrs.add(at);
    return _helperAddrs.length - 1;
  }

  // NativeEnv

  @override
  int get readTableOffset => _readTable - _ctxAddr;

  @override
  int get writeTableOffset => _writeTable - _ctxAddr;

  @override
  int get slotsOffset => _slots - _ctxAddr;

  @override
  int get dynOffset => _dyn - _ctxAddr;

  @override
  bool get win64 => _os.win64;

  @override
  int get readFn => _readFn;

  @override
  int get writeFn => _writeFn;

  @override
  int helperFn(int id) => _helperAddrs[id];

  @override
  int? guardAddr(int guestAddr) {
    final masked = guestAddr & addrMask;
    final page = readPages[masked >>> pageShift];
    if (page == null) return null;
    return _hostAddr[page.$1]! + page.$2 + (masked & (pageBytes - 1));
  }

  @override
  int slotFor(int pc, int tag) {
    if (_slotCount == _maxSlots) throw _Full();
    final s = _slotCount++;
    (_slotsOf[jitKey(pc, tag)] ??= []).add(s);
    final entry = _blocks.get(jitKey(pc, tag));
    _slotView[s] = entry == IntMap.absent ? 0 : entry;
    return s;
  }

  // JitRuntime

  @override
  bool contains(int pc, int tag) => _entryOf(pc, tag) != IntMap.absent;

  /// The entry of the installed block, or [IntMap.absent]. The 2-way table
  /// that the native code searches answers first.
  int _entryOf(int pc, int tag) {
    final key = pc | tag << 32;
    final d = X64Backend.dynIndex(pc, tag) * 2;
    if (_dynView[d] == key) {
      final entry = _dynView[d + 1];
      if (entry != 0) return entry;
    }
    if (_dynView[d + 2] == key) {
      final entry = _dynView[d + 3];
      if (entry != 0) return entry;
    }
    return _blocks.get(jitKey(pc, tag));
  }

  /// Writes (pc, tag) -> [entry] into way 0 of its 2-way set, demoting the
  /// previous way 0 into way 1 unless way 0 already holds this key.
  void _writeDyn(int pc, int tag, int key, int entry) {
    final d = X64Backend.dynIndex(pc, tag) * 2;
    if (_dynView[d] != key) {
      final prevKey = _dynView[d];
      final prevEntry = _dynView[d + 1];
      if (prevEntry != 0) {
        _dynView[d + 2] = prevKey;
        _dynView[d + 3] = prevEntry;
      }
      _dynView[d] = key;
    }
    _dynView[d + 1] = entry;
  }

  @override
  int installBlock(IrBlock block) {
    _checkAlive();
    checkBlock(block);
    block = optimizeIrBlock(block);
    List<int> bytes;
    int at;
    try {
      at = _codeEnd;
      bytes = _os.arm64
          ? Arm64Backend.compile(block, _code + at, this,
              localMemory: _localAddress)
          : _compileX64(block, _code + at);
      if (at + bytes.length > _codeSize) throw _Full();
    } on _Full {
      clear();
      at = _codeEnd;
      bytes = _os.arm64
          ? Arm64Backend.compile(block, _code + at, this,
              localMemory: _localAddress)
          : _compileX64(block, _code + at);
    }
    try {
      _write(_code + at, bytes);
    } catch (_) {
      // A failed protection change may leave existing code non-executable.
      // Keep shared guest buffers alive until their owner disposes the core.
      _failed = true;
      rethrow;
    }
    onNativeInstall?.call(block, _code + at, bytes);
    _codeEnd = (at + bytes.length + 15) & ~15;

    final key = jitKey(block.pc, block.tag);
    if (block.guards.isEmpty) {
      _guardsOf.remove(key);
    } else {
      _guardsOf[key] = block.guards;
    }
    _publish(key, block.pc, block.tag, _code + at);
    return bytes.length;
  }

  void _publish(int key, int pc, int tag, int entry) {
    _blocks.put(key, entry);
    for (final s in _slotsOf[key] ?? const <int>[]) {
      _slotView[s] = entry;
    }
    _writeDyn(pc, tag, pc | tag << 32, entry);
  }

  @override
  bool restore(int pc, int tag) {
    if (_retired.isEmpty) return false;
    final key = jitKey(pc, tag);
    final versions = _retired[key];
    if (versions == null || _blocks.get(key) != IntMap.absent) return false;
    for (var i = versions.length - 1; i >= 0; i--) {
      final (entry, guards) = versions[i];
      var match = true;
      for (final g in guards) {
        if (mappedWord(g.addr, endian: g.endian) != g.value) {
          match = false;
          break;
        }
      }
      if (!match) continue;
      versions.removeAt(i);
      _guardsOf[key] = guards;
      _publish(key, pc, tag, entry);
      compilationStats?.restores++;
      return true;
    }
    return false;
  }

  @override
  void invalidate(int pc, int tag, {bool retain = false}) {
    final key = jitKey(pc, tag);
    if (!retain) _retired.remove(key);
    final entry = _blocks.get(key);
    if (entry == IntMap.absent) return;
    _blocks.remove(key);
    _epoch[0]++;
    final guards = _guardsOf.remove(key);
    if (retain && guards != null) {
      final versions = _retired[key] ??= [];
      if (versions.length == _retiredVersions) versions.removeAt(0);
      versions.add((entry, guards));
    }
    compilationStats?.recordInvalidation(pc, tag);
    for (final s in _slotsOf[key] ?? const <int>[]) {
      _slotView[s] = 0;
    }
    final packed = pc | tag << 32;
    final d = X64Backend.dynIndex(pc, tag) * 2;
    if (_dynView[d] == packed) _dynView[d + 1] = 0;
    if (_dynView[d + 2] == packed) _dynView[d + 3] = 0;
  }

  @override
  void clear() {
    compilationStats?.recordCacheClear(_blocks.length);
    _blocks.clear();
    _epoch[0]++;
    _guardsOf.clear();
    _retired.clear();
    _slotsOf.clear();
    _slotView.fillRange(0, _slotCount, 0);
    _slotCount = 0;
    _dynView.fillRange(0, _dynView.length, 0);
    _codeEnd = _codeStart;
  }

  @override
  int run(int pc, int tag) {
    _checkAlive();
    final entry = _entryOf(pc, tag);
    if (entry == IntMap.absent) {
      _ctx[JitCtx.exitReason] = JitReason.miss;
      _ctx[JitCtx.exitPc] = pc;
      _ctx[JitCtx.exitTag] = tag;
      return JitReason.miss;
    }
    return _runEntry(pc, entry);
  }

  @override
  int tryRun(int pc, int tag) {
    _checkAlive();
    final entry = _entryOf(pc, tag);
    if (entry == IntMap.absent) return -1;
    return _runEntry(pc, entry);
  }

  @pragma('vm:prefer-inline')
  int _runEntry(int pc, int entry) {
    nativeEntries++;
    final observe = onNativeExit;
    if (blockEntryFn == 0 && observe == null) {
      var target = entry;
      var retries = 0;
      while (true) {
        final before = _ctx[JitCtx.budget].toSigned(32);
        final reason = _enter(target);
        if (reason != JitReason.miss) return reason;
        final next = _refreshExitTarget();
        final after = _ctx[JitCtx.budget].toSigned(32);
        if (next == IntMap.absent ||
            ++retries >= 8 ||
            after <= 0 ||
            after >= before ||
            _ctx[JitCtx.stop] != 0) {
          return reason;
        }
        target = next;
        nativeEntries++;
      }
    }
    return enterCompiled(pc, () => _enter(entry), _refreshExitTarget,
        profiled: blockEntryFn != 0);
  }

  // A cold installation may evict a hot indirect target from its 2-way set.
  // A native miss to an installed block refreshes it without compilation.
  int _refreshExitTarget() {
    final pc = exitPc, tag = exitTag;
    final key = jitKey(pc, tag);
    final entry = _blocks.get(key);
    if (entry == IntMap.absent) return IntMap.absent;
    _writeDyn(pc, tag, key, entry);
    return entry;
  }

  void _checkAlive() {
    if (_disposed) throw StateError('JIT runtime is disposed');
    if (_failed) throw StateError('JIT code protection failed');
  }

  @override
  void dispose() {
    if (_disposed) return;
    compilationStats?.recordCacheClear(_blocks.length);
    _disposed = true;
    for (final c in _callables) {
      c.close();
    }
    _callables.clear();
    for (final (p, size) in _allocs) {
      _os.free(p, size);
    }
    _allocs.clear();
  }
}

final class _Full implements Exception {}
