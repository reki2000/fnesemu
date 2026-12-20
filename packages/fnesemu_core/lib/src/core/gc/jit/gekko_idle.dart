import '../../../util/int.dart';

/// Finds the short loops of Gekko code that only poll, so that an adapter
/// can skip the time they wait.
///
/// A loop is idle when its body reads memory, computes, compares and
/// branches without any store or other effect, and no register carries a
/// value from one iteration to the next: every register that the body
/// reads is either never written in the loop or written earlier in the
/// same iteration. Then each iteration computes the same values from the
/// same memory. The devices do not advance while the CPU runs to its
/// target clocks, so once an iteration has come back to the head with the
/// registers of the iteration before, the loop repeats until the target
/// or an interrupt.
///
/// The body is up to [maxLength] instructions from the head to a closing
/// `b` or `bc` back to the head, without link or CTR decrement. A
/// conditional branch in the body may leave the loop forward or backward,
/// but not into it. One `bl` in the body may call a leaf function of up
/// to [maxCallee] such instructions without branches, ending at `blr`,
/// such as one that reads a device register: the `bl` writes the same LR
/// in each iteration, which the `blr` reads.
abstract final class GekkoIdle {
  static const maxLength = 8, maxCallee = 6;

  /// The number of instructions of the idle loop at [head], or 0.
  static int loopAt(int head, int? Function(int pc) fetch) =>
      loop(head, fetch)?.length ?? 0;

  /// The idle loop at [head]: its number of instructions, and the address
  /// and the number of instructions (with the `blr`) of the function that
  /// it calls, or 0 and 0; null when there is none.
  static ({int length, int callee, int calleeLength})? loop(
      int head, int? Function(int pc) fetch) {
    // the GPRs and the CR fields that each instruction reads and writes
    final reads = <int>[], writes = <int>[];
    final crReads = <int>[], crWrites = <int>[];
    final exits = <int>[];
    var length = 0, callee = 0, calleeLength = 0;
    for (var i = 0; i < maxLength && length == 0; i++) {
      final pc = (head + i * 4).mask32;
      final op = fetch(pc);
      if (op == null) return null;
      final code = op >>> 26;
      if (code == 18 && op & 3 == 1 && callee == 0) {
        // bl to a leaf function, whose instructions run here
        callee = (pc + (op & 0x3fffffc ^ 0x2000000) - 0x2000000).mask32;
        for (var j = 0;; j++) {
          if (j == maxCallee) return null;
          final inner = fetch((callee + j * 4).mask32);
          if (inner == null) return null;
          if (inner == 0x4e800020) {
            calleeLength = j + 1;
            break;
          }
          final effect = _effect(inner);
          if (effect == null) return null;
          reads.add(effect.$1);
          writes.add(effect.$2);
          crReads.add(0);
          crWrites.add(effect.$3);
        }
        continue;
      }
      if (code == 18 || code == 16) {
        // no link, no CTR decrement
        if (op.bit0) return null;
        final bo = (op >> 21).mask5;
        if (code == 16 && !bo.bit2) return null;
        final d = code == 18
            ? (op & 0x3fffffc ^ 0x2000000) - 0x2000000
            : (op & 0xfffc ^ 0x8000) - 0x8000;
        final target = (op & 2 != 0 ? d : pc + d).mask32;
        reads.add(0);
        writes.add(0);
        crReads.add(code == 16 && !bo.bit4 ? 1 << ((op >> 18).mask3) : 0);
        crWrites.add(0);
        if (target == head) {
          length = i + 1;
        } else {
          if (code == 18 || bo & 0x14 == 0x14) return null;
          exits.add(target);
        }
        continue;
      }
      final effect = _effect(op);
      if (effect == null) return null;
      reads.add(effect.$1);
      writes.add(effect.$2);
      crReads.add(0);
      crWrites.add(effect.$3);
    }
    if (length == 0) return null;
    final end = head + length * 4;
    for (final target in exits) {
      if (target >= head && target < end) return null;
    }
    // the effects in the order of execution, the callee's in place of the bl
    var all = 0, crAll = 0;
    for (var i = 0; i < reads.length; i++) {
      all |= writes[i];
      crAll |= crWrites[i];
    }
    var written = 0, crWritten = 0;
    for (var i = 0; i < reads.length; i++) {
      if (reads[i] & ~written & all != 0) return null;
      if (crReads[i] & ~crWritten & crAll != 0) return null;
      written |= writes[i];
      crWritten |= crWrites[i];
    }
    return (length: length, callee: callee, calleeLength: calleeLength);
  }

  /// The GPRs that [op] reads and writes and the CR fields that it writes,
  /// as masks, or null when it is not allowed in an idle loop. The
  /// compares and the Rc forms also read XER[SO], which is never written
  /// in an idle loop, and the other CR fields, which they keep.
  @pragma('vm:prefer-inline')
  static (int, int, int)? _effect(int op) {
    final rd = (op >> 21).mask5, ra = (op >> 16).mask5, rb = (op >> 11).mask5;
    final d = 1 << rd, a = 1 << ra, b = 1 << rb;
    final a0 = ra == 0 ? 0 : a;
    final rc = op.mask1;
    final field = 1 << ((op >> 23).mask3);
    switch (op >>> 26) {
      case 32 || 34 || 40 || 42: // lwz, lbz, lhz, lha
        return (a0, d, 0);
      case 10 || 11: // cmpli, cmpi
        return (a, 0, field);
      case 14 || 15: // addi, addis
        return (a0, d, 0);
      case 24 || 25 || 26 || 27: // ori, oris, xori, xoris
        return (d, a, 0);
      case 28 || 29: // andi., andis.
        return (d, a, 1);
      case 21: // rlwinm
        return (d, a, rc);
      case 31:
        switch ((op >> 1).mask10) {
          case 0 || 32: // cmp, cmpl
            return (a | b, 0, field);
          case 23 || 87 || 279 || 343: // lwzx, lbzx, lhzx, lhax
            return (a0 | b, d, 0);
          case 28 ||
                60 ||
                124 ||
                284 ||
                316 ||
                412 ||
                444 ||
                476 ||
                24 ||
                536: // the logical operations, slw and srw
            return (d | b, a, rc);
          case 26 || 922 || 954: // cntlzw, extsh, extsb
            return (d, a, rc);
          case 266 || 40: // add, subf, without OE
            return op.bit10 ? null : (a | b, d, rc);
          case 598 || 854: // sync, eieio
            return (0, 0, 0);
        }
    }
    return null;
  }
}
