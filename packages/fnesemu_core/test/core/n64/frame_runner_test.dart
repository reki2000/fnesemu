import 'dart:typed_data';

import 'package:fnesemu_core/src/core/n64/n64.dart';
import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';
import 'package:test/test.dart';

import '../../support/frame_runner.dart';

N64 createCore({bool jit = true}) {
  final rom = ByteData(0x1008);
  rom.setUint32(0, 0x80371240);
  rom.setUint32(8, 0x80000400);
  rom.setUint32(0x1000, 0x1000ffff);
  final core = N64(jit: jit)..setRom(rom.buffer.asUint8List());
  addTearDown(core.dispose);
  core.reset();
  return core;
}

void main() {
  test('a suspended JIT runs frames with the interpreter and can resume', () {
    if (!JitRuntime.nativeSupported) {
      markTestSkipped('no native recompiler on this host');
      return;
    }
    N64 spin(bool enabled) {
      final bytes = ByteData(0x100c);
      bytes.setUint32(0, 0x80371240);
      bytes.setUint32(8, 0x80000400);
      bytes.setUint32(0x1000, 0x24210001);
      bytes.setUint32(0x1004, 0x1000fffe);
      final core = N64(jit: enabled)..setRom(bytes.buffer.asUint8List());
      core.reset();
      addTearDown(core.dispose);
      return core;
    }

    final reference = spin(false), actual = spin(true);
    actual.jitSuspended = true;
    reference.runFrame(reference.scanlinesInFrame);
    actual.runFrame(actual.scanlinesInFrame);
    expect(actual.jitClocks, 0);
    expect(actual.dump(), reference.dump());
    actual.jitSuspended = false;
    actual.runFrame(actual.scanlinesInFrame);
    expect(actual.jitClocks, greaterThan(0));
  });

  testFrameRunner(createCore, createReference: () => createCore(jit: false));
}
