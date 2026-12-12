import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:test/test.dart';

void main() {
  for (final native in [false, true]) {
    final name = native ? 'compiled' : 'reference';

    JitRuntime? create(List<int> accesses) {
      int read(int addr, int size) {
        accesses.add(addr);
        return 0x5a5a5a5a;
      }

      void write(int addr, int size, int value) => accesses.add(addr);
      return native
          ? JitRuntime.native(
              ctxWords: 32,
              addrMask: 0x1fffffff,
              read: read,
              write: write,
            )
          : JitRuntime.interpreter(
              ctxWords: 32,
              addrMask: 0x1fffffff,
              read: read,
              write: write,
            );
    }

    test('$name translated accesses follow their tables', () {
      final accesses = <int>[];
      final rt = create(accesses);
      if (rt == null) {
        markTestSkipped('no compiled runtime on this host');
        return;
      }
      addTearDown(rt.dispose);
      final memory = rt.alloc(0x4000);
      rt.mapPages(0x0c000000, memory.length, memory);
      // P1-like addresses bypass the tables.
      final reads = rt.addTranslationTable(
        write: false,
        directStart: 0x80000000,
        directEnd: 0xc0000000,
      );
      final writes = rt.addTranslationTable(
        write: true,
        directStart: 0x80000000,
        directEnd: 0xc0000000,
      );
      const key = 0x801;
      rt.mapTranslation(reads, 0x00010000, key, 0x0c001000);
      rt.mapTranslation(writes, 0x00010000, key, 0x0c001000);
      rt.mapTranslation(reads, 0x00020000, key + 1, 0x0c002000);
      expect(rt.translate(reads, key, 0x00010ffc), 0x0c001ffc);
      expect(rt.translate(reads, key, 0x00020000), isNull);
      expect(rt.translate(reads, key, 0x8c003000), 0x8c003000);

      // ctx[1] is stored through the translation of ctx[0], then loaded
      // back through it and through the direct window at ctx[2].
      final b = IrBuilder(0x100);
      final exit = IrExit(JitReason.user + 1, 0x100, spent: 0);
      const r = IrTranslation(0, key), w = IrTranslation(1, key);
      b.store(4, b.ctxLoad(16), b.ctxLoad(17), unmapped: exit, translation: w);
      b.ctxStore(18, b.load(4, b.ctxLoad(16), unmapped: exit, translation: r));
      b.ctxStore(19, b.load(2, b.ctxLoad(20), unmapped: exit, translation: r));
      rt.install(
        b.finish(const IrExitTerm(IrExit(JitReason.user, 0x104)), cost: 1),
      );

      int run(int virtual, int value, int direct) {
        rt.ctx
          ..[16] = virtual
          ..[17] = value
          ..[20] = direct
          ..[18] = 0
          ..[19] = 0
          ..[JitCtx.budget] = 100;
        return rt.run(0x100, 0);
      }

      expect(run(0x00010010, 0x12345678, 0x8c001010), JitReason.user);
      expect(
        memory.buffer
            .asByteData(memory.offsetInBytes)
            .getUint32(0x1010, Endian.little),
        0x12345678,
      );
      expect(rt.ctx[18], 0x12345678);
      expect(rt.ctx[19], 0x5678);

      // Another key, or a slot of another page, misses with the virtual
      // address as the fault address.
      expect(run(0x00020010, 1, 0x8c001010), JitReason.user + 1);
      expect(rt.ctx[JitCtx.faultAddr], 0x00020010);
      expect(run(0x00410010, 1, 0x8c001010), JitReason.user + 1);
      expect(rt.ctx[JitCtx.faultAddr], 0x00410010);

      // Write-protecting the guest page empties the write slot only.
      rt.unmapPages(0x0c001000, 0x1000, read: false);
      expect(run(0x00010010, 2, 0x8c001010), JitReason.user + 1);
      expect(rt.translate(reads, key, 0x00010010), 0x0c001010);
      rt.mapPages(0x0c001000, 0x1000, memory, offset: 0x1000, read: false);
      expect(run(0x00010010, 2, 0x8c001010), JitReason.user + 1);
      rt.mapTranslation(writes, 0x00010000, key, 0x0c001000);
      expect(run(0x00010010, 3, 0x8c001010), JitReason.user);
      expect(rt.ctx[18], 3);

      // Moving the guest page moves the slot with it.
      rt.mapPages(0x0c001000, 0x1000, memory, offset: 0x3000);
      expect(run(0x00010020, 4, 0x8c003020), JitReason.user);
      expect(rt.ctx[19], 4);

      // Unmapping a virtual page, or the whole table, empties slots.
      rt.unmapTranslation(reads, 0x00011000);
      expect(rt.translate(reads, key, 0x00010000), isNotNull);
      rt.unmapTranslation(reads, 0x00010000);
      expect(run(0x00010020, 5, 0x8c003020), JitReason.user + 1);
      rt.mapTranslation(reads, 0x00010000, key, 0x0c001000);
      rt.clearTranslations(writes);
      expect(run(0x00010020, 6, 0x8c003020), JitReason.user + 1);
      expect(accesses, isEmpty);
    });

    test('$name keyed tables keep one page under each key', () {
      final rt = create([]);
      if (rt == null) {
        markTestSkipped('no compiled runtime on this host');
        return;
      }
      addTearDown(rt.dispose);
      final memory = rt.alloc(0x4000);
      rt.mapPages(0x0c000000, memory.length, memory);
      final data = memory.buffer.asByteData(memory.offsetInBytes);
      data.setUint32(0x1010, 0x11111111, Endian.little);
      data.setUint32(0x2010, 0x22222222, Endian.little);
      final reads = rt.addTranslationTable(write: false, keyed: true);
      const user = 0x801, system = 0xc01;
      rt.mapTranslation(reads, 0x00010000, user, 0x0c001000);
      rt.mapTranslation(reads, 0x00010000, system, 0x0c002000);
      expect(rt.translate(reads, user, 0x00010010), 0x0c001010);
      expect(rt.translate(reads, system, 0x00010010), 0x0c002010);

      // ctx[16] is loaded through the translation under each key.
      for (final (pc, key) in [(0x100, user), (0x200, system)]) {
        final b = IrBuilder(pc);
        final exit = IrExit(JitReason.user + 1, pc, spent: 0);
        b.ctxStore(
          18,
          b.load(
            4,
            b.ctxLoad(16),
            unmapped: exit,
            translation: IrTranslation(reads, key),
          ),
        );
        rt.install(
          b.finish(IrExitTerm(IrExit(JitReason.user, pc + 4)), cost: 1),
        );
      }

      int run(int pc) {
        rt.ctx
          ..[16] = 0x00010010
          ..[18] = 0
          ..[JitCtx.budget] = 100;
        return rt.run(pc, 0);
      }

      expect(run(0x100), JitReason.user);
      expect(rt.ctx[18], 0x11111111);
      expect(run(0x200), JitReason.user);
      expect(rt.ctx[18], 0x22222222);

      // Unmapping the virtual page empties its slot under both keys.
      rt.unmapTranslation(reads, 0x00010000);
      expect(rt.translate(reads, user, 0x00010010), isNull);
      expect(rt.translate(reads, system, 0x00010010), isNull);
      expect(run(0x100), JitReason.user + 1);
      expect(run(0x200), JitReason.user + 1);
    });

    test('$name translations require an exit and a registered table', () {
      final rt = create([]);
      if (rt == null) {
        markTestSkipped('no compiled runtime on this host');
        return;
      }
      addTearDown(rt.dispose);
      final table = rt.addTranslationTable(write: false);
      final b = IrBuilder(0x100);
      b.ctxStore(
        16,
        b.load(4, b.ctxLoad(16), translation: IrTranslation(table, 1)),
      );
      expect(
        () => rt.install(
          b.finish(const IrExitTerm(IrExit(JitReason.user, 0x104)), cost: 1),
        ),
        throwsA(anything),
      );
      final c = IrBuilder(0x100);
      c.ctxStore(
        16,
        c.load(
          4,
          c.ctxLoad(16),
          unmapped: const IrExit(JitReason.user, 0x100),
          translation: IrTranslation(table + 1, 1),
        ),
      );
      expect(
        () => rt.install(
          c.finish(const IrExitTerm(IrExit(JitReason.user, 0x104)), cost: 1),
        ),
        throwsA(anything),
      );
      expect(() => rt.mapTranslation(table, 0, 0, 0), throwsArgumentError);
    });

    test('$name constant-address translations handle direct, remap, eviction and clear', () {
      final rt = create([]);
      if (rt == null) {
        markTestSkipped('no compiled runtime on this host');
        return;
      }
      addTearDown(rt.dispose);
      final ram = rt.alloc(0x4000);
      final words = ByteData.sublistView(ram);
      // Direct page 0x1000..0x1fff -> ram 0x0000..0x0fff
      // Physical page A: 0x2000..0x2fff -> ram 0x1000..0x1fff
      // Physical page B: 0x3000..0x3fff -> ram 0x2000..0x2fff
      rt.mapPages(0x1000, 0x3000, ram);
      words.setUint32(0x0010, 0xaaaa0001, Endian.little);
      words.setUint32(0x1020, 0xbbbb0002, Endian.little);
      words.setUint32(0x2020, 0xcccc0003, Endian.little);

      final reads = rt.addTranslationTable(
        write: false,
        slots: 4,
        directStart: 0x1000,
        directEnd: 0x2000,
        keyed: true,
      );
      final writes = rt.addTranslationTable(
        write: true,
        slots: 4,
        directStart: 0x1000,
        directEnd: 0x2000,
        keyed: true,
      );

      void installConstLoad(int pc, int guestAddr, int key) {
        final b = IrBuilder(pc);
        final v = b.load(
          4,
          b.c32(guestAddr),
          unmapped: IrExit(JitReason.user + 1, pc),
          translation: IrTranslation(reads, key),
        );
        b.ctxStore(18, v);
        rt.install(
          b.finish(IrExitTerm(IrExit(JitReason.user, pc + 4)), cost: 1),
        );
      }

      void installConstStore(int pc, int guestAddr, int key) {
        final b = IrBuilder(pc);
        b.store(
          4,
          b.c32(guestAddr),
          b.ctxLoad(19),
          unmapped: IrExit(JitReason.user + 2, pc),
          translation: IrTranslation(writes, key),
        );
        rt.install(
          b.finish(IrExitTerm(IrExit(JitReason.user, pc + 4)), cost: 1),
        );
      }

      int run(int pc) {
        rt.ctx
          ..[JitCtx.faultAddr] = 0xffffffff
          ..[JitCtx.budget] = 100;
        return rt.run(pc, 0);
      }

      const key = 5;
      // 1. Constant address inside direct window (hit)
      installConstLoad(0x100, 0x1010, key);
      expect(run(0x100), JitReason.user);
      expect(rt.ctx[18], 0xaaaa0001);

      // 2. Constant address inside direct window (unmapped miss + faultAddr)
      installConstLoad(0x110, 0x1800, key);
      rt.unmapPages(0x1000, 0x1000);
      expect(run(0x110), JitReason.user + 1);
      expect(rt.ctx[JitCtx.faultAddr], 0x1800);

      // 3. Translated constant load & store: miss -> map A -> hit -> remap B -> hit
      installConstLoad(0x200, 0x00010020, key);
      installConstStore(0x210, 0x00010024, key);
      expect(run(0x200), JitReason.user + 1);
      expect(rt.ctx[JitCtx.faultAddr], 0x00010020);

      rt.mapTranslation(reads, 0x00010000, key, 0x2000);
      rt.mapTranslation(writes, 0x00010000, key, 0x2000);
      expect(run(0x200), JitReason.user);
      expect(rt.ctx[18], 0xbbbb0002);
      rt.ctx[19] = 0x12345678;
      expect(run(0x210), JitReason.user);
      expect(words.getUint32(0x1024, Endian.little), 0x12345678);

      // Remap same virtual page & key to physical page B
      rt.mapTranslation(reads, 0x00010000, key, 0x3000);
      expect(run(0x200), JitReason.user);
      expect(rt.ctx[18], 0xcccc0003);

      // Slot collision (slots=4, so +0x4000 maps to the same slot under key)
      rt.mapTranslation(reads, 0x00014000, key, 0x2000);
      expect(run(0x200), JitReason.user + 1);
      expect(rt.ctx[JitCtx.faultAddr], 0x00010020);

      // Re-map and then clear full table
      rt.mapTranslation(reads, 0x00010000, key, 0x2000);
      expect(run(0x200), JitReason.user);
      rt.clearTranslations(reads);
      expect(run(0x200), JitReason.user + 1);
      expect(rt.ctx[JitCtx.faultAddr], 0x00010020);
    });
  }
}
