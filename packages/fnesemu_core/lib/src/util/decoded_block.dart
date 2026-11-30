import 'dart:typed_data';

import 'decoded_code_map.dart';

// The parts of the pre-decoded basic-block interpreters that do not depend
// on the instruction set: the block with its successor links, the cache of
// blocks by start address, the detector of idle self-loops, and the field
// packing and lui fusion that the MIPS interpreters share. Each interpreter
// keeps its own operations, decoder and run loop.

/// A pre-decoded basic block of up to 255 guest instructions in one page.
///
/// [code] holds two words per operation: the operation with its register
/// fields ([packMips]), and an immediate, a target or a raw instruction.
/// [guestOff] is the guest instruction offset of each operation, which
/// differs from its index after fused instructions.
abstract base class DecodedBlock<B extends DecodedBlock<B>> {
  DecodedBlock(this.startPc, this.pageVersion, this.code, this.guestOff,
      this.endPc, this.guestCount, this.isPure);

  /// A block for a start address whose first instruction cannot be decoded,
  /// so that later visits run the interpreter without decoding again.
  DecodedBlock.undecodable(this.startPc, this.pageVersion)
      : code = _noCode,
        guestOff = _noOffsets,
        endPc = startPc,
        guestCount = 0,
        isPure = false;

  static final _noCode = Int32List(0);
  static final _noOffsets = Uint8List(0);

  final int startPc;

  /// the version of the page in the [DecodedCodeMap] when it was decoded
  final int pageVersion;

  final Int32List code;
  final Uint8List guestOff;

  /// the address after the block, where it continues without a taken branch
  final int endPc;

  /// the guest instructions of the block
  final int guestCount;

  /// whether the block has no store and no other effect than on registers,
  /// so a self-loop of it that keeps the registers waits for an interrupt
  final bool isPure;

  /// the blocks that followed this one after a taken and a not taken exit
  B? nextTaken;
  B? nextFallthrough;

  /// Whether this block stands for an address that cannot be decoded.
  bool get undecodable => guestCount == 0;
}

/// The decoded blocks of a RAM by start address, valid while the version of
/// their page in [code] is unchanged.
final class DecodedBlockCache<B extends DecodedBlock<B>> {
  DecodedBlockCache(int ramSize)
      : code = DecodedCodeMap(ramSize),
        _slots = List<B?>.filled(ramSize >>> 2, null);

  /// the decoded code of the RAM, told of every write by the bus
  final DecodedCodeMap code;

  final List<B?> _slots;

  /// the version of the page of the RAM offset [phys]
  @pragma('vm:prefer-inline')
  int version(int phys) => code.versions[phys >>> DecodedCodeMap.pageShift];

  /// The valid block at [pc], which is at the RAM offset [phys]: the
  /// successor of [previous] after a [taken] exit, or the cached block,
  /// which is then linked to [previous]. Null when there is none.
  @pragma('vm:prefer-inline')
  B? lookup(B? previous, bool taken, int pc, int phys) {
    final version = this.version(phys);
    if (previous != null) {
      final next = taken ? previous.nextTaken : previous.nextFallthrough;
      if (next != null && next.startPc == pc && next.pageVersion == version) {
        return next;
      }
    }
    final block = _slots[phys >>> 2];
    if (block == null || block.startPc != pc || block.pageVersion != version) {
      return null;
    }
    link(previous, taken, block);
    return block;
  }

  /// Caches [block], decoded from the RAM offset [phys].
  void store(int phys, B block) => _slots[phys >>> 2] = block;

  @pragma('vm:prefer-inline')
  static void link<B extends DecodedBlock<B>>(
      B? previous, bool taken, B block) {
    if (previous == null) return;
    if (taken) {
      previous.nextTaken = block;
    } else {
      previous.nextFallthrough = block;
    }
  }
}

/// Detects a pure self-loop that ran an iteration without changing the
/// registers 1-31: it waits for an interrupt, so the remaining time of the
/// batch can be skipped.
final class SelfLoopDetector {
  SelfLoopDetector(this._snapshot);

  // the registers after the previous iteration, of the type of the CPU's
  final List<int> _snapshot;

  int _pc = -1;

  void reset() => _pc = -1;

  /// Whether the self-loop at [pc] has kept the registers [r] since its
  /// previous iteration; records them otherwise.
  bool repeats(int pc, List<int> r) {
    final snapshot = _snapshot;
    if (_pc == pc) {
      var same = true;
      for (var k = 1; k < 32; k++) {
        if (snapshot[k] != r[k]) {
          same = false;
          break;
        }
      }
      if (same) return true;
    }
    _pc = pc;
    for (var k = 1; k < 32; k++) {
      snapshot[k] = r[k];
    }
    return false;
  }
}

/// The first word of a decoded MIPS operation: the operation in bits 0-7 and
/// the rd, rs, rt and shamt fields above it.
int packMips(int op, int rd, int rs, int rt, int shamt) =>
    op | (rd << 8) | (rs << 13) | (rt << 18) | (shamt << 23);

/// The value that `lui rd` with the shifted immediate [upper] and the next
/// instruction [next] leave in rd, when [next] is `ori rd, rd, lo` or
/// `addiu rd, rd, lo`; null otherwise. The value is a 32-bit word.
int? fuseMipsLui(int rd, int upper, int next) {
  final primary = next >>> 26;
  if (rd == 0 ||
      (primary != 0x0d && primary != 0x09) ||
      (next >>> 21) & 31 != rd ||
      (next >>> 16) & 31 != rd) {
    return null;
  }
  return primary == 0x0d
      ? upper | (next & 0xffff)
      : (upper + (next & 0xffff).toSigned(16)) & 0xffffffff;
}
