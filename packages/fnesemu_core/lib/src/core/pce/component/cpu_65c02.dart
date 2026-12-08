import 'dart:core';

import '../../../util/int.dart';

import 'cpu.dart';

extension Cpu65c02 on Cpu {
  bool exec65c02(int op) {
    switch (op) {
      // LDA (zero page indirect)
      case 0xb2:
        regs.a = readAddressing(op);
        cycle += 2;
        flagsNZ(regs.a);

      // STA (zero page indirect)
      case 0x92:
        write(address(op, st: true), regs.a);
        cycle += 2;

      // ADC (zero page indirect): the arithmetic lives in the shared engine
      case 0x72:
        execAdc(op);

      // SBC (zero page indirect)
      case 0xf2:
        execSbc(op);

      // CMP (zero page indirect)
      case 0xd2:
        final cmp = regs.a - readAddressing(op);
        cycle += 2;
        flags(cmp, sub: true);

      // AND (zero page indirect)
      case 0x32:
        execAnd(op);

      // EOR (zero page indirect)
      case 0x52:
        execEor(op);

      // ORA (zero page indirect)
      case 0x12:
        execOra(op);

      // BIT zero page X, absolute X and immediate forms
      case 0x34:
      case 0x3c:
      case 0x89:
        final dst = switch (op) {
          0x3c => read(absoluteXY(regs.x)),
          0x34 => read(zeropageXY(regs.x)),
          0x89 => immediate(),
          _ => 0, // never reach
        };
        regs.p = (dst & 0xc0) |
            ((dst & regs.a == 0) ? Flags.Z : 0) |
            (regs.p & 0x3d);
        cycle += 2;

      // JMP (indirect) and (absolute, X): the CMOS forms read the high byte
      // from the next linear address, without the NMOS page wrap bug
      case 0x6c:
      case 0x7c:
        final addr = absolute() + (op == 0x7c ? regs.x : 0);
        regs.pc = read(addr) | (read((addr + 1).mask16).shl8);
        cycle += 3;

      // BRA
      case 0x80:
        branch(true);

      // TSB : Test and Set Bits with A
      case 0x04:
      case 0x0c:
        final addr = (op == 0x04) ? zeropage() : absolute();
        final m = read(addr);
        // N and V come from the memory, Z from A AND the memory
        regs.p = (m & 0xc0) |
            ((m & regs.a == 0) ? Flags.Z : 0) |
            (regs.p & ~(Flags.N | Flags.V | Flags.Z));
        write(addr, m | regs.a);
        cycle += 5;

      // TRB : Test and Reset Bits with A
      case 0x14:
      case 0x1c:
        final addr = (op == 0x14) ? zeropage() : absolute();
        final m = read(addr);
        // N and V come from the memory, Z from A AND the memory
        regs.p = (m & 0xc0) |
            ((m & regs.a == 0) ? Flags.Z : 0) |
            (regs.p & ~(Flags.N | Flags.V | Flags.Z));
        write(addr, m & ~regs.a);
        cycle += 5;

      // STZ
      case 0x64:
        write(zeropage(), 0);
        cycle += 2;
      case 0x74:
        write(zeropageXY(regs.x), 0);
        cycle += 2;
      case 0x9c:
        write(absolute(), 0);
        cycle += 2;
      case 0x9e:
        write(absoluteXY(regs.x), 0);
        cycle += 2;

      // RMB
      case 0x07:
      case 0x17:
      case 0x27:
      case 0x37:
      case 0x47:
      case 0x57:
      case 0x67:
      case 0x77:
        final addr = zeropage();
        write(addr, read(addr) & ~(1 << op.shr4));
        cycle += 7;

      // SMB
      case 0x87:
      case 0x97:
      case 0xa7:
      case 0xb7:
      case 0xc7:
      case 0xd7:
      case 0xe7:
      case 0xf7:
        final addr = zeropage();
        write(addr, read(addr) | (1 << (op & 0x70).shr4));
        cycle += 7;

      // INC
      case 0x1a:
        regs.a++;
        flagsNZ(regs.a);
        regs.a &= 0xff;
        cycle += 2;

      // DEC
      case 0x3a:
        regs.a--;
        flagsNZ(regs.a);
        regs.a &= 0xff;
        cycle += 2;

      // PHX
      case 0xda:
        push(regs.x);
        cycle += 3;

      // PLX
      case 0xfa:
        regs.x = pop();
        flagsNZ(regs.x);
        cycle += 4;

      // PHY
      case 0x5a:
        push(regs.y);
        cycle += 3;

      // PLY
      case 0x7a:
        regs.y = pop();
        flagsNZ(regs.y);
        cycle += 4;

      // BBR : Branch if bit n is Reset (also some 65c02)
      case 0x0f:
      case 0x1f:
      case 0x2f:
      case 0x3f:
      case 0x4f:
      case 0x5f:
      case 0x6f:
      case 0x7f:
        int value = read(zeropage());
        branch(!(value >> op.shr4).bit0);
        cycle += 5;

      // BBS : Branch if bit n is Set (also some 65c02)
      case 0x8f:
      case 0x9f:
      case 0xaf:
      case 0xbf:
      case 0xcf:
      case 0xdf:
      case 0xef:
      case 0xff:
        int value = read(zeropage());
        branch((value >> (op & 0x70).shr4).bit0);
        cycle += 5;

      default:
        return false;
    }

    return true;
  }
}
