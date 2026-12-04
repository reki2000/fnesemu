@TestOn('vm')
library;

import 'dart:math';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:mp_jit_recompiler/src/native_env.dart';
import 'package:mp_jit_recompiler/src/native_ffi.dart' as host;
import 'package:mp_jit_recompiler/src/native_memory.dart';
import 'package:mp_jit_recompiler/src/x64/backend.dart';
import 'package:test/test.dart';

final class _Env implements NativeEnv {
  @override
  final bool win64;

  _Env({this.win64 = false});

  @override
  int get blockEntryFn => 0;

  @override
  int get exitStub => 0x10000;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void _install(JitRuntime rt) {
  final fn = IrBuilder(0);
  final fv = fn.ctxLoad(16, type: IrType.v128);
  fn.ctxStore(220, fn.vuArithmetic(IrOp.vuAdd, fv, fv));
  final compiledFn = rt.addFunction(
      fn.finish(const IrExitTerm(IrExit(0, 0)), cost: 0),
      (_, __, ___) => throw StateError('The compiled helper must run'));
  final hostFn = rt.addHelper((a, b, c) => a ^ b ^ c);

  final b = IrBuilder(0x100);
  final a = b.ctxLoad(16, type: IrType.v128);
  final y = b.ctxLoad(20, type: IrType.v128);
  final acc = b.ctxLoad(24, type: IrType.v128);
  final w = b.vSplat(b.vExtract(y, 3));
  final base = b.vInsert(a, b.vExtract(acc, 2), 1);
  final products = [
    for (var i = 0; i < 14; i++)
      b.vuArithmetic(i.isEven ? IrOp.vuMadd : IrOp.vuMsub, base,
          i < 7 ? y : w, c: acc, aLanes: (0xe4 + 11 * i) & 255,
          bLanes: const [0xe4, 0xd2, 0x55][i % 3]),
  ];
  b.exitIf(b.ctxLoad(8),
      IrExit(JitReason.user, 0x104, spent: 1, stores: [(80, products.first)]));

  // Many decoded values remain live across a compiled helper, a host
  // helper and a returning memory callback.
  b.call(compiledFn);
  final loaded = b.load(16, b.c32(0xf000), type: IrType.v128);
  b.ctxStore(9, b.call(hostFn, b.vExtract(loaded, 2), b.ctxLoad(28), b.c32(7)));
  final scalar = b.floatSqrt(b.floatBinary(IrOp.floatAdd,
      b.ctxLoad(28), b.ctxLoad(29)));
  b.ctxStore(10, b.floatToInt(b.floatConvert(scalar), truncate: true));
  for (final (i, product) in products.indexed) {
    final mixed = b.vBlend(product, products.last, (i + 1) & 15);
    final sum = b.vuArithmetic(IrOp.vuAdd, b.vShuffle(mixed, 0x4e), loaded);
    final fixed = b.vuFtoi(sum, i);
    b.ctxStore(80 + 4 * i, b.vuItof(fixed, i));
    b.ctxStore(144 + i, b.vuMac(product));
  }
  rt.install(b.finish(IrJumpDyn(b.ctxLoad(11)), cost: 4));
  final next = IrBuilder(0x108);
  next.ctxStore(12, next.add(next.ctxLoad(9), next.c32(9)));
  rt.install(next.finish(const IrExitTerm(IrExit(JitReason.user, 0x10c)),
      cost: 1));
}

void main() {
  test('Generated vector code gates packed arithmetic and FMA separately', () {
    final b = IrBuilder(0x100);
    final x = b.ctxLoad(16, type: IrType.v128);
    final y = b.ctxLoad(20, type: IrType.v128);
    b.ctxStore(24, b.vuArithmetic(IrOp.vuMsub, x, y, c: x));
    final block = b.finish(const IrExitTerm(IrExit(JitReason.user, 0x104)),
        cost: 1);
    for (final (avx2, fma) in [(false, true), (true, false), (true, true)]) {
      final code = X64Backend.compile(block, 0, _Env(), avx2: avx2, fma: fma);
      var clearsUpper = false, fused = false;
      for (var i = 0; i + 3 < code.length; i++) {
        clearsUpper |= code[i] == 0xc5 && code[i + 1] == 0xf8 &&
            code[i + 2] == 0x77;
        fused |= code[i] == 0xc4 && code[i + 1] & 31 == 2 &&
            code[i + 2] & 0x85 == 0x85 && code[i + 3] == 0xbc;
      }
      expect(clearsUpper, avx2);
      expect(fused, avx2 && fma);
    }
  });

  test('Win64 uses VEX for trampoline and helper frame saves', () {
    int vexFrameMoves(List<int> code) {
      var count = 0;
      for (var i = 0; i + 3 < code.length; i++) {
        if (code[i] == 0xc5 && code[i + 1] == 0x7a &&
            (code[i + 2] == 0x6f || code[i + 2] == 0x7f) &&
            code[i + 3] & 0xc7 == 0x84) {
          count++;
        }
      }
      return count;
    }

    final b = IrBuilder(0);
    final x = b.ctxLoad(16, type: IrType.v128);
    b.ctxStore(20, b.vuArithmetic(IrOp.vuAdd, x, x));
    final function = b.finish(const IrExitTerm(IrExit(0, 0)), cost: 0);
    for (final avx2 in [false, true]) {
      final (trampoline, _) = X64Backend.trampoline(win64: true, ctx: 0,
          readTable: 0, writeTable: 0, slots: 0, dyn: 0, avx2: avx2);
      final helper = X64Backend.compile(function, 0, _Env(win64: true),
          function: true, avx2: avx2);
      expect(vexFrameMoves(trampoline), avx2 ? 16 : 0);
      expect(vexFrameMoves(helper), avx2 ? 16 : 0);
    }
  });

  for (final (avx2, fma) in [(false, false), (true, false), (true, true)]) {
    test('Native vector state matches reference with AVX2=$avx2 FMA=$fma', () {
      final features = nativeCpuFeatures();
      if (avx2 && (features & 1 == 0 || fma && features & 2 == 0)) {
        markTestSkipped('The requested vector instructions are unavailable');
        return;
      }
      const words = 256, addrMask = 0xffff;
      int read(int address, int size) => (address * 0x9e3779b1) & 0xffffffff;
      void write(int _, int __, int ___) {}
      final native = host.create(words, addrMask, read, write,
          JitRuntime.pageBits, avx2: avx2, fma: fma);
      if (native == null) {
        markTestSkipped('No native recompiler on this host');
        return;
      }
      final reference = JitRuntime.interpreter(
          ctxWords: words, addrMask: addrMask, read: read, write: write);
      addTearDown(reference.dispose);
      addTearDown(native.dispose);
      for (final rt in [reference, native]) {
        _install(rt);
      }
      final random = Random(17);
      const edges = [
        0, 0x80000000, 1, 0x80000001, 0x00800000, 0x80800000,
        0x3f000000, 0xbf800000, 0x40000000, 0x7f800001, 0xffffffff,
        0x7fffffff,
      ];
      for (var trial = 0; trial < 96; trial++) {
        final data = [
          for (var i = 0; i < 12; i++)
            trial.isEven ? edges[random.nextInt(edges.length)]
                         : random.nextInt(0x100000000),
        ];
        for (final rt in [native, reference]) {
          rt.ctx.fillRange(0, words, 0);
          rt.ctx[JitCtx.budget] = 10;
          rt.ctx[8] = trial % 3 == 0 ? 1 : 0;
          rt.ctx[11] = 0x108;
          rt.ctx.setAll(16, data);
          rt.ctx.setAll(28, [0x41100000, 0x40e00000]);
          expect(rt.run(0x100, 0), JitReason.user);
        }
        expect(native.ctx, orderedEquals(reference.ctx), reason: 'trial $trial');
      }
    });
  }
}
