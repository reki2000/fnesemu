import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:mp_jit_recompiler/src/wasm/backend.dart';
import 'package:test/test.dart';

final class _TestEnv implements WasmEnv {
  @override
  int get ctxOffset => 0;
  @override
  int get readTable => 0x1000;
  @override
  int get writeTable => 0x2000;
  @override
  int get slots => 0x3000;
  @override
  int get dyn => 0x4000;
  @override
  int get vectorConstants => 0x5000;
  @override
  int get addrMask => 0x1fffffff;
  @override
  int get pageShift => 12;
  @override
  int get helperCount => 4;
  @override
  JitTranslationTable translationTable(int id) => throw UnimplementedError();
  @override
  int translationAddress(int id) => 0;
  @override
  bool get profileBlocks => false;
  @override
  bool get simd => false;
  @override
  bool get tailCalls => false;
  @override
  int slotFor(int pc, int tag) => (pc >> 2) & 0xff;
}

/// Parses a Wasm binary's section structure and validates every LEB128 section
/// and function-body length, returning the section IDs and code body count.
(List<int>, int) _validateWasmSections(Uint8List bytes) {
  expect(bytes.length, greaterThanOrEqualTo(8));
  expect(bytes.sublist(0, 8), [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]);
  var pos = 8;

  int readUleb() {
    var result = 0, shift = 0;
    while (true) {
      expect(pos, lessThan(bytes.length));
      final b = bytes[pos++];
      result |= (b & 0x7f) << shift;
      if ((b & 0x80) == 0) return result;
      shift += 7;
    }
  }

  final sectionIds = <int>[];
  var codeBodyCount = -1;
  while (pos < bytes.length) {
    final id = bytes[pos++];
    final len = readUleb();
    final end = pos + len;
    expect(
      end,
      lessThanOrEqualTo(bytes.length),
      reason: 'section $id overruns module',
    );
    sectionIds.add(id);
    if (id == 10) {
      codeBodyCount = readUleb();
      for (var i = 0; i < codeBodyCount; i++) {
        final bodyLen = readUleb();
        expect(
          pos + bodyLen,
          lessThanOrEqualTo(end),
          reason: 'function body $i overruns code section',
        );
        // Body must end with 0x0b (end opcode).
        expect(bytes[pos + bodyLen - 1], 0x0b);
        pos += bodyLen;
      }
      expect(pos, end, reason: 'trailing bytes in code section');
    } else {
      pos = end;
    }
  }
  expect(pos, bytes.length);
  return (sectionIds, codeBodyCount);
}

IrBlock _makeBlock(int pc, {required int ops, bool callHelpers = false}) {
  final b = IrBuilder(pc);
  var acc = b.ctxLoad(8);
  for (var i = 0; i < ops; i++) {
    acc = b.add(acc, b.c32(i + 1));
  }
  if (callHelpers) {
    b.call(0);
    b.call(2);
  }
  b.ctxStore(8, acc);
  return b.finish(IrExitTerm(IrExit(JitReason.user, pc + 4)), cost: ops + 1);
}

void main() {
  final env = _TestEnv();

  test('single-block compile validates sections across LEB128 boundaries', () {
    for (final ops in [0, 1, 20, 80]) {
      final bytes = WasmBackend.compile(
        _makeBlock(0x100, ops: ops, callHelpers: ops > 0),
        env,
      );
      final (sections, count) = _validateWasmSections(bytes);
      expect(sections, [1, 2, 3, 7, 10]);
      expect(count, 1);
    }
  });

  test(
    'batch compile validates multi-function sections across 128B and 16KB boundaries',
    () {
      // Small batch (< 128B per body)
      final smallBlocks = [
        for (var i = 0; i < 4; i++) _makeBlock(0x100 + i * 4, ops: i),
      ];
      final smallBytes = WasmBackend.compileBatch(smallBlocks, env);
      final (smallSec, smallCount) = _validateWasmSections(smallBytes);
      expect(smallSec, [1, 2, 3, 7, 10]);
      expect(smallCount, 4);

      // Large batch crossing 16,384B (3-byte LEB128 code section length)
      final largeBlocks = [
        for (var i = 0; i < 24; i++)
          _makeBlock(0x400 + i * 4, ops: 80, callHelpers: i.isEven),
      ];
      final largeBytes = WasmBackend.compileBatch(largeBlocks, env);
      expect(largeBytes.length, greaterThan(16384));
      final (largeSec, largeCount) = _validateWasmSections(largeBytes);
      expect(largeSec, [1, 2, 3, 7, 10]);
      expect(largeCount, 24);
    },
  );

  test('empty batch emits exact code section without reallocating output', () {
    final bytes = WasmBackend.compileBatch(const [], env);
    final (sections, count) = _validateWasmSections(bytes);
    expect(sections, [1, 2, 3, 7, 10]);
    expect(count, 0);
    expect(bytes.sublist(bytes.length - 3), [0x0a, 0x01, 0x00]);
  });

  test('dispatcher module validates sections', () {
    for (final tailCalls in [false, true]) {
      final bytes = WasmBackend.dispatcher(
        0,
        dyn: 0x4000,
        lookup: 0x5000,
        tailCalls: tailCalls,
      );
      final (sections, count) = _validateWasmSections(bytes);
      expect(sections, [1, 2, 3, 7, 10]);
      expect(count, 1);
    }
  });
}
