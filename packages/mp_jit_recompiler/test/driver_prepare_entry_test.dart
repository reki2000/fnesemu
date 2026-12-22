import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:test/test.dart';

IrBlock _makeBlock(int pc, int guardWord, {int cost = 5}) {
  final b = IrBuilder(pc);
  b.guard(pc, guardWord);
  return b.finish(IrExitTerm(IrExit(JitReason.user, pc + 4)), cost: cost);
}

void main() {
  test(
    'prepareEntry skips ctx writes on miss, preserves stale ctx and clears lastClocks',
    () {
      final rt = JitRuntime.native(
        ctxWords: 16,
        addrMask: 0x1fffffff,
        read: (_, __) => 0,
        write: (_, __, ___) {},
      );
      if (rt == null) return;
      addTearDown(rt.dispose);

      final ram = rt.alloc(4096);
      final words = Uint32List.sublistView(ram);
      words[0x100 >> 2] = 0x11111111;
      words[0x200 >> 2] = 0x22222222;
      words[0x300 >> 2] = 0x33333333;
      rt.mapPages(0, ram.length, ram);

      var translates = 0;
      final driver = JitDriver(
        rt,
        threshold: 2,
        codeWord: (pc) => words[(pc & 0xfff) >> 2],
        translate: (pc, tag) {
          translates++;
          if (pc == 0x300) return null;
          return _makeBlock(pc, words[(pc & 0xfff) >> 2], cost: 5);
        },
      );

      // Below threshold: returns false without translating or touching clocks.
      expect(driver.prepareEntry(0x100, 0), isFalse);
      expect(driver.lastClocks, 0);
      expect(driver.executedClocks, 0);
      expect(translates, 0);

      // Second call hits threshold and installs (sync for first blocks on Web and always on VM).
      expect(driver.prepareEntry(0x100, 0), isTrue);
      expect(translates, 1);
      expect(driver.runBudgeted(0x100, 0, 10), JitReason.user);
      expect(driver.lastClocks, 5);
      expect(driver.executedClocks, 5);
      expect(rt.exitPc, 0x104);

      // Cold PC: returns false, clears lastClocks, preserves executedClocks and stale exitPc.
      expect(driver.prepareEntry(0x200, 0), isFalse);
      expect(driver.lastClocks, 0);
      expect(driver.executedClocks, 5);
      expect(rt.exitPc, 0x104);

      // Guarded invalidation + restore via prepareEntry without retranslating.
      driver.invalidate(0x100, 0, retain: true);
      expect(rt.contains(0x100, 0), isFalse);
      expect(driver.prepareEntry(0x100, 0), isTrue);
      expect(rt.contains(0x100, 0), isTrue);
      expect(translates, 1);

      // Refused translation caches fallback and returns false without touching ctx.
      expect(driver.prepareEntry(0x300, 0), isFalse); // seen = 1
      expect(
        driver.prepareEntry(0x300, 0),
        isFalse,
      ); // seen = 2 -> translate null -> fallback
      expect(translates, 2);
      expect(driver.isFallback(0x300, 0), isTrue);
      expect(driver.prepareEntry(0x300, 0), isFalse); // fallback cache hit
      expect(translates, 2);
      expect(driver.lastClocks, 0);
      expect(rt.exitPc, 0x104);
    },
  );

  test('an invalidation without retention drops the older versions', () {
    for (final create in [JitRuntime.native, JitRuntime.interpreter]) {
      final rt = create(
        ctxWords: 16,
        addrMask: 0xffffffff,
        pageShift: 14,
        read: (_, __) => 0,
        write: (_, __, ___) {},
      );
      if (rt == null) continue;
      addTearDown(rt.dispose);
      final memory = rt.alloc(1 << 14);
      rt.mapPages(0x80000000, memory.length, memory);
      final builder = IrBuilder(0x80000100)..guard(0x80000100, 0);
      rt.install(builder.finish(const IrJump(0x80000104), cost: 1));
      rt.invalidate(0x80000100, 0, retain: true);
      expect(rt.restore(0x80000100, 0), isTrue);
      rt
        ..invalidate(0x80000100, 0, retain: true)
        ..invalidate(0x80000100, 0);
      expect(rt.restore(0x80000100, 0), isFalse);
    }
  });

  test(
    'prepareEntry falls through to runBudgeted when hooks or limits are set',
    () {
      final rt = JitRuntime.native(
        ctxWords: 16,
        addrMask: 0x1fffffff,
        read: (_, __) => 0,
        write: (_, __, ___) {},
      );
      if (rt == null) return;
      addTearDown(rt.dispose);

      final withExit = JitDriver(
        rt,
        threshold: 2,
        codeWord: (_) => 1,
        translate: (_, __) => null,
      )..onExit = (_, __) {};
      expect(withExit.prepareEntry(0x100, 0), isTrue);

      final withLimit = JitDriver(
        rt,
        threshold: 2,
        maxDispatches: 4,
        codeWord: (_) => 1,
        translate: (_, __) => null,
      );
      expect(withLimit.prepareEntry(0x100, 0), isTrue);

      final withPrep = JitDriver(
        rt,
        threshold: 2,
        prepareFirst: true,
        codeWord: (_) => 1,
        translate: (_, __) => null,
      );
      expect(withPrep.prepareEntry(0x100, 0), isTrue);
    },
  );
}
