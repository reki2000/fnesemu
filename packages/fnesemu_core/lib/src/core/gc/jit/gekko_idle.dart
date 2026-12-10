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
/// but not into it.
abstract final class GekkoIdle {
  static const maxLength = 8;

  /// The number of instructions of the idle loop at [head], or 0.
  static int loopAt(int head, int? Function(int pc) fetch) {
    // the GPRs and the CR fields that each instruction reads and writes
    final reads = <int>[], writes = <int>[];
    final crReads = <int>[], crWrites = <int>[];
    final exits = <int>[];
    var length = 0;
    for (var i = 0; i < maxLength && length == 0; i++) {
      final pc = head + i * 4 & 0xffffffff;
      final op = fetch(pc);
      if (op == null) return 0;
      final code = op >>> 26;
      if (code == 18 || code == 16) {
        // no link, no CTR decrement
        if (op & 1 != 0) return 0;
        final bo = op >> 21 & 31;
        if (code == 16 && bo & 4 == 0) return 0;
        final d = code == 18
            ? (op & 0x3fffffc ^ 0x2000000) - 0x2000000
            : (op & 0xfffc ^ 0x8000) - 0x8000;
        final target = (op & 2 != 0 ? d : pc + d) & 0xffffffff;
        reads.add(0);
        writes.add(0);
        crReads.add(code == 16 && bo & 16 == 0 ? 1 << (op >> 18 & 7) : 0);
        crWrites.add(0);
        if (target == head) {
          length = i + 1;
        } else {
          if (code == 18 || bo & 0x14 == 0x14) return 0;
          exits.add(target);
        }
        continue;
      }
      final effect = _effect(op);
      if (effect == null) return 0;
      reads.add(effect.$1);
      writes.add(effect.$2);
      crReads.add(0);
      crWrites.add(effect.$3);
    }
    if (length == 0) return 0;
    final end = head + length * 4;
    for (final target in exits) {
      if (target >= head && target < end) return 0;
    }
    var all = 0, crAll = 0;
    for (var i = 0; i < length; i++) {
      all |= writes[i];
      crAll |= crWrites[i];
    }
    var written = 0, crWritten = 0;
    for (var i = 0; i < length; i++) {
      if (reads[i] & ~written & all != 0) return 0;
      if (crReads[i] & ~crWritten & crAll != 0) return 0;
      written |= writes[i];
      crWritten |= crWrites[i];
    }
    return length;
  }

  /// The GPRs that [op] reads and writes and the CR fields that it writes,
  /// as masks, or null when it is not allowed in an idle loop. The
  /// compares and the Rc forms also read XER[SO], which is never written
  /// in an idle loop, and the other CR fields, which they keep.
  static (int, int, int)? _effect(int op) {
    final rd = op >> 21 & 31, ra = op >> 16 & 31, rb = op >> 11 & 31;
    final d = 1 << rd, a = 1 << ra, b = 1 << rb;
    final a0 = ra == 0 ? 0 : a;
    final rc = op & 1;
    final field = 1 << (op >> 23 & 7);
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
        switch (op >> 1 & 0x3ff) {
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
            return op & 0x400 != 0 ? null : (a | b, d, rc);
          case 598 || 854: // sync, eieio
            return (0, 0, 0);
        }
    }
    return null;
  }
}
