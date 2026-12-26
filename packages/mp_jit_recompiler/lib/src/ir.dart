/// The IR of a guest code block: straight-line SSA with one entry, optional
/// side exits ([IrBuilder.exitIf]) and one terminator. Values are i32, i64 or
/// v128 (only with [JitRuntime.vectors]). Guest state is a context of 32-bit
/// words accessed by constant index ([IrBuilder.ctxLoad], [IrBuilder.ctxStore]);
/// an i64 takes two words, low first. Addresses are i32, and each memory access
/// states its byte order.
/// explicit on each access and is independent of the context layout.
library;

/// Value widths for bit patterns; integer arithmetic wraps at the declared width.
enum IrType {
  i32(32),
  i64(64),

  /// four 32-bit lanes, lane 0 at the lowest context word, or two binary64
  /// lanes, each the size of two 32-bit lanes
  v128(128);

  final int bits;
  const IrType(this.bits);
  int get bytes => bits ~/ 8;
}

/// Byte order of a guest memory access, independent of host byte order.
enum IrEndian { little, big }

/// The operations of [IrInst].
enum IrOp {
  /// `imm`
  constant,

  /// ctx[imm]
  ctxLoad,

  /// ctx[imm] = a
  ctxStore,

  add,
  sub,
  mul,

  /// Truncating quotient/remainder in the width of the operands.
  /// A zero divisor returns zero. Signed MIN / -1 returns MIN (wrapped)
  /// and a zero remainder, without trapping on any backend.
  divS,
  divU,
  remS,
  remU,

  /// IEEE bit patterns: evaluate in binary64, then round to the result width.
  /// Frontends requiring specific NaN payload behavior must guard operands.
  floatAdd,
  floatSub,
  floatMul,
  floatDiv,

  /// the square root of a; IEEE bit patterns as for the binary operations
  floatSqrt,

  /// Converts IEEE bits between binary32 (i32) and binary64 (i64); widening
  /// is exact and narrowing rounds to nearest even.
  floatConvert,

  /// Converts IEEE bits (binary32 in i32 or binary64 in i64) to a signed
  /// 32-bit integer, rounding to nearest even (imm 0) or toward zero (imm 1).
  /// Nonfinite and out-of-range results are unspecified; frontends guard.
  floatToInt,

  /// the upper half of the signed double-width product
  mulHiS,

  /// the upper half of the unsigned double-width product
  mulHiU,
  and,
  or,
  xor,

  /// a << (b & (width - 1)); b is i32
  shl,

  /// a >>> (b & (width - 1)); b is i32
  shrU,

  /// a >> (b & (width - 1)), arithmetic; b is i32
  shrS,

  /// 1 if a == b else 0
  eq,
  ne,

  /// signed a < b
  ltS,

  /// unsigned a < b
  ltU,

  /// a != 0 ? b : c
  select,
  sext8,
  sext16,
  zext8,
  zext16,

  /// Sign/zero extends an i32 value to i64, or truncates i64 to i32.
  sext32,
  zext32,
  trunc32,

  /// loads imm bytes (1, 2, 4 or 8) at the guest address a; aux is 1 to sign
  /// extend. With an [IrInst.exit], an unmapped page exits the block instead
  /// of calling the host read function. With an [IrInst.translation], a is
  /// a virtual address translated by a table, see [IrTranslation]
  load,

  /// stores imm bytes (1, 2, 4 or 8) of b at the guest address a; an
  /// [IrInst.exit] works as for load
  store,

  /// calls the helper imm with (a, b, c) and returns its result
  call,

  /// exits the block if a != 0, see [IrExit]
  exitIf,

  /// exits through aux if address a has no mapped page; imm is 1 for write
  guardMapped,

  // ---- vector operations (v128) ----

  /// the i32 a in every lane
  vSplat,

  /// lane imm (0 to 3) of a, as i32
  vExtract,

  /// a with lane imm (0 to 3) replaced by the i32 b
  vInsert,

  /// lane i is lane `(imm >> 2 * i) & 3` of a
  vShuffle,

  /// lane i is lane i of b if bit i of imm is set, else lane i of a
  vBlend,

  /// The vector unit operations on register images of a console: binary32
  /// bits with no infinity or NaN, whose exponent 0 is a zero (+0) and 255
  /// a normal exponent. Lane i of the result takes lane `(imm >> 2 * i) & 3`
  /// of a and lane `(imm >> 8 + 2 * i) & 3` of b. The images are converted
  /// to binary64 exactly, the product is exact, a sum is rounded to nearest,
  /// and the result is truncated to an image: an exponent below the single
  /// range gives a zero of the sign, one above it the largest magnitude of
  /// the sign, and otherwise the bits below single precision are dropped.
  ///
  /// a + b, a - b and a * b
  vuAdd,
  vuSub,
  vuMul,

  /// c + a * b and c - a * b, with lane i of the accumulator c
  vuMadd,
  vuMsub,

  /// The flags of the result of the operation a ([vuAdd] to [vuMsub]) as
  /// i32: for lane i, bit 3 - i is set for a zero image, 7 - i for a set
  /// sign, 11 - i for an underflow (a zero image of a nonzero value) and
  /// 15 - i for an overflow.
  vuMac,

  /// The register image of each signed 32-bit lane of a divided by 2^imm
  /// (0 to 31), truncated as the result of [vuAdd].
  vuItof,

  /// Each register image of a multiplied by 2^imm (0 to 31) as a signed
  /// 32-bit integer, truncated toward zero; a value beyond the range gives
  /// the limit of its sign.
  vuFtoi,

  /// Lane i is the larger (vuMax) or the smaller (vuMin) of the register
  /// images in lane i of a and b, compared by value with every image of
  /// exponent 0 equal to zero; a for equal values.
  vuMax,
  vuMin,

  /// The clip judgement of lanes 0 to 2 of a against the magnitude of lane
  /// 3 of b, as i32: for lane i, bit 2 * i is set when the value is above
  /// the magnitude, and bit 2 * i + 1 when it is below its negation, with
  /// the images compared as for [vuMax].
  vuClip,
}

/// Whether [op] is one of [IrOp.vuAdd] to [IrOp.vuMsub].
bool irIsVuArithmetic(IrOp op) =>
    op.index >= IrOp.vuAdd.index && op.index <= IrOp.vuMsub.index;

/// Whether [op] is a vector operation.
bool irIsVector(IrOp op) => op.index >= IrOp.vSplat.index;

/// Number of value operands of each [IrOp].
int irOperandCount(IrOp op) => switch (op) {
  IrOp.constant || IrOp.ctxLoad => 0,
  IrOp.ctxStore ||
  IrOp.sext8 ||
  IrOp.sext16 ||
  IrOp.zext8 ||
  IrOp.zext16 ||
  IrOp.sext32 ||
  IrOp.zext32 ||
  IrOp.trunc32 ||
  IrOp.floatConvert ||
  IrOp.floatToInt ||
  IrOp.floatSqrt ||
  IrOp.load ||
  IrOp.exitIf ||
  IrOp.guardMapped ||
  IrOp.vSplat ||
  IrOp.vExtract ||
  IrOp.vShuffle ||
  IrOp.vuMac ||
  IrOp.vuItof ||
  IrOp.vuFtoi => 1,
  IrOp.select || IrOp.call || IrOp.vuMadd || IrOp.vuMsub => 3,
  _ => 2,
};

/// The index of the exit/terminal consuming each single-use comparison,
/// or -1 when its boolean result must be materialized. Side-exit snapshots,
/// calls and all other consumers count as uses; only an exitIf or terminator
/// may fuse, and with [selects] also a select that takes the comparison as
/// its condition. Backends emit the comparison at that consumer, not at its
/// IR definition, so intervening flag-clobbering instructions are harmless.
List<int> irFusedCompareConsumers(IrBlock block, {bool selects = false}) {
  final n = block.insts.length;
  final uses = List<int>.filled(n, 0);
  final consumers = List<int>.filled(n, -1);
  void use(int v) {
    if (v >= 0) uses[v]++;
  }
  void exitUses(IrExit exit) {
    for (final (_, v) in exit.stores) {
      use(v.index);
    }
  }
  for (var at = 0; at < n; at++) {
    final i = block.insts[at];
    use(i.a);
    use(i.b);
    use(i.c);
    if (i.exit >= 0) exitUses(block.exits[i.exit]);
    if (i.op == IrOp.exitIf || i.op == IrOp.guardMapped) {
      exitUses(block.exits[i.aux]);
    }
    if (i.op == IrOp.exitIf || selects && i.op == IrOp.select) {
      consumers[i.a] = at;
    }
  }
  switch (block.term) {
    case IrBranch t:
      use(t.cond.index);
      consumers[t.cond.index] = n;
    case IrJumpDyn t:
      use(t.pc.index);
    case IrExitTerm t:
      exitUses(t.exit);
    default:
      break;
  }
  for (var i = 0; i < n; i++) {
    // AND used only as a condition can branch on the masked value's
    // zero flag directly. This covers T-bit tests in the SH family.
    if (uses[i] != 1 ||
        !(block.insts[i].op == IrOp.eq ||
          block.insts[i].op == IrOp.ne ||
          block.insts[i].op == IrOp.ltS ||
          block.insts[i].op == IrOp.ltU ||
          block.insts[i].op == IrOp.and)) {
      consumers[i] = -1;
    }
  }
  return consumers;
}

/// Whether an [IrOp] produces a value.
bool irHasResult(IrOp op) =>
    op != IrOp.ctxStore &&
    op != IrOp.store &&
    op != IrOp.exitIf &&
    op != IrOp.guardMapped;

/// A value produced by an instruction, identified by its index in the block.
extension type const IrValue(int index) {}

/// One instruction. Unused operands are -1.
final class IrInst {
  final IrOp op;

  /// Result width, or the stored value width for ctxStore/store.
  /// Comparisons and conditions produce i32, even with i64 operands.
  final IrType type;
  final IrEndian endian;

  /// Upper constant word for i64; imm holds the low word. This avoids
  /// routing exact 64-bit constants through JavaScript numbers.
  final int immHi;
  final int a, b, c;

  /// constant, context index, access size or helper id
  final int imm;

  /// sign extension of a load, or the exit of an exitIf
  final int aux;

  /// the exit of a load or store at an unmapped page, or -1 to call the
  /// host read or write function
  final int exit;

  /// the translation of a load or store as `table << 16 | key`, or -1
  final int translation;

  /// A naturally aligned, wrapping access to the runtime local buffer.
  final bool local;
  int get translationTable => translation >> 16;
  int get translationKey => translation & 0xffff;

  const IrInst(
    this.op, {
    this.a = -1,
    this.b = -1,
    this.c = -1,
    this.imm = 0,
    this.aux = 0,
    this.exit = -1,
    this.type = IrType.i32,
    this.endian = IrEndian.little,
    this.immHi = 0,
    this.translation = -1,
    this.local = false,
  });

  @override
  String toString() {
    final ops = [a, b, c].where((v) => v >= 0).map((v) => 'v$v').join(', ');
    return '${op.name}.${type.name}.${endian.name}($ops${ops.isEmpty ? '' : ', '}imm: $imm, immHi: $immHi, aux: $aux${exit < 0 ? '' : ', exit: $exit'}${local ? ', local' : ''}${translation < 0 ? '' : ', translation: $translationTable/$translationKey'})';
  }
}

/// Address translation through a runtime table ([JitRuntime.addTranslationTable]).
/// An address outside the table's direct window is virtual: the slot chosen by
/// its page bits hits when its key equals those bits combined with [key], and
/// a miss leaves through the required unmapped exit with the virtual address.
/// An address in the window is a guest address.
final class IrTranslation {
  final int table;

  /// the low bits of the slot key, nonzero and below the page size
  final int key;
  const IrTranslation(this.table, this.key);
}

/// A side exit either returns to the host or links to another block.
/// After a host return, the reserved context words contain [reason], [pc] and [tag].
final class IrExit {
  /// a host defined reason, at least [JitReason.user]
  final int reason;

  /// Chain to (pc, tag) after stores and the refund, with normal entry checks.
  /// A missing target returns JitReason.miss; reason is ignored when linking.
  final bool link;
  final int pc;
  final int tag;

  /// clocks of the block cost taken by the part run before the exit; the
  /// rest is given back to the budget. Null takes the whole cost.
  final int? spent;

  /// context words written only when the block leaves through this exit,
  /// such as guest registers kept in values; an i64 value writes two words
  final List<(int, IrValue)> stores;

  /// Allows the backend to defer pure calculations before a conditional
  /// exit, or a load or store with an exit, when their results are used only
  /// on that exit.
  final bool deferStores;

  const IrExit(
    this.reason,
    this.pc, {
    this.tag = 0,
    this.spent,
    this.stores = const [],
    this.link = false,
    this.deferStores = false,
  });

  int refund(int cost) => spent == null ? 0 : cost - spent!;
}

/// The reasons a run returns with. Host reasons start at [user].
abstract final class JitReason {
  /// the budget ran out or the stop word was set at the entry of a block
  static const budget = 1;

  /// the next block (exit pc and tag) is not installed
  static const miss = 2;

  /// a code guard of the block failed at its entry
  static const invalid = 3;

  static const user = 16;
}

/// The reserved words at the start of the context.
abstract final class JitCtx {
  static const exitReason = 0;
  static const exitPc = 1;
  static const exitTag = 2;

  /// signed clocks left; a block exits at its entry when this is <= 0
  static const budget = 3;

  /// a block exits at its entry when this is not 0
  static const stop = 4;

  /// the guest address of the access which left through an unmapped page
  /// exit, see [IrInst.exit] and [IrOp.guardMapped]
  static const faultAddr = 5;

  /// the first word free for the guest
  static const user = 8;
}

/// How a block ends.
sealed class IrTerm {
  const IrTerm();
}

/// Continues at the block ([pc], [tag]).
final class IrJump extends IrTerm {
  final int pc, tag;
  const IrJump(this.pc, {this.tag = 0});
}

/// Continues at ([pcTrue], [tagTrue]) if [cond] != 0, else at the other.
final class IrBranch extends IrTerm {
  final IrValue cond;
  final int pcTrue, tagTrue, pcFalse, tagFalse;
  const IrBranch(
    this.cond,
    this.pcTrue,
    this.pcFalse, {
    this.tagTrue = 0,
    this.tagFalse = 0,
  });
}

/// Continues at the block whose pc is the value [pc].
final class IrJumpDyn extends IrTerm {
  final IrValue pc;
  final int tag;
  const IrJumpDyn(this.pc, {this.tag = 0});
}

/// Returns to the host.
final class IrExitTerm extends IrTerm {
  final IrExit exit;
  const IrExitTerm(this.exit);
}

/// A word of guest memory that must still hold [value] when the block is
/// entered, used to detect modified code. Compiled code compares it at the
/// entry when [entry] is set. Otherwise the host invalidates the block before
/// it can be entered after a change ([JitCodeMemory.noteWrite]).
typedef IrGuard = ({int addr, int value, IrEndian endian, bool entry});

final class IrBlock {
  /// the key of the block
  final int pc, tag;

  /// clocks taken from the budget at the entry
  final int cost;
  final List<IrInst> insts;
  final IrTerm term;

  final List<IrGuard> guards;

  /// the guards that compiled code compares at the entry
  Iterable<IrGuard> get entryGuards => guards.where((g) => g.entry);

  /// side exits referenced by exitIf instructions
  final List<IrExit> exits;

  IrBlock(
    this.pc,
    this.tag,
    this.cost,
    this.insts,
    this.term,
    this.guards,
    this.exits,
  ) {
    assert(() {
      verify();
      return true;
    }());
  }

  late final bool usesI64 = insts.any((i) => i.type == IrType.i64);

  /// One past the last context word, or -1 for a negative context index.
  late final int _ctxEnd = _contextEnd();

  int _contextEnd() {
    var end = 0;
    void access(int word, IrType type) {
      if (word < 0) end = -1;
      if (end < 0) return;
      final next = word + type.bytes ~/ 4;
      if (next > end) end = next;
    }
    void stores(IrExit exit) {
      for (final (word, value) in exit.stores) {
        access(word, insts[value.index].type);
      }
    }
    for (final inst in insts) {
      if (inst.op == IrOp.ctxLoad || inst.op == IrOp.ctxStore) {
        access(inst.imm, inst.type);
      }
      if (inst.op == IrOp.exitIf || inst.op == IrOp.guardMapped) {
        stores(exits[inst.aux]);
      } else if ((inst.op == IrOp.load || inst.op == IrOp.store) && inst.exit >= 0) {
        stores(exits[inst.exit]);
      }
    }
    if (term case IrExitTerm(:final exit)) stores(exit);
    return end;
  }

  /// Checks context bounds even when assertions and full verification are off.
  void checkContext(int ctxWords) {
    if (_ctxEnd < 0 || _ctxEnd > ctxWords) {
      throw StateError('IrBlock ${pc.toRadixString(16)}: out-of-bounds context access');
    }
  }

  /// Checks SSA operands and widths; runtimes also check context bounds.
  void verify({int? ctxWords}) {
    // Build diagnostic messages only on failure.
    void fail(String message) {
      throw StateError('IrBlock ${pc.toRadixString(16)}: $message');
    }

    void value(int v, int at) {
      if (!(v >= 0 && v < at && irHasResult(insts[v].op))) {
        fail('v$at uses an invalid value v$v');
      }
    }

    IrType type(int v) => insts[v].type;
    void lanes(int imm, int limit) {
      if (!(imm >= 0 && imm < limit)) fail('an immediate is out of range');
    }

    if (!(cost >= 0)) {
      fail('negative block cost');
    }
    void exitStores(int at, IrExit e) {
      for (final (word, v) in e.stores) {
        value(v.index, at);
        if (!(word >= 0 &&
            (ctxWords == null ||
                word + insts[v.index].type.bytes ~/ 4 <= ctxWords))) {
          fail('an exit of v$at has an invalid store');
        }
      }
    }

    void exitAt(int i, int e) {
      if (!(e >= 0 && e < exits.length)) {
        fail('v$i has an invalid exit');
      }
      final spent = exits[e].spent;
      if (!(spent == null || (spent >= 0 && spent <= cost))) {
        fail('v$i spends more than the cost');
      }
      exitStores(i, exits[e]);
    }

    for (int i = 0; i < insts.length; i++) {
      final inst = insts[i];
      final n = irOperandCount(inst.op);
      if (n > 0) {
        value(inst.a, i);
      } else {
        if (!(inst.a == -1)) {
          fail('v$i has an extra operand');
        }
      }
      if (n > 1) {
        value(inst.b, i);
      } else {
        if (!(inst.b == -1)) {
          fail('v$i has an extra operand');
        }
      }
      if (n > 2) {
        value(inst.c, i);
      } else {
        if (!(inst.c == -1)) {
          fail('v$i has an extra operand');
        }
      }
      void width(bool ok) {
        if (!(ok)) {
          fail('v$i has incompatible operand/result widths');
        }
      }

      if (!(inst.op == IrOp.load ||
          inst.op == IrOp.store ||
          inst.endian == IrEndian.little)) {
        fail('v$i assigns byte order to a non-memory operation');
      }
      if (!(inst.op == IrOp.constant || inst.immHi == 0)) {
        fail('v$i has an extra constant word');
      }
      if (!(inst.op == IrOp.load || inst.op == IrOp.store || inst.exit == -1)) {
        fail('v$i has an unmapped exit on a non-memory operation');
      }
      if (inst.translation != -1 &&
          (!(inst.op == IrOp.load || inst.op == IrOp.store) ||
              inst.exit < 0 ||
              inst.translationTable < 0 ||
              inst.translationKey == 0)) {
        fail('v$i has an invalid translation');
      }
      if (inst.local && inst.op != IrOp.load && inst.op != IrOp.store) {
        fail('v$i has an invalid local memory operation');
      }
      switch (inst.op) {
        case IrOp.constant:
          if (!(inst.type == IrType.i64 || inst.immHi == 0)) {
            fail('i32 constant has an upper word');
          }
        case IrOp.ctxLoad || IrOp.ctxStore:
          if (!(inst.imm >= 0 &&
              (ctxWords == null ||
                  inst.imm + inst.type.bytes ~/ 4 <= ctxWords))) {
            fail('v$i has an out-of-bounds context access');
          }
          if (inst.op == IrOp.ctxStore) width(type(inst.a) == inst.type);
        case IrOp.load || IrOp.store:
          if (inst.local &&
              !(inst.exit == -1 &&
                  inst.translation == -1 &&
                  inst.endian == IrEndian.little &&
                  inst.aux == 0 &&
                  ((inst.type == IrType.i32 && inst.imm == 4) ||
                      (inst.type == IrType.v128 && inst.imm == 16)))) {
            fail('v$i has an invalid local memory access');
          }
          if (inst.type == IrType.v128) {
            // a whole aligned vector, which stays in one page
            if (!(inst.imm == 16 &&
                inst.endian == IrEndian.little &&
                inst.translation == -1 &&
                inst.aux == 0)) {
              fail('v$i is an invalid v128 access');
            }
          } else if (!([1, 2, 4, 8].contains(inst.imm) &&
              inst.imm <= inst.type.bytes)) {
            fail('v$i has an invalid access size ${inst.imm}');
          }
          width(type(inst.a) == IrType.i32);
          if (inst.exit >= 0) exitAt(i, inst.exit);
          if (inst.op == IrOp.store) {
            width(type(inst.b) == inst.type);
          } else {
            if (!(inst.aux == 0 || inst.aux == 1)) {
              fail('v$i has invalid sign extension');
            }
          }
        case IrOp.call:
          width(
            inst.type == IrType.i32 &&
                [inst.a, inst.b, inst.c].every((v) => type(v) == IrType.i32),
          );
        case IrOp.exitIf || IrOp.guardMapped:
          width(inst.type == IrType.i32 && type(inst.a) == IrType.i32);
          exitAt(i, inst.aux);
          if (inst.op == IrOp.guardMapped) {
            if (!(inst.imm == 0 || inst.imm == 1)) {
              fail('v$i has an invalid mapping access mode');
            }
          }
        case IrOp.eq || IrOp.ne || IrOp.ltS || IrOp.ltU:
          width(inst.type == IrType.i32 && type(inst.a) == type(inst.b));
        case IrOp.shl || IrOp.shrU || IrOp.shrS:
          width(inst.type == type(inst.a) && type(inst.b) == IrType.i32);
        case IrOp.select:
          width(
            type(inst.a) == IrType.i32 &&
                type(inst.b) == type(inst.c) &&
                inst.type == type(inst.b),
          );
        case IrOp.sext32 || IrOp.zext32:
          width(type(inst.a) == IrType.i32 && inst.type == IrType.i64);
        case IrOp.trunc32:
          width(type(inst.a) == IrType.i64 && inst.type == IrType.i32);
        case IrOp.floatSqrt:
          width(inst.type == type(inst.a));
        case IrOp.floatConvert:
          width(type(inst.a) != inst.type);
        case IrOp.floatToInt:
          width(inst.type == IrType.i32);
          if (!(inst.imm == 0 || inst.imm == 1)) {
            fail('v$i has an invalid rounding mode');
          }
        case IrOp.sext8 || IrOp.sext16 || IrOp.zext8 || IrOp.zext16:
          // These conversions may extend a narrow value to either width.
          break;
        case IrOp.vSplat:
          width(inst.type == IrType.v128 && type(inst.a) == IrType.i32);
        case IrOp.vExtract:
          width(inst.type == IrType.i32 && type(inst.a) == IrType.v128);
          lanes(inst.imm, 4);
        case IrOp.vInsert:
          width(inst.type == IrType.v128 &&
              type(inst.a) == IrType.v128 &&
              type(inst.b) == IrType.i32);
          lanes(inst.imm, 4);
        case IrOp.vShuffle:
          width(inst.type == IrType.v128 && type(inst.a) == IrType.v128);
          lanes(inst.imm, 256);
        case IrOp.vuAdd || IrOp.vuSub || IrOp.vuMul:
          width(inst.type == IrType.v128 &&
              type(inst.a) == IrType.v128 &&
              type(inst.b) == IrType.v128);
          lanes(inst.imm, 0x10000);
        case IrOp.vuMadd || IrOp.vuMsub:
          width(inst.type == IrType.v128 &&
              type(inst.a) == IrType.v128 &&
              type(inst.b) == IrType.v128 &&
              type(inst.c) == IrType.v128);
          lanes(inst.imm, 0x10000);
        case IrOp.vuMac:
          width(inst.type == IrType.i32 && irIsVuArithmetic(insts[inst.a].op));
        case IrOp.vuItof || IrOp.vuFtoi:
          width(inst.type == IrType.v128 && type(inst.a) == IrType.v128);
          lanes(inst.imm, 32);
        case IrOp.vBlend:
          width(inst.type == IrType.v128 &&
              type(inst.a) == IrType.v128 &&
              type(inst.b) == IrType.v128);
          lanes(inst.imm, 16);
        case IrOp.vuClip:
          width(inst.type == IrType.i32 &&
              type(inst.a) == IrType.v128 &&
              type(inst.b) == IrType.v128);
        default:
          width(inst.type == type(inst.a) && inst.type == type(inst.b));
      }
      if (!irIsVector(inst.op) &&
          inst.op != IrOp.ctxLoad &&
          inst.op != IrOp.ctxStore &&
          inst.op != IrOp.load &&
          inst.op != IrOp.store &&
          (inst.type == IrType.v128 ||
              [inst.a, inst.b, inst.c]
                  .any((v) => v >= 0 && type(v) == IrType.v128))) {
        fail('v$i uses a v128 value outside the vector operations');
      }
    }
    switch (term) {
      case IrExitTerm(:final exit):
        exitStores(insts.length, exit);
      case IrBranch(:final cond):
        value(cond.index, insts.length);
        if (!(type(cond.index) == IrType.i32)) {
          fail('branch condition must be i32');
        }
      case IrJumpDyn(pc: final v):
        value(v.index, insts.length);
        if (!(type(v.index) == IrType.i32)) {
          fail('guest addresses must be i32');
        }
      default:
    }
  }

  @override
  String toString() => [
    'block ${pc.toRadixString(16)}/$tag cost $cost',
    for (final g in guards)
      '  guard ${g.addr.toRadixString(16)} == ${g.value.toRadixString(16)}',
    for (final (i, inst) in insts.indexed) '  v$i = $inst',
    '  $term',
  ].join('\n');
}

/// Builds an [IrBlock].
final class IrBuilder {
  final int pc, tag;
  final _insts = <IrInst>[];
  final _guards = <IrGuard>[];
  final _exits = <IrExit>[];
  final _constants = <(IrType, int, int), IrValue>{};

  IrBuilder(this.pc, {this.tag = 0});

  int get length => _insts.length;

  /// the v128 values so far
  int get vectors => _vectors;
  int _vectors = 0;

  IrValue _emit(IrInst inst) {
    if (inst.type == IrType.v128) _vectors++;
    _insts.add(inst);
    return IrValue(_insts.length - 1);
  }

  IrType typeOf(IrValue value) => _insts[value.index].type;

  IrValue _bin(IrOp op, IrValue a, IrValue b) =>
      _emit(IrInst(op, a: a.index, b: b.index, type: typeOf(a)));

  IrValue _compare(IrOp op, IrValue a, IrValue b) {
    final y = _insts[b.index];
    if ((op == IrOp.eq || op == IrOp.ne) &&
        y.op == IrOp.constant && y.imm == 0 && y.immHi == 0) {
      // a condition against zero is that condition or its inverse
      final x = _insts[a.index];
      switch (x.op) {
        case IrOp.eq || IrOp.ne || IrOp.ltS || IrOp.ltU when op == IrOp.ne:
          return a;
        case IrOp.eq || IrOp.ne:
          return _emit(IrInst(x.op == IrOp.eq ? IrOp.ne : IrOp.eq,
              a: x.a, b: x.b));
        default:
      }
    }
    return _emit(IrInst(op, a: a.index, b: b.index));
  }

  /// a constant; the same constant is shared in a block
  IrValue c32(int value) {
    value = value.toSigned(32);
    return _constants[(IrType.i32, value, 0)] ??= _emit(
      IrInst(IrOp.constant, imm: value),
    );
  }

  /// Portable exact constants, including in dart2js builds.
  IrValue c64(BigInt value) => c64Parts(
    (value & BigInt.from(0xffffffff)).toInt(),
    ((value >> 32) & BigInt.from(0xffffffff)).toInt(),
  );

  IrValue c64Parts(int low, int high) {
    low = low.toSigned(32);
    high = high.toSigned(32);
    return _constants[(IrType.i64, low, high)] ??= _emit(
      IrInst(IrOp.constant, imm: low, immHi: high, type: IrType.i64),
    );
  }

  IrValue ctxLoad(int index, {IrType type = IrType.i32}) =>
      _emit(IrInst(IrOp.ctxLoad, imm: index, type: type));
  void ctxStore(int index, IrValue v) =>
      _emit(IrInst(IrOp.ctxStore, a: v.index, imm: index, type: typeOf(v)));

  IrValue add(IrValue a, IrValue b) => _bin(IrOp.add, a, b);
  IrValue sub(IrValue a, IrValue b) => _bin(IrOp.sub, a, b);
  IrValue mul(IrValue a, IrValue b) => _bin(IrOp.mul, a, b);
  IrValue divS(IrValue a, IrValue b) => _bin(IrOp.divS, a, b);
  IrValue divU(IrValue a, IrValue b) => _bin(IrOp.divU, a, b);
  IrValue remS(IrValue a, IrValue b) => _bin(IrOp.remS, a, b);
  IrValue remU(IrValue a, IrValue b) => _bin(IrOp.remU, a, b);
  IrValue mulHiS(IrValue a, IrValue b) => _bin(IrOp.mulHiS, a, b);
  IrValue mulHiU(IrValue a, IrValue b) => _bin(IrOp.mulHiU, a, b);
  IrValue and(IrValue a, IrValue b) => _bin(IrOp.and, a, b);
  IrValue or(IrValue a, IrValue b) => _bin(IrOp.or, a, b);
  IrValue xor(IrValue a, IrValue b) => _bin(IrOp.xor, a, b);
  IrValue not(IrValue a) =>
      xor(a, typeOf(a) == IrType.i32 ? c32(-1) : c64Parts(-1, -1));
  IrValue shl(IrValue a, IrValue b) => _bin(IrOp.shl, a, b);
  IrValue shrU(IrValue a, IrValue b) => _bin(IrOp.shrU, a, b);
  IrValue shrS(IrValue a, IrValue b) => _bin(IrOp.shrS, a, b);
  IrValue eq(IrValue a, IrValue b) => _compare(IrOp.eq, a, b);
  IrValue ne(IrValue a, IrValue b) => _compare(IrOp.ne, a, b);
  IrValue ltS(IrValue a, IrValue b) => _compare(IrOp.ltS, a, b);
  IrValue ltU(IrValue a, IrValue b) => _compare(IrOp.ltU, a, b);
  IrValue select(IrValue cond, IrValue a, IrValue b) => _emit(
    IrInst(IrOp.select, a: cond.index, b: a.index, c: b.index, type: typeOf(a)),
  );
  IrValue sext8(IrValue a, {IrType? type}) =>
      _emit(IrInst(IrOp.sext8, a: a.index, type: type ?? typeOf(a)));
  IrValue sext16(IrValue a, {IrType? type}) =>
      _emit(IrInst(IrOp.sext16, a: a.index, type: type ?? typeOf(a)));
  IrValue zext8(IrValue a, {IrType? type}) =>
      _emit(IrInst(IrOp.zext8, a: a.index, type: type ?? typeOf(a)));
  IrValue zext16(IrValue a, {IrType? type}) =>
      _emit(IrInst(IrOp.zext16, a: a.index, type: type ?? typeOf(a)));

  IrValue sext32(IrValue a) =>
      _emit(IrInst(IrOp.sext32, a: a.index, type: IrType.i64));
  IrValue zext32(IrValue a) =>
      _emit(IrInst(IrOp.zext32, a: a.index, type: IrType.i64));
  IrValue trunc32(IrValue a) => _emit(IrInst(IrOp.trunc32, a: a.index));

  int _exitIndex(IrExit? exit) {
    if (exit == null) return -1;
    if (_exits.isNotEmpty && identical(_exits.last, exit))
      return _exits.length - 1;
    _exits.add(exit);
    return _exits.length - 1;
  }

  /// [unmapped] exits the block before an access to an unmapped page,
  /// instead of calling the host; the address is left in [JitCtx.faultAddr]
  ///
  /// [local] uses the runtime local buffer, wrapping and aligning the byte
  /// offset to the access size. It supports little-endian words and vectors.
  IrValue load(
    int size,
    IrValue addr, {
    bool signed = false,
    IrType type = IrType.i32,
    IrEndian endian = IrEndian.little,
    IrExit? unmapped,
    IrTranslation? translation,
    bool local = false,
  }) => _emit(
    IrInst(
      IrOp.load,
      a: addr.index,
      imm: size,
      aux: signed ? 1 : 0,
      exit: _exitIndex(unmapped),
      type: type,
      endian: endian,
      translation: _translation(translation),
      local: local,
    ),
  );
  void store(
    int size,
    IrValue addr,
    IrValue v, {
    IrEndian endian = IrEndian.little,
    IrExit? unmapped,
    IrTranslation? translation,
    bool local = false,
  }) => _emit(
    IrInst(
      IrOp.store,
      a: addr.index,
      b: v.index,
      imm: size,
      exit: _exitIndex(unmapped),
      type: typeOf(v),
      endian: endian,
      translation: _translation(translation),
      local: local,
    ),
  );

  static int _translation(IrTranslation? t) {
    if (t == null) return -1;
    if (t.table < 0 || t.table > 0x7fff || t.key <= 0 || t.key > 0xffff) {
      throw ArgumentError('invalid translation table or key');
    }
    return t.table << 16 | t.key;
  }

  IrValue floatBinary(IrOp op, IrValue a, IrValue value) {
    if (!const [
      IrOp.floatAdd,
      IrOp.floatSub,
      IrOp.floatMul,
      IrOp.floatDiv,
    ].contains(op)) {
      throw ArgumentError.value(op);
    }
    return _emit(IrInst(op, a: a.index, b: value.index, type: typeOf(a)));
  }

  IrValue floatSqrt(IrValue a) =>
      _emit(IrInst(IrOp.floatSqrt, a: a.index, type: typeOf(a)));

  /// binary32 (i32) to binary64 (i64) exactly, or back rounding to nearest
  IrValue floatConvert(IrValue a) => _emit(
    IrInst(
      IrOp.floatConvert,
      a: a.index,
      type: typeOf(a) == IrType.i32 ? IrType.i64 : IrType.i32,
    ),
  );

  /// IEEE bits to a signed word, to nearest even or with [truncate] toward zero
  IrValue floatToInt(IrValue a, {bool truncate = false}) =>
      _emit(IrInst(IrOp.floatToInt, a: a.index, imm: truncate ? 1 : 0));

  IrValue vSplat(IrValue a) =>
      _emit(IrInst(IrOp.vSplat, a: a.index, type: IrType.v128));
  IrValue vExtract(IrValue a, int lane) =>
      _emit(IrInst(IrOp.vExtract, a: a.index, imm: lane));
  IrValue vInsert(IrValue a, IrValue value, int lane) => _emit(IrInst(
      IrOp.vInsert,
      a: a.index,
      b: value.index,
      imm: lane,
      type: IrType.v128));
  IrValue vShuffle(IrValue a, int lanes) => _emit(
      IrInst(IrOp.vShuffle, a: a.index, imm: lanes, type: IrType.v128));
  IrValue vBlend(IrValue a, IrValue b, int mask) => _emit(IrInst(IrOp.vBlend,
      a: a.index, b: b.index, imm: mask, type: IrType.v128));
  /// [IrOp.vuAdd] to [IrOp.vuMsub] ([op]) of the lanes [aLanes] of [a] and
  /// [bLanes] of [b], as for [vShuffle], with the accumulator [c] of
  /// vuMadd and vuMsub
  IrValue vuArithmetic(IrOp op, IrValue a, IrValue b,
      {IrValue? c, int aLanes = 0xe4, int bLanes = 0xe4}) {
    if (!irIsVuArithmetic(op) ||
        (c != null) != (op == IrOp.vuMadd || op == IrOp.vuMsub)) {
      throw ArgumentError.value(op);
    }
    return _emit(IrInst(op,
        a: a.index,
        b: b.index,
        c: c?.index ?? -1,
        imm: aLanes | bLanes << 8,
        type: IrType.v128));
  }

  IrValue vuMac(IrValue result) =>
      _emit(IrInst(IrOp.vuMac, a: result.index));
  IrValue vuItof(IrValue a, int shift) => _emit(
      IrInst(IrOp.vuItof, a: a.index, imm: shift, type: IrType.v128));
  IrValue vuFtoi(IrValue a, int shift) => _emit(
      IrInst(IrOp.vuFtoi, a: a.index, imm: shift, type: IrType.v128));
  IrValue vuMax(IrValue a, IrValue b) =>
      _emit(IrInst(IrOp.vuMax, a: a.index, b: b.index, type: IrType.v128));
  IrValue vuMin(IrValue a, IrValue b) =>
      _emit(IrInst(IrOp.vuMin, a: a.index, b: b.index, type: IrType.v128));
  IrValue vuClip(IrValue a, IrValue b) =>
      _emit(IrInst(IrOp.vuClip, a: a.index, b: b.index));

  IrValue call(int helper, [IrValue? a, IrValue? b, IrValue? c]) {
    final zero = c32(0);
    return _emit(
      IrInst(
        IrOp.call,
        a: (a ?? zero).index,
        b: (b ?? zero).index,
        c: (c ?? zero).index,
        imm: helper,
      ),
    );
  }

  void exitIf(IrValue cond, IrExit exit) {
    _emit(IrInst(IrOp.exitIf, a: cond.index, aux: _exitIndex(exit)));
  }

  /// Exits before an access requiring a host callback. The caller can
  /// synchronize guest state and execute that access outside the block.
  void guardMapped(IrValue address, IrExit exit, {bool write = false}) {
    _emit(
      IrInst(
        IrOp.guardMapped,
        a: address.index,
        imm: write ? 1 : 0,
        aux: _exitIndex(exit),
      ),
    );
  }

  void guard(int addr, int value,
          {IrEndian endian = IrEndian.little, bool entry = true}) =>
      _guards.add((
        addr: addr.toUnsigned(32),
        value: value.toUnsigned(32),
        endian: endian,
        entry: entry,
      ));

  IrBlock finish(IrTerm term, {required int cost}) => IrBlock(
    pc,
    tag,
    cost,
    List.unmodifiable(_insts),
    term,
    List.unmodifiable(_guards),
    List.unmodifiable(_exits),
  );
}
