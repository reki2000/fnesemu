import 'dart:typed_data';

import '../bus.dart';

/// The block address translation of the Gekko: four instruction and four
/// data BAT pairs (SPR 528..543), each mapping a block of 128 KiB to
/// 256 MiB, as in the 32-bit PowerPC programming environments manual.
///
/// The translation is kept as tables of the physical base of every 128 KiB
/// block of the effective address space, or -1 where no BAT matches. They
/// are rebuilt when a BAT, MSR[IR], MSR[DR] or MSR[PR] changes. With
/// translation off (real mode) an effective address is physical.
///
/// Page table translation through the segment registers is not
/// implemented: an access no BAT maps raises a DSI or ISI exception.
class GekkoMmu {
  static const _blocks = 1 << 15; // 4 GiB / 128 KiB

  /// The BAT registers in SPR order: IBAT0U, IBAT0L, ..., DBAT3L.
  final bats = Uint32List(16);

  final _instruction = Int32List(_blocks), _data = Int32List(_blocks);

  bool _ir = false, _dr = false;

  /// Whether instruction and data translation are on and map main memory
  /// at 0x80000000 and 0xc0000000 to physical 0, as the boot leaves them.
  /// Compiled code assumes this mapping (see `jit/gekko_jit.dart`).
  bool standard = false;

  GekkoMmu() {
    update(0);
  }

  /// Rebuilds the tables for the translation bits of [msr].
  void update(int msr) {
    _ir = msr & 0x20 != 0;
    _dr = msr & 0x10 != 0;
    final user = msr & 0x4000 != 0;
    _build(_instruction, 0, user);
    _build(_data, 8, user);
    standard = _ir && _dr && _linear(_instruction) && _linear(_data);
  }

  static bool _linear(Int32List table) {
    for (var i = 0; i < GcBus.ramSize >> 17; i++) {
      if (table[0x4000 + i] != i << 17 || table[0x6000 + i] != i << 17) {
        return false;
      }
    }
    return true;
  }

  void _build(Int32List table, int first, bool user) {
    table.fillRange(0, _blocks, -1);
    // A lower-numbered BAT wins where two overlap, so fill from the last.
    for (var n = first + 6; n >= first; n -= 2) {
      final upper = bats[n], lower = bats[n + 1];
      if ((user ? upper & 1 : upper & 2) == 0) continue;
      final length = (upper >> 2) & 0x7ff; // mask of the block size in 128 KiB
      final effective = upper >> 17 & ~length & 0x7fff;
      final physical = lower >> 17 & ~length & 0x7fff;
      for (var i = 0; i <= length; i++) {
        if (i & ~length != 0) continue;
        table[effective | i] = (physical | i) << 17;
      }
    }
  }

  /// The physical address of a data access, or -1 if no BAT maps it.
  @pragma('vm:prefer-inline')
  int data(int ea) {
    if (!_dr) return ea;
    final base = _data[ea >> 17];
    return base < 0 ? -1 : base | ea & 0x1ffff;
  }

  /// The physical address of an instruction fetch, or -1 if no BAT maps it.
  @pragma('vm:prefer-inline')
  int instruction(int ea) {
    if (!_ir) return ea;
    final base = _instruction[ea >> 17];
    return base < 0 ? -1 : base | ea & 0x1ffff;
  }
}
