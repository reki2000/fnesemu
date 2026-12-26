import '../ir.dart';
import 'assembler.dart';

/// Block-local linear scan over registers reserved from emitter temporaries.
/// Values spanning a possible host call take registers that the host keeps,
/// which a compiled helper leaves alone, or stay in their stack slots. Side exits
/// use the allocation at their branch point, before any later register reuse.
final class X64Allocation {
  final List<int> registers;
  final List<int> lastUse;
  final List<int> fused;

  /// The exit instruction owning each deferred scalar value, or -1.
  final List<int> exitOwners;

  /// Deferred instructions in dependency order, indexed by exit instruction.
  final exitValues = <int, List<int>>{};

  X64Allocation(IrBlock block, {bool win64 = false, bool function = false})
      : registers = List<int>.filled(block.insts.length, -1),
        lastUse = List<int>.filled(block.insts.length, -1),
        fused = irFusedCompareConsumers(block, selects: true),
        exitOwners = List<int>.filled(block.insts.length, -1) {
    final n = block.insts.length;
    if (block.exits.any((exit) => exit.deferStores)) _scheduleExits(block);
    final calls = List<int>.filled(n + 1, 0);
    final liveIns = <int, Map<int, int>>{
      for (final exit in exitValues.keys) exit: {},
    };

    void use(int value, int at, int owner) {
      if (value < 0) return;
      if (owner >= 0 && exitOwners[value] < 0 &&
          block.insts[value].op != IrOp.constant) {
        final inputs = liveIns[owner]!;
        if (at > (inputs[value] ?? -1)) inputs[value] = at;
        at = owner;
      }
      if (at > lastUse[value]) lastUse[value] = at;
    }

    void exitUses(IrExit e, int at, [int owner = -1]) {
      for (final (_, v) in e.stores) {
        use(v.index, at, owner);
      }
    }

    for (int i = 0; i < n; i++) {
      final inst = block.insts[i], owner = exitOwners[i];
      use(inst.a, i, owner);
      use(inst.b, i, owner);
      use(inst.c, i, owner);
      if (inst.exit >= 0) {
        exitUses(block.exits[inst.exit], i, exitValues.containsKey(i) ? i : -1);
      }
      if (inst.op == IrOp.exitIf || inst.op == IrOp.guardMapped) {
        exitUses(block.exits[inst.aux], i, exitValues.containsKey(i) ? i : -1);
      }
      calls[i + 1] = calls[i] + (_mayCall(inst) ? 1 : 0);
    }
    switch (block.term) {
      case IrBranch t:
        use(t.cond.index, n, -1);
      case IrJumpDyn t:
        use(t.pc.index, n, -1);
      case IrExitTerm t:
        exitUses(t.exit, n);
      default:
        break;
    }
    // A fused comparison reads its operands at the consumer. They may
    // therefore be needed after a helper or inside an exit stub.
    for (var i = 0; i < n; i++) {
      final at = fused[i];
      if (at < 0) continue;
      final owner = at == n ? -1 : exitOwners[at];
      use(block.insts[i].a, at, owner);
      use(block.insts[i].b, at, owner);
    }

    _allocate(block, Iterable<int>.generate(n).where((i) => exitOwners[i] < 0),
        calls, win64, function);
    for (final MapEntry(key: exit, value: values) in exitValues.entries) {
      final reserved = <int, int>{};
      for (final MapEntry(key: value, value: end) in liveIns[exit]!.entries) {
        final reg = registers[value];
        if (reg >= 0 && end > (reserved[reg] ?? -1)) reserved[reg] = end;
      }
      _allocate(block, values, calls, win64, function,
          reserved: reserved);
    }
  }

  void _allocate(IrBlock block, Iterable<int> values, List<int> calls,
      bool win64, bool function, {Map<int, int>? reserved}) {
    const kept = [R.rbp, R.r12, R.r13, R.r14, R.r15];
    final pool = [
      R.r9, R.r10, R.r11, R.r8,
      if (!function || !win64) ...[R.rsi, R.rdi],
      if (!function) ...kept, //
    ];
    final active = <int>[];
    final n = block.insts.length;
    for (final i in values) {
      final inst = block.insts[i], end = lastUse[i];
      if (end <= i ||
          inst.type == IrType.v128 ||
          inst.op == IrOp.constant ||
          !irHasResult(inst.op) ||
          reserved != null && fused[i] >= 0) {
        continue;
      }
      final crosses = reserved == null && calls[end] != calls[i + 1];
      for (var j = active.length - 1; j >= 0; j--) {
        if (lastUse[active[j]] < i) active.removeAt(j);
      }
      var occupied = 0;
      for (final v in active) {
        occupied |= 1 << registers[v];
      }
      // SysV argument setup writes RDI and RSI before later arguments load.
      bool allowed(int r) => reserved != null
          ? (reserved[r] ?? -1) < i
          : crosses
          ? !function &&
              (kept.contains(r) || win64 && (r == R.rsi || r == R.rdi))
          : win64 ||
              (r != R.rsi && r != R.rdi) ||
              end >= n ||
              calls[end + 1] == calls[end];
      var reg = -1;
      // A select tests its condition before writing the result. Either
      // arm that dies here can therefore supply the result register.
      if (inst.op == IrOp.select) {
        for (final operand in [inst.b, inst.c]) {
          if (exitOwners[operand] == exitOwners[i] &&
              lastUse[operand] == i &&
              registers[operand] >= 0 &&
              allowed(registers[operand])) {
            reg = registers[operand];
            active.remove(operand);
            break;
          }
        }
      }
      final operand = inst.a;
      if (operand >= 0 &&
          exitOwners[operand] == exitOwners[i] &&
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
          }.contains(inst.op)) {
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
              (victim < 0 || lastUse[v] > lastUse[victim])) {
            victim = v;
          }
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

  static bool _mayCall(IrInst inst) => inst.op == IrOp.call ||
      ((inst.op == IrOp.load || inst.op == IrOp.store) &&
          !inst.local && inst.exit < 0);

  void _scheduleExits(IrBlock block) {
    final insts = block.insts, n = insts.length;
    final contextVersion = List<int>.filled(n, 0);
    var version = 0;
    for (var i = 0; i < n; i++) {
      final inst = insts[i];
      contextVersion[i] = version;
      // Memory stores can alias context. A helper can change it as well.
      if (inst.op == IrOp.ctxStore || inst.op == IrOp.store || _mayCall(inst)) {
        version++;
      }
    }

    // Work backwards so that every use already has a placement. Only values
    // whose consumers all belong to one marked exit may leave the hot path.
    const unused = -2, main = -1;
    final uses = List<int>.filled(n, unused);
    void use(int v, int owner) {
      if (v < 0) return;
      final old = uses[v];
      uses[v] = old == unused || old == owner ? owner : main;
    }

    void exitUses(IrExit exit, int owner) {
      for (final (_, v) in exit.stores) {
        use(v.index, owner);
      }
    }

    switch (block.term) {
      case IrBranch t:
        use(t.cond.index, main);
      case IrJumpDyn t:
        use(t.pc.index, main);
      case IrExitTerm t:
        exitUses(t.exit, main);
      default:
        break;
    }

    for (var i = n - 1; i >= 0; i--) {
      final inst = insts[i];
      final candidate = uses[i];
      var owner = main;
      if (candidate >= 0 &&
          _canDefer(inst) &&
          (inst.op != IrOp.ctxLoad ||
              contextVersion[i] == contextVersion[candidate])) {
        owner = exitOwners[i] = candidate;
        (exitValues[owner] ??= []).add(i);
      }
      use(inst.a, owner);
      use(inst.b, owner);
      use(inst.c, owner);
      if (inst.exit >= 0) {
        final exit = block.exits[inst.exit];
        exitUses(exit, exit.deferStores ? i : main);
      }
      if (inst.op == IrOp.exitIf || inst.op == IrOp.guardMapped) {
        final exit = block.exits[inst.aux];
        exitUses(exit, inst.op == IrOp.exitIf && exit.deferStores ? i : main);
      }
    }
    for (final entry in exitValues.entries.toList()) {
      exitValues[entry.key] = entry.value.reversed.toList();
    }
  }

  // Keep vector homes and operations with externally visible effects on
  // the main path. The exit reuses only the scalar emitter.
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
