import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'int_map.dart';
import 'ir.dart';
import 'optimizer.dart';
import 'runtime.dart';
import 'wasm/backend.dart';

@JS('WebAssembly.Memory')
extension type _Memory._(JSObject _) implements JSObject {
  external factory _Memory(JSObject descriptor);
  external JSArrayBuffer get buffer;
}
@JS('WebAssembly.Table')
extension type _Table._(JSObject _) implements JSObject {
  external factory _Table(JSObject descriptor);
  external int get length;
  external int grow(int count);
  external void set(int index, JSFunction? value);
}
@JS('WebAssembly.Module')
extension type _Module._(JSObject _) implements JSObject {
  external factory _Module(JSUint8Array bytes);
}
@JS('WebAssembly.Instance')
extension type _Instance._(JSObject _) implements JSObject {
  external factory _Instance(_Module module, JSObject imports);
  external JSObject get exports;
}

extension type _DispatcherExports._(JSObject _) implements JSObject {
  external int run(int slot);
}

@JS('WebAssembly.validate')
external bool _validate(JSUint8Array bytes);
@JS('WebAssembly.compile')
external JSPromise<_Module> _compileAsync(JSUint8Array bytes);

/// Whether the host compiles the fixed-width SIMD of Wasm: a module whose
/// function returns a lane of a v128 constant.
final bool _simd = () {
  try {
    return _validate(Uint8List.fromList([
      0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, //
      1, 5, 1, 0x60, 0, 1, 0x7f, // type () -> i32
      3, 2, 1, 0, // function
      10, 0x19, 1, 0x17, 0, // code
      0xfd, 0x0c, for (var i = 0; i < 16; i++) 0, // v128.const
      0xfd, 0x1b, 0, // i32x4.extract_lane 0
      0x0b,
    ]).toJS);
  } catch (_) {
    return false;
  }
}();

/// Whether the host compiles the tail-call extension of Wasm (`return_call_indirect`).
final bool _tailCall = () {
  try {
    return _validate(Uint8List.fromList([
      0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, //
      1, 5, 1, 0x60, 0, 1, 0x7f, // type 0: () -> i32
      3, 2, 1, 0, // function 0: type 0
      4, 4, 1, 0x70, 0, 0, // table 0: funcref, min 0
      10, 9, 1, 7, 0, // code section: 1 body, 7 bytes, 0 locals
      0x41, 0, // i32.const 0
      0x13, 0, 0, // return_call_indirect type=0 table=0
      0x0b,
    ]).toJS);
  } catch (_) {
    return false;
  }
}();

/// Capability detection includes policy restrictions on compiling Wasm.
/// No dynamic JavaScript evaluation or external loader is needed.
final bool supported = () {
  try {
    _Module(Uint8List.fromList([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]).toJS);
    return true;
  } catch (_) {
    return false;
  }
}();

JitRuntime? create(int ctxWords, int addrMask, JitRead read, JitWrite write,
        int pageShift, {bool singleVectors = false}) =>
    supported ? _WasmRuntime(ctxWords, addrMask, read, write, pageShift) : null;

/// The runtimes currently sharing the linear memory.
final _liveRuntimes = <_WasmRuntime>{};

/// Retires every live runtime and returns the shared linear memory to its
/// initial state; see [JitRuntime.resetPool].
void resetPool() {
  if (!supported) return;
  for (final runtime in _liveRuntimes) {
    runtime._retire();
  }
  _liveRuntimes.clear();
  _linear.reset();
}

/// One fixed linear memory holds every Wasm runtime, so runtimes can map
/// each other's guest buffers as native runtimes do. It never grows, which
/// keeps every Dart view valid; growing would detach existing views.
final class _LinearMemory {
  static const bytes = 64 << 20;
  final memory = _Memory(
      {'initial': bytes >> 16, 'maximum': bytes >> 16}.jsify()! as JSObject);
  late final ByteBuffer buffer = memory.buffer.toDart;

  /// Free ranges as (offset, size), sorted by offset. Offset zero is never
  /// allocated, so a zero page-table entry means unmapped.
  final _free = <(int, int)>[
    (JitRuntime.pageSize, bytes - JitRuntime.pageSize)
  ];

  static int _round(int size) => size == 0
      ? JitRuntime.pageSize
      : (size + JitRuntime.pageSize - 1) & ~(JitRuntime.pageSize - 1);

  /// Returns zeroed memory, aligned to the host page size.
  int allocate(int size) {
    size = _round(size);
    for (var i = 0; i < _free.length; i++) {
      final (offset, free) = _free[i];
      if (free < size) continue;
      if (free == size) {
        _free.removeAt(i);
      } else {
        _free[i] = (offset + size, free - size);
      }
      // Fill in JavaScript rather than crossing interop for each byte.
      buffer
          .asUint8List(offset, size)
          .toJS
          .callMethod<JSAny?>('fill'.toJS, 0.toJS);
      return offset;
    }
    throw StateError('Wasm JIT linear memory exhausted');
  }

  /// Reclaims every allocation at once. Offsets handed out so far must not
  /// be released afterwards; [resetPool] retires their runtimes first.
  void reset() {
    _free
      ..clear()
      ..add((JitRuntime.pageSize, bytes - JitRuntime.pageSize));
  }

  void release(int offset, int size) {
    size = _round(size);
    var i = 0;
    while (i < _free.length && _free[i].$1 < offset) {
      i++;
    }
    _free.insert(i, (offset, size));
    if (i + 1 < _free.length && offset + size == _free[i + 1].$1) {
      _free[i] = (offset, size + _free[i + 1].$2);
      _free.removeAt(i + 1);
    }
    if (i > 0 && _free[i - 1].$1 + _free[i - 1].$2 == offset) {
      _free[i - 1] = (_free[i - 1].$1, _free[i - 1].$2 + _free[i].$2);
      _free.removeAt(i);
    }
  }
}

final _linear = _LinearMemory();

final class _WasmRuntime extends JitRuntime
    with CompiledRuntimeHelpers
    implements WasmEnv {
  static const _maxSlots = 1 << 19;
  static const _maxBlocks = 32768;
  static const _batchSize = 24;
  static const _syncWarmupBlocks = 8;
  static const _maxInFlightBatches = 32;
  static const _maxQueuedBlocks = 256;

  final _Table _table = _Table({
    'element': 'anyfunc',
    'initial': 256,
    'maximum': _maxSlots
  }.jsify()! as JSObject);
  ByteBuffer get _buffer => _linear.buffer;
  int _slotCount = 1;
  bool _disposed = false;
  int _epoch = 0;
  int _pendingGen = 0;
  int _inFlightBatches = 0;
  int _syncInstalls = 0;
  int _asyncBatches = 0;
  int _asyncPublished = 0;
  int _asyncDiscarded = 0;
  int _asyncDiscardGen = 0;
  int _asyncDiscardGuard = 0;
  bool _forceSync = false;
  int _invalidations = 0;
  int _totalPublishMicros = 0;
  int _maxPublishMicros = 0;
  final _pending = <int, (int, List<int>)>{};
  final _pendingAddrs = <int, int>{};
  final _queue = <IrBlock>[];
  bool _flushScheduled = false;
  final _allocations = <(int, int)>[];

  /// Returns the memory of runtimes dropped without [dispose]; the shared
  /// linear memory would otherwise keep it forever.
  static final _finalizer = Finalizer<List<(int, int)>>((allocations) {
    for (final (offset, size) in allocations) {
      _linear.release(offset, size);
    }
  });
  final _hostOffsets = Map<Uint8List, int>.identity();
  final _keys = IntMap();

  /// the function and the code guards of each installed block that has some
  final _guarded = <int, (JSFunction, List<IrGuard>)>{};

  /// older versions of blocks by key, newest last
  final _retired = <int, List<(JSFunction, List<IrGuard>)>>{};
  static const _retiredVersions = 4;
  final _blocks = IntMap();
  final _helpers = <JSFunction>[];
  late final JSObject _env, _imports;
  late final JSFunction _readFn, _writeFn;
  late final _DispatcherExports _dispatcher;
  late final Uint32List _ctx, _reads, _writes, _slotWords, _dynWords, _lookupWords;

  @override
  late final int ctxOffset, readTable, writeTable, slots, dyn;
  @override
  late final int vectorConstants;
  late final int _lookup;
  @override
  int get helperCount => _helpers.length;
  @override
  bool get simd => _simd;
  @override
  bool get tailCalls => _tailCall;

  JSFunction? _profileFn;

  @override
  bool get profileBlocks => _profileFn != null;

  @override
  void enableBlockProfiling() {
    _checkAlive();
    if (_blocks.isNotEmpty) throw StateError('Clear blocks before profiling');
    _profileFn ??= ((int _, int __, int ___) {
      beginProfileBlock();
      return 0;
    }).toJS;
    _env['f${_helpers.length + 2}'] = _profileFn;
  }

  _WasmRuntime(
      int ctxWords, super.addrMask, super.read, super.write, super.pageShift) {
    _liveRuntimes.add(this);
    _finalizer.attach(this, _allocations, detach: this);
    ctxOffset = _allocate(ctxWords * 4);
    _ctx = _buffer.asUint32List(ctxOffset, ctxWords);
    final pages = (addrMask >>> pageShift) + 1;
    readTable = _allocate(pages * 4);
    writeTable = _allocate(pages * 4);
    _reads = _buffer.asUint32List(readTable, pages);
    _writes = _buffer.asUint32List(writeTable, pages);
    slots = _allocate(_maxSlots * 4);
    _slotWords = _buffer.asUint32List(slots, _maxSlots);
    const words = WasmBackend.vectorWords;
    vectorConstants = _allocate(words.length * 16);
    final lanes = _buffer.asUint32List(vectorConstants, words.length * 4);
    for (var i = 0; i < lanes.length; i++) {
      lanes[i] = words[i >> 2];
    }
    dyn = _allocate(WasmBackend.dynEntries * 12);
    _dynWords = _buffer.asUint32List(dyn, WasmBackend.dynEntries * 3);
    _lookup = _allocate(WasmBackend.lookupEntries * 12);
    _lookupWords = _buffer.asUint32List(_lookup, WasmBackend.lookupEntries * 3);
    _readFn = ((int addr, int size, int _) =>
        read(addr.toUnsigned(32), size).toSigned(32)).toJS;
    _writeFn = ((int addr, int value, int size) {
      write(
          addr.toUnsigned(32),
          size,
          value.toUnsigned(32) &
              (size == 4 ? 0xffffffff : (1 << (size * 8)) - 1));
      return 0;
    }).toJS;
    _env = JSObject()
      ..['memory'] = _linear.memory
      ..['table'] = _table
      ..['f0'] = _readFn
      ..['f1'] = _writeFn;
    _imports = JSObject()..['env'] = _env;
    _dispatcher = _Instance(
      _Module(WasmBackend.dispatcher(
        ctxOffset,
        dyn: dyn,
        lookup: _lookup,
        tailCalls: _tailCall,
      ).toJS),
      _imports,
    ).exports as _DispatcherExports;
  }

  JSFunction _instantiate(Uint8List bytes) =>
      _Instance(_Module(bytes.toJS), _imports).exports['run'] as JSFunction;

  int _allocate(int size) {
    _checkAlive();
    final offset = _linear.allocate(size);
    _allocations.add((offset, size));
    return offset;
  }

  @override
  Uint32List get ctx => _ctx;

  /// Keep threshold at 32 so short warmups still compile hot loops promptly.
  @override
  int get compileThreshold => 32;

  @override
  bool get supportsAsyncInstall => !_forceSync;

  @override
  Map<String, int> get asyncCompileStats => {
        'installedBlocks': _blocks.length,
        'queuedBlocks': _queue.length,
        'pendingBlocks': _pending.length,
        'inFlightBatches': _inFlightBatches,
        'syncInstalls': _syncInstalls,
        'asyncBatches': _asyncBatches,
        'asyncPublished': _asyncPublished,
        'asyncDiscarded': _asyncDiscarded,
        'asyncDiscardGen': _asyncDiscardGen,
        'asyncDiscardGuard': _asyncDiscardGuard,
        'forceSync': _forceSync ? 1 : 0,
        'runtimeInvalidations': _invalidations,
        'meanPublishMicros':
            _asyncBatches == 0 ? 0 : _totalPublishMicros ~/ _asyncBatches,
        'maxPublishMicros': _maxPublishMicros,
      };

  @override
  bool isPending(int pc, int tag) {
    if (_forceSync) return false;
    if (_queue.length >= _maxQueuedBlocks) return true;
    if (_pending.isEmpty) return false;
    final key = jitKey(pc, tag);
    if (_pending.containsKey(key) || _pendingAddrs.containsKey(key)) {
      return true;
    }
    return _pendingAddrs.containsKey(jitKey(pc & ~3, tag)) ||
        _pendingAddrs.containsKey(jitKey((pc & addrMask) & ~3, tag));
  }

  void _trackPending(int key, int gen, IrBlock block) {
    final base = block.pc & ~3;
    final words = block.guards.isEmpty ? 1 : block.guards.length;
    final addrs = <int>[
      for (var i = 0; i < words; i++)
        jitKey((base + i * 4) & 0xffffffff, block.tag),
      for (final g in block.guards) jitKey((g.addr & addrMask) & ~3, block.tag),
    ];
    _pending[key] = (gen, addrs);
    for (final a in addrs) {
      _pendingAddrs[a] = (_pendingAddrs[a] ?? 0) + 1;
    }
  }

  void _untrackPending(int key) {
    final entry = _pending.remove(key);
    if (entry == null) return;
    for (final a in entry.$2) {
      final left = (_pendingAddrs[a] ?? 1) - 1;
      if (left <= 0) {
        _pendingAddrs.remove(a);
      } else {
        _pendingAddrs[a] = left;
      }
    }
  }

  @override
  bool enqueueInstall(IrBlock block) {
    _checkAlive();
    checkBlock(block);
    final key = jitKey(block.pc, block.tag);
    if (_pending.containsKey(key)) return false;
    // Publish the first few hot blocks synchronously so the earliest loop runs
    // in compiled Wasm without waiting for an event-loop turn.
    if (_blocks.length < _syncWarmupBlocks && _queue.isEmpty && _inFlightBatches == 0) {
      install(block);
      _syncInstalls++;
      return true;
    }
    block = optimizeIrBlock(block);
    _trackPending(key, ++_pendingGen, block);
    _queue.add(block);
    if (_queue.length >= _batchSize) {
      _flushQueue();
    } else if (!_flushScheduled) {
      _flushScheduled = true;
      Future.microtask(_flushQueue);
    }
    return false;
  }

  void _flushQueue() {
    _flushScheduled = false;
    if (_disposed || _queue.isEmpty) return;
    if (_inFlightBatches >= _maxInFlightBatches) return;
    final take = _queue.length <= _batchSize ? _queue.length : _batchSize;
    final batch = _queue.sublist(0, take);
    _queue.removeRange(0, take);
    if (_blocks.length + batch.length >= _maxBlocks ||
        _slotCount + batch.length >= _maxSlots - 3) {
      clear();
      for (final b in batch) {
        _trackPending(jitKey(b.pc, b.tag), ++_pendingGen, b);
      }
    }
    final batchEpoch = _epoch;
    final gens = [
      for (final b in batch) _pending[jitKey(b.pc, b.tag)]?.$1 ?? -1,
    ];
    final batchSlots = [
      for (final b in batch) slotFor(b.pc, b.tag),
    ];
    final bytes =
        WasmBackend.compileBatch(batch, this, localMemory: _localAddress);
    final timer = Stopwatch()..start();
    _inFlightBatches++;
    _asyncBatches++;
    _compileAsync(bytes.toJS).toDart.then((module) {
      timer.stop();
      if (_disposed || _epoch != batchEpoch) return;
      _inFlightBatches--;
      final us = timer.elapsedMicroseconds;
      _totalPublishMicros += us;
      if (us > _maxPublishMicros) _maxPublishMicros = us;
      final exports = _Instance(module, _imports).exports;
      for (var i = 0; i < batch.length; i++) {
        final block = batch[i];
        final key = jitKey(block.pc, block.tag);
        if (_pending[key]?.$1 != gens[i]) {
          _asyncDiscarded++;
          _asyncDiscardGen++;
          continue;
        }
        _untrackPending(key);
        if (block.guards.any((g) {
          final current = mappedWord(g.addr, endian: g.endian);
          return current != null && current != g.value;
        })) {
          _asyncDiscarded++;
          _asyncDiscardGuard++;
          if (!_forceSync &&
              _asyncDiscardGuard >= 16 &&
              _asyncDiscardGuard * 2 >= _asyncPublished) {
            _forceSync = true;
            for (final q in _queue) {
              _untrackPending(jitKey(q.pc, q.tag));
            }
            _queue.clear();
          }
          continue;
        }
        final function = exports['r$i'] as JSFunction;
        if (block.guards.isEmpty) {
          _guarded.remove(key);
        } else {
          _guarded[key] = (function, block.guards);
        }
        _publish(block.pc, block.tag, batchSlots[i], function);
        _asyncPublished++;
      }
      if (_queue.isNotEmpty) _flushQueue();
    }, onError: (_) {
      timer.stop();
      if (_disposed || _epoch != batchEpoch) return;
      _inFlightBatches--;
      for (var i = 0; i < batch.length; i++) {
        final key = jitKey(batch[i].pc, batch[i].tag);
        if (_pending[key]?.$1 == gens[i]) _untrackPending(key);
      }
      if (_queue.isNotEmpty) _flushQueue();
    });
  }

  @override
  bool get vectors => _simd;

  @override
  Uint8List alloc(int size) {
    final offset = _allocate(size);
    final bytes = _buffer.asUint8List(offset, size);
    _hostOffsets[bytes] = offset;
    return bytes;
  }

  @override
  void shareBuffer(JitRuntime owner, Uint8List buffer) {
    _checkAlive();
    if (owner is! _WasmRuntime || !owner._hostOffsets.containsKey(buffer)) {
      throw ArgumentError('buffer must belong to a live Wasm runtime');
    }
    owner._checkAlive();
    _hostOffsets[buffer] = owner._hostOffsets[buffer]!;
  }

  @override
  void setPage(bool write, int page, (Uint8List, int)? host) {
    _checkAlive();
    final pointer = host == null ? 0 : _hostOffsets[host.$1]! + host.$2;
    super.setPage(write, page, host);
    (write ? _writes : _reads)[page] = pointer;
  }

  final _translationOffsets = <int>[];
  final _translationWords = <Uint32List>[];

  @override
  void createTranslationTable(int table) {
    _checkAlive();
    final slots = translationTables[table].slots;
    final offset = _allocate(slots * 8);
    _translationOffsets.add(offset);
    _translationWords.add(_buffer.asUint32List(offset, slots * 2));
  }

  @override
  void writeTranslationSlot(
    int table,
    int slot,
    int key,
    (Uint8List, int)? host,
  ) {
    final words = _translationWords[table];
    words[slot * 2] = key;
    words[slot * 2 + 1] = host == null ? 0 : _hostOffsets[host.$1]! + host.$2;
  }

  @override
  JitTranslationTable translationTable(int id) => translationTables[id];

  @override
  int translationAddress(int id) => _translationOffsets[id];

  @override
  int addHelper(JitHelper helper) {
    _checkAlive();
    final fn = ((int a, int b, int c) =>
        helper(a.toUnsigned(32), b.toUnsigned(32), c.toUnsigned(32))
            .toSigned(32)).toJS;
    _helpers.add(fn);
    _env['f${_helpers.length + 1}'] = fn;
    if (_profileFn case final profile?) {
      _env['f${_helpers.length + 2}'] = profile;
    }
    return _helpers.length - 1;
  }

  (int, int)? get _localAddress {
    final bytes = localMemory;
    return bytes == null ? null : (_hostOffsets[bytes]!, bytes.length - 1);
  }

  @override
  int addFunction(IrBlock function, JitHelper fallback) {
    _checkAlive();
    checkBlock(function);
    final bytes =
        WasmBackend.compile(optimizeIrBlock(function), this,
            function: true, localMemory: _localAddress);
    // Another Wasm function as an import is called directly, without
    // leaving Wasm as a host helper does.
    final fn = _instantiate(bytes);
    _helpers.add(fn);
    _env['f${_helpers.length + 1}'] = fn;
    if (_profileFn case final profile?) {
      _env['f${_helpers.length + 2}'] = profile;
    }
    return _helpers.length - 1;
  }

  @override
  int slotFor(int pc, int tag) {
    final key = jitKey(pc, tag);
    final existing = _keys.get(key);
    if (existing != IntMap.absent) return existing;
    if (_slotCount >= _maxSlots) {
      throw StateError('Wasm JIT link slots exhausted');
    }
    final slot = _slotCount++;
    if (slot >= _table.length) _table.grow((slot + 1 - _table.length));
    _keys.put(key, slot);
    return slot;
  }

  @override
  bool contains(int pc, int tag) => _blocks.get(jitKey(pc, tag)) != IntMap.absent;

  @override
  int installBlock(IrBlock block) {
    _checkAlive();
    checkBlock(block);
    block = optimizeIrBlock(block);
    if (_blocks.length >= _maxBlocks || _slotCount >= _maxSlots - 3) clear();
    final slot = slotFor(block.pc, block.tag);
    final bytes = WasmBackend.compile(block, this, localMemory: _localAddress);
    final function = _instantiate(bytes);
    final key = jitKey(block.pc, block.tag);
    _untrackPending(key);
    if (block.guards.isEmpty) {
      _guarded.remove(key);
    } else {
      _guarded[key] = (function, block.guards);
    }
    _publish(block.pc, block.tag, slot, function);
    return bytes.length;
  }

  void _writeDyn(int pc, int tag, int slot) {
    final d = WasmBackend.dynIndex(pc, tag) * 3;
    if (_dynWords[d] != pc || _dynWords[d + 1] != tag) {
      final prevSlot = _dynWords[d + 2];
      if (prevSlot != 0) {
        _dynWords[d + 3] = _dynWords[d];
        _dynWords[d + 4] = _dynWords[d + 1];
        _dynWords[d + 5] = prevSlot;
      }
      _dynWords[d] = pc;
      _dynWords[d + 1] = tag;
    }
    _dynWords[d + 2] = slot;
  }

  void _writeLookup(int pc, int tag, int slot) {
    final base = WasmBackend.lookupIndex(pc, tag);
    var empty = -1;
    for (var p = 0; p < WasmBackend.lookupProbes; p++) {
      final off = ((base + p) & WasmBackend.lookupMask) * 3;
      final existing = _lookupWords[off + 2];
      if (existing != 0 && _lookupWords[off] == pc && _lookupWords[off + 1] == tag) {
        _lookupWords[off + 2] = slot;
        return;
      }
      if (existing == 0 && empty < 0) empty = off;
    }
    final dst = empty >= 0 ? empty : base * 3;
    _lookupWords[dst] = pc;
    _lookupWords[dst + 1] = tag;
    _lookupWords[dst + 2] = slot;
  }

  void _clearLookup(int pc, int tag) {
    final base = WasmBackend.lookupIndex(pc, tag);
    for (var p = 0; p < WasmBackend.lookupProbes; p++) {
      final off = ((base + p) & WasmBackend.lookupMask) * 3;
      if (_lookupWords[off + 2] != 0 &&
          _lookupWords[off] == pc &&
          _lookupWords[off + 1] == tag) {
        _lookupWords[off + 2] = 0;
        return;
      }
    }
  }

  void _publish(int pc, int tag, int slot, JSFunction function) {
    _table.set(slot, function);
    _slotWords[slot] = slot;
    _blocks.put(jitKey(pc, tag), slot);
    _writeDyn(pc, tag, slot);
    _writeLookup(pc, tag, slot);
  }

  @override
  bool restore(int pc, int tag) {
    if (_retired.isEmpty) return false;
    final key = jitKey(pc, tag);
    final versions = _retired[key];
    if (versions == null || _blocks.get(key) != IntMap.absent) return false;
    for (var i = versions.length - 1; i >= 0; i--) {
      final version = versions[i];
      final (function, guards) = version;
      if (guards.any((g) => mappedWord(g.addr, endian: g.endian) != g.value)) {
        continue;
      }
      if (_blocks.length >= _maxBlocks || _slotCount >= _maxSlots - 3) {
        return false;
      }
      versions.removeAt(i);
      _guarded[key] = version;
      _publish(pc, tag, slotFor(pc, tag), function);
      compilationStats?.restores++;
      return true;
    }
    return false;
  }

  @override
  void invalidate(int pc, int tag, {bool retain = false}) {
    _checkAlive();
    _invalidations++;
    final key = jitKey(pc, tag);
    if (!retain) _retired.remove(key);
    if (_pending.containsKey(key)) {
      // a block queued again must not take this one's place in the batch
      _queue.removeWhere((b) => jitKey(b.pc, b.tag) == key);
      _untrackPending(key);
    }
    final slot = _blocks.get(key);
    if (slot == IntMap.absent) return;
    _blocks.remove(key);
    final version = _guarded.remove(key);
    if (retain && version != null) {
      final versions = _retired[key] ??= [];
      if (versions.length == _retiredVersions) versions.removeAt(0);
      versions.add(version);
    }
    compilationStats?.recordInvalidation(pc, tag);
    _slotWords[slot] = 0;
    _table.set(slot, null);
    final d = WasmBackend.dynIndex(pc, tag) * 3;
    if (_dynWords[d] == pc && _dynWords[d + 1] == tag) _dynWords[d + 2] = 0;
    if (_dynWords[d + 3] == pc && _dynWords[d + 4] == tag) {
      _dynWords[d + 5] = 0;
    }
    _clearLookup(pc, tag);
  }

  @override
  int tryRun(int pc, int tag) {
    final slot = _blocks.get(jitKey(pc, tag));
    if (slot == IntMap.absent) return -1;
    _checkAlive();
    return _runSlot(pc, slot);
  }

  @override
  int run(int pc, int tag) {
    _checkAlive();
    final slot = _blocks.get(jitKey(pc, tag));
    if (slot == IntMap.absent) {
      _ctx[JitCtx.exitPc] = pc;
      _ctx[JitCtx.exitTag] = tag;
      return _ctx[JitCtx.exitReason] = JitReason.miss;
    }
    return _runSlot(pc, slot);
  }

  int _runSlot(int pc, int slot) {
    nativeEntries++;
    if (_profileFn == null && onNativeExit == null) {
      var target = slot;
      var retries = 0;
      while (true) {
        final before = _ctx[JitCtx.budget].toSigned(32);
        final reason = _dispatcher.run(target);
        if (reason != JitReason.miss) return reason;
        final next = _refreshExitTarget();
        final after = _ctx[JitCtx.budget].toSigned(32);
        if (next == null ||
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
    return enterCompiled(
        pc,
        () => _dispatcher.run(slot),
        _refreshExitTarget,
        profiled: _profileFn != null);
  }

  // A cold installation may evict a hot indirect target from its 2-way set.
  // A miss to an installed block refreshes it without compilation.
  int? _refreshExitTarget() {
    final pc = exitPc, tag = exitTag;
    final target = _blocks.get(jitKey(pc, tag));
    if (target == IntMap.absent) return null;
    _writeDyn(pc, tag, target);
    _writeLookup(pc, tag, target);
    return target;
  }

  @override
  void clear() {
    _checkAlive();
    _epoch++;
    _inFlightBatches = 0;
    _pending.clear();
    _pendingAddrs.clear();
    _queue.clear();
    compilationStats?.recordCacheClear(_blocks.length);
    for (var slot = 1; slot < _slotCount; slot++) {
      if (_slotWords[slot] != 0) _table.set(slot, null);
    }
    _blocks.clear();
    _guarded.clear();
    _retired.clear();
    _keys.clear();
    _slotWords.toJS.callMethod<JSAny?>(
        'fill'.toJS, 0.toJS, 0.toJS, _slotCount.toJS);
    _dynWords.toJS.callMethod<JSAny?>('fill'.toJS, 0.toJS);
    _lookupWords.toJS.callMethod<JSAny?>('fill'.toJS, 0.toJS);
    _slotCount = 1;
  }

  @override
  void dispose() {
    if (_disposed) return;
    clear();
    _helpers.clear();
    _hostOffsets.clear();
    _finalizer.detach(this);
    _liveRuntimes.remove(this);
    for (final (offset, size) in _allocations) {
      _linear.release(offset, size);
    }
    _allocations.clear();
    _disposed = true;
  }

  /// Marks this runtime disposed without returning its allocations; the
  /// pool reset that retires it reclaims every allocation at once.
  void _retire() {
    _disposed = true;
    _epoch++;
    _inFlightBatches = 0;
    _pending.clear();
    _pendingAddrs.clear();
    _queue.clear();
    _finalizer.detach(this);
    _allocations.clear();
    _hostOffsets.clear();
    _helpers.clear();
  }

  void _checkAlive() {
    if (_disposed) throw StateError('JIT runtime is disposed');
  }
}
