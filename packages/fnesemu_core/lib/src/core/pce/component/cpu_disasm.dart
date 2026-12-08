import '../../../components/6502/disasm.dart';

export '../../../components/6502/disasm.dart' show Operand;

/// The HuC6280: the 65C02 instructions and its own ones.
final pceDisasm = Disasm6502(_ops());

Map<int, (String, Operand)> _ops() {
  final ops = Disasm6502.common();
  ops.addAll({
    0x03: ("ST0", Operand.im),
    0x13: ("ST1", Operand.im),
    0x23: ("ST2", Operand.im),
    0x43: ("TMA", Operand.im),
    0x53: ("TAM", Operand.im),
    0x73: ("TII", Operand.blk),
    0x83: ("TST", Operand.imzp),
    0x93: ("TST", Operand.imabs),
    0xa3: ("TST", Operand.imzpx),
    0xb3: ("TST", Operand.imabsx),
    0xc3: ("TDD", Operand.blk),
    0xd3: ("TIN", Operand.blk),
    0xe3: ("TIA", Operand.blk),
    0xf3: ("TAI", Operand.blk),
    0x02: ("SXY", Operand.none),
    0x22: ("SAX", Operand.none),
    0x42: ("SAY", Operand.none),
    0x62: ("CLA", Operand.none),
    0x82: ("CLX", Operand.none),
    0xc2: ("CLY", Operand.none),
    0x04: ("TSB", Operand.zp),
    0x0c: ("TSB", Operand.abs),
    0x14: ("TRB", Operand.zp),
    0x1c: ("TRB", Operand.abs),
    0x64: ("STZ", Operand.zp),
    0x74: ("STZ", Operand.zpx),
    0x9c: ("STZ", Operand.abs),
    0x9e: ("STZ", Operand.absx),
    0x54: ("CSL", Operand.none),
    0xd4: ("CSH", Operand.none),
    0xf4: ("SET", Operand.none),
    0x44: ("BSR", Operand.rel),
    0x34: ("BIT", Operand.zpx),
    0x3c: ("BIT", Operand.absx),
    0x89: ("BIT", Operand.im),
    0x1a: ("INC", Operand.none),
    0x3a: ("DEC", Operand.none),
    0x5a: ("PHY", Operand.none),
    0x7a: ("PLY", Operand.none),
    0xda: ("PHX", Operand.none),
    0xfa: ("PLX", Operand.none),
    0x7c: ("JMP", Operand.absx),
    0x80: ("BRA", Operand.rel),
  });
  for (final (i, name)
      in ["ORA", "AND", "EOR", "ADC", "STA", "LDA", "CMP", "SBC"].indexed) {
    ops[i * 0x20 + 0x12] = (name, Operand.zpind);
  }
  for (var i = 0; i < 8; i++) {
    ops[i * 0x10 + 0x07] = ("RMB$i", Operand.zp);
    ops[i * 0x10 + 0x87] = ("SMB$i", Operand.zp);
    ops[i * 0x10 + 0x0f] = ("BBR$i", Operand.zerorel);
    ops[i * 0x10 + 0x8f] = ("BBS$i", Operand.zerorel);
  }
  return ops;
}
