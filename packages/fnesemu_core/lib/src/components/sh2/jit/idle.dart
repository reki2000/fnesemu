import 'dart:typed_data';

import 'jit.dart';

/// Finds a loop that repeats without effect.
///
/// The other devices do not advance while a CPU runs to its target clocks. So
/// a loop is idle when it comes back to the same place with the same registers
/// and without any write: it repeats until the target. The owner then moves
/// the clocks to the target. Registers are compared only for a repeat of the
/// same branch, and the comparison stops at the first difference.
final class Sh2IdleDetector {
  /// the registers r0 to r15, then SR, GBR, VBR, PR, MACH and MACL
  static const words = 22;
  // Whether 64-bit views of 32-bit words are fast. JavaScript has none, and
  // dart2wasm writes them byte by byte.
  static const _native64 = !identical(0, 0.0) &&
      !bool.fromEnvironment('dart.tool.dart2wasm');

  /// r0 to r15 of the CPU
  final Uint32List _regs;

  /// SR, GBR, VBR, PR, MACH and MACL of the CPU
  final Uint32List _state;

  /// the snapshot at the last branch, in the layout of [words]
  final snapshot = Uint32List(words);
  late final Uint64List? _snap64 = _regs64 != null
      ? Uint64List.view(snapshot.buffer, snapshot.offsetInBytes, 11)
      : null;
  final Uint64List? _regs64, _state64;
  int pc = -1, writes = -1;
  int _diff = 0;

  /// Whether a hit leaves the snapshot, so that the next run needs one pass.
  final bool keepSnapshot;

  Sh2IdleDetector(this._regs, this._state, {this.keepSnapshot = false})
      : _regs64 = _native64 &&
                _regs.offsetInBytes & 7 == 0 &&
                _state.offsetInBytes & 7 == 0
            ? Uint64List.view(_regs.buffer, _regs.offsetInBytes, 8)
            : null,
        _state64 = _native64 &&
                _regs.offsetInBytes & 7 == 0 &&
                _state.offsetInBytes & 7 == 0
            ? Uint64List.view(_state.buffer, _state.offsetInBytes, 3)
            : null;

  void reset() => pc = writes = -1;

  /// Whether the branch that left [from] and arrived at [at] closes a short
  /// loop. A compiled block can end on its own entry.
  static bool isBackEdge(int at, int from, {required bool compiled}) =>
      (at < from || compiled && at == from) &&
      from - at <= Sh2Jit.idleBranchDistance;

  /// Whether the CPU is back at [at] with the state of the last call and the
  /// same [writeCount]; otherwise keeps the state for the next call.
  @pragma('vm:unsafe:no-bounds-checks')
  bool check(int at, int writeCount) {
    final snap = snapshot;
    final regs = _regs, st = _state;
    if (at == pc && writeCount == writes) {
      final d = _diff;
      final firstSame = d < 16 ? regs[d] == snap[d] : st[d - 16] == snap[d];
      if (firstSame) {
        var same = true;
        for (var i = 0; i < 16; i++) {
          if (regs[i] != snap[i]) {
            _diff = i;
            same = false;
            break;
          }
        }
        if (same) {
          for (var i = 0; i < 6; i++) {
            if (st[i] != snap[16 + i]) {
              _diff = 16 + i;
              same = false;
              break;
            }
          }
        }
        if (same) {
          if (!keepSnapshot) reset();
          return true;
        }
      }
    }
    final s64 = _snap64;
    if (s64 != null) {
      final r64 = _regs64!, st64 = _state64!;
      s64[0] = r64[0];
      s64[1] = r64[1];
      s64[2] = r64[2];
      s64[3] = r64[3];
      s64[4] = r64[4];
      s64[5] = r64[5];
      s64[6] = r64[6];
      s64[7] = r64[7];
      s64[8] = st64[0];
      s64[9] = st64[1];
      s64[10] = st64[2];
    } else {
      for (var i = 0; i < 16; i++) {
        snap[i] = regs[i];
      }
      for (var i = 0; i < 6; i++) {
        snap[16 + i] = st[i];
      }
    }
    pc = at;
    writes = writeCount;
    return false;
  }
}
