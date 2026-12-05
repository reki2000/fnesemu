/// The 2-way set-associative dynamic jump table shared by every backend: each
/// set holds [ways] entries starting at the entry index [index] computes, and
/// the generated code of the x64, ARM64 and Wasm backends all reproduces that
/// index from these same constants.
abstract final class DynTable {
  static const sets = 2048;
  static const ways = 2;
  static const entries = sets * ways;

  /// Guest pcs are word aligned, so the index drops their low [pcShift] bits.
  static const pcShift = 2;

  /// The size of a native table entry in bits: 16 bytes holding the packed pc
  /// and tag in one word and the entry in the next; the Wasm table's entries
  /// are 12 bytes, so its generated code scales the set index by 24 instead.
  static const entryBits = 4;

  /// The size of a native 2-way set in bits (32 bytes = 2 × 16-byte entries).
  static const setBits = entryBits + 1;

  /// the entry index of way 0 for (pc, tag); way 1 is at `index + 1`
  static int index(int pc, int tag) =>
      (((pc >>> pcShift) ^ tag) & (sets - 1)) * ways;
}
