import 'dart:typed_data';

/// Tracks the guest RAM that holds pre-decoded code, for interpreters that
/// cache decoded basic blocks.
///
/// A block records the [versions] entry of its 4KiB page when it is decoded,
/// and stays valid while the entry is unchanged; blocks never cross a page.
/// Code is tracked in 64-byte lines: a write into a line that holds decoded
/// code bumps the version of its page, which drops every block of the page,
/// while writes to the other lines of the page, such as data next to code,
/// keep the blocks.
///
/// Every write to the RAM must be reported through [write]: CPU stores made
/// outside the decoded blocks, DMA, and high-level emulation of other
/// processors. A decoded block checks [lines] before each of its own stores
/// and leaves the block when the store hits code.
final class DecodedCodeMap {
  static const pageShift = 12;
  static const lineShift = 6;
  static const _lineBytes = 1 << lineShift;
  static const _linesPerPage = 1 << (pageShift - lineShift);

  /// Tracks [size] bytes of RAM, a power of two; offsets wrap at [size].
  DecodedCodeMap(int size)
      : mask = size - 1,
        versions = Uint32List(size >>> pageShift),
        lines = Uint8List(size >>> lineShift),
        _pages = Uint8List(size >>> pageShift);

  final int mask;

  /// the version of each page
  final Uint32List versions;

  /// nonzero for each line that holds decoded code
  final Uint8List lines;

  /// nonzero for each page with a line that holds decoded code
  final Uint8List _pages;

  /// Marks the bytes from [start] to [end] (exclusive) as decoded code. The
  /// range lies in one page.
  void mark(int start, int end) {
    final last = (end - 1) >>> lineShift;
    for (var line = start >>> lineShift; line <= last; line++) {
      lines[line] = 1;
    }
    _pages[start >>> pageShift] = 1;
  }

  /// Reports a write of [size] bytes at [offset].
  @pragma('vm:prefer-inline')
  void write(int offset, int size) {
    final at = offset & mask;
    if (size > _lineBytes ||
        lines[at >>> lineShift] != 0 ||
        lines[((at + size - 1) & mask) >>> lineShift] != 0) {
      _write(at, size);
    }
  }

  void _write(int at, int size) {
    final lineMask = lines.length - 1;
    final count = ((at & (_lineBytes - 1)) + size + _lineBytes - 1) >>> lineShift;
    var line = at >>> lineShift;
    for (var i = 0; i < count; i++, line = (line + 1) & lineMask) {
      if (lines[line] != 0) invalidatePage(line >>> (pageShift - lineShift));
    }
  }

  /// Drops the blocks of [page].
  void invalidatePage(int page) {
    versions[page]++;
    final first = page * _linesPerPage;
    lines.fillRange(first, first + _linesPerPage, 0);
    _pages[page] = 0;
  }

  /// Drops every block, for a reset or a loaded state.
  void invalidateAll() {
    for (var page = 0; page < _pages.length; page++) {
      if (_pages[page] != 0) invalidatePage(page);
    }
  }
}
