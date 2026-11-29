import 'dart:typed_data';

import '../../../util/decoded_block.dart';
import '../../../util/decoded_code_map.dart';
import '../bus.dart';
import 'r3000.dart';

/// Compact pre-decoded basic-block interpreter for R3000 (PS1).
/// Each IR instruction is packed into 2 int32 words:
///   w0: op (0..7) | rd (8..12) | rs (13..17) | rt (18..22) | shamt (23..27)
///   w1: pre-extended immediate, branch target address, or raw COP2 command
final class _DecodedBlock extends DecodedBlock<_DecodedBlock> {
  final int clocks;
  final bool hasDelay;

  _DecodedBlock(super.startPc, super.pageVersion, super.code, super.guestOff,
      super.endPc, this.clocks, super.guestCount, this.hasDelay, super.isPure);

  _DecodedBlock.undecodable(super.startPc, super.pageVersion)
      : clocks = 0,
        hasDelay = false,
        super.undecodable();
}

final class PsDecodedBlockRunner {
  static const int _opNop = 0;
  static const int _opAddu = 1;
  static const int _opSubu = 2;
  static const int _opAnd = 3;
  static const int _opOr = 4;
  static const int _opXor = 5;
  static const int _opNor = 6;
  static const int _opSlt = 7;
  static const int _opSltu = 8;
  static const int _opSll = 9;
  static const int _opSrl = 10;
  static const int _opSra = 11;
  static const int _opSllv = 12;
  static const int _opSrlv = 13;
  static const int _opSrav = 14;
  static const int _opAddiu = 15;
  static const int _opAndi = 16;
  static const int _opOri = 17;
  static const int _opXori = 18;
  static const int _opSlti = 19;
  static const int _opSltiu = 20;
  static const int _opLui = 21;
  // Immediate loads (fused with following nop -> no load delay slot)
  static const int _opLwNow = 22;
  static const int _opLhNow = 23;
  static const int _opLhuNow = 24;
  static const int _opLbNow = 25;
  static const int _opLbuNow = 26;
  // Delayed loads
  static const int _opLw = 27;
  static const int _opLh = 28;
  static const int _opLhu = 29;
  static const int _opLb = 30;
  static const int _opLbu = 31;
  // Stores
  static const int _opSw = 32;
  static const int _opSh = 33;
  static const int _opSb = 34;
  // HI/LO & mul/div
  static const int _opMfhi = 35;
  static const int _opMflo = 36;
  static const int _opMthi = 37;
  static const int _opMtlo = 38;
  static const int _opMult = 39;
  static const int _opMultu = 40;
  static const int _opDiv = 41;
  static const int _opDivu = 42;
  // COP2 (GTE)
  static const int _opCop2Cmd = 43;
  static const int _opMfc2 = 44; // delayed load
  static const int _opCfc2 = 45; // delayed load
  static const int _opMfc2Now = 46; // fused with nop
  static const int _opCfc2Now = 47; // fused with nop
  static const int _opMtc2 = 48;
  static const int _opCtc2 = 49;
  static const int _opLwc2 = 50;
  static const int _opSwc2 = 51;
  // Terminators (always followed by 1 delay-slot instruction in the block)
  static const int _opBeq = 52;
  static const int _opBne = 53;
  static const int _opBlez = 54;
  static const int _opBgtz = 55;
  static const int _opBltz = 56;
  static const int _opBgez = 57;
  static const int _opJ = 58;
  static const int _opJal = 59;
  static const int _opJr = 60;
  static const int _opJalr = 61;
  // Adds and subtracts that trap on overflow: an overflow bails to the CPU step
  static const int _opAdd = 62;
  static const int _opSub = 63;
  static const int _opAddi = 64;

  static const int _ramSize = 2 * 1024 * 1024;
  static const int _maxBlockInsts = 40;

  final R3000 cpu;
  final Bus bus;
  final _blocks = DecodedBlockCache<_DecodedBlock>(_ramSize);
  final _idle = SelfLoopDetector(Uint32List(32));
  final Int32List _buf = Int32List(_maxBlockInsts * 2);
  final Uint8List _offs = Uint8List(_maxBlockInsts);
  bool _yielded = false;

  int blockInsts = 0;
  int fallbackInsts = 0;
  int blocksDecoded = 0;

  /// the start addresses that were found not decodable
  int undecodableBlocks = 0;

  PsDecodedBlockRunner(this.cpu, this.bus) {
    bus.decodedCode = _blocks.code;
  }

  void yieldForDevice() {
    _yielded = true;
  }

  /// Drops every decoded block, for a reset or a loaded state.
  void invalidateAll() => _blocks.code.invalidateAll();

  /// Runs one instruction at [pc] in the interpreter, from [clocks].
  void _interpret(int clocks, int pc) {
    final cpu = this.cpu;
    cpu.clocks = clocks;
    cpu.pc = pc;
    if (!cpu.inBranchDelay) cpu.nextPc = (pc + 4) & 0xffffffff;
    cpu.step();
    fallbackInsts++;
  }

  static bool _isBranch(int op) => op >= _opBeq && op <= _opJalr;
  static bool _isDelayedLoad(int op) =>
      (op >= _opLw && op <= _opLbu) || op == _opMfc2 || op == _opCfc2;

  (int, int)? _decodeWord(int word, int pc) {
    if (word == 0) return (packMips(_opNop, 0, 0, 0, 0), 0);
    final primary = word >>> 26;
    final rs = (word >>> 21) & 31;
    final rt = (word >>> 16) & 31;
    final rd = (word >>> 11) & 31;
    final shamt = (word >>> 6) & 31;
    final funct = word & 63;
    final uimm = word & 0xffff;
    final simm = uimm.toSigned(16);

    switch (primary) {
      case 0x00:
        return switch (funct) {
          0x00 => (packMips(_opSll, rd, 0, rt, shamt), 0),
          0x02 => (packMips(_opSrl, rd, 0, rt, shamt), 0),
          0x03 => (packMips(_opSra, rd, 0, rt, shamt), 0),
          0x04 => (packMips(_opSllv, rd, rs, rt, 0), 0),
          0x06 => (packMips(_opSrlv, rd, rs, rt, 0), 0),
          0x07 => (packMips(_opSrav, rd, rs, rt, 0), 0),
          0x08 => (packMips(_opJr, 0, rs, 0, 0), 0),
          0x09 => (packMips(_opJalr, rd, rs, 0, 0), (pc + 8) & 0xffffffff),
          0x10 => (packMips(_opMfhi, rd, 0, 0, 0), 0),
          0x11 => (packMips(_opMthi, 0, rs, 0, 0), 0),
          0x12 => (packMips(_opMflo, rd, 0, 0, 0), 0),
          0x13 => (packMips(_opMtlo, 0, rs, 0, 0), 0),
          0x18 => (packMips(_opMult, 0, rs, rt, 0), 0),
          0x19 => (packMips(_opMultu, 0, rs, rt, 0), 0),
          0x1a => (packMips(_opDiv, 0, rs, rt, 0), 0),
          0x1b => (packMips(_opDivu, 0, rs, rt, 0), 0),
          0x20 => (packMips(_opAdd, rd, rs, rt, 0), 0),
          0x21 => (packMips(_opAddu, rd, rs, rt, 0), 0),
          0x22 => (packMips(_opSub, rd, rs, rt, 0), 0),
          0x23 => (packMips(_opSubu, rd, rs, rt, 0), 0),
          0x24 => (packMips(_opAnd, rd, rs, rt, 0), 0),
          0x25 => (packMips(_opOr, rd, rs, rt, 0), 0),
          0x26 => (packMips(_opXor, rd, rs, rt, 0), 0),
          0x27 => (packMips(_opNor, rd, rs, rt, 0), 0),
          0x2a => (packMips(_opSlt, rd, rs, rt, 0), 0),
          0x2b => (packMips(_opSltu, rd, rs, rt, 0), 0),
          _ => null,
        };
      case 0x01:
        final target = (pc + 4 + (simm << 2)) & 0xffffffff;
        if (rt == 0) return (packMips(_opBltz, 0, rs, 0, 0), target);
        if (rt == 1) return (packMips(_opBgez, 0, rs, 0, 0), target);
        return null;
      case 0x02:
        final target = ((pc + 4) & 0xf0000000) | ((word & 0x03ffffff) << 2);
        return (packMips(_opJ, 0, 0, 0, 0), target);
      case 0x03:
        final target = ((pc + 4) & 0xf0000000) | ((word & 0x03ffffff) << 2);
        return (packMips(_opJal, 31, 0, 0, 0), target);
      case 0x04:
        return (packMips(_opBeq, 0, rs, rt, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x05:
        return (packMips(_opBne, 0, rs, rt, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x06:
        return (packMips(_opBlez, 0, rs, 0, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x07:
        return (packMips(_opBgtz, 0, rs, 0, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x08:
        return (packMips(_opAddi, rt, rs, 0, 0), simm);
      case 0x09:
        return (packMips(_opAddiu, rt, rs, 0, 0), simm);
      case 0x0a:
        return (packMips(_opSlti, rt, rs, 0, 0), simm);
      case 0x0b:
        return (packMips(_opSltiu, rt, rs, 0, 0), simm);
      case 0x0c:
        return (packMips(_opAndi, rt, rs, 0, 0), uimm);
      case 0x0d:
        return (packMips(_opOri, rt, rs, 0, 0), uimm);
      case 0x0e:
        return (packMips(_opXori, rt, rs, 0, 0), uimm);
      case 0x0f:
        return (packMips(_opLui, rt, 0, 0, 0), uimm << 16);
      case 0x12: // COP2 (GTE)
        if ((word & 0x02000000) != 0) {
          return (packMips(_opCop2Cmd, 0, 0, 0, 0), word);
        }
        return switch (rs) {
          0x00 => (packMips(_opMfc2, rd, 0, rt, 0), 0),
          0x02 => (packMips(_opCfc2, rd, 0, rt, 0), 0),
          0x04 => (packMips(_opMtc2, rd, 0, rt, 0), 0),
          0x06 => (packMips(_opCtc2, rd, 0, rt, 0), 0),
          _ => null,
        };
      case 0x20:
        return (packMips(_opLb, 0, rs, rt, 0), simm);
      case 0x21:
        return (packMips(_opLh, 0, rs, rt, 0), simm);
      case 0x23:
        return (packMips(_opLw, 0, rs, rt, 0), simm);
      case 0x24:
        return (packMips(_opLbu, 0, rs, rt, 0), simm);
      case 0x25:
        return (packMips(_opLhu, 0, rs, rt, 0), simm);
      case 0x28:
        return (packMips(_opSb, 0, rs, rt, 0), simm);
      case 0x29:
        return (packMips(_opSh, 0, rs, rt, 0), simm);
      case 0x2b:
        return (packMips(_opSw, 0, rs, rt, 0), simm);
      case 0x32:
        return (packMips(_opLwc2, 0, rs, rt, 0), simm);
      case 0x3a:
        return (packMips(_opSwc2, 0, rs, rt, 0), simm);
      default:
        return null;
    }
  }

  /// Decodes the block at [startPc] and caches it. When the first
  /// instruction cannot be decoded, the result is an undecodable block, which
  /// the cache keeps until the page is written.
  _DecodedBlock _decodeBlock(int startPc) {
    final phys0 = startPc & 0x1fffffff;
    final page = phys0 >>> 12;
    final pageEnd = (page + 1) << 12;
    final mem32 = bus.mem32;
    final buf = _buf;
    final offs = _offs;
    var n = 0; // IR op count
    var g = 0; // guest instruction count
    var pc = startPc;
    var hasDelay = false;
    var isPure = true;

    while (n < _maxBlockInsts && g < _maxBlockInsts) {
      final phys = pc & 0x1fffffff;
      if (phys >= pageEnd || phys >= _ramSize) break;
      final word = mem32[phys >>> 2];
      final dec = _decodeWord(word, pc);
      if (dec == null) break;
      var (w0, w1) = dec;
      final op = w0 & 0xff;
      if ((op >= _opSw && op <= _opSb) || (op >= _opCop2Cmd && op <= _opSwc2)) {
        isPure = false;
      }

      if (_isBranch(op)) {
        final dsPhys = (pc + 4) & 0x1fffffff;
        if (n + 2 > _maxBlockInsts || dsPhys >= pageEnd || dsPhys >= _ramSize) {
          break;
        }
        final dsDec = _decodeWord(mem32[dsPhys >>> 2], pc + 4);
        if (dsDec == null) break;
        final dsOp = dsDec.$1 & 0xff;
        if (_isBranch(dsOp) || _isDelayedLoad(dsOp)) break;
        if ((dsOp >= _opSw && dsOp <= _opSb) ||
            (dsOp >= _opCop2Cmd && dsOp <= _opSwc2)) {
          isPure = false;
        }
        buf[n * 2] = w0;
        buf[n * 2 + 1] = w1;
        offs[n] = g;
        buf[(n + 1) * 2] = dsDec.$1;
        buf[(n + 1) * 2 + 1] = dsDec.$2;
        offs[n + 1] = g + 1;
        n += 2;
        g += 2;
        pc = (pc + 8) & 0xffffffff;
        break;
      }

      // Fuse delayed load + nop into immediate load (eliminates nop & delay slot)
      if (_isDelayedLoad(op)) {
        final nextPhys = (pc + 4) & 0x1fffffff;
        if (nextPhys < pageEnd && nextPhys < _ramSize && mem32[nextPhys >>> 2] == 0) {
          final nowOp = switch (op) {
            _opLw => _opLwNow,
            _opLh => _opLhNow,
            _opLhu => _opLhuNow,
            _opLb => _opLbNow,
            _opLbu => _opLbuNow,
            _opMfc2 => _opMfc2Now,
            _opCfc2 => _opCfc2Now,
            _ => op,
          };
          w0 = (w0 & ~0xff) | nowOp;
          buf[n * 2] = w0;
          buf[n * 2 + 1] = w1;
          offs[n] = g;
          n++;
          g += 2;
          pc = (pc + 8) & 0xffffffff;
          continue;
        }
        hasDelay = true;
      }

      // Fuse lui rd, hi + ori/addiu rd, rd, lo into single _opLui (only if no pending delay)
      if (op == _opLui && !hasDelay) {
        final nextPhys = (pc + 4) & 0x1fffffff;
        if (nextPhys < pageEnd && nextPhys < _ramSize) {
          final combined =
              fuseMipsLui((w0 >>> 8) & 31, w1, mem32[nextPhys >>> 2]);
          if (combined != null) {
            buf[n * 2] = w0;
            buf[n * 2 + 1] = combined;
            offs[n] = g;
            n++;
            g += 2;
            pc = (pc + 8) & 0xffffffff;
            continue;
          }
        }
      }

      buf[n * 2] = w0;
      buf[n * 2 + 1] = w1;
      offs[n] = g;
      n++;
      g++;
      pc = (pc + 4) & 0xffffffff;
    }

    if (n == 0) {
      // Mark the instruction so that a write to it drops the failure.
      _blocks.code.mark(phys0, phys0 + 4);
      undecodableBlocks++;
      final block = _DecodedBlock.undecodable(startPc, _blocks.code.versions[page]);
      _blocks.store(phys0, block);
      return block;
    }
    _blocks.code.mark(phys0, phys0 + g * 4);
    blocksDecoded++;
    final code = Int32List(n * 2)..setRange(0, n * 2, buf);
    final guestOff = Uint8List(n)..setRange(0, n, offs);
    final block = _DecodedBlock(startPc, _blocks.code.versions[page], code, guestOff,
        pc, g * 2, g, hasDelay, isPure);
    _blocks.store(phys0, block);
    return block;
  }

  @pragma('vm:unsafe:no-bounds-checks')
  void run(int limit) {
    final cpu = this.cpu;
    final r = cpu.r;
    final cop2 = cpu.cop2;
    final mem32 = bus.mem32;
    final sp32 = bus.scratchPad32;
    // A store to the cache control register in the interpreter changes it.
    var useSp = bus.useScratchPad;
    final blocks = _blocks;
    final codeLines = _blocks.code.lines;
    _DecodedBlock? prevBlock;
    var prevTaken = false;
    var clocks = cpu.clocks;
    var pc = cpu.pc;
    final idle = _idle..reset();
    _yielded = false;

    while (clocks <= limit && !_yielded) {
      if (((cpu.cause & cpu.sr & 0xff00) != 0 && (cpu.sr & 1) != 0) ||
          (cpu.sr & 0x10000) != 0 ||
          cpu.inBranchDelay) {
        _interpret(clocks, pc);
        clocks = cpu.clocks;
        pc = cpu.pc;
        useSp = bus.useScratchPad;
        prevBlock = null;
        continue;
      }

      final phys = pc & 0x1fffffff;
      // The interpreter runs the hooks of R3000.step, the same addresses as PsJit.
      if ((pc & 3) != 0 ||
          phys >= _ramSize ||
          phys == 0xa0 ||
          phys == 0xb0 ||
          phys == 0xc0 ||
          pc == 0x80030000) {
        _interpret(clocks, pc);
        clocks = cpu.clocks;
        pc = cpu.pc;
        useSp = bus.useScratchPad;
        prevBlock = null;
        continue;
      }

      var block = blocks.lookup(prevBlock, prevTaken, pc, phys);
      if (block == null) {
        block = _decodeBlock(pc);
        DecodedBlockCache.link(prevBlock, prevTaken, block);
      }
      if (block.undecodable) {
        _interpret(clocks, pc);
        clocks = cpu.clocks;
        pc = cpu.pc;
        useSp = bus.useScratchPad;
        prevBlock = null;
        continue;
      }

      // When the block does not fit before the deadline, run the part of it
      // that the CPU step would run: the guest instructions up to the first
      // one that starts after [limit], each taking 2 clocks.
      final code = block.code;
      var len = code.length;
      var cut = false;
      if (clocks + block.clocks > limit + 2) {
        final fit = ((limit - clocks) >> 1) + 1;
        final offs = block.guestOff;
        var j = 0;
        while (j + 1 < offs.length && offs[j + 1] <= fit) {
          j++;
        }
        // run the ops before the first one that ends after [fit]
        len = j * 2;
        if (len == 0) {
          _interpret(clocks, pc);
          clocks = cpu.clocks;
          pc = cpu.pc;
          useSp = bus.useScratchPad;
          prevBlock = null;
          idle.reset();
          continue;
        }
        cut = true;
      }

      // A load of the previous instruction still pending lands after the
      // first instruction of the block, as in the CPU step.
      var dReg = cpu.nextDelayReg;
      var dVal = cpu.nextDelayVal;
      final hasDelay = block.hasDelay || dReg != 0;
      if (dReg != 0) {
        cpu.nextDelayReg = 0;
        cpu.nextDelayVal = 0;
      }
      var nextReg = 0;
      var nextVal = 0;
      var taken = false;
      var targetPc = block.endPc;
      var bailed = false;
      var bailIdx = 0;

      for (var i = 0; i < len; i += 2) {
        final w0 = code[i];
        final w1 = code[i + 1];
        final op = w0 & 0xff;
        nextReg = 0;

        switch (op) {
          case _opNop:
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opAddu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = (r[rs] + r[rt]) & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSubu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = (r[rs] - r[rt]) & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opAnd:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = r[rs] & r[rt];
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opOr:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = r[rs] | r[rt];
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opXor:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = r[rs] ^ r[rt];
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opNor:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = ~(r[rs] | r[rt]) & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSlt:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = r[rs].toSigned(32) < r[rt].toSigned(32) ? 1 : 0;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSltu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = r[rs] < r[rt] ? 1 : 0;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSll:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = (w0 >>> 23) & 31;
            final v = (r[rt] << sh) & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSrl:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = (w0 >>> 23) & 31;
            final v = r[rt] >>> sh;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSra:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = (w0 >>> 23) & 31;
            final v = (r[rt].toSigned(32) >> sh) & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSllv:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = (r[rt] << (r[rs] & 31)) & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSrlv:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = r[rt] >>> (r[rs] & 31);
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSrav:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = (r[rt].toSigned(32) >> (r[rs] & 31)) & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opAdd:
            final rd = (w0 >>> 8) & 31;
            final a = r[(w0 >>> 13) & 31];
            final b = r[(w0 >>> 18) & 31];
            final v = (a + b) & 0xffffffff;
            if ((~(a ^ b) & (v ^ a) & 0x80000000) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSub:
            final rd = (w0 >>> 8) & 31;
            final a = r[(w0 >>> 13) & 31];
            final b = r[(w0 >>> 18) & 31];
            final v = (a - b) & 0xffffffff;
            if (((a ^ b) & (v ^ a) & 0x80000000) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opAddi:
            final rd = (w0 >>> 8) & 31;
            final a = r[(w0 >>> 13) & 31];
            final b = w1 & 0xffffffff;
            final v = (a + b) & 0xffffffff;
            if ((~(a ^ b) & (v ^ a) & 0x80000000) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opAddiu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final v = (r[rs] + w1) & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opAndi:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final v = r[rs] & w1;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opOri:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final v = r[rs] | w1;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opXori:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final v = r[rs] ^ w1;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSlti:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final v = r[rs].toSigned(32) < w1 ? 1 : 0;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opSltiu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final v = r[rs] < (w1 & 0xffffffff) ? 1 : 0;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = v;
          case _opLui:
            final rd = (w0 >>> 8) & 31;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = w1 & 0xffffffff;
          case _opLwNow:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if ((addr & 3) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            int v;
            if (p < _ramSize) {
              v = mem32[p >>> 2];
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              v = sp32[(p & 0x3ff) >>> 2];
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rt != 0) r[rt] = v;
          case _opLhNow:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if ((addr & 1) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            int h;
            if (p < _ramSize) {
              h = (mem32[p >>> 2] >>> ((p & 2) << 3)) & 0xffff;
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              final o = p & 0x3ff;
              h = (sp32[o >>> 2] >>> ((o & 2) << 3)) & 0xffff;
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rt != 0) r[rt] = h.toSigned(16) & 0xffffffff;
          case _opLhuNow:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if ((addr & 1) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            int v;
            if (p < _ramSize) {
              v = (mem32[p >>> 2] >>> ((p & 2) << 3)) & 0xffff;
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              final o = p & 0x3ff;
              v = (sp32[o >>> 2] >>> ((o & 2) << 3)) & 0xffff;
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rt != 0) r[rt] = v;
          case _opLbNow:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            int b;
            if (p < _ramSize) {
              b = (mem32[p >>> 2] >>> ((p & 3) << 3)) & 0xff;
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              b = (sp32[(p & 0x3ff) >>> 2] >>> ((p & 3) << 3)) & 0xff;
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rt != 0) r[rt] = b.toSigned(8) & 0xffffffff;
          case _opLbuNow:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            int v;
            if (p < _ramSize) {
              v = (mem32[p >>> 2] >>> ((p & 3) << 3)) & 0xff;
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              v = (sp32[(p & 0x3ff) >>> 2] >>> ((p & 3) << 3)) & 0xff;
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rt != 0) r[rt] = v;
          case _opLw:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if ((addr & 3) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            if (p < _ramSize) {
              nextVal = mem32[p >>> 2];
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              nextVal = sp32[(p & 0x3ff) >>> 2];
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            nextReg = rt;
            if (dReg != 0 && dReg != rt) r[dReg] = dVal;
            dReg = 0;
          case _opLh:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if ((addr & 1) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            int h;
            if (p < _ramSize) {
              h = (mem32[p >>> 2] >>> ((p & 2) << 3)) & 0xffff;
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              final o = p & 0x3ff;
              h = (sp32[o >>> 2] >>> ((o & 2) << 3)) & 0xffff;
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            nextVal = h.toSigned(16) & 0xffffffff;
            nextReg = rt;
            if (dReg != 0 && dReg != rt) r[dReg] = dVal;
            dReg = 0;
          case _opLhu:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if ((addr & 1) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            if (p < _ramSize) {
              nextVal = (mem32[p >>> 2] >>> ((p & 2) << 3)) & 0xffff;
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              final o = p & 0x3ff;
              nextVal = (sp32[o >>> 2] >>> ((o & 2) << 3)) & 0xffff;
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            nextReg = rt;
            if (dReg != 0 && dReg != rt) r[dReg] = dVal;
            dReg = 0;
          case _opLb:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            int b;
            if (p < _ramSize) {
              b = (mem32[p >>> 2] >>> ((p & 3) << 3)) & 0xff;
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              b = (sp32[(p & 0x3ff) >>> 2] >>> ((p & 3) << 3)) & 0xff;
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            nextVal = b.toSigned(8) & 0xffffffff;
            nextReg = rt;
            if (dReg != 0 && dReg != rt) r[dReg] = dVal;
            dReg = 0;
          case _opLbu:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if (p < _ramSize) {
              nextVal = (mem32[p >>> 2] >>> ((p & 3) << 3)) & 0xff;
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              nextVal = (sp32[(p & 0x3ff) >>> 2] >>> ((p & 3) << 3)) & 0xff;
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            nextReg = rt;
            if (dReg != 0 && dReg != rt) r[dReg] = dVal;
            dReg = 0;
          case _opSw:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if ((addr & 3) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            if (p < _ramSize) {
              if (codeLines[p >>> DecodedCodeMap.lineShift] != 0) { bailed = true; bailIdx = i >>> 1; break; }
              mem32[p >>> 2] = r[rt];
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              sp32[(p & 0x3ff) >>> 2] = r[rt];
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opSh:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if ((addr & 1) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            final v = r[rt];
            if (p < _ramSize) {
              if (codeLines[p >>> DecodedCodeMap.lineShift] != 0) { bailed = true; bailIdx = i >>> 1; break; }
              final sh = (p & 2) << 3;
              mem32[p >>> 2] = (mem32[p >>> 2] & ~(0xffff << sh)) | ((v & 0xffff) << sh);
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              final o = p & 0x3ff;
              final sh = (o & 2) << 3;
              sp32[o >>> 2] = (sp32[o >>> 2] & ~(0xffff << sh)) | ((v & 0xffff) << sh);
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opSb:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if (p < _ramSize) {
              if (codeLines[p >>> DecodedCodeMap.lineShift] != 0) { bailed = true; bailIdx = i >>> 1; break; }
              final sh = (p & 3) << 3;
              mem32[p >>> 2] = (mem32[p >>> 2] & ~(0xff << sh)) | ((r[rt] & 0xff) << sh);
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              final o = p & 0x3ff, sh = (o & 3) << 3;
              sp32[o >>> 2] = (sp32[o >>> 2] & ~(0xff << sh)) | ((r[rt] & 0xff) << sh);
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opMfhi:
            final rd = (w0 >>> 8) & 31;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = cpu.hi;
          case _opMflo:
            final rd = (w0 >>> 8) & 31;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = cpu.lo;
          case _opMthi:
            final rs = (w0 >>> 13) & 31;
            cpu.hi = r[rs];
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opMtlo:
            final rs = (w0 >>> 13) & 31;
            cpu.lo = r[rs];
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opMult:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final prod = r[rs].toSigned(32) * r[rt].toSigned(32);
            cpu.lo = prod & 0xffffffff;
            cpu.hi = (prod >>> 32) & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opMultu:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final prod = r[rs] * r[rt];
            cpu.lo = prod & 0xffffffff;
            cpu.hi = (prod >>> 32) & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opDiv:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final n = r[rs].toSigned(32);
            final d = r[rt].toSigned(32);
            if (d == 0) {
              cpu.hi = n & 0xffffffff;
              cpu.lo = n >= 0 ? 0xffffffff : 1;
            } else if (n == -0x80000000 && d == -1) {
              cpu.lo = 0x80000000;
              cpu.hi = 0;
            } else {
              cpu.lo = (n ~/ d) & 0xffffffff;
              cpu.hi = (n.remainder(d)) & 0xffffffff;
            }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opDivu:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final n = r[rs];
            final d = r[rt];
            if (d == 0) {
              cpu.hi = n;
              cpu.lo = 0xffffffff;
            } else {
              cpu.lo = n ~/ d;
              cpu.hi = n % d;
            }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opCop2Cmd:
            cop2.execCmd(w1 & 0xffffffff);
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opMfc2:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            nextVal = cop2.readReg(rd);
            nextReg = rt;
            if (dReg != 0 && dReg != rt) r[dReg] = dVal;
            dReg = 0;
          case _opCfc2:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            nextVal = cop2.readCtrl(rd);
            nextReg = rt;
            if (dReg != 0 && dReg != rt) r[dReg] = dVal;
            dReg = 0;
          case _opMfc2Now:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = cop2.readReg(rd);
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rt != 0) r[rt] = v;
          case _opCfc2Now:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final v = cop2.readCtrl(rd);
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rt != 0) r[rt] = v;
          case _opMtc2:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            cop2.writeReg(rd, r[rt]);
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opCtc2:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            cop2.writeCtrl(rd, r[rt]);
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opLwc2:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if ((addr & 3) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            int v;
            if (p < _ramSize) {
              v = mem32[p >>> 2];
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              v = sp32[(p & 0x3ff) >>> 2];
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            cop2.writeReg(rt, v);
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opSwc2:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            final p = addr & 0x1fffffff;
            if ((addr & 3) != 0) { bailed = true; bailIdx = i >>> 1; break; }
            final v = cop2.readReg(rt);
            if (p < _ramSize) {
              if (codeLines[p >>> DecodedCodeMap.lineShift] != 0) { bailed = true; bailIdx = i >>> 1; break; }
              mem32[p >>> 2] = v;
            } else if (useSp && (addr & 0x20000000) == 0 && p >= 0x1f800000 && p < 0x1f800400) {
              sp32[(p & 0x3ff) >>> 2] = v;
            } else {
              bailed = true; bailIdx = i >>> 1; break;
            }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opBeq:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (r[rs] == r[rt]) { taken = true; targetPc = w1 & 0xffffffff; }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opBne:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (r[rs] != r[rt]) { taken = true; targetPc = w1 & 0xffffffff; }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opBlez:
            final rs = (w0 >>> 13) & 31;
            if (r[rs].toSigned(32) <= 0) { taken = true; targetPc = w1 & 0xffffffff; }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opBgtz:
            final rs = (w0 >>> 13) & 31;
            if (r[rs].toSigned(32) > 0) { taken = true; targetPc = w1 & 0xffffffff; }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opBltz:
            final rs = (w0 >>> 13) & 31;
            if (r[rs].toSigned(32) < 0) { taken = true; targetPc = w1 & 0xffffffff; }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opBgez:
            final rs = (w0 >>> 13) & 31;
            if (r[rs].toSigned(32) >= 0) { taken = true; targetPc = w1 & 0xffffffff; }
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opJ:
            taken = true;
            targetPc = w1 & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opJal:
            taken = true;
            targetPc = w1 & 0xffffffff;
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            r[31] = (pc + block.guestOff[i >>> 1] * 4 + 8) & 0xffffffff;
          case _opJr:
            final rs = (w0 >>> 13) & 31;
            taken = true;
            targetPc = r[rs];
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
          case _opJalr:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            taken = true;
            targetPc = r[rs];
            if (hasDelay && dReg != 0) { r[dReg] = dVal; dReg = 0; }
            if (rd != 0) r[rd] = w1 & 0xffffffff;
        }

        if (bailed) {
          prevBlock = null;
          final gOff = block.guestOff[bailIdx];
          final curPc = (pc + gOff * 4) & 0xffffffff;
          clocks += gOff * 2;
          blockInsts += gOff;
          cpu.clocks = clocks;
          cpu.pc = curPc;
          cpu.nextPc = (taken ? targetPc : (curPc + 4)) & 0xffffffff;
          // the delay slot of a branch, taken or not, as the CPU step marks it
          if (bailIdx > 0 && _isBranch(code[(bailIdx - 1) * 2] & 0xff)) {
            cpu.inBranchDelay = true;
            cpu.inBranchTaken = taken;
          }
          if (dReg != 0) {
            cpu.nextDelayReg = dReg;
            cpu.nextDelayVal = dVal;
          }
          r[0] = 0;
          // A store into decoded code drops its page through the bus.
          cpu.step();
          clocks = cpu.clocks;
          pc = cpu.pc;
          useSp = bus.useScratchPad;
          fallbackInsts++;
          break;
        }

        if (nextReg != 0) {
          dReg = nextReg;
          dVal = nextVal;
        }
      }

      if (cut && !bailed) {
        final gOff = block.guestOff[len >>> 1];
        final curPc = (pc + gOff * 4) & 0xffffffff;
        clocks += gOff * 2;
        blockInsts += gOff;
        cpu.pc = curPc;
        cpu.nextPc = (taken ? targetPc : (curPc + 4)) & 0xffffffff;
        if (_isBranch(code[len - 2] & 0xff)) {
          cpu.inBranchDelay = true;
          cpu.inBranchTaken = taken;
        }
        if (dReg != 0) {
          cpu.nextDelayReg = dReg;
          cpu.nextDelayVal = dVal;
        }
        r[0] = 0;
        pc = curPc;
        prevBlock = null;
        idle.reset();
        continue;
      }

      if (!bailed) {
        if (dReg != 0) {
          cpu.nextDelayReg = dReg;
          cpu.nextDelayVal = dVal;
        }
        r[0] = 0;
        clocks += block.clocks;
        blockInsts += block.guestCount;
        if (taken && targetPc == pc && block.isPure && dReg == 0) {
          if (idle.repeats(pc, r) && clocks + block.clocks <= limit + 2) {
            // Pure self-loop with identical registers: fast-forward to limit without overshooting.
            final rem = limit + 2 - clocks;
            final iters = rem ~/ block.clocks;
            clocks += iters * block.clocks;
            idle.reset();
          }
        } else {
          idle.reset();
        }
        pc = targetPc;
        prevBlock = block;
        prevTaken = taken;
      } else {
        idle.reset();
      }
    }

    cpu.clocks = clocks;
    cpu.pc = pc;
    if (!cpu.inBranchDelay) cpu.nextPc = (pc + 4) & 0xffffffff;
  }
}
