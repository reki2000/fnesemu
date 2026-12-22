@TestOn('browser || node')
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:mp_jit_recompiler/src/wasm/module_bytes_web.dart';
import 'package:test/test.dart';

void main() {
  late JitRuntime rt;
  setUp(() {
    expect(JitRuntime.nativeSupported, isTrue,
        reason: 'Web tests must exercise compiled Wasm, not skip the backend');
    rt = JitRuntime.native(
        ctxWords: 32,
        addrMask: 0x1fffffff,
        read: (_, __) => 0,
        write: (_, __, ___) {})!;
  });
  tearDown(() => rt.dispose());

  test('assembled modules cross the JS boundary without cloning', () {
    final builder = moduleBytes()
      ..addAll(List.generate(1025, (i) => i & 255));
    final bytes = finishModuleBytes(builder);
    final js = bytes.toJS;
    js.toDart[1000] = 17;
    expect(bytes[1000], 17);
    expect(js.toDart.length, 1025);
  });

  test('Dart buffer views remain shared after allocations and cache clears',
      () {
    final ram = rt.alloc(4096);
    expect(ram.offsetInBytes, greaterThan(0));
    rt.mapPages(0x1000, ram.length, ram);
    final words = Uint32List.sublistView(ram);
    words[0] = 0x89abcdef;
    final b = IrBuilder(0x100);
    b.ctxStore(8, b.load(4, b.c32(0x1000)));
    b.store(4, b.c32(0x1004), b.ctxLoad(9));
    final block =
        b.finish(const IrExitTerm(IrExit(JitReason.user, 0x104)), cost: 1);
    for (int i = 0; i < 3; i++) {
      rt.alloc(1024 * 1024);
      rt.clear();
      expect(rt.contains(0x100, 0), isFalse);
      rt.install(block);
      expect(rt.contains(0x100, 0), isTrue);
      rt.ctx[9] = 0xfedcba98;
      rt.ctx[JitCtx.budget] = 100;
      expect(rt.run(0x100, 0), JitReason.user);
      expect(rt.ctx[8], 0x89abcdef);
      expect(words[1], 0xfedcba98);
    }
    expect(() => rt.alloc(64 << 20), throwsStateError);
    expect(words[1], 0xfedcba98);
  });

  test('a function computes in Wasm instead of its fallback', () {
    final f = IrBuilder(0);
    final x = f.sext32(f.ctxLoad(8));
    f.ctxStore(9, f.trunc32(f.shrS(f.mul(x, x), f.c32(4))));
    f.ctxStore(10, f.add(f.ctxLoad(10), f.c32(1)));
    var fallbacks = 0;
    final id = rt.addFunction(
        f.finish(const IrExitTerm(IrExit(0, 0)), cost: 0), (_, __, ___) {
      fallbacks++;
      return 0;
    });
    final b = IrBuilder(0x100);
    b.call(id);
    b.call(id);
    rt.install(
        b.finish(const IrExitTerm(IrExit(JitReason.user, 0x104)), cost: 1));
    rt.ctx[8] = 0xfffff000;
    rt.ctx[10] = 5;
    rt.ctx[JitCtx.budget] = 100;
    expect(rt.run(0x100, 0), JitReason.user);
    expect(rt.ctx[9], 0x100000);
    expect(rt.ctx[10], 7);
    expect(rt.exitPc, 0x104);
    expect(fallbacks, 0);
  });

  test('allocation and cache zeroing preserve neighbouring guest memory', () {
    final first = rt.alloc(4096);
    first.fillRange(0, first.length, 0xa5);
    final second = rt.alloc(4096);
    expect(second, everyElement(0));
    second.fillRange(0, second.length, 0x5a);
    rt.ctx[8] = 0x12345678;
    final b = IrBuilder(0x100);
    rt.install(b.finish(const IrJump(0x104), cost: 1));
    rt.clear();
    expect(first, everyElement(0xa5));
    expect(second, everyElement(0x5a));
    expect(rt.ctx[8], 0x12345678);
    expect(rt.alloc(1), [0]);
    expect(first, everyElement(0xa5));
    expect(second, everyElement(0x5a));
  });

  test('table growth preserves static links and helpers preserve unsigned bits',
      () {
    final helper = rt.addHelper((a, b, c) {
      expect([a, b, c], [0xffffffff, 0x80000000, 0x12345678]);
      return 0x89abcdef;
    });
    for (int i = 0; i < 300; i++) {
      final b = IrBuilder(0x1000 + 4 * i);
      b.ctxStore(8, b.add(b.ctxLoad(8), b.c32(1)));
      if (i == 299) {
        b.ctxStore(
            9, b.call(helper, b.c32(-1), b.c32(0x80000000), b.c32(0x12345678)));
      }
      rt.install(b.finish(
          i == 299
              ? const IrExitTerm(IrExit(JitReason.user, 0x2000))
              : IrJump(0x1000 + 4 * (i + 1)),
          cost: 1));
    }
    rt.ctx[JitCtx.budget] = 1000;
    expect(rt.run(0x1000, 0), JitReason.user);
    expect(rt.ctx[8], 300);
    expect(rt.ctx[9], 0x89abcdef);
  });

  test('long guest loops use constant host stack space', () {
    final b = IrBuilder(0x100);
    b.ctxStore(8, b.add(b.ctxLoad(8), b.c32(1)));
    rt.install(b.finish(const IrJump(0x100), cost: 1));
    rt.ctx[JitCtx.budget] = 1000000;
    expect(rt.run(0x100, 0), JitReason.budget);
    expect(rt.ctx[8], 1000000);
  });

  test('cache eviction drops old links and permits recompilation', () {
    // Four blocks more than the 32768 that the cache keeps.
    const count = 32768 + 4;
    for (int i = 0; i < count; i++) {
      final b = IrBuilder(0x1000 + 4 * i);
      rt.install(b.finish(IrExitTerm(IrExit(JitReason.user, 0x1000 + 4 * i)),
          cost: 1));
    }
    expect(rt.contains(0x1000, 0), isFalse);
    rt.ctx[JitCtx.budget] = 100;
    expect(rt.run(0x1000 + 4 * (count - 1), 0), JitReason.user);
    expect(rt.run(0x1000, 0), JitReason.miss);
    rt.clear();
    final b = IrBuilder(0x1000);
    rt.install(
        b.finish(const IrExitTerm(IrExit(JitReason.user, 0x1004)), cost: 1));
    expect(rt.run(0x1000, 0), JitReason.user);
  });

  test('disposed runtimes return their shared linear memory', () {
    // Each runtime takes more than a fifth of the fixed linear memory.
    for (int i = 0; i < 12; i++) {
      final other = JitRuntime.native(
        ctxWords: 32,
        addrMask: 0x1fffffff,
        read: (_, __) => 0,
        write: (_, __, ___) {},
      )!;
      final ram = other.alloc(12 << 20);
      expect(ram.every((b) => b == 0), isTrue);
      ram.fillRange(0, ram.length, 0xff);
      other.dispose();
    }
  });

  test('batched async compilation via JitDriver publishes chained blocks',
      () async {
    expect(rt.supportsAsyncInstall, isTrue);
    var translations = 0;
    final driver = JitDriver(
      rt,
      threshold: 2,
      codeWord: (_) => 1,
      translate: (pc, tag) {
        translations++;
        final b = IrBuilder(pc, tag: tag);
        b.ctxStore(8, b.add(b.ctxLoad(8), b.c32(1)));
        return b.finish(
          pc < 0x1040
              ? IrJump(pc + 4)
              : const IrExitTerm(IrExit(JitReason.user, 0x2000)),
          cost: 1,
        );
      },
    );
    // Warm up 17 blocks across threshold: the first 8 publish synchronously
    // for zero-latency cold start, and the rest queue asynchronously in batches
    // without re-translating while pending.
    for (var i = 0; i < 17; i++) {
      final pc = 0x1000 + 4 * i;
      expect(driver.runBudgeted(pc, 0, 10), JitReason.miss);
      expect(driver.runBudgeted(pc, 0, 10), JitReason.miss);
      if (i < 8) {
        expect(rt.contains(pc, 0), isTrue);
        expect(rt.isPending(pc, 0), isFalse);
      } else {
        expect(rt.isPending(pc, 0), isTrue);
        expect(driver.runBudgeted(pc, 0, 10), JitReason.miss);
      }
    }
    expect(translations, 17);
    // Wait for the microtask-flushed WebAssembly.compile promises to publish.
    for (var i = 0; i < 50 && !rt.contains(0x1040, 0); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(rt.contains(0x1000, 0), isTrue);
    expect(rt.contains(0x1040, 0), isTrue);
    expect(rt.isPending(0x1040, 0), isFalse);
    rt.ctx[8] = 0;
    expect(driver.runBudgeted(0x1000, 0, 100), JitReason.user);
    expect(rt.ctx[8], 17);
    expect(rt.exitPc, 0x2000);
    final stats = driver.stats();
    expect(stats['installedBlocks'], 17);
    expect(stats['syncInstalls'], 8);
    expect(stats['asyncPublished'], 9);
    expect(stats['asyncBatches'], greaterThanOrEqualTo(1));
  });

  test('pending blocks suppress overlapping mid-block translations', () async {
    // Fill the synchronous warmup quota first so subsequent installs are async.
    for (var i = 0; i < 8; i++) {
      final w = IrBuilder(0x3000 + 4 * i);
      rt.install(w.finish(
          IrExitTerm(IrExit(JitReason.user, 0x3004 + 4 * i)),
          cost: 1));
    }
    final ram = rt.alloc(4096);
    rt.mapPages(0x2000, ram.length, ram);
    final words = Uint32List.sublistView(ram);
    words[0] = 0x12345678;
    words[1] = 0x12345678;
    words[2] = 0x12345678;
    var translations = 0;
    final driver = JitDriver(
      rt,
      threshold: 2,
      codeWord: (_) => 0x12345678,
      translate: (pc, tag) {
        translations++;
        final b = IrBuilder(pc, tag: tag)
          ..guard(pc, 0x12345678)
          ..guard(pc + 4, 0x12345678)
          ..guard(pc + 8, 0x12345678);
        return b.finish(IrExitTerm(IrExit(JitReason.user, pc + 12)), cost: 3);
      },
    );
    expect(driver.runBudgeted(0x2000, 0, 10), JitReason.miss);
    expect(driver.runBudgeted(0x2000, 0, 10), JitReason.miss);
    expect(translations, 1);
    expect(rt.isPending(0x2000, 0), isTrue);
    expect(rt.isPending(0x2004, 0), isTrue);
    expect(rt.isPending(0x2006, 0), isTrue);
    expect(rt.isPending(0x2008, 0), isTrue);
    expect(rt.isPending(0x200c, 0), isFalse);
    // Stepping through mid-block PCs while 0x2000 compiles must not trigger
    // overlapping translations.
    for (var i = 0; i < 5; i++) {
      expect(driver.runBudgeted(0x2004, 0, 10), JitReason.miss);
      expect(driver.runBudgeted(0x2006, 0, 10), JitReason.miss);
      expect(driver.runBudgeted(0x2008, 0, 10), JitReason.miss);
    }
    expect(translations, 1);
    for (var i = 0; i < 50 && !rt.contains(0x2000, 0); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(rt.contains(0x2000, 0), isTrue);
    expect(rt.isPending(0x2004, 0), isFalse);
  });

  test('invalidate and clear discard in-flight async batches safely', () async {
    // Fill the synchronous warmup quota first so subsequent installs are async.
    for (var i = 0; i < 8; i++) {
      final w = IrBuilder(0x3000 + 4 * i);
      rt.install(w.finish(
          IrExitTerm(IrExit(JitReason.user, 0x3004 + 4 * i)),
          cost: 1));
    }
    final ram = rt.alloc(4096);
    rt.mapPages(0x1000, ram.length, ram);
    final words = Uint32List.sublistView(ram);
    words[0] = 0x11111111;
    words[1] = 0x22222222;
    words[2] = 0x44444444;

    final b0 = IrBuilder(0x1000)..guard(0x1000, 0x11111111);
    final b1 = IrBuilder(0x1004)..guard(0x1004, 0x22222222);
    final b2 = IrBuilder(0x1008)..guard(0x1008, 0x44444444);
    expect(
        rt.enqueueInstall(b0.finish(
            const IrExitTerm(IrExit(JitReason.user, 0x1004)),
            cost: 1)),
        isFalse);
    expect(
        rt.enqueueInstall(b1.finish(
            const IrExitTerm(IrExit(JitReason.user, 0x1008)),
            cost: 1)),
        isFalse);
    expect(
        rt.enqueueInstall(b2.finish(
            const IrExitTerm(IrExit(JitReason.user, 0x100c)),
            cost: 1)),
        isFalse);
    // Invalidate b0 and mutate b1's guarded memory before the batch resolves;
    // b2 in the same batch must still publish.
    rt.invalidate(0x1000, 0);
    words[1] = 0x33333333;
    for (var i = 0; i < 50 && rt.isPending(0x1008, 0); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(rt.contains(0x1000, 0), isFalse);
    expect(rt.contains(0x1004, 0), isFalse);
    expect(rt.contains(0x1008, 0), isTrue);

    // Enqueue a batch and clear() before it resolves.
    final b3 = IrBuilder(0x1010);
    expect(
        rt.enqueueInstall(b3.finish(
            const IrExitTerm(IrExit(JitReason.user, 0x1014)),
            cost: 1)),
        isFalse);
    rt.clear();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(rt.contains(0x1010, 0), isFalse);
  });

  test('a block queued again replaces the one that was invalidated', () async {
    for (var i = 0; i < 8; i++) {
      final w = IrBuilder(0x3000 + 4 * i);
      rt.install(w.finish(
          IrExitTerm(IrExit(JitReason.user, 0x3004 + 4 * i)),
          cost: 1));
    }
    // the same key before and after the invalidation, in one batch
    rt.enqueueInstall(IrBuilder(0x1000).finish(
        const IrExitTerm(IrExit(JitReason.user, 0x2000)),
        cost: 1));
    rt.invalidate(0x1000, 0);
    rt.enqueueInstall(IrBuilder(0x1000).finish(
        const IrExitTerm(IrExit(JitReason.user, 0x2004)),
        cost: 1));
    for (var i = 0; i < 50 && rt.isPending(0x1000, 0); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    rt.ctx[JitCtx.budget] = 10;
    expect(rt.run(0x1000, 0), JitReason.user);
    expect(rt.exitPc, 0x2004);
  });

  test('virtual PC pending suppression and unmapped guard publish work',
      () async {
    for (var i = 0; i < 8; i++) {
      final w = IrBuilder(0x3000 + 4 * i);
      rt.install(w.finish(
          IrExitTerm(IrExit(JitReason.user, 0x3004 + 4 * i)),
          cost: 1));
    }
    // Block at virtual PC 0x00401000 with guards at unmapped physical address
    // 0x0c010000..0x0c010008 (mappedWord returns null for unmapped code pages).
    final b = IrBuilder(0x00401000)
      ..guard(0x0c010000, 0xaaaaaaaa)
      ..guard(0x0c010004, 0xbbbbbbbb)
      ..guard(0x0c010008, 0xcccccccc);
    expect(
        rt.enqueueInstall(b.finish(
            const IrExitTerm(IrExit(JitReason.user, 0x0040100c)),
            cost: 3)),
        isFalse);
    expect(rt.isPending(0x00401004, 0), isTrue);
    expect(rt.isPending(0x00401006, 0), isTrue);
    expect(rt.isPending(0x00401008, 0), isTrue);
    expect(rt.isPending(0x0040100c, 0), isFalse);
    for (var i = 0; i < 50 && !rt.contains(0x00401000, 0); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(rt.contains(0x00401000, 0), isTrue);
    expect(rt.asyncCompileStats!['asyncDiscarded'], 0);
  });

  test('repeated async guard discards switch the runtime to sync fallback',
      () async {
    for (var i = 0; i < 8; i++) {
      final w = IrBuilder(0x3000 + 4 * i);
      rt.install(w.finish(
          IrExitTerm(IrExit(JitReason.user, 0x3004 + 4 * i)),
          cost: 1));
    }
    final ram = rt.alloc(4096);
    rt.mapPages(0x1000, ram.length, ram);
    final words = Uint32List.sublistView(ram);
    for (var i = 0; i < 20; i++) {
      words[i] = 0x11111111;
      final b = IrBuilder(0x1000 + 4 * i)..guard(0x1000 + 4 * i, 0x11111111);
      expect(
          rt.enqueueInstall(b.finish(
              IrExitTerm(IrExit(JitReason.user, 0x1004 + 4 * i)),
              cost: 1)),
          isFalse);
      words[i] = 0x22222222;
    }
    for (var i = 0; i < 50 && rt.supportsAsyncInstall; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(rt.supportsAsyncInstall, isFalse);
    expect(rt.asyncCompileStats!['forceSync'], 1);
  });

  test('prepareEntry handles async enqueue, pending suppression, and publish',
      () async {
    // Exhaust the 8-block sync warmup quota.
    for (var i = 0; i < 8; i++) {
      final w = IrBuilder(0x3000 + 4 * i);
      rt.install(w.finish(
          IrExitTerm(IrExit(JitReason.user, 0x3004 + 4 * i)),
          cost: 1));
    }
    var translates = 0;
    final driver = JitDriver(
      rt,
      threshold: 2,
      codeWord: (_) => 0x12345678,
      translate: (pc, tag) {
        translates++;
        final b = IrBuilder(pc);
        return b.finish(IrExitTerm(IrExit(JitReason.user, pc + 4)), cost: 7);
      },
    );
    // Run a warmup block first so lastClocks > 0 and ctx exitPc is populated.
    expect(driver.runBudgeted(0x3000, 0, 10), JitReason.user);
    expect(driver.lastClocks, 1);
    expect(driver.executedClocks, 1);
    expect(rt.exitPc, 0x3004);

    // Below threshold: false, lastClocks cleared, ctx and executedClocks untouched.
    expect(driver.prepareEntry(0x5000, 0), isFalse);
    expect(translates, 0);
    expect(driver.lastClocks, 0);
    expect(driver.executedClocks, 1);
    expect(rt.exitPc, 0x3004);

    // Hits threshold: enqueues async batch and returns false without touching ctx.
    expect(driver.prepareEntry(0x5000, 0), isFalse);
    expect(translates, 1);
    expect(rt.isPending(0x5000, 0), isTrue);
    expect(driver.lastClocks, 0);
    expect(driver.executedClocks, 1);
    expect(rt.exitPc, 0x3004);

    // While pending: returns false without duplicate translation.
    expect(driver.prepareEntry(0x5000, 0), isFalse);
    expect(driver.prepareEntry(0x5000, 0), isFalse);
    expect(translates, 1);
    expect(driver.lastClocks, 0);
    expect(rt.exitPc, 0x3004);

    // Once published, prepareEntry returns true and runBudgeted executes it.
    for (var i = 0; i < 50 && !rt.contains(0x5000, 0); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(driver.prepareEntry(0x5000, 0), isTrue);
    expect(driver.runBudgeted(0x5000, 0, 20), JitReason.user);
    expect(driver.lastClocks, 7);
    expect(driver.executedClocks, 8);
    expect(rt.exitPc, 0x5004);
  });
}
