@TestOn('vm')
library;

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:mp_jit_recompiler/src/x64/allocation.dart';
import 'package:test/test.dart';

void main() {
  for (final win64 in [false, true]) {
    for (final keepTrue in [false, true]) {
      test('select reuses its dying arm with win64=$win64 keepTrue=$keepTrue', () {
        final b = IrBuilder(0x100);
        final x = b.ctxLoad(8, type: IrType.i64);
        final y = b.ctxLoad(10, type: IrType.i64);
        final selected = b.select(b.ltS(x, y), x, y);
        if (keepTrue) b.ctxStore(12, x);
        b.ctxStore(14, selected);
        final block = b.finish(const IrExitTerm(IrExit(0, 0)), cost: 1);
        final allocation = X64Allocation(block, win64: win64);
        expect(allocation.registers[selected.index],
            allocation.registers[keepTrue ? y.index : x.index]);
        expect(allocation.registers[selected.index], greaterThanOrEqualTo(0));
      });
    }
  }

  for (final wide in [false, true]) {
    test('select arm reuse keeps comparisons, live inputs and exit stores ($wide)', () {
      final native = JitRuntime.native(ctxWords: 128, addrMask: 0xffff,
          read: (_, __) => 0, write: (_, __, ___) {});
      if (native == null) {
        markTestSkipped('No compiled backend');
        return;
      }
      final reference = JitRuntime.interpreter(ctxWords: 128, addrMask: 0xffff,
          read: (_, __) => 0, write: (_, __, ___) {});
      addTearDown(native.dispose);
      addTearDown(reference.dispose);
      final b = IrBuilder(0x100);
      final type = wide ? IrType.i64 : IrType.i32;
      final inputs = [for (var k = 0; k < 14; k++) b.ctxLoad(8 + k * 2, type: type)];
      final outputs = <IrValue>[];
      for (var k = 0; k < inputs.length - 1; k++) {
        final x = inputs[k], y = inputs[k + 1];
        final cond = k.isEven ? b.ltS(x, y) : b.ltU(y, x);
        final selected = b.select(cond, x, y);
        outputs.add(selected);
        if (k % 3 == 0) {
          b.exitIf(b.ctxLoad(6), IrExit(JitReason.user, 0x200,
              spent: 1, stores: [(80, selected), (82, x), (84, y)]));
        }
      }
      for (var k = 0; k < outputs.length; k++) {
        b.ctxStore(48 + k * 2, outputs[k]);
      }
      final block = b.finish(const IrExitTerm(IrExit(0, 0x300)), cost: 1);
      native.install(block);
      reference.install(block);
      for (final stop in [0, 1]) {
        for (final seed in [0, 1, 0x80000000, 0xffffffff]) {
          for (final rt in [native, reference]) {
            rt.ctx.fillRange(0, rt.ctx.length, 0);
            rt.ctx[JitCtx.budget] = 10;
            rt.ctx[6] = stop;
            for (var k = 0; k < inputs.length; k++) {
              rt.ctx[8 + k * 2] = seed ^ (k * 0x153719);
              rt.ctx[9 + k * 2] = k.isEven ? 0x92345678 : 0x12345678;
            }
          }
          expect(native.run(0x100, 0), reference.run(0x100, 0));
          expect(native.ctx, reference.ctx);
        }
      }
    });
  }
}
