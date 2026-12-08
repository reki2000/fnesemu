import '../../../components/6502/disasm.dart';

/// The 6502 of the NES with the undocumented instructions.
final nesDisasm = Disasm6502(_ops());

Map<int, (String, Operand)> _ops() {
  final ops = Disasm6502.common();
  ops[0x9c] = ("SHY", Operand.absx);
  for (final (i, name)
      in ["SLO", "RLA", "SRE", "RRA", "SAX", "LAX", "DCP", "ISC"].indexed) {
    ops[i * 0x20 + 0x03] = (name, Operand.zpindx);
    ops[i * 0x20 + 0x07] = (name, Operand.zp);
    ops[i * 0x20 + 0x0f] = (name, Operand.abs);
  }
  for (final (i, name)
      in ["ANC", "ANC", "ALR", "ARR", "XAA", "LAX", "AXS", "SBC"].indexed) {
    ops[i * 0x20 + 0x0b] = (name, Operand.im);
  }
  return ops;
}
