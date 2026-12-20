import 'dart:typed_data';

import '../../../util/int.dart';
import '../bus.dart';

/// The block address translation of the Gekko: four instruction and four
/// data BAT pairs (SPR 528..543), each mapping a block of 128 KiB to
/// 256 MiB, as in the 32-bit PowerPC programming environments manual.
///
/// The translation is kept as tables of the physical block number of every
/// 128 KiB block of the effective address space, or -1 where no BAT
/// matches. (Block numbers, not addresses: a physical address from
/// 0x80000000 up, such as the locked cache at 0xe0000000, is negative as a
/// 32-bit signed value.) They are rebuilt when a BAT or MSR[PR] changes;
/// MSR[IR] and MSR[DR] only select whether they are used, so an exception
/// and its return cost no rebuild. With translation off (real mode) an effective address is
/// physical.
///
/// Page table translation through the segment registers is not
/// implemented: an access no BAT maps raises a DSI or ISI exception.
class GekkoMmu {
  static const _blocks = 1 << 15; // 4 GiB / 128 KiB

  /// The BAT registers in SPR order: IBAT0U, IBAT0L, ..., DBAT3L.
  final bats = Uint32List(16);

  final _instruction = Int32List(_blocks), _data = Int32List(_blocks);

  bool _ir = false, _dr = false;

  // the BATs and MSR[PR] of the tables, and whether they map main memory
  // linearly; [_user] is null before the first build
  final _built = Uint32List(16);
  bool? _user;
  bool _linearTables = false;

  /// Whether instruction and data translation are on and map main memory
  /// at 0x80000000 and 0xc0000000 to physical 0, as the boot leaves them.
  /// Compiled code assumes this mapping (see `jit/gekko_jit.dart`).
  bool standard = false;

  GekkoMmu() {
    update(0);
  }

  /// Rebuilds the tables for the translation bits of [msr].
  void update(int msr) {
    _ir = msr.bit5;
    _dr = msr.bit4;
    final user = msr.bit14;
    var same = _user == user;
    for (var i = 0; same && i < 16; i++) {
      same = bats[i] == _built[i];
    }
    if (!same) {
      _user = user;
      _built.setAll(0, bats);
      _build(_instruction, 0, user);
      _build(_data, 8, user);
      _linearTables = _linear(_instruction) && _linear(_data);
    }
    standard = _ir && _dr && _linearTables;
  }

  static bool _linear(Int32List table) {
    for (var i = 0; i < GcBus.ramSize >> 17; i++) {
      if (table[0x4000 + i] != i || table[0x6000 + i] != i) {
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
      if ((user ? upper.mask1 : upper & 2) == 0) continue;
      final length = (upper >> 2).mask11; // mask of the block size in 128 KiB
      final effective = (upper >> 17 & ~length).mask15;
      final physical = (lower >> 17 & ~length).mask15;
      for (var i = 0; i <= length; i++) {
        if (i & ~length != 0) continue;
        table[effective | i] = physical | i;
      }
    }
  }

  /// The physical address of a data access, or -1 if no BAT maps it.
  @pragma('vm:prefer-inline')
  int data(int ea) {
    if (!_dr) return ea;
    final block = _data[ea >> 17];
    return block < 0 ? -1 : block << 17 | ea & 0x1ffff;
  }

  /// The physical address of an instruction fetch, or -1 if no BAT maps it.
  @pragma('vm:prefer-inline')
  int instruction(int ea) {
    if (!_ir) return ea;
    final block = _instruction[ea >> 17];
    return block < 0 ? -1 : block << 17 | ea & 0x1ffff;
  }
}
