import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../util/int.dart';
import 'allegrex.dart';
import 'vfpu.dart';

/// Lowers instructions with the same state and clock model as Allegrex.step.
final class AllegrexTranslator {
  static const ctxRegs = JitCtx.user;
  static const ctxHi = ctxRegs + 32;
  static const ctxLo = ctxHi + 1;
  static const ctxLinked = ctxLo + 1;
  static const ctxFcc = ctxLinked + 1;
  static const ctxVfpuZeroLanes = ctxFcc + 1;
  static const ctxVcc = ctxVfpuZeroLanes + 1;
  static const ctxPrefixS = ctxVcc + 1;
  static const ctxPrefixT = ctxPrefixS + 1;
  static const ctxPrefixD = ctxPrefixT + 1;
  static const ctxFpr = ctxPrefixD + 1;
  static const ctxVfpr = ctxFpr + 32;
  static const ctxWords = ctxVfpr + 128;
  static const maxInstructions = 32;

  static const reasonInterpret = JitReason.user;
  static const reasonStore = JitReason.user + 1;

  final int? Function(int pc) fetch;
  final int pageBytes;
  final bool Function(int pc) isReleased;

  AllegrexTranslator(this.fetch, this.pageBytes, this.isReleased);

  IrBlock? translate(int pc) => _Block(this, pc).translate();
}

final class _Block {
  final AllegrexTranslator t;
  final int pc;
  final IrBuilder b;
  final _values =
      List<IrValue?>.filled(AllegrexTranslator.ctxWords - JitCtx.user, null);
  final _dirty = <int>{};
  int _count = 0;

  // The pending VFPU prefixes, known while translating: a block starts
  // with the defaults, and a prefix instruction sets one from its
  // immediate. They are kept in the context too, so that every exit
  // hands the pending prefixes to the interpreter.
  int _prefixS = AllegrexState.pfxDefault;
  int _prefixT = AllegrexState.pfxDefault;
  int _prefixD = AllegrexState.pfxdDefault;

  bool get _prefixPending =>
      _prefixS != AllegrexState.pfxDefault ||
      _prefixT != AllegrexState.pfxDefault ||
      _prefixD != AllegrexState.pfxdDefault;

  _Block(this.t, this.pc) : b = IrBuilder(pc);

  IrValue _get(int index) {
    if (index == AllegrexTranslator.ctxRegs) return b.c32(0);
    return _values[index - JitCtx.user] ??= b.ctxLoad(index);
  }

  void _set(int index, IrValue value) {
    if (index == AllegrexTranslator.ctxRegs) return;
    _values[index - JitCtx.user] = value;
    _dirty.add(index);
  }

  List<(int, IrValue)> _stores() => [
        for (final index in _dirty) (index, _values[index - JitCtx.user]!),
      ];

  IrExit _interpret(int at) => IrExit(AllegrexTranslator.reasonInterpret, at,
      spent: _count, stores: _stores());

  IrBlock _finish(IrTerm term) {
    for (final index in _dirty) {
      b.ctxStore(index, _values[index - JitCtx.user]!);
    }
    return b.finish(term, cost: _count);
  }

  int? _fetch(int at) {
    final word = t.fetch(at);
    if (word != null) b.guard(at, word);
    return word;
  }

  IrBlock? translate() {
    // A block on a released page ends after a store. Keeping all its words
    // on one page lets the next entry guard check any modified instruction.
    final pageEnd = (pc & -t.pageBytes) + t.pageBytes;
    final stopAfterStore = t.isReleased(pc);
    var at = pc;
    while (at < pageEnd && _count < AllegrexTranslator.maxInstructions) {
      final word = _fetch(at);
      if (word == null) break;
      if (_isBranch(word)) {
        // A pending prefix must not reach a chained block, which starts
        // with the defaults.
        if (_prefixPending) {
          return _finish(
              IrExitTerm(IrExit(AllegrexTranslator.reasonInterpret, at)));
        }
        if (at + 4 < pageEnd &&
            _count + 2 <= AllegrexTranslator.maxInstructions) {
          return _branch(word, at);
        }
        break;
      }
      if (!_lower(word, at)) {
        if (_count == 0) return null;
        return _finish(
            IrExitTerm(IrExit(AllegrexTranslator.reasonInterpret, at)));
      }
      _count++;
      at += 4;
      if (stopAfterStore && _writesMemory(word)) break;
    }
    if (_count == 0) return null;
    return _finish(_prefixPending
        ? IrExitTerm(IrExit(AllegrexTranslator.reasonInterpret, at))
        : IrJump(at));
  }

  @pragma('vm:prefer-inline')
  static bool _isBranch(int word) => switch (word >>> 26) {
        0 => (word.mask6) == 8 || (word.mask6) == 9,
        1 => ((word >>> 16).mask4) <= 3,
        >= 2 && <= 7 || >= 0x14 && <= 0x17 => true,
        0x11 => ((word >>> 21).mask5) == 8,
        _ => false,
      };

  IrBlock _branch(int word, int at) {
    final before = _interpret(at);
    final slot = _fetch(at + 4);
    if (slot == null) return b.finish(IrExitTerm(before), cost: _count);

    final op = word >>> 26, rs = (word >>> 21).mask5, rt = (word >>> 16).mask5;
    final source = _get(AllegrexTranslator.ctxRegs + rs);
    final zero = b.c32(0);
    final afterSlot = at + 8;
    final IrTerm term;
    if (op == 0) {
      // JR and JALR take the signed register value in the interpreter.
      // Leave negative destinations to it so their PC representation survives.
      b.exitIf(b.ltS(source, zero), before);
      if ((word.mask6) == 9) {
        _set(AllegrexTranslator.ctxRegs + ((word >>> 11).mask5), b.c32(afterSlot));
      }
      term = IrJumpDyn(source);
    } else if (op == 2 || op == 3) {
      if (op == 3) _set(AllegrexTranslator.ctxRegs + 31, b.c32(afterSlot));
      term = IrJump(((at + 4) & 0xf0000000) | ((word.mask26) << 2));
    } else {
      final other = _get(AllegrexTranslator.ctxRegs + rt);
      final cond = switch (op) {
        1 => !rt.bit0 ? b.ltS(source, zero) : b.ltS(b.c32(-1), source),
        4 || 0x14 => b.eq(source, other),
        5 || 0x15 => b.ne(source, other),
        6 || 0x16 => b.ltS(source, b.c32(1)),
        0x11 => _fpBranchCondition(rt),
        _ => b.ltS(zero, source),
      };
      final target = at + 4 + (word.rel16 << 2);
      final likely = op == 1 || op == 0x11 ? rt.bit1 : op >= 0x14;
      if (likely) {
        b.exitIf(
            b.eq(cond, zero),
            IrExit(AllegrexTranslator.reasonInterpret, afterSlot,
                spent: _count + 1, stores: before.stores, link: true));
      }
      if (op == 1 && rt >= 0x10) {
        _set(AllegrexTranslator.ctxRegs + 31, b.c32(afterSlot));
      }
      term = likely ? IrJump(target) : IrBranch(cond, target, afterSlot);
    }

    // A fault or an unsupported instruction in the slot replays the branch
    // from its original registers, including the link register.
    if (!_lower(slot, at + 4, before: before)) {
      return b.finish(IrExitTerm(before), cost: _count + 1);
    }
    _count += 2;
    return _finish(term);
  }

  IrValue _fpBranchCondition(int rt) {
    final mask = 1 << (rt >>> 2);
    return b.eq(b.and(_get(AllegrexTranslator.ctxFcc), b.c32(mask)),
        b.c32(!rt.bit0 ? 0 : mask));
  }

  bool _lower(int word, int at, {IrExit? before}) {
    final op = word >>> 26;
    final rs = (word >>> 21).mask5, rt = (word >>> 16).mask5, rd = (word >>> 11).mask5;
    final sa = (word >>> 6).mask5, fn = word.mask6;
    final imm = word.rel16;
    final uimm = word.mask16;
    IrValue source() => _get(AllegrexTranslator.ctxRegs + rs);
    IrValue other() => _get(AllegrexTranslator.ctxRegs + rt);
    final IrValue result;
    var dest = rt;
    switch (op) {
      case 0:
        dest = rd;
        switch (fn) {
          case 0x00:
            result = b.shl(other(), b.c32(sa));
          case 0x02:
            result = rs == 1
                ? _rotate(other(), b.c32(sa))
                : b.shrU(other(), b.c32(sa));
          case 0x03:
            result = b.shrS(other(), b.c32(sa));
          case 0x04:
            result = b.shl(other(), _shift(source()));
          case 0x06:
            final by = _shift(source());
            result = sa.bit0 ? _rotate(other(), by) : b.shrU(other(), by);
          case 0x07:
            result = b.shrS(other(), _shift(source()));
          case 0x0a || 0x0b:
            final cond =
                fn == 0x0a ? b.eq(other(), b.c32(0)) : b.ne(other(), b.c32(0));
            result =
                b.select(cond, source(), _get(AllegrexTranslator.ctxRegs + rd));
          case 0x0d || 0x0f:
            return true; // BREAK and SYNC
          case 0x10:
            result = _get(AllegrexTranslator.ctxHi);
          case 0x11:
            _set(AllegrexTranslator.ctxHi, source());
            return true;
          case 0x12:
            result = _get(AllegrexTranslator.ctxLo);
          case 0x13:
            _set(AllegrexTranslator.ctxLo, source());
            return true;
          case 0x18 || 0x19:
            final a = source(), v = other();
            _set(AllegrexTranslator.ctxHi,
                fn == 0x18 ? b.mulHiS(a, v) : b.mulHiU(a, v));
            _set(AllegrexTranslator.ctxLo, b.mul(a, v));
            return true;
          case 0x1a || 0x1b:
            _divide(source(), other(), signed: fn == 0x1a);
            return true;
          case 0x20 || 0x21:
            result = b.add(source(), other());
          case 0x22 || 0x23:
            result = b.sub(source(), other());
          case 0x24:
            result = b.and(source(), other());
          case 0x25:
            result = b.or(source(), other());
          case 0x26:
            result = b.xor(source(), other());
          case 0x27:
            result = b.not(b.or(source(), other()));
          case 0x2a:
            result = b.ltS(source(), other());
          case 0x2b:
            result = b.ltU(source(), other());
          case 0x2c:
            result = b.select(b.ltS(other(), source()), source(), other());
          case 0x2d:
            result = b.select(b.ltS(source(), other()), source(), other());
          default:
            return false;
        }
      case 1:
        return rt == 0x1f; // SYNCI
      case 0x08 || 0x09:
        result = b.add(source(), b.c32(imm));
      case 0x0a:
        result = b.ltS(source(), b.c32(imm));
      case 0x0b:
        result = b.ltU(source(), b.c32(imm));
      case 0x0c:
        result = b.and(source(), b.c32(uimm));
      case 0x0d:
        result = b.or(source(), b.c32(uimm));
      case 0x0e:
        result = b.xor(source(), b.c32(uimm));
      case 0x0f:
        result = b.c32(uimm << 16);
      case 0x11:
        switch (rs) {
          case 0 || 1:
            result = _get(AllegrexTranslator.ctxFpr + rd);
          case 4 || 5:
            _set(AllegrexTranslator.ctxFpr + rd, other());
            return true;
          case 0x10:
            return _singleFloat(rd, rt, sa, fn, at, before);
          case 0x14:
            if (fn != 0x20) return false;
            _intToFloat(rd, sa);
            return true;
          default:
            return false;
        }
      case 0x1c:
        if (fn != 2) return false;
        dest = rd;
        result = b.mul(source(), other());
      case 0x1f:
        switch (fn) {
          case 0:
            result =
                b.and(b.shrU(source(), b.c32(sa)), b.c32((1 << (rd + 1)) - 1));
          case 4:
            if (rd < sa) return false;
            final mask = b.c32(((1 << (rd - sa + 1)) - 1) << sa);
            result = b.or(b.and(other(), b.not(mask)),
                b.and(b.shl(source(), b.c32(sa)), mask));
          case 0x20:
            dest = rd;
            switch (sa) {
              case 0x10:
                result = b.sext8(other());
              case 0x18:
                result = b.sext16(other());
              default:
                return false;
            }
          default:
            return false;
        }
      case 0x20 ||
            0x21 ||
            0x23 ||
            0x24 ||
            0x25 ||
            0x28 ||
            0x29 ||
            0x2b ||
            0x31 ||
            0x39:
        _memory(word, source(), at, before);
        return true;
      case 0x2f || 0x33:
        return true; // CACHE and PREF
      case 0x12 || 0x18 || 0x19 || 0x1b || 0x34 || 0x3c:
        return _vfpu(word, at, before);
      case 0x37:
        return _vfpuImmediate(word, before);
      case 0x32 || 0x36 || 0x3a || 0x3e:
        _vectorMemory(word, source(), at, before);
        return true;
      case 0x3f:
        if (word >>> 16 != 0xffff) return false;
        _set(AllegrexTranslator.ctxVfpuZeroLanes, b.c32(0));
        return true; // VNOP and VFPU synchronisation
      default:
        return false;
    }
    _set(AllegrexTranslator.ctxRegs + dest, result);
    return true;
  }

  IrValue _shift(IrValue value) => b.and(value, b.c32(31));

  IrValue _rotate(IrValue value, IrValue by) =>
      b.or(b.shrU(value, by), b.shl(value, _shift(b.sub(b.c32(0), by))));

  void _divide(IrValue a, IrValue divisor, {required bool signed}) {
    final zero = b.eq(divisor, b.c32(0));
    final quotient = signed ? b.divS(a, divisor) : b.divU(a, divisor);
    final remainder = signed ? b.remS(a, divisor) : b.remU(a, divisor);
    final zeroQuotient =
        signed ? b.select(b.ltS(a, b.c32(0)), b.c32(1), b.c32(-1)) : b.c32(-1);
    _set(AllegrexTranslator.ctxLo, b.select(zero, zeroQuotient, quotient));
    _set(AllegrexTranslator.ctxHi, b.select(zero, a, remainder));
  }

  IrValue _floatMagnitude(IrValue bits) => b.and(bits, b.c32(0x7fffffff));

  bool _singleFloat(int fs, int ft, int fd, int fn, int at, IrExit? before) {
    final dest = AllegrexTranslator.ctxFpr + fd;
    final a = _get(AllegrexTranslator.ctxFpr + fs);
    final magnitude = _floatMagnitude(a);
    final zero = b.c32(0), infinity = b.c32(0x7f800000);
    if (fn >= 0x30) {
      _compareFloat(a, _get(AllegrexTranslator.ctxFpr + ft), fn.mask3, fd >>> 2);
      return true;
    }
    final replay = before ?? _interpret(at);
    if (fn == 0x0d) {
      // The CPU clamps large and NaN results differently from the IR.
      b.exitIf(b.eq(b.ltU(magnitude, b.c32(0x4f000000)), zero), replay);
      _set(dest, b.floatToInt(a, truncate: true));
      return true;
    }
    if (fn > 7) return false;

    // Exceptional operations use the interpreter's NaN and infinity rules.
    final finite = b.ltU(magnitude, infinity);
    final IrValue result;
    if (fn <= 3) {
      final other = _get(AllegrexTranslator.ctxFpr + ft);
      final otherMagnitude = _floatMagnitude(other);
      final otherValid = fn == 3
          ? b.and(b.ltU(otherMagnitude, infinity), b.ne(otherMagnitude, zero))
          : b.ltU(otherMagnitude, infinity);
      b.exitIf(b.eq(b.and(finite, otherValid), zero), replay);
      const ops = [IrOp.floatAdd, IrOp.floatSub, IrOp.floatMul, IrOp.floatDiv];
      result = b.floatConvert(
          b.floatBinary(ops[fn], b.floatConvert(a), b.floatConvert(other)));
    } else {
      final invalid = fn == 4
          ? b.or(
              b.eq(finite, zero), b.and(b.ltS(a, zero), b.ne(magnitude, zero)))
          : b.eq(finite, zero);
      b.exitIf(invalid, replay);
      result = switch (fn) {
        4 => b.floatConvert(b.floatSqrt(b.floatConvert(a))),
        5 => magnitude,
        6 => a,
        _ => b.xor(a, b.c32(0x80000000)),
      };
    }
    _set(dest, result);
    return true;
  }

  void _intToFloat(int fs, int fd) {
    final raw = _get(AllegrexTranslator.ctxFpr + fs);
    // Encode the biased word in the low mantissa bits of 2^52. Subtracting
    // the bias in binary64 gives the exact signed value before narrowing.
    final biased = b.zext32(b.xor(raw, b.c32(0x80000000)));
    final encoded = b.or(b.c64Parts(0, 0x43300000), biased);
    final value = b.floatBinary(
        IrOp.floatSub, encoded, b.c64Parts(0x80000000, 0x43300000));
    _set(AllegrexTranslator.ctxFpr + fd, b.floatConvert(value));
  }

  void _compareFloat(IrValue a, IrValue other, int cond, int cc) {
    final zero = b.c32(0), infinity = b.c32(0x7f800000);
    final x = _floatMagnitude(a), y = _floatMagnitude(other);
    final unordered = b.or(b.ltU(infinity, x), b.ltU(infinity, y));
    final bothZero = b.eq(b.or(x, y), zero);
    var result = !cond.bit0 ? zero : unordered;
    if (cond.bit1) {
      final equal =
          b.and(b.eq(unordered, zero), b.or(b.eq(a, other), bothZero));
      result = b.or(result, equal);
    }
    if (cond.bit2) {
      final negative = b.ltS(a, zero);
      final sameSign = b.select(negative, b.ltU(y, x), b.ltU(x, y));
      final less = b.select(b.ltS(b.xor(a, other), zero), negative, sameSign);
      result = b.or(result, b.and(less, b.eq(b.or(unordered, bothZero), zero)));
    }
    final fcc = _get(AllegrexTranslator.ctxFcc);
    _set(AllegrexTranslator.ctxFcc,
        b.or(b.and(fcc, b.c32(~(1 << cc))), b.shl(result, b.c32(cc))));
  }

  static bool _writesMemory(int word) => switch (word >>> 26) {
        0x28 || 0x29 || 0x2b || 0x39 || 0x3a || 0x3e => true,
        _ => false,
      };

  void _memory(int word, IrValue base, int at, IrExit? before) {
    final op = word >>> 26, rt = (word >>> 16).mask5;
    final size = switch (op) {
      0x20 || 0x24 || 0x28 => 1,
      0x21 || 0x25 || 0x29 => 2,
      _ => 4,
    };
    final address = b.add(base, b.c32(word.rel16));
    final replay = before ?? _interpret(at);
    if (size > 1) {
      // The interpreter handles the unaligned and region-end cases.
      b.exitIf(b.and(address, b.c32(size - 1)), replay);
    }

    final fp = op == 0x31 || op == 0x39;
    final index =
        (fp ? AllegrexTranslator.ctxFpr : AllegrexTranslator.ctxRegs) + rt;
    if (_writesMemory(word)) {
      b.store(size, address, _get(index),
          unmapped: IrExit(AllegrexTranslator.reasonStore, replay.pc,
              spent: replay.spent, stores: replay.stores));
      if (!fp) _set(AllegrexTranslator.ctxLinked, b.c32(0));
    } else {
      _set(
          index,
          b.load(size, address,
              signed: op == 0x20 || op == 0x21, unmapped: replay));
    }
  }

  /// The values of [count] lanes of a vector operand.
  List<IrValue> _vector(int operand, int count) => [
        for (final lane in PspVfpuExec.operandLanes(operand, count))
          _get(AllegrexTranslator.ctxVfpr + lane),
      ];

  /// The first [count] lanes of a source operand of [size] lanes as
  /// [prefix] presents them, or null when the interpreter handles the
  /// combination. The register lanes read are added to [reads] for the
  /// caller's check. With [raw] (the bit moves) the constants are their
  /// single-precision bits; the arithmetic takes only the exact ones.
  /// With [pipes] (the arithmetic) a lane naming a register lane past
  /// the size has a quirk left to the interpreter.
  List<IrValue>? _source(
      int operand, int size, int prefix, int count, List<IrValue> reads,
      {bool raw = false, bool pipes = false}) {
    final lanes = PspVfpuExec.operandLanes(operand, size);
    final out = <IrValue>[];
    for (var i = 0; i < count; i++) {
      final swizzle = (prefix >> 2 * i).mask2;
      final abs = (prefix >> 8 + i).mask1;
      IrValue value;
      if ((prefix >> 12 + i).bit0) {
        final index = swizzle + abs * 4;
        if (!raw && !PspVfpuExec.prefixConstantExact(index)) return null;
        value = b.c32(PspVfpuExec.prefixConstantBits(index));
      } else {
        if (swizzle >= size) {
          if (pipes) return null;
          value = b.c32(0);
        } else {
          value = _get(AllegrexTranslator.ctxVfpr + lanes[swizzle]);
          reads.add(value);
        }
        if (abs != 0) value = _floatMagnitude(value);
      }
      if ((prefix >> 16 + i).bit0) value = b.xor(value, b.c32(0x80000000));
      out.add(value);
    }
    return out;
  }

  /// Whether the destination prefix only masks lanes out of [count],
  /// with no saturation, which the interpreter applies.
  bool _plainDestination(int count) {
    for (var i = 0; i < count; i++) {
      if (!(_prefixD >> 8 + i).bit0 && _prefixD >> 2 * i & 3 != 0) {
        return false;
      }
    }
    return true;
  }

  /// Nonzero when any of [values] is a denormal, an infinity or a NaN.
  /// The interpreter flushes denormals and has its own NaN rules, so
  /// those operands leave compiled code.
  IrValue _irregular(List<IrValue> values) {
    var any = b.c32(0);
    for (final value in values) {
      final magnitude = _floatMagnitude(value);
      final normal = b.ltU(
          b.sub(magnitude, b.c32(0x00800000)), b.c32(0x7f000000));
      final regular = b.or(normal, b.eq(magnitude, b.c32(0)));
      any = b.or(any, b.eq(regular, b.c32(0)));
    }
    return any;
  }

  IrValue _wide(IrValue bits) => b.floatConvert(bits);

  /// Writes single-precision [results] to the lanes of [operand] the
  /// destination prefix does not mask, after leaving for the interpreter
  /// when [irregular] is set or a written result is a denormal, which
  /// the interpreter flushes. Then consumes the prefixes.
  void _writeVector(int operand, List<IrValue> results, IrValue irregular,
      IrExit replay,
      {bool raw = false}) {
    var exit = irregular;
    for (var i = 0; i < results.length; i++) {
      if (raw || (_prefixD >> 8 + i).bit0) continue;
      final magnitude = _floatMagnitude(results[i]);
      exit = b.or(exit, b.ltU(b.sub(magnitude, b.c32(1)), b.c32(0x007fffff)));
    }
    b.exitIf(exit, replay);
    final lanes = PspVfpuExec.operandLanes(operand, results.length);
    for (var i = 0; i < results.length; i++) {
      if ((_prefixD >> 8 + i).bit0) continue;
      _set(AllegrexTranslator.ctxVfpr + lanes[i], results[i]);
    }
    _consumePrefixes();
  }

  void _setPrefixes(int s, int t, int d) {
    _prefixS = s;
    _prefixT = t;
    _prefixD = d;
    _set(AllegrexTranslator.ctxPrefixS, b.c32(s));
    _set(AllegrexTranslator.ctxPrefixT, b.c32(t));
    _set(AllegrexTranslator.ctxPrefixD, b.c32(d));
  }

  void _consumePrefixes() {
    if (_prefixPending) {
      _setPrefixes(AllegrexState.pfxDefault, AllegrexState.pfxDefault,
          AllegrexState.pfxdDefault);
    }
    _set(AllegrexTranslator.ctxVfpuZeroLanes, b.c32(0));
  }

  /// The prefix instructions and VIIM / VFIM. A prefix only updates the
  /// translator's pending prefixes; the operation that consumes it is
  /// translated for that immediate value.
  bool _vfpuImmediate(int word, IrExit? before) {
    final value = word & 0xfffff;
    switch ((word >>> 23).mask3) {
      case 0 || 2 || 4:
        // A prefix in a delay slot would reach the branch target.
        if (before != null) return false;
        final func = (word >>> 23).mask3;
        _setPrefixes(func == 0 ? value : _prefixS,
            func == 2 ? value : _prefixT, func == 4 ? value : _prefixD);
      case 6 || 7:
        final lane = PspVfpuExec.operandLanes((word >>> 16).mask7, 1)[0];
        _set(
            AllegrexTranslator.ctxVfpr + lane,
            b.c32(word >>> 23 & 7 == 6
                ? PspVfpuExec.immediateIntBits(word)
                : PspVfpuExec.immediateHalfBits(word)));
      default:
        return false;
    }
    _set(AllegrexTranslator.ctxVfpuZeroLanes, b.c32(0));
    return true;
  }

  /// The common VFPU operations, specialised for the pending prefixes,
  /// which the translator knows from the prefix instructions' immediates.
  /// [PspJit.run] enters compiled code only with the default prefixes,
  /// and a block ends with an exit to the interpreter while a prefix is
  /// pending, so no other prefixes reach compiled code.
  bool _vfpu(int word, int at, IrExit? before) {
    final op = word >>> 26;
    final vd = word.mask7, vs = (word >>> 8).mask7, vt = (word >>> 16).mask7;
    final n = PspVfpuExec.sizeOfWord(word);
    final zero = b.c32(0);
    final reads = <IrValue>[];
    switch (op) {
      case 0x12:
        return _vfpuTransfer(word);
      case 0x18 || 0x19:
        final key = op << 4 | ((word >>> 23).mask3);
        if (key != 0x180 &&
            key != 0x181 &&
            key != 0x190 &&
            key != 0x191 &&
            key != 0x192) {
          return false;
        }
        final List<IrValue> results;
        if (key == 0x191) {
          // VDOT sums the products in order from a positive zero, and
          // the lanes past the size add a positive zero.
          if (_prefixS != AllegrexState.pfxDefault ||
              _prefixT != AllegrexState.pfxDefault ||
              !_plainDestination(1)) {
            return false;
          }
          final a = _vector(vs, n), other = _vector(vt, n);
          reads
            ..addAll(a)
            ..addAll(other);
          var total = b.c64Parts(0, 0);
          for (var i = 0; i < n; i++) {
            total = b.floatBinary(IrOp.floatAdd, total,
                b.floatBinary(IrOp.floatMul, _wide(a[i]), _wide(other[i])));
          }
          if (n < 4) {
            total = b.floatBinary(IrOp.floatAdd, total, b.c64Parts(0, 0));
          }
          results = [b.floatConvert(total)];
        } else {
          if (!_plainDestination(n)) return false;
          final a = _source(vs, n, _prefixS, n, reads, pipes: true);
          final other = _source(
              vt, key == 0x192 ? 1 : n, _prefixT, key == 0x192 ? 1 : n, reads,
              pipes: true);
          if (a == null || other == null) return false;
          final binary = switch (key) {
            0x180 => IrOp.floatAdd,
            0x181 => IrOp.floatSub,
            _ => IrOp.floatMul,
          };
          results = [
            for (var i = 0; i < n; i++)
              b.floatConvert(b.floatBinary(binary, _wide(a[i]),
                  _wide(other[key == 0x192 ? 0 : i]))),
          ];
        }
        _writeVector(vd, results, _irregular(reads), before ?? _interpret(at));
        return true;
      case 0x1b:
        if (word >>> 23 & 7 != 0) return false;
        final a = _source(vs, n, _prefixS, n, reads);
        final other = _source(vt, n, _prefixT, n, reads);
        if (a == null || other == null) return false;
        return _vfpuCompare(word.mask5, a, other, reads, at, before);
      case 0x34:
        final family = (word >>> 23).mask3;
        if (family == 0 && vt <= 2) {
          // VMOV, VABS and VNEG move the raw bits.
          if (!_plainDestination(n)) return false;
          final a = _source(vs, n, _prefixS, n, reads, raw: true)!;
          _writeVector(
              vd,
              [
                for (final x in a)
                  switch (vt) {
                    0 => x,
                    1 => _floatMagnitude(x),
                    _ => b.xor(x, b.c32(0x80000000)),
                  },
              ],
              zero,
              before ?? _interpret(at),
              raw: true);
          return true;
        }
        if (family == 0 && vt == 6) {
          // VZERO writes positive zero to every lane under default prefixes.
          if (_prefixPending) return false;
          _writeVector(
              vd, List<IrValue>.filled(n, zero), zero, before ?? _interpret(at),
              raw: true);
          return true;
        }
        if (family == 5 && ((word >>> 21).mask2) == 0) {
          // VI2F reads the register lanes without the source prefix,
          // exactly in binary64, rounded once.
          if (!_plainDestination(n)) return false;
          final scale = b.c64Parts(0, (1023 - ((word >>> 16).mask5)) << 20);
          final results = [
            for (final x in _vector(vs, n))
              b.floatConvert(
                  b.floatBinary(IrOp.floatMul, _intToWide(x), scale)),
          ];
          _writeVector(vd, results, zero, before ?? _interpret(at));
          return true;
        }
        return false;
      case 0x3c:
        final func = (word >>> 23).mask3;
        if (func < 1 || func > 3) return false;
        // VTFM and VHTFM: lane i is the dot product of the vector with
        // line i of the matrix read transposed.
        final count = func + 1;
        final homogeneous = n == func;
        if (!homogeneous && n != count) return false;
        if (!_plainDestination(count)) return false;
        final vector = _source(vt, n, _prefixT, n, reads);
        if (vector == null) return false;
        final results = <IrValue>[];
        for (var i = 0; i < count; i++) {
          var total = b.c64Parts(0, 0);
          for (var j = 0; j < count; j++) {
            final m = _get(AllegrexTranslator.ctxVfpr +
                PspVfpuExec.matrixIndex(vs, j, i));
            reads.add(m);
            final term = homogeneous && j == count - 1
                ? _wide(m)
                : b.floatBinary(IrOp.floatMul, _wide(m), _wide(vector[j]));
            total = b.floatBinary(IrOp.floatAdd, total, term);
          }
          results.add(b.floatConvert(total));
        }
        _writeVector(vd, results, _irregular(reads), before ?? _interpret(at));
        return true;
      default:
        return false;
    }
  }

  /// A signed word converted exactly to binary64 bits.
  IrValue _intToWide(IrValue raw) {
    final biased = b.zext32(b.xor(raw, b.c32(0x80000000)));
    final encoded = b.or(b.c64Parts(0, 0x43300000), biased);
    return b.floatBinary(
        IrOp.floatSub, encoded, b.c64Parts(0x80000000, 0x43300000));
  }

  /// MFC2, MTC2, CFC2, MFVC and MTVC (register file).
  bool _vfpuTransfer(int word) {
    final rs = (word >>> 21).mask5, rt = (word >>> 16).mask5;
    final reg = ((word >>> 11).mask5) | (((word >>> 6).mask2) << 5);
    final IrValue value;
    switch (rs) {
      case 0:
        value = _get(AllegrexTranslator.ctxVfpr +
            PspVfpuExec.operandLanes(reg, 1)[0]);
      case 2:
        value = ((word >>> 11).mask5) == 31
            ? _get(AllegrexTranslator.ctxVcc)
            : b.c32(0);
      case 3:
        final index = word.mask8;
        if (index < 128) {
          value = _get(AllegrexTranslator.ctxVfpr +
              PspVfpuExec.operandLanes(index, 1)[0]);
        } else {
          value = switch (index) {
            128 => b.c32(_prefixS),
            129 => b.c32(_prefixT),
            130 => b.c32(_prefixD),
            131 => _get(AllegrexTranslator.ctxVcc),
            _ => b.c32(-1),
          };
          if (index > 131) return false;
        }
      case 4:
        _set(
            AllegrexTranslator.ctxVfpr + PspVfpuExec.operandLanes(reg, 1)[0],
            _get(AllegrexTranslator.ctxRegs + rt));
        _set(AllegrexTranslator.ctxVfpuZeroLanes, b.c32(0));
        return true;
      case 7:
        final index = word.mask8;
        if (index >= 128) return false;
        _set(
            AllegrexTranslator.ctxVfpr + PspVfpuExec.operandLanes(index, 1)[0],
            _get(AllegrexTranslator.ctxRegs + rt));
        _set(AllegrexTranslator.ctxVfpuZeroLanes, b.c32(0));
        return true;
      default:
        return false;
    }
    _set(AllegrexTranslator.ctxRegs + rt, value);
    _set(AllegrexTranslator.ctxVfpuZeroLanes, b.c32(0));
    return true;
  }

  /// VCMP: the lane results, any, all and none into the condition codes.
  bool _vfpuCompare(int cond, List<IrValue> a, List<IrValue> other,
      List<IrValue> reads, int at, IrExit? before) {
    final zero = b.c32(0), one = b.c32(1);
    IrValue equal(IrValue x, IrValue y) => b.or(b.eq(x, y),
        b.eq(b.or(_floatMagnitude(x), _floatMagnitude(y)), zero));
    IrValue less(IrValue x, IrValue y) {
      final negative = b.ltS(x, zero);
      final mx = _floatMagnitude(x), my = _floatMagnitude(y);
      final sameSign = b.select(negative, b.ltU(my, mx), b.ltU(mx, my));
      final result =
          b.select(b.ltS(b.xor(x, y), zero), negative, sameSign);
      return b.and(result, b.ne(b.or(mx, my), zero));
    }

    var bits = zero;
    for (var i = 0; i < a.length; i++) {
      final x = a[i], y = other[i];
      final lane = switch (cond) {
        1 => equal(x, y),
        2 => less(x, y),
        3 => b.or(less(x, y), equal(x, y)),
        4 || 13 || 14 || 15 => one,
        5 => b.xor(equal(x, y), one),
        6 => b.or(less(y, x), equal(x, y)),
        7 => less(y, x),
        8 => b.eq(_floatMagnitude(x), zero),
        12 => b.ne(_floatMagnitude(x), zero),
        _ => zero,
      };
      bits = b.or(bits, b.shl(lane, b.c32(i)));
    }
    b.exitIf(_irregular(reads), before ?? _interpret(at));
    final any = b.ne(bits, zero);
    final all = b.eq(bits, b.c32((1 << a.length) - 1));
    _set(
        AllegrexTranslator.ctxVcc,
        b.or(
            b.or(bits, b.shl(any, b.c32(4))),
            b.or(b.shl(all, b.c32(5)), b.shl(b.xor(any, one), b.c32(6)))));
    _consumePrefixes();
    return true;
  }

  void _vectorMemory(int word, IrValue base, int at, IrExit? before) {
    final lanes = PspVfpuExec.memoryRegisters(word);
    final address = b.add(base, b.c32(PspVfpuExec.memoryOffset(word)));
    final replay = before ?? _interpret(at);
    // A naturally aligned transfer stays on one page, so a write cannot
    // exit partway through the vector after committing its first lanes.
    b.exitIf(b.and(address, b.c32(lanes.length * 4 - 1)), replay);
    final write = _writesMemory(word);
    final unmapped = write
        ? IrExit(AllegrexTranslator.reasonStore, replay.pc,
            spent: replay.spent, stores: replay.stores)
        : replay;
    for (final (i, lane) in lanes.indexed) {
      final addr = b.add(address, b.c32(i * 4));
      final index = AllegrexTranslator.ctxVfpr + lane;
      if (write) {
        b.store(4, addr, _get(index), unmapped: unmapped);
      } else {
        _set(index, b.load(4, addr, unmapped: unmapped));
      }
    }
    _set(AllegrexTranslator.ctxVfpuZeroLanes, b.c32(0));
  }
}
