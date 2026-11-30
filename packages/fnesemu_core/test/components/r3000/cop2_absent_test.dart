import 'dart:typed_data';

import 'package:fnesemu_core/src/core/ps2/iop/iop.dart';
import 'package:test/test.dart';

class _Ram implements IopBus {
  final data = ByteData(0x10000);

  int _a(int a) => a & 0xffff;
  @override
  int read8(int a) => data.getUint8(_a(a));
  @override
  int read16(int a) => data.getUint16(_a(a), Endian.little);
  @override
  int read32(int a) => data.getUint32(_a(a), Endian.little);
  @override
  void write8(int a, int v) => data.setUint8(_a(a), v);
  @override
  void write16(int a, int v) => data.setUint16(_a(a), v, Endian.little);
  @override
  void write32(int a, int v) => data.setUint32(_a(a), v, Endian.little);
}

int _i(int op, int rs, int rt, int imm) =>
    (op << 26) | (rs << 21) | (rt << 16) | (imm & 0xffff);

void main() {
  // The IOP has no COP2, so its loads and stores raise the coprocessor
  // unusable exception for coprocessor 2, as the COP2 operations do.
  for (final (name, op) in [('lwc2', 0x32), ('swc2', 0x3a), ('cop2', 0x12)]) {
    test('$name without a COP2 raises coprocessor unusable', () {
      final ram = _Ram();
      ram.write32(0x1000, _i(op, 0, 1, 0x100));
      final cpu = Iop(ram)..jump(0x1000);
      cpu.cop0[Iop.cop0Status] = 0;
      cpu.step();
      final cause = cpu.cop0[Iop.cop0Cause];
      expect((cause >> 2) & 0x1f, Iop.excCopUnusable);
      expect((cause >> 28) & 3, 2);
      expect(cpu.cop0[Iop.cop0Epc], 0x1000);
    });
  }
}
