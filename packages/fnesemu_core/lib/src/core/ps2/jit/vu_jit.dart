import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../../util/jit_adapter.dart';
import '../vu.dart';
import 'vu_context.dart';
import 'vu_translator.dart';

/// [VuTranslator] blocks run VU1 or VU0 micro programs at pair boundaries;
/// unsupported pairs use the interpreter. Data, micro memory at [microBase],
/// registers and readiness cycles are shared, while pipeline state is copied
/// around each run.
///
/// [Vu.writeMicro] changes code outside compiled runs, where guards detect
/// new programs. Hashes of micro memory select tags so replaced programs can
/// reuse their blocks. VU0 uses the EE context for macros, so its VF, VI and
/// accumulator registers are copied into this context and back around runs.
final class VuJit extends JitAdapter implements VuCompiler {
  static const microBase = 0x8000;
  final int _index, _pairs, _dataQuads;

  final Uint8List microBytes, dataBytes;
  late final Uint32List micro =
      Uint32List.view(microBytes.buffer, microBytes.offsetInBytes, _pairs * 2);
  late final Uint32List data = Uint32List.view(
      dataBytes.buffer, dataBytes.offsetInBytes, _dataQuads * 4);
  late final Uint32List vf =
      Uint32List.view(rt.ctx.buffer, rt.ctx.offsetInBytes + VuCtx.vf * 4, 128);
  late final Uint32List acc =
      Uint32List.view(rt.ctx.buffer, rt.ctx.offsetInBytes + VuCtx.acc * 4, 4);
  late final Uint16List vi =
      Uint16List.view(rt.ctx.buffer, rt.ctx.offsetInBytes + VuCtx.vi * 4, 16);
  late final Int64List ready = Int64List.view(
      rt.ctx.buffer, rt.ctx.offsetInBytes + VuCtx.ready * 4, 128);

  Vu? _vu;

  /// the addresses of the kick, top and itop helpers of a native machine that
  /// runs the code
  List<int>? nativeHelpers;

  int _helper(int which, JitHelper f) {
    final native = nativeHelpers;
    return native == null
        ? rt.addHelper(f)
        : rt.addNativeHelper(native[which]);
  }

  late final _translator = VuTranslator(
      pairCount: _pairs,
      dataQuads: _dataQuads,
      microBase: microBase,
      fetch: (word) => micro[word],
      kickHelper: _helper(0, (a, b, c) {
        _vu!.onXgkick?.call(a);
        return 0;
      }),
      topHelper: _helper(1, (a, b, c) => _vu!.top()),
      itopHelper: _helper(2, (a, b, c) => _vu!.itop()),
      traceStaticBranches: _index == 1,
      deferExitStores: _index == 1 && rt.supportsDeferredExitStores,
      vectors: rt.vectors,
      single: rt.singleVectors);
  late final _driver = JitDriver(rt,
      translate: (pc, tag) => _translator.translate(pc, tag: tag),
      codeWord: (pc) => micro[pc * 2] | micro[pc * 2 + 1] << 32,
      threshold: compileThreshold);

  VuJit._(super.rt, super.native, int? threshold, this.microBytes,
      this.dataBytes, this._index, this._pairs, this._dataQuads)
      : super(compileThreshold: threshold);

  @override
  JitDriver get driver => _driver;

  /// The recompiler of VU [index] on this host, or null when it has none.
  /// It does not reset the shared runtime pool, as the EE recompiler did.
  /// With [exact] its results equal those of the interpreter; without it the
  /// runtime may use the faster [JitRuntime.native] `singleVectors`.
  static VuJit? create(
      {int index = 1,
      bool native = true,
      bool exact = false,
      int? compileThreshold}) {
    final pairs = index == 0 ? 512 : 2048;
    final dataQuads = index == 0 ? 256 : 1024;
    if (Endian.host != Endian.little) return null;
    int read(int a, int s) => throw StateError('Unmapped compiled read');
    void write(int a, int s, int v) =>
        throw StateError('Unmapped compiled write');
    final runtime = native
        ? JitRuntime.native(
            ctxWords: VuCtx.words,
            addrMask: 0xffff,
            read: read,
            write: write,
            singleVectors: !exact)
        : JitRuntime.interpreter(
            ctxWords: VuCtx.words, addrMask: 0xffff, read: read, write: write);
    if (runtime == null) return null;
    final Uint8List microBytes, dataBytes;
    try {
      dataBytes = runtime.allocLocalMemory(dataQuads * 16);
      microBytes = runtime.alloc(pairs * 8);
    } on StateError {
      runtime.dispose();
      return null;
    }
    runtime.mapPages(microBase, microBytes.length, microBytes, write: false);
    return VuJit._(runtime, native, compileThreshold, microBytes, dataBytes,
        index, pairs, dataQuads);
  }

  /// a VU1 on the buffers of this recompiler, which runs its programs
  Vu newVu() => _vu =
      Vu(1, micro: micro, data: data, vf: vf, vi: vi, acc: acc, vfReady: ready)
        ..compiler = this;

  /// Runs the programs of [vu], whose memories and ready cycles are the
  /// buffers of this recompiler ([micro], [data] and [ready]) and whose
  /// registers may be elsewhere.
  void attach(Vu vu) {
    _vu = vu..compiler = this;
    _copyRegisters = !identical(vu.vf, vf);
  }

  bool _copyRegisters = false;

  /// the pairs that the last [run] took, for checks
  int lastPairs = 0;

  /// The tags of the latest contents of micro memory by their hashes, the
  /// least recently used first. Contents that come back after they left take
  /// a new tag, as a block depends on more pairs than its guards cover.
  static const _tagLimit = 64;
  final _tags = <int, int>{};
  int _tag = 0, _tagCount = 0;
  bool _changed = true;

  @override
  void codeChanged() => _changed = true;

  /// The tag of the current contents of micro memory. It tells whether they
  /// read the status flag. The EE can read the one of VU0 between programs.
  int _currentTag() {
    if (!_changed) return _tag;
    _changed = false;
    var h = 0;
    var status = _index == 0;
    for (var w = 0; w < micro.length; w += 2) {
      final lo = micro[w], hi = micro[w + 1];
      h = (h * 0x1000193 ^ lo) & 0xffffffffffff;
      h = (h * 0x1000193 ^ hi) & 0xffffffffffff;
      if (VuTranslator.readsStatus(lo, hi)) status = true;
    }
    final tag = _tags.remove(h) ??
        _tagCount++ << 1 | (status ? VuTranslator.statusTag : 0);
    if (_tags.length == _tagLimit) _tags.remove(_tags.keys.first);
    return _tag = _tags[h] = tag;
  }

  @override
  void run(Vu vu, int maxPairs) {
    final ctx = rt.ctx;
    var left = maxPairs;
    lastPairs = 0;
    final tag = _currentTag();
    while (vu.running && left > 0) {
      // A block may take its pairs past the budget, so the last pairs
      // before [maxPairs] are left to the interpreter, which stops at it.
      final budget = left - (VuTranslator.defaultMaxPairs - 1);
      if (budget > 0 &&
          !suspended &&
          vu.atPairBoundary &&
          !_driver.isFallback(vu.pc, tag)) {
        vu.exportPipeline(ctx);
        final copy = _copyRegisters;
        if (copy) {
          vf.setAll(0, vu.vf);
          acc.setAll(0, vu.acc);
          vi.setAll(0, vu.vi);
        }
        final reason = _driver.runBudgeted(vu.pc, tag, budget);
        final spent = _driver.lastClocks;
        if (copy) {
          vu.vf.setAll(0, vf);
          vu.acc.setAll(0, acc);
          vu.vi.setAll(0, vi);
        }
        vu.importPipeline(ctx, rt.exitPc);
        left -= spent;
        lastPairs += spent;
        if (reason == VuTranslator.reasonEnd) {
          vu.running = false;
          return;
        }
        if (spent > 0) continue;
      }
      vu.step();
      left--;
      lastPairs++;
    }
  }
}
