import '../ir.dart';
import 'assembler.dart';

/// Block-local linear scan over registers reserved from emitter temporaries.
/// Values spanning a possible host call stay in their stack slots. Side exits
/// use the allocation at their branch point, before any later register reuse.
final class X64Allocation {
  final List<int> registers;
  final List<int> lastUse;

  /// Conditional exit instruction to the start of its out-of-line suffix.
  final exitTails = <int, int>{};

  X64Allocation(IrBlock block, {bool win64 = false})
      : registers = List<int>.filled(block.insts.length, -1),
        lastUse = List<int>.filled(block.insts.length, -1) {
    final n = block.insts.length;
    final calls = List<int>.filled(n + 1, 0);
    void use(int value, int at) {
      if (value >= 0 && at > lastUse[value]) lastUse[value] = at;
    }

    void exitUses(IrExit e, int at) {
      for (final (_, v) in e.stores) {
        use(v.index, at);
      }
    }

    for (int i = 0; i < n; i++) {
      final inst = block.insts[i];
      use(inst.a, i);
      use(inst.b, i);
      use(inst.c, i);
      if (inst.exit >= 0) exitUses(block.exits[inst.exit], i);
      if (inst.op == IrOp.exitIf || inst.op == IrOp.guardMapped) {
        exitUses(block.exits[inst.aux], i);
      }
      final call = inst.op == IrOp.call ||
          ((inst.op == IrOp.load || inst.op == IrOp.store) &&
              !inst.local && inst.exit < 0);
      calls[i + 1] = calls[i] + (call ? 1 : 0);
    }
    switch (block.term) {
      case IrBranch t:
        use(t.cond.index, n);
      case IrJumpDyn t:
        use(t.pc.index, n);
      case IrExitTerm t:
        exitUses(t.exit, n);
      default:
        break;
    }
    // When the comparison is emitted at the branch/exit, its operands must
    // remain live until then, even across helpers and later register writes.
    final fusion = irFusedCompareConsumers(block, selects: true);
    for (var i = 0; i < n; i++) {
      if (fusion[i] < 0) continue;
      use(block.insts[i].a, fusion[i]);
      use(block.insts[i].b, fusion[i]);
    }
    for (var i = 0; i < n; i++) {
      final inst = block.insts[i];
      if (inst.op != IrOp.exitIf || !block.exits[inst.aux].deferStores) {
        continue;
      }
      var start = i;
      for (var v = i - 1; v > inst.a; v--) {
        final candidate = block.insts[v];
        if (candidate.op == IrOp.constant) continue;
        if (lastUse[v] > i || !_canDefer(candidate)) break;
        start = v;
      }
      if (start < i) exitTails[i] = start;
    }
    const pool = [R.r9, R.r10, R.r11, R.r8, R.rbp, R.rsi, R.rdi];
    final active = <int>[];
    for (int i = 0; i < n; i++) {
      for (var j = active.length - 1; j >= 0; j--) {
        if (lastUse[active[j]] < i) active.removeAt(j);
      }
      var occupied = 0;
      for (final v in active) occupied |= 1 << registers[v];
      final end = lastUse[i];
      if (end <= i ||
          block.insts[i].type == IrType.v128 ||
          block.insts[i].op == IrOp.constant ||
          !irHasResult(block.insts[i].op) ||
          calls[end] != calls[i + 1]) {
        continue;
      }
      // SysV argument setup writes RDI and RSI before later arguments load.
      bool allowed(int r) =>
          win64 ||
          (r != R.rsi && r != R.rdi) ||
          end >= n ||
          calls[end + 1] == calls[end];
      var reg = -1;
      final operand = block.insts[i].a;
      if (operand >= 0 &&
          lastUse[operand] == i &&
          registers[operand] >= 0 &&
          allowed(registers[operand]) &&
          const {
            IrOp.add,
            IrOp.sub,
            IrOp.mul,
            IrOp.and,
            IrOp.or,
            IrOp.xor,
            IrOp.shl,
            IrOp.shrU,
            IrOp.shrS,
            IrOp.eq,
            IrOp.ne,
            IrOp.ltS,
            IrOp.ltU
          }.contains(block.insts[i].op)) {
        reg = registers[operand];
        active.remove(operand);
      }
      for (final r in pool) {
        if (reg >= 0) break;
        if (allowed(r) && (occupied & (1 << r)) == 0) {
          reg = r;
          break;
        }
      }
      if (reg < 0) {
        var victim = -1;
        for (final v in active) {
          if (allowed(registers[v]) &&
              (victim < 0 || lastUse[v] > lastUse[victim])) victim = v;
        }
        if (victim < 0 || lastUse[victim] <= end) continue;
        reg = registers[victim];
        registers[victim] = -1;
        active.remove(victim);
      }
      registers[i] = reg;
      active.add(i);
    }
  }

  // Keep the original register allocation and instruction order. A suffix
  // of scalar operations cannot change the vector homes or move a read
  // across a write or a call. The condition and its operands precede it.
  static bool _canDefer(IrInst inst) =>
      inst.type != IrType.v128 &&
      switch (inst.op) {
        IrOp.ctxLoad || IrOp.add || IrOp.sub ||
        IrOp.and || IrOp.or || IrOp.xor ||
        IrOp.shl || IrOp.shrU || IrOp.shrS ||
        IrOp.eq || IrOp.ne || IrOp.ltS || IrOp.ltU || IrOp.select ||
        IrOp.sext8 || IrOp.sext16 || IrOp.sext32 ||
        IrOp.zext8 || IrOp.zext16 || IrOp.zext32 || IrOp.trunc32 => true,
        _ => false,
      };
}
