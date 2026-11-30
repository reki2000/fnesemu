import 'dart:typed_data';

import '../../util/decoded_code_map.dart';
import 'bus.dart';
import 'cpu.dart';

/// Compact pre-decoded basic-block interpreter for N64 VR4300.
/// Each IR instruction is packed into 2 int32 words:
///   w0: op (0..7) | rd (8..12) | rs (13..17) | rt (18..22) | shamt (23..27)
///   w1: sign/zero-extended immediate, branch target PC, or raw COP1 word
final class _N64Block {
  final int startPc;
  final int pageVer;
  final Int32List code;
  final Uint8List guestOff;
  final int endPc;
  final int guestCount;
  final bool usesCop1;
  final bool isPure;
  _N64Block? nextTaken;
  _N64Block? nextFallthrough;

  _N64Block(
      this.startPc,
      this.pageVer,
      this.code,
      this.guestOff,
      this.endPc,
      this.guestCount,
      this.usesCop1,
      this.isPure);

  /// A block for a start address whose first instruction cannot be decoded,
  /// so that later visits leave to the interpreter without decoding again.
  _N64Block.undecodable(this.startPc, this.pageVer)
      : code = _noCode,
        guestOff = _noOffsets,
        endPc = startPc,
        guestCount = 0,
        usesCop1 = false,
        isPure = false;

  static final _noCode = Int32List(0);
  static final _noOffsets = Uint8List(0);

  /// Whether this block stands for an address that cannot be decoded.
  bool get undecodable => guestCount == 0;
}

final class N64DecodedBlockRunner {
  static const int _opNop = 0;
  static const int _opAddu = 1;
  static const int _opSubu = 2;
  static const int _opDaddu = 3;
  static const int _opDsubu = 4;
  static const int _opAnd = 5;
  static const int _opOr = 6;
  static const int _opXor = 7;
  static const int _opNor = 8;
  static const int _opSlt = 9;
  static const int _opSltu = 10;
  static const int _opSll = 11;
  static const int _opSrl = 12;
  static const int _opSra = 13;
  static const int _opSllv = 14;
  static const int _opSrlv = 15;
  static const int _opSrav = 16;
  static const int _opDsll = 17;
  static const int _opDsrl = 18;
  static const int _opDsra = 19;
  static const int _opDsll32 = 20;
  static const int _opDsrl32 = 21;
  static const int _opDsra32 = 22;
  static const int _opDsllv = 23;
  static const int _opDsrlv = 24;
  static const int _opDsrav = 25;
  static const int _opAddiu = 26;
  static const int _opDaddiu = 27;
  static const int _opAndi = 28;
  static const int _opOri = 29;
  static const int _opXori = 30;
  static const int _opSlti = 31;
  static const int _opSltiu = 32;
  static const int _opLui = 33;
  // Loads (no load delay slot on VR4300)
  static const int _opLb = 34;
  static const int _opLbu = 35;
  static const int _opLh = 36;
  static const int _opLhu = 37;
  static const int _opLw = 38;
  static const int _opLwu = 39;
  static const int _opLd = 40;
  // Stores
  static const int _opSb = 41;
  static const int _opSh = 42;
  static const int _opSw = 43;
  static const int _opSd = 44;
  // HI/LO & mul/div
  static const int _opMfhi = 45;
  static const int _opMflo = 46;
  static const int _opMthi = 47;
  static const int _opMtlo = 48;
  static const int _opMult = 49;
  static const int _opMultu = 50;
  static const int _opDiv = 51;
  static const int _opDivu = 52;
  // COP1 (FPU)
  static const int _opMfc1 = 53;
  static const int _opDmfc1 = 54;
  static const int _opCfc1 = 55;
  static const int _opMtc1 = 56;
  static const int _opDmtc1 = 57;
  static const int _opCtc1 = 58;
  static const int _opCop1Exec = 59;
  static const int _opLwc1 = 60;
  static const int _opLdc1 = 61;
  static const int _opSwc1 = 62;
  static const int _opSdc1 = 63;
  // Terminators (followed by 1 delay-slot instruction in the block)
  static const int _opBeq = 64;
  static const int _opBne = 65;
  static const int _opBlez = 66;
  static const int _opBgtz = 67;
  static const int _opBltz = 68;
  static const int _opBgez = 69;
  static const int _opBeql = 70;
  static const int _opBnel = 71;
  static const int _opBlezl = 72;
  static const int _opBgtzl = 73;
  static const int _opBltzl = 74;
  static const int _opBgezl = 75;
  static const int _opBc1f = 76;
  static const int _opBc1t = 77;
  static const int _opBc1fl = 78;
  static const int _opBc1tl = 79;
  static const int _opJ = 80;
  static const int _opJal = 81;
  static const int _opJr = 82;
  static const int _opJalr = 83;

  static const int _ramSize = 0x800000; // 8 MiB
  static const int _maxBlockInsts = 40;

  final Vr4300 cpu;
  final N64Bus bus;
  final List<_N64Block?> _cache =
      List<_N64Block?>.filled(_ramSize >> 2, null);
  final _code = DecodedCodeMap(_ramSize);
  final Int64List _snap = Int64List(32);
  final Int32List _buf = Int32List(_maxBlockInsts * 2);
  final Uint8List _offs = Uint8List(_maxBlockInsts);

  int blockInsts = 0;
  int fallbackInsts = 0;
  int blocksDecoded = 0;

  /// the start addresses that were found not decodable
  int undecodableBlocks = 0;

  N64DecodedBlockRunner(this.cpu, this.bus) {
    bus.decodedCode = _code;
  }

  /// Drops every decoded block, for a reset or a loaded state.
  void invalidateAll() => _code.invalidateAll();

  static int _pack(int op, int rd, int rs, int rt, int shamt) =>
      op | (rd << 8) | (rs << 13) | (rt << 18) | (shamt << 23);

  static bool _isBranch(int op) => op >= _opBeq;
  static bool _isCop1Op(int op) =>
      (op >= _opMfc1 && op <= _opSdc1) ||
      (op >= _opBc1f && op <= _opBc1tl);

  (int, int)? _decodeWord(int word, int pc) {
    if (word == 0) return (_pack(_opNop, 0, 0, 0, 0), 0);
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
          0x00 => (_pack(_opSll, rd, 0, rt, shamt), 0),
          0x02 => (_pack(_opSrl, rd, 0, rt, shamt), 0),
          0x03 => (_pack(_opSra, rd, 0, rt, shamt), 0),
          0x04 => (_pack(_opSllv, rd, rs, rt, 0), 0),
          0x06 => (_pack(_opSrlv, rd, rs, rt, 0), 0),
          0x07 => (_pack(_opSrav, rd, rs, rt, 0), 0),
          0x08 => (_pack(_opJr, 0, rs, 0, 0), 0),
          0x09 => (_pack(_opJalr, rd, rs, 0, 0), (pc + 8) & 0xffffffff),
          0x10 => (_pack(_opMfhi, rd, 0, 0, 0), 0),
          0x11 => (_pack(_opMthi, 0, rs, 0, 0), 0),
          0x12 => (_pack(_opMflo, rd, 0, 0, 0), 0),
          0x13 => (_pack(_opMtlo, 0, rs, 0, 0), 0),
          0x14 => (_pack(_opDsllv, rd, rs, rt, 0), 0),
          0x16 => (_pack(_opDsrlv, rd, rs, rt, 0), 0),
          0x17 => (_pack(_opDsrav, rd, rs, rt, 0), 0),
          0x18 => (_pack(_opMult, 0, rs, rt, 0), 0),
          0x19 => (_pack(_opMultu, 0, rs, rt, 0), 0),
          0x1a => (_pack(_opDiv, 0, rs, rt, 0), 0),
          0x1b => (_pack(_opDivu, 0, rs, rt, 0), 0),
          0x21 => (_pack(_opAddu, rd, rs, rt, 0), 0),
          0x23 => (_pack(_opSubu, rd, rs, rt, 0), 0),
          0x24 => (_pack(_opAnd, rd, rs, rt, 0), 0),
          0x25 => (_pack(_opOr, rd, rs, rt, 0), 0),
          0x26 => (_pack(_opXor, rd, rs, rt, 0), 0),
          0x27 => (_pack(_opNor, rd, rs, rt, 0), 0),
          0x2a => (_pack(_opSlt, rd, rs, rt, 0), 0),
          0x2b => (_pack(_opSltu, rd, rs, rt, 0), 0),
          0x2d => (_pack(_opDaddu, rd, rs, rt, 0), 0),
          0x2f => (_pack(_opDsubu, rd, rs, rt, 0), 0),
          0x38 => (_pack(_opDsll, rd, 0, rt, shamt), 0),
          0x3a => (_pack(_opDsrl, rd, 0, rt, shamt), 0),
          0x3b => (_pack(_opDsra, rd, 0, rt, shamt), 0),
          0x3c => (_pack(_opDsll32, rd, 0, rt, shamt), 0),
          0x3e => (_pack(_opDsrl32, rd, 0, rt, shamt), 0),
          0x3f => (_pack(_opDsra32, rd, 0, rt, shamt), 0),
          _ => null,
        };
      case 0x01:
        final target = (pc + 4 + (simm << 2)) & 0xffffffff;
        return switch (rt) {
          0x00 => (_pack(_opBltz, 0, rs, 0, 0), target),
          0x01 => (_pack(_opBgez, 0, rs, 0, 0), target),
          0x02 => (_pack(_opBltzl, 0, rs, 0, 0), target),
          0x03 => (_pack(_opBgezl, 0, rs, 0, 0), target),
          _ => null,
        };
      case 0x02:
        final target = ((pc + 4) & 0xf0000000) | ((word & 0x03ffffff) << 2);
        return (_pack(_opJ, 0, 0, 0, 0), target);
      case 0x03:
        final target = ((pc + 4) & 0xf0000000) | ((word & 0x03ffffff) << 2);
        return (_pack(_opJal, 31, 0, 0, 0), target);
      case 0x04:
        return (_pack(_opBeq, 0, rs, rt, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x05:
        return (_pack(_opBne, 0, rs, rt, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x06:
        return (_pack(_opBlez, 0, rs, 0, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x07:
        return (_pack(_opBgtz, 0, rs, 0, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x09:
        return (_pack(_opAddiu, rt, rs, 0, 0), simm);
      case 0x0a:
        return (_pack(_opSlti, rt, rs, 0, 0), simm);
      case 0x0b:
        return (_pack(_opSltiu, rt, rs, 0, 0), simm);
      case 0x0c:
        return (_pack(_opAndi, rt, rs, 0, 0), uimm);
      case 0x0d:
        return (_pack(_opOri, rt, rs, 0, 0), uimm);
      case 0x0e:
        return (_pack(_opXori, rt, rs, 0, 0), uimm);
      case 0x0f:
        return (_pack(_opLui, rt, 0, 0, 0), uimm << 16);
      case 0x11: // COP1 (FPU)
        return switch (rs) {
          0x00 => (_pack(_opMfc1, rd, 0, rt, 0), 0),
          0x01 => (_pack(_opDmfc1, rd, 0, rt, 0), 0),
          0x02 => (_pack(_opCfc1, rd, 0, rt, 0), 0),
          0x04 => (_pack(_opMtc1, rd, 0, rt, 0), 0),
          0x05 => (_pack(_opDmtc1, rd, 0, rt, 0), 0),
          0x06 => (_pack(_opCtc1, rd, 0, rt, 0), 0),
          0x08 => switch (rt & 3) {
              0 => (_pack(_opBc1f, 0, 0, 0, 0), (pc + 4 + (simm << 2)) & 0xffffffff),
              1 => (_pack(_opBc1t, 0, 0, 0, 0), (pc + 4 + (simm << 2)) & 0xffffffff),
              2 => (_pack(_opBc1fl, 0, 0, 0, 0), (pc + 4 + (simm << 2)) & 0xffffffff),
              _ => (_pack(_opBc1tl, 0, 0, 0, 0), (pc + 4 + (simm << 2)) & 0xffffffff),
            },
          >= 0x10 => (_pack(_opCop1Exec, 0, 0, 0, 0), word),
          _ => null,
        };
      case 0x14:
        return (_pack(_opBeql, 0, rs, rt, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x15:
        return (_pack(_opBnel, 0, rs, rt, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x16:
        return (_pack(_opBlezl, 0, rs, 0, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x17:
        return (_pack(_opBgtzl, 0, rs, 0, 0), (pc + 4 + (simm << 2)) & 0xffffffff);
      case 0x19:
        return (_pack(_opDaddiu, rt, rs, 0, 0), simm);
      case 0x20:
        return (_pack(_opLb, 0, rs, rt, 0), simm);
      case 0x21:
        return (_pack(_opLh, 0, rs, rt, 0), simm);
      case 0x23:
        return (_pack(_opLw, 0, rs, rt, 0), simm);
      case 0x24:
        return (_pack(_opLbu, 0, rs, rt, 0), simm);
      case 0x25:
        return (_pack(_opLhu, 0, rs, rt, 0), simm);
      case 0x27:
        return (_pack(_opLwu, 0, rs, rt, 0), simm);
      case 0x28:
        return (_pack(_opSb, 0, rs, rt, 0), simm);
      case 0x29:
        return (_pack(_opSh, 0, rs, rt, 0), simm);
      case 0x2b:
        return (_pack(_opSw, 0, rs, rt, 0), simm);
      case 0x31:
        return (_pack(_opLwc1, 0, rs, rt, 0), simm);
      case 0x35:
        return (_pack(_opLdc1, 0, rs, rt, 0), simm);
      case 0x37:
        return (_pack(_opLd, 0, rs, rt, 0), simm);
      case 0x39:
        return (_pack(_opSwc1, 0, rs, rt, 0), simm);
      case 0x3d:
        return (_pack(_opSdc1, 0, rs, rt, 0), simm);
      case 0x3f:
        return (_pack(_opSd, 0, rs, rt, 0), simm);
      default:
        return null;
    }
  }

  /// Decodes the block at [startPc] and caches it. When the first
  /// instruction cannot be decoded, the result is an undecodable block, which
  /// the cache keeps until the page is written.
  _N64Block _decodeBlock(int startPc) {
    final phys0 = startPc & 0x1fffffff;
    final page = phys0 >>> 12;
    final pageEnd = (page + 1) << 12;
    final ramData = bus.ramData;
    final buf = _buf;
    final offs = _offs;
    var n = 0;
    var g = 0;
    var pc = startPc;
    var usesCop1 = false;
    var isPure = true;

    while (n < _maxBlockInsts && g < _maxBlockInsts) {
      final phys = pc & 0x1fffffff;
      if (phys >= pageEnd || phys >= _ramSize) break;
      final word = ramData.getUint32(phys);
      final dec = _decodeWord(word, pc);
      if (dec == null) break;
      final (w0, w1) = dec;
      final op = w0 & 0xff;
      if (_isCop1Op(op)) usesCop1 = true;
      if ((op >= _opSb && op <= _opSd) ||
          op == _opSwc1 ||
          op == _opSdc1 ||
          op == _opMtc1 ||
          op == _opDmtc1 ||
          op == _opCtc1 ||
          op == _opCop1Exec) {
        isPure = false;
      }

      if (_isBranch(op)) {
        final dsPhys = (pc + 4) & 0x1fffffff;
        if (n + 2 > _maxBlockInsts || dsPhys >= pageEnd || dsPhys >= _ramSize) {
          break;
        }
        final dsDec = _decodeWord(ramData.getUint32(dsPhys), pc + 4);
        if (dsDec == null) break;
        final dsOp = dsDec.$1 & 0xff;
        if (_isBranch(dsOp)) break;
        if (_isCop1Op(dsOp)) usesCop1 = true;
        if ((dsOp >= _opSb && dsOp <= _opSd) ||
            dsOp == _opSwc1 ||
            dsOp == _opSdc1 ||
            dsOp == _opMtc1 ||
            dsOp == _opDmtc1 ||
            dsOp == _opCtc1 ||
            dsOp == _opCop1Exec) {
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

      // Fuse lui rd, hi + ori/addiu rd, rd, lo into single _opLui (32-bit sign-extended)
      if (op == _opLui) {
        final nextPhys = (pc + 4) & 0x1fffffff;
        if (nextPhys < pageEnd && nextPhys < _ramSize) {
          final nextWord = ramData.getUint32(nextPhys);
          final nextPrim = nextWord >>> 26;
          final rd = (w0 >>> 8) & 31;
          if (rd != 0 &&
              (nextPrim == 0x0d || nextPrim == 0x09) &&
              ((nextWord >>> 21) & 31) == rd &&
              ((nextWord >>> 16) & 31) == rd) {
            final lo = nextPrim == 0x0d
                ? (nextWord & 0xffff)
                : (nextWord & 0xffff).toSigned(16);
            final combined = nextPrim == 0x0d ? (w1 | lo) : ((w1 + lo) & 0xffffffff);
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
      _code.mark(phys0, phys0 + 4);
      undecodableBlocks++;
      final block = _N64Block.undecodable(startPc, _code.versions[page]);
      _cache[phys0 >>> 2] = block;
      return block;
    }
    _code.mark(phys0, phys0 + g * 4);
    blocksDecoded++;
    final code = Int32List(n * 2)..setRange(0, n * 2, buf);
    final guestOff = Uint8List(n)..setRange(0, n, offs);
    final block = _N64Block(
        startPc, _code.versions[page], code, guestOff, pc, g, usesCop1, isPure);
    _cache[phys0 >>> 2] = block;
    return block;
  }

  /// Runs compiled blocks up to [budget] clocks. Returns true if at least one
  /// instruction ran, false if the caller should fall back to [Vr4300.step].
  @pragma('vm:unsafe:no-bounds-checks')
  bool run(int budget) {
    if (budget <= 0) return false;
    final cpu = this.cpu;
    if (!cpu.prepareCompiled()) return false;

    final r = cpu.r.values;
    final fpu = cpu.fpu;
    final ram = bus.ram;
    final ramData = bus.ramData;
    final cache = _cache;
    final pageVer = _code.versions;
    final codeLines = _code.lines;
    final snap = _snap;
    final cu1 = (cpu.cop0[12] & (1 << 29)) != 0;
    final hasWatch = bus.hasRdramWatch;

    var pc = cpu.pc;
    var spent = 0;
    _N64Block? prevBlock;
    var prevTaken = false;
    var idleCheckPc = -1;

    while (spent < budget) {
      if ((pc & 0xc0000003) != 0x80000000) break;
      final phys = pc & 0x1fffffff;
      if (phys >= _ramSize) break;
      if (hasWatch) bus.touchRdram(phys, 4);

      var block = prevBlock == null
          ? null
          : (prevTaken ? prevBlock.nextTaken : prevBlock.nextFallthrough);
      final page = phys >>> 12;
      if (block == null || block.startPc != pc || block.pageVer != pageVer[page]) {
        final slot = phys >>> 2;
        block = cache[slot];
        if (block == null || block.startPc != pc || block.pageVer != pageVer[page]) {
          block = _decodeBlock(pc);
        }
        if (block.undecodable) break;
        if (prevBlock != null) {
          if (prevTaken) {
            prevBlock.nextTaken = block;
          } else {
            prevBlock.nextFallthrough = block;
          }
        }
      }

      if (block.usesCop1 && !cu1) break;
      if (spent + block.guestCount > budget) break;

      final code = block.code;
      final len = code.length;
      var taken = false;
      var annulled = false;
      var targetPc = block.endPc;
      var bailed = false;
      var bailIdx = 0;

      for (var i = 0; i < len; i += 2) {
        final w0 = code[i];
        final w1 = code[i + 1];
        final op = w0 & 0xff;

        switch (op) {
          case _opNop:
            break;
          case _opAddu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = (r[rs] + r[rt]).toSigned(32);
          case _opSubu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = (r[rs] - r[rt]).toSigned(32);
          case _opDaddu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = r[rs] + r[rt];
          case _opDsubu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = r[rs] - r[rt];
          case _opAnd:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = r[rs] & r[rt];
          case _opOr:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = r[rs] | r[rt];
          case _opXor:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = r[rs] ^ r[rt];
          case _opNor:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = ~(r[rs] | r[rt]);
          case _opSlt:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = r[rs] < r[rt] ? 1 : 0;
          case _opSltu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = ltu(r[rs], r[rt]) ? 1 : 0;
          case _opSll:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = (w0 >>> 23) & 31;
            if (rd != 0) r[rd] = (r[rt] << sh).toSigned(32);
          case _opSrl:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = (w0 >>> 23) & 31;
            if (rd != 0) r[rd] = ((r[rt] & 0xffffffff) >>> sh).toSigned(32);
          case _opSra:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = (w0 >>> 23) & 31;
            if (rd != 0) r[rd] = r[rt].toSigned(32) >> sh;
          case _opSllv:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = (r[rt] << (r[rs] & 31)).toSigned(32);
          case _opSrlv:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = ((r[rt] & 0xffffffff) >>> (r[rs] & 31)).toSigned(32);
          case _opSrav:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = r[rt].toSigned(32) >> (r[rs] & 31);
          case _opDsll:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = (w0 >>> 23) & 31;
            if (rd != 0) r[rd] = r[rt] << sh;
          case _opDsrl:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = (w0 >>> 23) & 31;
            if (rd != 0) r[rd] = r[rt] >>> sh;
          case _opDsra:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = (w0 >>> 23) & 31;
            if (rd != 0) r[rd] = r[rt] >> sh;
          case _opDsll32:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = ((w0 >>> 23) & 31) + 32;
            if (rd != 0) r[rd] = r[rt] << sh;
          case _opDsrl32:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = ((w0 >>> 23) & 31) + 32;
            if (rd != 0) r[rd] = r[rt] >>> sh;
          case _opDsra32:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            final sh = ((w0 >>> 23) & 31) + 32;
            if (rd != 0) r[rd] = r[rt] >> sh;
          case _opDsllv:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = r[rt] << (r[rs] & 63);
          case _opDsrlv:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = r[rt] >>> (r[rs] & 63);
          case _opDsrav:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd != 0) r[rd] = r[rt] >> (r[rs] & 63);
          case _opAddiu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            if (rd != 0) r[rd] = (r[rs] + w1).toSigned(32);
          case _opDaddiu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            if (rd != 0) r[rd] = r[rs] + w1;
          case _opAndi:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            if (rd != 0) r[rd] = r[rs] & w1;
          case _opOri:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            if (rd != 0) r[rd] = r[rs] | w1;
          case _opXori:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            if (rd != 0) r[rd] = r[rs] ^ w1;
          case _opSlti:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            if (rd != 0) r[rd] = r[rs] < w1 ? 1 : 0;
          case _opSltiu:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            if (rd != 0) r[rd] = ltu(r[rs], w1) ? 1 : 0;
          case _opLui:
            final rd = (w0 >>> 8) & 31;
            if (rd != 0) r[rd] = w1.toSigned(32);
          case _opLb:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000000) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || (hasWatch && bus.isWatched(p, 1))) { bailed = true; bailIdx = i >>> 1; break; }
            if (rt != 0) r[rt] = ram[p].toSigned(8);
          case _opLbu:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000000) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || (hasWatch && bus.isWatched(p, 1))) { bailed = true; bailIdx = i >>> 1; break; }
            if (rt != 0) r[rt] = ram[p];
          case _opLh:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000001) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || (hasWatch && bus.isWatched(p, 2))) { bailed = true; bailIdx = i >>> 1; break; }
            if (rt != 0) r[rt] = ramData.getInt16(p);
          case _opLhu:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000001) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || (hasWatch && bus.isWatched(p, 2))) { bailed = true; bailIdx = i >>> 1; break; }
            if (rt != 0) r[rt] = ramData.getUint16(p);
          case _opLw:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000003) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || (hasWatch && bus.isWatched(p, 4))) { bailed = true; bailIdx = i >>> 1; break; }
            if (rt != 0) r[rt] = ramData.getInt32(p);
          case _opLwu:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000003) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || (hasWatch && bus.isWatched(p, 4))) { bailed = true; bailIdx = i >>> 1; break; }
            if (rt != 0) r[rt] = ramData.getUint32(p);
          case _opLd:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000007) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || (hasWatch && bus.isWatched(p, 8))) { bailed = true; bailIdx = i >>> 1; break; }
            if (rt != 0) {
              r[rt] = (ramData.getUint32(p) << 32) | ramData.getUint32(p + 4);
            }
          case _opSb:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000000) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || codeLines[p >>> DecodedCodeMap.lineShift] != 0 || (hasWatch && bus.isWatched(p, 1))) {
              bailed = true; bailIdx = i >>> 1; break;
            }
            ram[p] = r[rt] & 0xff;
          case _opSh:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000001) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || codeLines[p >>> DecodedCodeMap.lineShift] != 0 || (hasWatch && bus.isWatched(p, 2))) {
              bailed = true; bailIdx = i >>> 1; break;
            }
            ramData.setUint16(p, r[rt] & 0xffff);
          case _opSw:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000003) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || codeLines[p >>> DecodedCodeMap.lineShift] != 0 || (hasWatch && bus.isWatched(p, 4))) {
              bailed = true; bailIdx = i >>> 1; break;
            }
            ramData.setUint32(p, r[rt] & 0xffffffff);
          case _opSd:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000007) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || codeLines[p >>> DecodedCodeMap.lineShift] != 0 || (hasWatch && bus.isWatched(p, 8))) {
              bailed = true; bailIdx = i >>> 1; break;
            }
            final v = r[rt];
            ramData.setUint32(p, v >>> 32);
            ramData.setUint32(p + 4, v & 0xffffffff);
          case _opMfhi:
            final rd = (w0 >>> 8) & 31;
            if (rd != 0) r[rd] = cpu.hi;
          case _opMflo:
            final rd = (w0 >>> 8) & 31;
            if (rd != 0) r[rd] = cpu.lo;
          case _opMthi:
            final rs = (w0 >>> 13) & 31;
            cpu.hi = r[rs];
          case _opMtlo:
            final rs = (w0 >>> 13) & 31;
            cpu.lo = r[rs];
          case _opMult:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final prod = r[rs].toSigned(32) * r[rt].toSigned(32);
            cpu.lo = prod.toSigned(32);
            cpu.hi = (prod >> 32).toSigned(32);
          case _opMultu:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final prod = (r[rs] & 0xffffffff) * (r[rt] & 0xffffffff);
            cpu.lo = prod.toSigned(32);
            cpu.hi = (prod >>> 32).toSigned(32);
          case _opDiv:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final n = r[rs].toSigned(32);
            final d = r[rt].toSigned(32);
            if (d == 0) {
              cpu.hi = n;
              cpu.lo = n < 0 ? 1 : -1;
            } else if (n == -0x80000000 && d == -1) {
              cpu.lo = -0x80000000;
              cpu.hi = 0;
            } else {
              cpu.lo = (n ~/ d).toSigned(32);
              cpu.hi = n.remainder(d).toSigned(32);
            }
          case _opDivu:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final n = r[rs] & 0xffffffff;
            final d = r[rt] & 0xffffffff;
            if (d == 0) {
              cpu.hi = n.toSigned(32);
              cpu.lo = -1;
            } else {
              cpu.lo = (n ~/ d).toSigned(32);
              cpu.hi = (n % d).toSigned(32);
            }
          case _opMfc1:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rt != 0) r[rt] = fpu.word(rd).toSigned(32);
          case _opDmfc1:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rt != 0) r[rt] = fpu.long(rd);
          case _opCfc1:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rt != 0) r[rt] = (rd == 31 ? fpu.control : 0x511).toSigned(32);
          case _opMtc1:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            fpu.setWord(rd, r[rt].toSigned(32));
          case _opDmtc1:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            fpu.setLong(rd, r[rt]);
          case _opCtc1:
            final rd = (w0 >>> 8) & 31;
            final rt = (w0 >>> 18) & 31;
            if (rd == 31) fpu.control = r[rt] & 0xffffffff;
          case _opCop1Exec:
            fpu.execute((w1 >>> 21) & 31, (w1 >>> 16) & 31, (w1 >>> 11) & 31,
                (w1 >>> 6) & 31, w1 & 63);
          case _opLwc1:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000003) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || (hasWatch && bus.isWatched(p, 4))) { bailed = true; bailIdx = i >>> 1; break; }
            fpu.setWord(rt, ramData.getUint32(p));
          case _opLdc1:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000007) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || (hasWatch && bus.isWatched(p, 8))) { bailed = true; bailIdx = i >>> 1; break; }
            fpu.setLong(rt, (ramData.getUint32(p) << 32) | ramData.getUint32(p + 4));
          case _opSwc1:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000003) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || codeLines[p >>> DecodedCodeMap.lineShift] != 0 || (hasWatch && bus.isWatched(p, 4))) {
              bailed = true; bailIdx = i >>> 1; break;
            }
            ramData.setUint32(p, fpu.word(rt) & 0xffffffff);
          case _opSdc1:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            final addr = (r[rs] + w1) & 0xffffffff;
            if ((addr & 0xc0000007) != 0x80000000) { bailed = true; bailIdx = i >>> 1; break; }
            final p = addr & 0x1fffffff;
            if (p >= _ramSize || codeLines[p >>> DecodedCodeMap.lineShift] != 0 || (hasWatch && bus.isWatched(p, 8))) {
              bailed = true; bailIdx = i >>> 1; break;
            }
            final v = fpu.long(rt);
            ramData.setUint32(p, v >>> 32);
            ramData.setUint32(p + 4, v & 0xffffffff);
          case _opBeq:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (r[rs] == r[rt]) { taken = true; targetPc = w1 & 0xffffffff; }
          case _opBne:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (r[rs] != r[rt]) { taken = true; targetPc = w1 & 0xffffffff; }
          case _opBlez:
            final rs = (w0 >>> 13) & 31;
            if (r[rs] <= 0) { taken = true; targetPc = w1 & 0xffffffff; }
          case _opBgtz:
            final rs = (w0 >>> 13) & 31;
            if (r[rs] > 0) { taken = true; targetPc = w1 & 0xffffffff; }
          case _opBltz:
            final rs = (w0 >>> 13) & 31;
            if (r[rs] < 0) { taken = true; targetPc = w1 & 0xffffffff; }
          case _opBgez:
            final rs = (w0 >>> 13) & 31;
            if (r[rs] >= 0) { taken = true; targetPc = w1 & 0xffffffff; }
          case _opBeql:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (r[rs] == r[rt]) { taken = true; targetPc = w1 & 0xffffffff; }
            else { annulled = true; break; }
          case _opBnel:
            final rs = (w0 >>> 13) & 31;
            final rt = (w0 >>> 18) & 31;
            if (r[rs] != r[rt]) { taken = true; targetPc = w1 & 0xffffffff; }
            else { annulled = true; break; }
          case _opBlezl:
            final rs = (w0 >>> 13) & 31;
            if (r[rs] <= 0) { taken = true; targetPc = w1 & 0xffffffff; }
            else { annulled = true; break; }
          case _opBgtzl:
            final rs = (w0 >>> 13) & 31;
            if (r[rs] > 0) { taken = true; targetPc = w1 & 0xffffffff; }
            else { annulled = true; break; }
          case _opBltzl:
            final rs = (w0 >>> 13) & 31;
            if (r[rs] < 0) { taken = true; targetPc = w1 & 0xffffffff; }
            else { annulled = true; break; }
          case _opBgezl:
            final rs = (w0 >>> 13) & 31;
            if (r[rs] >= 0) { taken = true; targetPc = w1 & 0xffffffff; }
            else { annulled = true; break; }
          case _opBc1f:
            if (!fpu.condition) { taken = true; targetPc = w1 & 0xffffffff; }
          case _opBc1t:
            if (fpu.condition) { taken = true; targetPc = w1 & 0xffffffff; }
          case _opBc1fl:
            if (!fpu.condition) { taken = true; targetPc = w1 & 0xffffffff; }
            else { annulled = true; break; }
          case _opBc1tl:
            if (fpu.condition) { taken = true; targetPc = w1 & 0xffffffff; }
            else { annulled = true; break; }
          case _opJ:
            taken = true;
            targetPc = w1 & 0xffffffff;
          case _opJal:
            taken = true;
            targetPc = w1 & 0xffffffff;
            r[31] = ((pc + block.guestOff[i >>> 1] * 4 + 8) & 0xffffffff).toSigned(32);
          case _opJr:
            final rs = (w0 >>> 13) & 31;
            taken = true;
            targetPc = r[rs] & 0xffffffff;
          case _opJalr:
            final rd = (w0 >>> 8) & 31;
            final rs = (w0 >>> 13) & 31;
            taken = true;
            targetPc = r[rs] & 0xffffffff;
            if (rd != 0) r[rd] = (w1 & 0xffffffff).toSigned(32);
        }

        if (annulled) break;

        if (bailed) {
          final gOff = block.guestOff[bailIdx];
          final curPc = (pc + gOff * 4) & 0xffffffff;
          spent += gOff;
          blockInsts += gOff;
          r[0] = 0;
          if (taken) {
            // Delay slot bailed: commit branch target into CPU delay state.
            cpu.clocks += spent;
            cpu.pc = curPc;
            cpu.nextPc = targetPc;
            cpu.setDelaySlot();
            return true;
          }
          cpu.clocks += spent;
          cpu.pc = curPc;
          cpu.nextPc = (curPc + 4) & 0xffffffff;
          if (spent == 0) fallbackInsts++;
          return spent > 0;
        }
      }

      r[0] = 0;
      final ran = annulled ? block.guestCount - 1 : block.guestCount;
      spent += ran;
      blockInsts += ran;

      if (taken && targetPc == pc && block.isPure) {
        if (idleCheckPc == pc) {
          var same = true;
          for (var k = 1; k < 32; k++) {
            if (snap[k] != r[k]) {
              same = false;
              break;
            }
          }
          if (same && spent + ran <= budget) {
            final rem = budget - spent;
            final iters = rem ~/ ran;
            spent += iters * ran;
            idleCheckPc = -1;
          } else {
            for (var k = 1; k < 32; k++) {
              snap[k] = r[k];
            }
          }
        } else {
          idleCheckPc = pc;
          for (var k = 1; k < 32; k++) {
            snap[k] = r[k];
          }
        }
      } else {
        idleCheckPc = -1;
      }

      pc = targetPc;
      prevBlock = block;
      prevTaken = taken;
    }

    if (spent == 0) {
      fallbackInsts++;
      return false;
    }
    cpu.clocks += spent;
    cpu.pc = pc;
    cpu.nextPc = (pc + 4) & 0xffffffff;
    return true;
  }
}
