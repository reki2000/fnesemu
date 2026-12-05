@TestOn('vm')
library;

import 'dart:math';
import 'dart:typed_data';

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

IrBlock _clampBlock({bool raw = false, bool flags = false,
    IrOp consumer = IrOp.vuMul}) {
  final b = IrBuilder(0x100);
  final x = b.ctxLoad(16, type: IrType.v128);
  final y = b.ctxLoad(20, type: IrType.v128);
  final product = b.vuArithmetic(IrOp.vuMul, x, y);
  if (raw) b.ctxStore(32, product);
  if (flags) b.ctxStore(36, b.vuMac(product));
  final z = b.ctxLoad(24, type: IrType.v128);
  b.ctxStore(28, b.vuArithmetic(consumer, product, z));
  return b.finish(const IrExitTerm(IrExit(JitReason.user, 0x104)), cost: 1);
}

int _edgeOrRandom(Random random, List<int> edges) => random.nextBool()
    ? edges[random.nextInt(edges.length)] : random.nextInt(0x100000000);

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

  test('Decoded-only results compare and clamp in packed qwords', () {
    int count(List<int> code, int map, int opcode) {
      var matches = 0;
      for (var i = 0; i + 3 < code.length; i++) {
        if (code[i] == 0xc4 && code[i + 1] & 31 == map &&
            code[i + 2] & 7 == 5 && code[i + 3] == opcode) {
          matches++;
        }
      }
      return matches;
    }

    final decoded = X64Backend.compile(_clampBlock(), 0, _Env(), avx2: true);
    expect(count(decoded, 2, 0x37), 5); // VPCMPGTQ, three inputs and clamp
    expect(count(decoded, 3, 0x39), 2); // VEXTRACTI128, final image only
    for (final (raw, flags) in [(true, false), (false, true)]) {
      final packed = X64Backend.compile(
          _clampBlock(raw: raw, flags: flags), 0, _Env(), avx2: true);
      expect(count(packed, 2, 0x37), 3); // Three input decodes.
      expect(count(packed, 3, 0x39), greaterThan(2));
    }
    final sse = X64Backend.compile(_clampBlock(), 0, _Env());
    expect(count(sse, 2, 0x37), 0);
  });

  test('Packed clamp keeps decoded rounding, zeros and saturation exact', () {
    if (nativeCpuFeatures() & 1 == 0) {
      markTestSkipped('The host has no AVX2');
      return;
    }
    const words = 64, addrMask = 0xffff;
    int read(int _, int __) => 0;
    void write(int _, int __, int ___) {}
    final avx = host.create(words, addrMask, read, write, JitRuntime.pageBits)!;
    final sse = host.create(words, addrMask, read, write, JitRuntime.pageBits,
        avx2: false)!;
    final reference = JitRuntime.interpreter(
        ctxWords: words, addrMask: addrMask, read: read, write: write);

    const one = 0x3f800000, two = 0x40000000, half = 0x3f000000;
    const min = 0x00800000, max = 0x7fffffff;
    for (final rt in [avx, sse, reference]) {
      addTearDown(rt.dispose);
      for (final (op, inputs, expected) in [
        // A negative underflow would be visible after scaling up. Scale
        // down the saturated result to distinguish it from a late clamp.
        (IrOp.vuMul, [
          0x80800000, min, 0xffffffff, max,
          0x3f7fffff, one, two, one,
          two, one, half, half,
        ], [0, min, 0xff7fffff, 0x7f7fffff]),
        // Both signs at the overflow threshold and both zero images.
        (IrOp.vuMul, [
          0x7f800000, 0xff800000, 0, 0x80000000,
          two, two, 0xbf800000, 0xbf800000,
          half, half, one, one,
        ], [0x7f7fffff, 0xff7fffff, 0, 0]),
        // A product has extra fraction bits. A subtraction of the retained
        // image exposes any low bits carried into the next instruction.
        (IrOp.vuSub, [
          0x3f800001, 0xbf800001, 0x3f800001, 0xbf800001,
          0x3f800001, 0x3f800001, 0x3f800001, 0x3f800001,
          0x3f800002, 0xbf800002, 0x3f800002, 0xbf800002,
        ], [0, 0, 0, 0]),
      ]) {
        rt.install(_clampBlock(consumer: op));
        rt.ctx.setAll(16, inputs);
        rt.ctx[JitCtx.budget] = 10;
        expect(rt.run(0x100, 0), JitReason.user);
        expect(rt.ctx.sublist(28, 32), expected);
      }
    }
  });

  test('FMAC zero masks distinguish cancellation from tiny nonzero results', () {
    final reference = JitRuntime.interpreter(ctxWords: 64, addrMask: 0xffff,
        read: (_, __) => 0, write: (_, __, ___) {});
    addTearDown(reference.dispose);
    const inputs = [
      [0x00800000, 0x80800000, 0x20000001, 0xa0000001,
       0x00800000, 0x00800000, 0x20000001, 0x20000001,
       0, 0, 0x00800002, 0x80800002],
      [0x3f800000, 0xbf800000, 0x80000000, 0,
       0x3f800000, 0x3f800000, 0xbf800000, 0x3f800000,
       0xbf800000, 0x3f800000, 0, 0x80000000],
      [0x7fffffff, 0xffffffff, 0x7f800000, 0xff800000,
       0x40000000, 0x40000000, 0x3f800000, 0x3f800000,
       0x3f800000, 0xbf800000, 0x7f800000, 0xff800000],
    ];
    for (final (avx2, fma) in [(false, false), (true, false), (true, true)]) {
      final features = nativeCpuFeatures();
      if (avx2 && (features & 1 == 0 || fma && features & 2 == 0)) continue;
      final native = host.create(64, 0xffff, (_, __) => 0, (_, __, ___) {},
          JitRuntime.pageBits, avx2: avx2, fma: fma);
      if (native == null) continue;
      addTearDown(native.dispose);
      for (final op in [IrOp.vuAdd, IrOp.vuSub, IrOp.vuMul,
                        IrOp.vuMadd, IrOp.vuMsub]) {
        for (final raw in [false, true]) {
          for (final decoded in [false, true]) {
            final b = IrBuilder(0x100);
            final x = b.ctxLoad(16, type: IrType.v128);
            final y = b.ctxLoad(20, type: IrType.v128);
            final acc = b.ctxLoad(24, type: IrType.v128);
            final result = b.vuArithmetic(op, x, y,
                c: op == IrOp.vuMadd || op == IrOp.vuMsub ? acc : null);
            b.ctxStore(36, b.vuMac(result));
            if (raw) b.ctxStore(28, result);
            if (decoded) {
              b.ctxStore(32, b.vuArithmetic(IrOp.vuMul, result, y));
            }
            final block = b.finish(
                const IrExitTerm(IrExit(JitReason.user, 0x104)), cost: 1);
            for (final rt in [reference, native]) {
              rt.clear();
              rt.install(block);
            }
            for (final words in inputs) {
              for (final rt in [reference, native]) {
                rt.ctx.fillRange(0, 64, 0);
                rt.ctx.setAll(16, words);
                rt.ctx[JitCtx.budget] = 10;
                expect(rt.run(0x100, 0), JitReason.user);
              }
              expect(native.ctx, orderedEquals(reference.ctx),
                  reason: 'packed $avx2 fused $fma op $op raw $raw decoded $decoded');
            }
          }
        }
      }
    }
  });

  test('Vector clamps preserve images and flags across result forms', () {
    final reference = JitRuntime.interpreter(ctxWords: 64, addrMask: 0xffff,
        read: (_, __) => 0, write: (_, __, ___) {});
    addTearDown(reference.dispose);
    const edges = [
      0, 0x80000000, 1, 0x80000001, 0x007fffff, 0x807fffff,
      0x00800000, 0x80800000, 0x3f000000, 0xbf000000,
      0x3f800001, 0xbf800001, 0x40000000, 0xc0000000,
      0x7f7fffff, 0xff7fffff, 0x7f800000, 0xff800000,
      0x7fffffff, 0xffffffff,
    ];
    for (final avx2 in [false, true]) {
      if (avx2 && nativeCpuFeatures() & 1 == 0) continue;
      final native = host.create(64, 0xffff, (_, __) => 0, (_, __, ___) {},
          JitRuntime.pageBits, avx2: avx2);
      if (native == null) continue;
      addTearDown(native.dispose);
      for (final raw in [false, true]) {
        for (final flags in [false, true]) {
          for (final op in [IrOp.vuMul, IrOp.vuAdd, IrOp.vuSub]) {
            final block = _clampBlock(raw: raw, flags: flags, consumer: op);
            for (final rt in [reference, native]) {
              rt.clear();
              rt.install(block);
            }
            final random = Random(83);
            for (var trial = 0; trial < 160; trial++) {
              final inputs = [
                for (var k = 0; k < 12; k++)
                  trial < edges.length ? edges[(trial + k) % edges.length]
                      : _edgeOrRandom(random, edges),
              ];
              for (final rt in [reference, native]) {
                rt.ctx.fillRange(0, 64, 0);
                rt.ctx.setAll(16, inputs);
                rt.ctx[JitCtx.budget] = 10;
                expect(rt.run(0x100, 0), JitReason.user);
              }
              expect(native.ctx, orderedEquals(reference.ctx),
                  reason: 'packed $avx2 raw $raw flags $flags op $op trial $trial');
            }
          }
        }
      }
    }
  });

  test('Constant splats preserve raw and decoded images independently', () {
    final reference = JitRuntime.interpreter(ctxWords: 64, addrMask: 0xffff,
        read: (_, __) => 0, write: (_, __, ___) {});
    addTearDown(reference.dispose);
    const images = [
      0, 0x80000000, 1, 0x807fffff, 0x00800000, 0x80800000,
      0x3f800001, 0xbf800001, 0x7f800000, 0xff800000,
      0x7fffffff, 0xffffffff,
    ];
    for (final avx2 in [false, true]) {
      if (avx2 && nativeCpuFeatures() & 1 == 0) continue;
      final native = host.create(64, 0xffff, (_, __) => 0, (_, __, ___) {},
          JitRuntime.pageBits, avx2: avx2);
      if (native == null) continue;
      addTearDown(native.dispose);
      for (final image in images) {
        for (final raw in [false, true]) {
          for (final decoded in [false, true]) {
            final b = IrBuilder(0x100);
            final value = b.vSplat(b.c32(image));
            if (raw) b.ctxStore(24, value);
            if (decoded) {
              final other = b.ctxLoad(16, type: IrType.v128);
              final result = b.vuArithmetic(IrOp.vuMul, value, other);
              b.ctxStore(28, result);
              b.ctxStore(32, b.vuMac(result));
            }
            final block = b.finish(
                const IrExitTerm(IrExit(JitReason.user, 0x104)), cost: 1);
            for (final rt in [reference, native]) {
              rt.clear();
              rt.install(block);
              rt.ctx.fillRange(0, 64, 0);
              rt.ctx.setAll(16, [0x3f800000, 0xbf800000, 0x40000000, 0x3f000000]);
              rt.ctx[JitCtx.budget] = 10;
              expect(rt.run(0x100, 0), JitReason.user);
            }
            expect(native.ctx, orderedEquals(reference.ctx),
                reason: 'packed $avx2 image $image raw $raw decoded $decoded');
          }
        }
      }
    }
  });

  test('Packed decoding preserves every exponent and both signs', () {
    final reference = JitRuntime.interpreter(ctxWords: 64, addrMask: 0xffff,
        read: (_, __) => 0, write: (_, __, ___) {});
    addTearDown(reference.dispose);
    for (final avx2 in [false, true]) {
      if (avx2 && nativeCpuFeatures() & 1 == 0) continue;
      final native = host.create(64, 0xffff, (_, __) => 0, (_, __, ___) {},
          JitRuntime.pageBits, avx2: avx2);
      if (native == null) continue;
      addTearDown(native.dispose);
      final b = IrBuilder(0x100);
      final x = b.ctxLoad(16, type: IrType.v128);
      final one = b.vSplat(b.c32(0x3f800000));
      final result = b.vuArithmetic(IrOp.vuMul, x, one);
      b.ctxStore(24, result);
      b.ctxStore(28, b.vuMac(result));
      b.ctxStore(32, x);
      final block = b.finish(
          const IrExitTerm(IrExit(JitReason.user, 0x104)), cost: 1);
      for (final rt in [reference, native]) {
        rt.install(block);
      }
      for (var exponent = 0; exponent < 256; exponent++) {
        for (final fraction in [0, 1, 0x7fffff]) {
          final images = [
            exponent << 23 | fraction,
            0x80000000 | exponent << 23 | fraction,
            ((exponent + 1) & 255) << 23 | fraction,
            0x80000000 | ((exponent + 1) & 255) << 23 | fraction,
          ];
          for (final rt in [reference, native]) {
            rt.ctx.fillRange(0, 64, 0);
            rt.ctx.setAll(16, images);
            rt.ctx[JitCtx.budget] = 10;
            expect(rt.run(0x100, 0), JitReason.user);
          }
          expect(native.ctx, orderedEquals(reference.ctx),
              reason: 'packed $avx2 exponent $exponent fraction $fraction');
        }
      }
    }
  });

  test('Packed guards check every bit in full, partial and gapped groups', () {
    for (final avx2 in [false, true]) {
      if (avx2 && nativeCpuFeatures() & 1 == 0) continue;
      final rt = host.create(64, 0xffff, (_, __) => 0, (_, __, ___) {},
          JitRuntime.pageBits, avx2: avx2);
      if (rt == null) continue;
      addTearDown(rt.dispose);
      final bytes = rt.alloc(4096);
      rt.mapPages(0x4000, bytes.length, bytes);
      final data = ByteData.sublistView(bytes);
      for (final endian in [IrEndian.little, IrEndian.big]) {
        for (final gap in [false, true]) {
          for (final count in [1, 3, 4, 7, 8, 9, 12, 13, 16, 17]) {
            final b = IrBuilder(0x100);
            final start = 4096 - 4 * (count + (gap ? (count - 1) ~/ 4 : 0));
            final offsets = [
              for (var k = 0; k < count; k++)
                start + 4 * (k + (gap ? k ~/ 4 : 0)),
            ];
            int value(int k) => (0x01020304 * (k + 1)) & 0xffffffff;
            // Reverse declaration order to exercise sorting by host address.
            for (var k = count - 1; k >= 0; k--) {
              data.setUint32(offsets[k], value(k),
                  endian == IrEndian.little ? Endian.little : Endian.big);
              b.guard(0x4000 + offsets[k], value(k), endian: endian);
            }
            final x = b.ctxLoad(16, type: IrType.v128);
            b.ctxStore(20, b.vuArithmetic(IrOp.vuAdd, x, x));
            rt.clear();
            rt.install(b.finish(
                const IrExitTerm(IrExit(JitReason.user, 0x104)), cost: 1));
            for (var k = 0; k < count; k++) {
              for (final bit in [1, 0x80000000]) {
                rt.ctx[JitCtx.budget] = 10;
                expect(rt.run(0x100, 0), JitReason.user);
                final saved = data.getUint32(offsets[k], Endian.little);
                data.setUint32(offsets[k], saved ^ bit, Endian.little);
                rt.ctx[JitCtx.budget] = 10;
                expect(rt.run(0x100, 0), JitReason.invalid,
                    reason: 'packed $avx2 endian $endian gap $gap count $count word $k bit $bit');
                data.setUint32(offsets[k], saved, Endian.little);
              }
            }
          }
        }
      }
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
