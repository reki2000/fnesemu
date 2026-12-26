import 'dart:typed_data';

import 'code_memory.dart';
import 'int_map.dart';
import 'ir.dart';
import 'runtime.dart';

/// Dispatch, warmup and fallback for a core adapter. A block is translated
/// after [threshold] entries and run by the interpreter until then; one that
/// fails to translate goes to the interpreter until its code word changes.
/// Counters and the fallback cache share [capacity] entries and clear when
/// full. Entry, budget, interrupts and timing stay with the adapter.
final class JitDriver {
  final JitRuntime rt;
  final JitCodeMemory? _codeMemory;

  /// Guest clocks consumed by [runBudgeted], including reference IR execution.
  /// Adapters expose these as compiled clocks only for compiled runtimes.
  int get executedClocks => _executedClocks;
  int _executedClocks = 0;

  /// Guest clocks consumed by the latest [runBudgeted] call.
  int get lastClocks => _lastClocks;
  int _lastClocks = 0;

  /// Translates the block at (pc, tag), or returns null when it cannot.
  final IrBlock? Function(int pc, int tag) translate;

  /// The code word at pc whose change invalidates a fallback decision, or
  /// null when pc cannot hold translatable code.
  final int? Function(int pc) codeWord;

  final int threshold;
  final int capacity;

  /// Retranslates a block whose code guard failed at once instead of
  /// counting it as a new miss.
  final bool recompileInvalid;

  /// Prepare cold entries before entering the runtime, including successors.
  final bool prepareFirst;

  /// Bounds host dispatch retries, independently of the guest clock budget.
  final int? maxDispatches;

  /// Adapter policy for continuing after a runtime return.
  final bool Function(int reason)? continueAfterExit;

  /// Optional diagnostics: every runtime return, and every installed block.
  void Function(int reason, int pc)? onExit;
  void Function(IrBlock block)? onInstall;

  /// Cold-entry observations and lifecycle hooks for adapter-owned profiles.
  void Function(int pc, int tag)? onObserve;
  void Function(int pc, int tag)? onInvalidate;
  void Function()? onClear;

  final _misses = IntMap();
  final _fallbacks = IntMap();
  // Set for every hash of a fallback key, so most lookups skip [_fallbacks].
  final _fallbackHashes = Uint8List(4096);
  static int _hash(int pc, int tag) => ((pc >>> 1) ^ tag) & 4095;

  JitDriver(
    this.rt, {
    required this.translate,
    required this.codeWord,
    JitCodeMemory? codeMemory,
    int? threshold,
    this.capacity = 1 << 16,
    this.recompileInvalid = false,
    this.prepareFirst = false,
    this.maxDispatches,
    this.continueAfterExit,
  }) : threshold = threshold ?? rt.compileThreshold,
       _codeMemory = codeMemory {
    if (codeMemory != null && !identical(codeMemory.rt, rt)) {
      throw ArgumentError('Code memory belongs to a different runtime');
    }
  }

  int _invalidations = 0;

  /// Lightweight runtime/driver diagnostics (including async compile state on Web).
  Map<String, Object?> stats() => {
        'executedClocks': _executedClocks,
        'misses': _misses.length,
        'fallbacks': _fallbacks.length,
        'invalidations': _invalidations,
        'nativeEntries': rt.nativeEntries,
        if (rt.asyncCompileStats case final asyncStats?) ...asyncStats,
      };

  /// Checks whether an executable block is ready at ([pc], [tag]) without
  /// touching [JitRuntime.ctx], advancing observation, restore and compilation
  /// when absent. Returns false with [lastClocks] cleared to 0 when the caller
  /// can skip host-to-ctx synchronization and stay on the interpreter.
  ///
  /// Configurations with [prepareFirst], compilation statistics, exit hooks, or
  /// dispatch limits return true so callers proceed through [runBudgeted].
  bool prepareEntry(int pc, int tag) {
    if (prepareFirst ||
        rt.compilationStats != null ||
        onExit != null ||
        continueAfterExit != null ||
        maxDispatches != null) {
      return true;
    }
    if (rt.contains(pc, tag) || rt.restore(pc, tag)) return true;
    if (_hot(pc, tag) && _compile(pc, tag)) return true;
    _lastClocks = 0;
    return false;
  }

  /// Starts a batch with a fresh budget and stop flag, returning its reason and recording consumed guest clocks in [lastClocks].
  /// The last block may overshoot the budget; the remaining context word is signed even though its storage is unsigned.
  /// Adapter state preparation and synchronization remain outside this method.
  int runBudgeted(int pc, int tag, int budget) {
    rt.ctx[JitCtx.budget] = budget;
    rt.ctx[JitCtx.stop] = 0;
    final reason = run(pc, tag);
    _lastClocks = budget - rt.ctx[JitCtx.budget].toSigned(32);
    _executedClocks += _lastClocks;
    return reason;
  }

  /// Drops compiled code, restores code-page mappings and forgets dispatch profiles and accounting.
  /// Guest registers, memory and helpers stay wired.
  void reset() {
    rt.clear();
    _codeMemory?.reset();
    clear();
    _executedClocks = 0;
    _lastClocks = 0;
  }

  /// Whether (pc, tag) failed to translate with its current code word.
  bool isFallback(int pc, int tag) {
    if (_fallbackHashes[_hash(pc, tag)] == 0) return false;
    final word = _fallbacks.get(jitKey(pc, tag));
    final hit = word != IntMap.absent && word == codeWord(pc);
    if (hit) rt.compilationStats?.fallbackCacheHits++;
    return hit;
  }

  /// Runs compiled code from (pc, tag) and returns the last runtime reason.
  /// A miss means that the block at [JitRuntime.exitPc] is not hot yet or
  /// does not translate.
  int run(int pc, int tag) {
    var reason = JitReason.miss;
    for (
      var dispatch = 0;
      maxDispatches == null || dispatch < maxDispatches!;
      dispatch++
    ) {
      final stats = rt.compilationStats;
      if (prepareFirst && stats == null) {
        reason = rt.tryRun(pc, tag);
        if (reason < 0) {
          rt.ctx[JitCtx.exitPc] = pc;
          rt.ctx[JitCtx.exitTag] = tag;
          if (!_hot(pc, tag) || !_compile(pc, tag)) return JitReason.miss;
          reason = rt.run(pc, tag);
        }
      } else {
        final present = prepareFirst || stats != null
            ? rt.contains(pc, tag)
            : false;
        stats?.recordLookup(present);
        if (prepareFirst && !present) {
          rt.ctx[JitCtx.exitPc] = pc;
          rt.ctx[JitCtx.exitTag] = tag;
          if (!_hot(pc, tag) || !_compile(pc, tag)) return JitReason.miss;
        }
        reason = rt.run(pc, tag);
      }
      pc = rt.exitPc;
      tag = rt.exitTag;
      onExit?.call(reason, pc);
      if (reason == JitReason.invalid) stats?.guardFailures++;
      if (continueAfterExit?.call(reason) == false) return reason;
      if (reason == JitReason.invalid) {
        invalidate(pc, tag, retain: true);
        if (rt.restore(pc, tag) || prepareFirst) continue;
        if (!recompileInvalid && !_hot(pc, tag)) return reason;
      } else if (reason != JitReason.miss) {
        return reason;
      } else if (prepareFirst ||
          rt.contains(pc, tag) ||
          rt.restore(pc, tag)) {
        // An installed target that the dispatch table lacked is already
        // refreshed by the runtime, so run it instead of translating it again.
        continue;
      } else if (!_hot(pc, tag)) {
        return reason;
      }
      if (!_compile(pc, tag)) return reason;
    }
    return reason;
  }

  /// Prepares the block at (pc, tag) for a native host that enters the code
  /// by itself ([JitRuntime.nativeEntry]) and left it with [reason], a miss
  /// or a failed guard. Returns true when the block can run.
  bool resolve(int reason, int pc, int tag) {
    if (reason == JitReason.invalid) {
      invalidate(pc, tag, retain: true);
      if (!rt.restore(pc, tag) && (recompileInvalid || _hot(pc, tag))) {
        _compile(pc, tag);
      }
    } else if (!rt.contains(pc, tag) &&
        !rt.restore(pc, tag) &&
        _hot(pc, tag)) {
      _compile(pc, tag);
    }
    return rt.publish(pc, tag);
  }

  bool _compile(int pc, int tag) {
    if (rt.restore(pc, tag)) return true;
    final stats = rt.compilationStats;
    final block = stats == null
        ? translate(pc, tag)
        : stats.measureTranslation(pc, tag, () => translate(pc, tag));
    if (block == null) {
      final word = codeWord(pc);
      if (word != null) {
        _fallbacks.put(jitKey(pc, tag), word);
        _fallbackHashes[_hash(pc, tag)] = 1;
      }
      return false;
    }
    if (rt.supportsAsyncInstall) {
      final published = rt.enqueueInstall(block);
      onInstall?.call(block);
      return published;
    }
    rt.install(block);
    onInstall?.call(block);
    return true;
  }

  /// Invalidates a block and its observations. [warm] makes its next miss hot.
  /// [retain] lets the runtime keep the code for [JitRuntime.restore], for a
  /// block whose code guard failed.
  void invalidate(int pc, int tag, {bool warm = false, bool retain = false}) {
    _invalidations++;
    rt.invalidate(pc, tag, retain: retain);
    final key = jitKey(pc, tag);
    _misses.remove(key);
    _fallbacks.remove(key);
    if (warm) _misses.put(key, threshold - 1);
    onInvalidate?.call(pc, tag);
  }

  /// Counts a miss of (pc, tag); true once it should be translated.
  bool _hot(int pc, int tag) {
    if (rt.isPending(pc, tag)) return false;
    final key = jitKey(pc, tag);
    final word = codeWord(pc);
    if (word == null) return false;
    if (_fallbackHashes[_hash(pc, tag)] != 0 && _fallbacks.get(key) == word) {
      rt.compilationStats?.fallbackCacheHits++;
      return false;
    }
    if (_misses.length + _fallbacks.length >= capacity) {
      clear();
    }
    onObserve?.call(pc, tag);
    final before = _misses.get(key);
    final seen = (before == IntMap.absent ? 0 : before) + 1;
    if (seen < threshold) {
      _misses.put(key, seen);
      return false;
    }
    _misses.remove(key);
    return true;
  }

  /// Forgets counters and fallbacks, for example after a reset.
  void clear() {
    rt.compilationStats?.dispatchProfileClears++;
    _misses.clear();
    _fallbacks.clear();
    _fallbackHashes.fillRange(0, _fallbackHashes.length, 0);
    onClear?.call();
  }
}
