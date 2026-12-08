import 'package:fnesemu_core/src/core/n64/disasm.dart';
import 'package:test/test.dart';

void main() {
  test('VR4300 integer, branch, memory and coprocessor instructions', () {
    const cases = <int, String>{
      0: 'nop',
      0x2402ffff: 'addiu v0, zero, -1',
      0x6422ffff: 'daddiu v0, at, -1',
      0x0022182d: 'daddu v1, at, v0',
      0x000219fc: 'dsll32 v1, v0, 7',
      0x1022ffff: 'beq at, v0, 0x80001000',
      0x0433fffe: 'bgezall at, 0x80000ffc',
      0xdc22fff8: 'ld v0, -8(at)',
      0xd4220008: 'ldc1 f2, 8(at)',
      0xbc220010: 'cache 0x2, 16(at)',
      0x40026000: 'mfc0 v0, status',
      0x42000018: 'eret',
      0x462218c0: 'add.d f3, f3, f2',
      0x46021832: 'c.eq.s f3, f2',
      0x4503ffff: 'bc1tl 0x80001000',
      0x44821800: 'mtc1 v0, f3',
      0x7c000000: '.word 0x7c000000',
    };
    for (final entry in cases.entries) {
      expect(Vr4300Disasm.disasm(entry.key, 0x80001000), entry.value,
          reason: entry.key.toRadixString(16));
    }
    expect(Vr4300Disasm.disasm(0x08000004, 0x8ffffffc), 'j 0x90000010');
  });

}
