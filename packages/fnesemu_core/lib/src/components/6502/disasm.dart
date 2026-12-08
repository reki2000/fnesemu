import '../../util/int.dart';

/// The operand forms of the 6502 family, including the HuC6280 ones.
enum Operand {
  im,
  zp,
  zpx,
  zpy,
  abs,
  absx,
  absy,
  ind16,
  zpind,
  zpindx,
  zpindy,
  rel,
  zerorel,
  blk,
  imzp,
  imabs,
  imzpx,
  imabsx,
  im16,
  none,
}

/// A disassembler of a 6502 variant, made from its opcode table.
class Disasm6502 {
  Disasm6502(this.ops);

  final Map<int, (String, Operand)> ops;

  /// The instructions of the NMOS 6502 that every variant has.
  static Map<int, (String, Operand)> common() {
    final ops = <int, (String, Operand)>{};
    for (final (name, op) in [
      ("BRK", 0x00), ("PHP", 0x08), ("CLC", 0x18), ("PLP", 0x28),
      ("SEC", 0x38), ("RTI", 0x40), ("PHA", 0x48), ("CLI", 0x58),
      ("RTS", 0x60), ("PLA", 0x68), ("SEI", 0x78), ("DEY", 0x88),
      ("TYA", 0x98), ("TAY", 0xa8), ("CLV", 0xb8), ("INY", 0xc8),
      ("CLD", 0xd8), ("INX", 0xe8), ("SED", 0xf8), ("TXA", 0x8a),
      ("TAX", 0xaa), ("DEX", 0xca), ("NOP", 0xea), ("TXS", 0x9a),
      ("TSX", 0xba), ("ASL", 0x0a), ("ROL", 0x2a), ("LSR", 0x4a),
      ("ROR", 0x6a),
    ]) {
      ops[op] = (name, Operand.none);
    }
    for (final (i, name)
        in ["BPL", "BMI", "BVC", "BVS", "BCC", "BCS", "BNE", "BEQ"].indexed) {
      ops[0x10 + i * 0x20] = (name, Operand.rel);
    }
    ops.addAll({
      0x20: ("JSR", Operand.im16),
      0x4c: ("JMP", Operand.im16),
      0x6c: ("JMP", Operand.ind16),
      0x24: ("BIT", Operand.zp),
      0x2c: ("BIT", Operand.abs),
      0x84: ("STY", Operand.zp),
      0x8c: ("STY", Operand.abs),
      0x94: ("STY", Operand.zpx),
      0xa0: ("LDY", Operand.im),
      0xa4: ("LDY", Operand.zp),
      0xac: ("LDY", Operand.abs),
      0xb4: ("LDY", Operand.zpx),
      0xbc: ("LDY", Operand.absx),
      0xc0: ("CPY", Operand.im),
      0xc4: ("CPY", Operand.zp),
      0xcc: ("CPY", Operand.abs),
      0xe0: ("CPX", Operand.im),
      0xe4: ("CPX", Operand.zp),
      0xec: ("CPX", Operand.abs),
      0xa2: ("LDX", Operand.im),
    });
    for (final (i, name)
        in ["ORA", "AND", "EOR", "ADC", "STA", "LDA", "CMP", "SBC"].indexed) {
      final base = i * 0x20;
      ops[base + 0x01] = (name, Operand.zpindx);
      ops[base + 0x05] = (name, Operand.zp);
      ops[base + 0x09] = (name, Operand.im);
      ops[base + 0x0d] = (name, Operand.abs);
      ops[base + 0x11] = (name, Operand.zpindy);
      ops[base + 0x15] = (name, Operand.zpx);
      ops[base + 0x19] = (name, Operand.absy);
      ops[base + 0x1d] = (name, Operand.absx);
    }
    for (final (i, name)
        in ["ASL", "ROL", "LSR", "ROR", "STX", "LDX", "DEC", "INC"].indexed) {
      final base = i * 0x20;
      ops[base + 0x06] = (name, Operand.zp);
      ops[base + 0x0e] = (name, Operand.abs);
      ops[base + 0x16] = (name, Operand.zpx);
      ops[base + 0x1e] = (name, Operand.absx);
    }
    // STX and LDX index with Y
    ops[0x96] = ("STX", Operand.zpy);
    ops[0xb6] = ("LDX", Operand.zpy);
    ops[0xbe] = ("LDX", Operand.absy);
    return ops;
  }

  Operand operand(int op) => ops[op]?.$2 ?? Operand.none;

  /// The number of bytes of the instruction [op].
  int length(int op) => switch (operand(op)) {
        Operand.im ||
        Operand.zp ||
        Operand.zpx ||
        Operand.zpy ||
        Operand.zpindx ||
        Operand.zpindy ||
        Operand.rel ||
        Operand.zpind =>
          2,
        Operand.abs ||
        Operand.absx ||
        Operand.absy ||
        Operand.ind16 ||
        Operand.im16 ||
        Operand.zerorel ||
        Operand.imzp ||
        Operand.imzpx =>
          3,
        Operand.imabs || Operand.imabsx => 4,
        Operand.blk => 7,
        Operand.none => 1,
      };

  /// Disassembles the instruction [d0] at [pc] with the operand bytes [d1],
  /// [d2] and, for the longer HuC6280 forms, the words [d34] and [d56].
  String disasm(int pc, int d0, int d1, int d2, {int d34 = 0, int d56 = 0}) {
    final addr = pc.x4;
    final op = d0.x2;
    final val = ops[d0];
    if (val == null) {
      return "$addr  $op        ---";
    }

    final inst = val.$1;
    final a1 = d1.x2;
    final a2 = d2.x2;
    final a3 = d34.mask8.x2;
    final a12 = (d2 << 8 | d1).x4;
    final a23 = (d34.mask8 << 8 | d2).x4;
    final a34 = d34.x4;
    final a56 = d56.x4;
    final rel = pc + 2 + (d1 + 128).mask8 - 128;
    final rel2 = pc + 3 + (d2 + 128).mask8 - 128;

    final args = switch (val.$2) {
      Operand.im => "$a1     $inst #\$$a1 ",
      Operand.zp => "$a1     $inst \$$a1 ",
      Operand.zpx => "$a1     $inst \$$a1, X ",
      Operand.zpy => "$a1     $inst \$$a1, Y ",
      Operand.abs || Operand.im16 => "$a1 $a2  $inst \$$a2$a1 ",
      Operand.absx => "$a1 $a2  $inst \$$a2$a1, X ",
      Operand.absy => "$a1 $a2  $inst \$$a2$a1, Y ",
      Operand.ind16 => "$a1 $a2  $inst \$($a2$a1) ",
      Operand.zpind => "$a1     $inst \$($a1) ",
      Operand.zpindx => "$a1     $inst \$($a1, X) ",
      Operand.zpindy => "$a1     $inst \$($a1), Y ",
      Operand.rel => "$a1     $inst \$${rel.x4}",
      Operand.zerorel => "$a1 $a2  $inst \$$a1, \$${rel2.x4}",
      Operand.blk => "$a12 $a34 $a56  $inst $a12,$a34,$a56 ",
      Operand.imzp => "$a1 $a2  $inst #\$$a1, \$$a2 ",
      Operand.imabs => "$a1 $a2 $a3 $inst #\$$a1, \$$a23 ",
      Operand.imzpx => "$a1 $a2  $inst #\$$a1, \$$a2, X ",
      Operand.imabsx => "$a1 $a2 $a3 $inst #\$$a1, \$$a23, X ",
      Operand.none => "       $inst",
    };
    return "$addr  $op $args";
  }
}
