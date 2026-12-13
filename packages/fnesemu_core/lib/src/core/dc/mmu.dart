import 'dart:typed_data';

import '../../state.dart';
import '../../util/int.dart';
import 'fault.dart';

class DcTranslation {
  const DcTranslation(this.physical, this.cacheable, this.writeThrough);
  final int physical;
  final bool cacheable, writeThrough;
}

class _TlbEntry {
  _TlbEntry(this._highs, this._lows, this._pageMasks, this._index,
      [this._bucket, this._other])
      : _word = _index >> 5,
        _bit = 1 << (_index & 31) {
    _pageMasks[_index] = 0xfffffc00;
  }

  /// Changes whenever any entry changes, so that lookup memos can be dropped.
  static int version = 0;
  final Uint32List _highs, _lows, _pageMasks;
  final Uint32List? _bucket, _other;
  final int _index, _word, _bit;
  int _offsetMask = 0x3ff;
  int _indexedSlot = -1;
  int assistance = 0;

  @pragma('vm:prefer-inline')
  void _reindex() {
    final bucket = _bucket;
    if (bucket == null) return;
    final prev = _indexedSlot;
    if (prev >= 0) {
      if (prev == 256) {
        _other![_word] &= ~_bit;
      } else {
        bucket[prev] &= ~_bit;
      }
      _indexedSlot = -1;
    }
    if (_lows[_index] & 0x100 != 0) {
      if (_offsetMask == 0xfff) {
        final slot = (_highs[_index] >>> 12) & 255;
        bucket[slot] |= _bit;
        _indexedSlot = slot;
      } else {
        _other![_word] |= _bit;
        _indexedSlot = 256;
      }
    }
  }

  int get high => _highs[_index];
  set high(int value) {
    _highs[_index] = value;
    _reindex();
    version++;
  }

  int get low => _lows[_index];
  set low(int value) {
    _lows[_index] = value;
    final mask = switch (((value >> 6) & 2) | ((value >> 4) & 1)) {
      0 => 0x3ff,
      1 => 0xfff,
      2 => 0xffff,
      _ => 0xfffff,
    };
    _offsetMask = mask;
    _pageMasks[_index] = ~mask & 0xffffffff;
    _reindex();
    version++;
  }

  void setBoth(int highValue, int lowValue) {
    _highs[_index] = highValue;
    _lows[_index] = lowValue;
    final mask = switch (((lowValue >> 6) & 2) | ((lowValue >> 4) & 1)) {
      0 => 0x3ff,
      1 => 0xfff,
      2 => 0xffff,
      _ => 0xfffff,
    };
    _offsetMask = mask;
    _pageMasks[_index] = ~mask & 0xffffffff;
    _reindex();
    version++;
  }

  bool get valid => _lows[_index] & 0x100 != 0;
  @pragma('vm:prefer-inline')
  int get offsetMask => _offsetMask;
}

/// SH7750 unified/instruction TLBs and software-visible MMU state.
class DcMmu {
  final _uHigh = Uint32List(64);
  final _uLow = Uint32List(64);
  final _uPageMask = Uint32List(64);
  final _uBucketLo = Uint32List(256);
  final _uBucketHi = Uint32List(256);
  final _uOther = Uint32List(2);
  final _iHigh = Uint32List(4);
  final _iLow = Uint32List(4);
  final _iPageMask = Uint32List(4);
  late final _unified = List.generate(
      64,
      (i) => _TlbEntry(_uHigh, _uLow, _uPageMask, i,
          i < 32 ? _uBucketLo : _uBucketHi, _uOther));
  late final _instruction =
      List.generate(4, (i) => _TlbEntry(_iHigh, _iLow, _iPageMask, i));
  int pteh = 0, ptel = 0, ptea = 0, ttb = 0;
  int _control = 0;
  int get control => _control;
  bool get enabled => _control & 1 != 0;

  set control(int value) {
    if (value & 4 != 0) {
      for (final entry in [..._unified, ..._instruction]) {
        entry.low &= ~0x100;
      }
    }
    if (value & 4 != 0 || (value ^ _control) & 0x101 != 0) onFlush?.call();
    _control = value & 0xfcfcff01;
  }

  /// Observers for a translation cache outside the MMU. [onTranslate]
  /// reports each successful TLB translation with the offset mask of its
  /// page. [onEntryChange] reports the old range of a valid entry before
  /// the entry changes, and [onFlush] reports changes to every entry or to
  /// the address space identifier rules.
  void Function(int address, int physical, int offsetMask, bool write,
      bool privileged)? onTranslate;
  void Function(int high, int offsetMask)? onEntryChange;
  void Function()? onFlush;

  void _changing(_TlbEntry entry) {
    if (entry.valid) onEntryChange?.call(entry.high, entry.offsetMask);
  }

  void reset({bool manual = false}) {
    pteh = ptel = ptea = ttb = _control = 0;
    if (!manual) {
      for (final entry in [..._unified, ..._instruction]) {
        entry.low &= ~0x100;
      }
    }
    onFlush?.call();
  }

  void saveState(StateWriter writer) {
    writer.section('dc.sh4.mmu');
    writer.ints([pteh, ptel, ptea, ttb, _control]);
    for (final entries in [_unified, _instruction]) {
      writer.ints([
        for (final entry in entries) ...[
          entry.high,
          entry.low,
          entry.assistance
        ]
      ]);
    }
  }

  /// Restore both TLBs directly, retaining stale ITLB entries and LRUI/URC.
  void loadState(StateReader reader) {
    reader.section('dc.sh4.mmu');
    final registers = reader.ints();
    final groups = [_unified, _instruction];
    final values = [reader.ints(), reader.ints()];
    if (registers.length != 5 ||
        registers.any((value) => value < 0 || value > 0xffffffff) ||
        registers[4] & ~0xfcfcff01 != 0) {
      throw const StateMismatch('SH4 MMU control state');
    }
    for (var group = 0; group < 2; group++) {
      final data = values[group];
      if (data.length != groups[group].length * 3) {
        throw const StateMismatch('SH4 TLB layout');
      }
      for (var i = 0; i < data.length; i += 3) {
        if (data[i] < 0 ||
            data[i] & ~0xfffffcff != 0 ||
            data[i + 1] < 0 ||
            data[i + 1] & ~(group == 0 ? 0x1ffffdff : 0x1ffffdda) != 0 ||
            data[i + 2] < 0 ||
            data[i + 2] > 15) {
          throw const StateMismatch('SH4 TLB entry');
        }
      }
    }
    onFlush?.call();
    pteh = registers[0];
    ptel = registers[1];
    ptea = registers[2];
    ttb = registers[3];
    _control = registers[4];
    for (var group = 0; group < 2; group++) {
      for (var i = 0; i < groups[group].length; i++) {
        final entry = groups[group][i], data = values[group];
        entry.high = data[i * 3];
        entry.low = data[i * 3 + 1];
        entry.assistance = data[i * 3 + 2];
      }
    }
  }

  void load() {
    final entry = _unified[(_control >> 10) & 63];
    _changing(entry);
    _assign(entry, pteh & 0xfffffcff, ptel & 0x1ffffdff);
    entry.assistance = ptea & 15;
  }

  /// Sets [entry] and keeps the lookup memos, apart from the pages that the
  /// old or the new entry covers, when both cover at most 4 KiB.
  void _assign(_TlbEntry entry, int high, int low) {
    final current = _memoVersion == _TlbEntry.version;
    final oldHigh = entry.high, oldMask = entry.offsetMask;
    entry.setBoth(high, low);
    final mask = entry.offsetMask;
    if (!current || oldMask > 0xfff || mask > 0xfff) return;
    _forgetPages(oldHigh, oldMask);
    _forgetPages(high, mask);
    _memoVersion = _TlbEntry.version;
  }

  void _forgetPages(int high, int mask) {
    final first = (high & ~mask & 0xffffffff) >>> 10;
    for (var page = first; page <= first + (mask >> 10); page++) {
      _memoKeys[page & 1023] = 0;
    }
  }

  final _memoKeys = Int64List(1024), _memoValues = Int32List(1024);
  int _memoVersion = -1, _memoEpoch = 1;

  int _find(List<_TlbEntry> entries, int address, bool privileged,
      {bool instruction = false}) {
    // Entries match whole 1 KiB pages at least, so the page decides the result.
    final single = _control & 0x100 != 0 && privileged;
    final ptehAsid = pteh & 255;
    final asid = single ? 256 : ptehAsid;
    if (_memoVersion != _TlbEntry.version) {
      if (++_memoEpoch >= 0x40000000) {
        _memoKeys.fillRange(0, _memoKeys.length, 0);
        _memoEpoch = 1;
      }
      _memoVersion = _TlbEntry.version;
    }
    final key = (address >>> 10) |
        (asid << 22) |
        (instruction ? 1 << 31 : 0) |
        (_memoEpoch << 32);
    final slot = (address >>> 10) & 1023;
    if (_memoKeys[slot] == key) return _memoValues[slot];
    var found = -1;
    if (instruction) {
      final highs = _iHigh, lows = _iLow, masks = _iPageMask;
      for (var i = 0; i < 4; i++) {
        final low = lows[i];
        if (low & 0x100 == 0) continue;
        final high = highs[i];
        if (((high ^ address) & masks[i]) != 0) continue;
        if (low & 2 == 0 && !single && (high & 255) != ptehAsid) continue;
        if (found >= 0) {
          throw DcCpuException(0x140, address: address, reset: true);
        }
        found = i;
      }
    } else {
      final highs = _uHigh, lows = _uLow, masks = _uPageMask;
      final bucket = (address >>> 12) & 255;
      var lo = _uBucketLo[bucket] | _uOther[0];
      var hi = _uBucketHi[bucket] | _uOther[1];
      while (lo != 0) {
        final bit = (lo & -lo) & 0xffffffff;
        lo ^= bit;
        final i = bit.bitLength - 1;
        final high = highs[i];
        if (((high ^ address) & masks[i]) != 0) continue;
        if (lows[i] & 2 == 0 && !single && (high & 255) != ptehAsid) continue;
        if (found >= 0) {
          throw DcCpuException(0x140, address: address, reset: true);
        }
        found = i;
      }
      while (hi != 0) {
        final bit = (hi & -hi) & 0xffffffff;
        hi ^= bit;
        final i = 31 + bit.bitLength;
        final high = highs[i];
        if (((high ^ address) & masks[i]) != 0) continue;
        if (lows[i] & 2 == 0 && !single && (high & 255) != ptehAsid) continue;
        if (found >= 0) {
          throw DcCpuException(0x140, address: address, reset: true);
        }
        found = i;
      }
    }
    _memoKeys[slot] = key;
    _memoValues[slot] = found;
    return found;
  }

  void _advanceCounter() {
    var next = (((_control >> 10) & 63) + 1) & 63;
    final boundary = (_control >> 18) & 63;
    if (boundary != 0 && next == boundary) next = 0;
    _control = (_control & ~0xfc00) | (next << 10);
  }

  int _replacement() {
    final lru = (_control >> 26) & 63;
    if (lru & 0x38 == 0x38) return 0;
    if (lru & 0x26 == 0x06) return 1;
    if (lru & 0x15 == 0x01) return 2;
    if (lru & 0x0b == 0) return 3;
    throw DcUnsupported('prohibited MMUCR.LRUI replacement state');
  }

  void _touchInstruction(int index) {
    const clear = [0x38, 0x26, 0x15, 0x0b];
    const set = [0, 0x20, 0x14, 0x0b];
    final lru = ((_control >> 26) & ~clear[index]) | set[index];
    _control = (_control & 0x03ffffff) | (lru << 26);
  }

  /// Direct regions return null so the bus retains their existing access policy.
  DcTranslation? translate(int address,
      {bool write = false,
      bool instruction = false,
      bool privileged = true,
      bool touch = true,
      bool ram = false}) {
    address = address.mask32;
    final queue = address >= 0xe0000000 && address < 0xe4000000;
    if (queue && !privileged && _control & 0x200 != 0) {
      throw DcCpuException(write ? 0x100 : 0xe0, address: address);
    }
    if (!enabled ||
        ram ||
        (instruction && queue) ||
        (address >= 0x80000000 && address < 0xc0000000) ||
        (address >= 0xe0000000 && !queue)) {
      return null;
    }
    _TlbEntry? entry;
    var instructionIndex = -1;
    if (instruction) {
      instructionIndex =
          _find(_instruction, address, privileged, instruction: true);
      if (instructionIndex >= 0) entry = _instruction[instructionIndex];
    }
    if (entry == null) {
      if (touch) _advanceCounter();
      final index = _find(_unified, address, privileged);
      if (index < 0) {
        throw DcCpuException(write ? 0x60 : 0x40,
            address: address, vector: 0x400);
      }
      entry = _unified[index];
      if (instruction && touch) {
        instructionIndex = _replacement();
        final target = _instruction[instructionIndex];
        _assign(target, entry.high, entry.low & 0x1ffffdda);
        target.assistance = entry.assistance;
        entry = target;
      }
    }
    if (instruction && touch) _touchInstruction(instructionIndex);
    final protection = (entry.low >> 5) & 3;
    if ((!privileged && protection < 2) ||
        (!instruction && write && protection & 1 == 0)) {
      throw DcCpuException(write ? 0xc0 : 0xa0, address: address);
    }
    if (write && entry.low & 4 == 0) {
      throw DcCpuException(0x80, address: address);
    }
    final physical = (entry.low & (0x1ffffc00 & ~entry.offsetMask)) |
        (address & entry.offsetMask);
    onTranslate?.call(address, physical, entry.offsetMask, write, privileged);
    return DcTranslation(physical, entry.low & 8 != 0, entry.low & 1 != 0);
  }

  /// The fault of the last [tryTranslateStoreQueue] that returned -2.
  DcCpuException? storeQueueFault;

  /// Translates a store-queue burst address (`0xe0000000..0xe3ffffff`),
  /// returning the physical address or `-1` when the MMU is disabled.
  int translateStoreQueue(int address, {required bool privileged}) {
    final physical = tryTranslateStoreQueue(address, privileged: privileged);
    if (physical == -2) throw storeQueueFault!;
    return physical;
  }

  /// [translateStoreQueue] without a Dart exception: a fault is left in
  /// [storeQueueFault] and `-2` returned, after the same side effects.
  int tryTranslateStoreQueue(int address, {required bool privileged}) {
    if (!privileged && _control & 0x200 != 0) {
      storeQueueFault = DcCpuException(0xe0, address: address);
      return -2;
    }
    if (!enabled) return -1;
    _advanceCounter();
    final index = _find(_unified, address, privileged);
    if (index < 0) {
      storeQueueFault =
          DcCpuException(0x40, address: address, vector: 0x400);
      return -2;
    }
    final low = _uLow[index];
    final protection = (low >> 5) & 3;
    if (!privileged && protection < 2) {
      storeQueueFault = DcCpuException(0xa0, address: address);
      return -2;
    }
    final mask = _unified[index].offsetMask;
    return (low & (0x1ffffc00 & ~mask)) | (address & mask);
  }

  /// Whether a data access at [address] misses the UTLB, where [translate]
  /// would raise a TLB miss; the miss advances the replacement counter as
  /// [translate] does. A multiple hit is left to [translate].
  bool dataMiss(int address, {required bool privileged}) {
    address = address.mask32;
    if (!enabled ||
        (address >= 0x80000000 && address < 0xc0000000) ||
        address >= 0xe0000000) {
      return false;
    }
    try {
      final index = _find(_unified, address, privileged);
      if (index >= 0) {
        _primeEntry(address, index, privileged);
        return false;
      }
    } on DcCpuException {
      return false;
    }
    _advanceCounter();
    return true;
  }

  /// Whether an instruction fetch at [address] misses both the ITLB and the
  /// UTLB, where [translate] would raise a TLB miss; the miss advances the
  /// replacement counter as [translate] does. A multiple hit is left to
  /// [translate].
  bool instructionMiss(int address, {required bool privileged}) {
    address = address.mask32;
    if (!enabled ||
        (address >= 0x80000000 && address < 0xc0000000) ||
        address >= 0xe0000000) {
      return false;
    }
    try {
      if (_find(_instruction, address, privileged, instruction: true) >= 0 ||
          _find(_unified, address, privileged) >= 0) {
        return false;
      }
    } on DcCpuException {
      return false;
    }
    _advanceCounter();
    return true;
  }

  /// Reports to [onTranslate] the data translations of [address] that the
  /// UTLB grants, the read and, if allowed, the write, as [translate] would
  /// on an access. Nothing is reported for a miss, a multiple hit or an
  /// address outside the translated areas.
  void prime(int address, {required bool privileged}) {
    final report = onTranslate;
    address = address.mask32;
    if (report == null ||
        !enabled ||
        (address >= 0x80000000 && address < 0xc0000000) ||
        address >= 0xe0000000) {
      return;
    }
    final int index;
    try {
      index = _find(_unified, address, privileged);
    } on DcCpuException {
      return;
    }
    if (index < 0) return;
    _primeEntry(address, index, privileged);
  }

  void _primeEntry(int address, int index, bool privileged) {
    final report = onTranslate;
    if (report == null) return;
    final entry = _unified[index];
    final low = _uLow[index];
    final protection = (low >> 5) & 3;
    if (!privileged && protection < 2) return;
    final mask = entry.offsetMask;
    final physical = (low & (0x1ffffc00 & ~mask)) | (address & mask);
    report(address, physical, mask, false, privileged);
    if (protection & 1 != 0 && low & 4 != 0) {
      report(address, physical, mask, true, privileged);
    }
  }

  /// Cache-array associative writes search existing entries without ITLB refill.
  DcTranslation? associative(int address, {bool instruction = false}) {
    if (!instruction) _advanceCounter();
    final entries = instruction ? _instruction : _unified;
    final index = _find(entries, address, true, instruction: instruction);
    if (index < 0) return null;
    final entry = entries[index];
    return DcTranslation(
        (entry.low & (0x1ffffc00 & ~entry.offsetMask)) |
            (address & entry.offsetMask),
        entry.low & 8 != 0,
        entry.low & 1 != 0);
  }

  static bool isArray(int address) => switch (address.mask32 >> 24) {
        0xf2 || 0xf3 || 0xf6 || 0xf7 => true,
        _ => false,
      };

  (_TlbEntry, bool, bool) _arrayEntry(int address) {
    if (address & 3 != 0) throw DcUnsupported('unaligned TLB array access');
    final instruction = address & 0x04000000 == 0;
    return (
      (instruction
          ? _instruction
          : _unified)[(address >> 8) & (instruction ? 3 : 63)],
      address & 0x01000000 != 0,
      instruction
    );
  }

  int readArray(int address) {
    final (entry, data, instruction) = _arrayEntry(address);
    if (data) return address & 0x800000 != 0 ? entry.assistance : entry.low;
    return entry.high |
        (entry.low & 0x100) |
        (instruction ? 0 : (entry.low & 4) << 7);
  }

  void writeArray(int address, int value, {bool privileged = true}) {
    final (entry, data, instruction) = _arrayEntry(address);
    if (data) {
      _changing(entry);
      if (address & 0x800000 != 0) {
        entry.assistance = value & 15;
      } else {
        entry.low = value & (instruction ? 0x1ffffdda : 0x1ffffdff);
      }
    } else if (!instruction && address & 0x80 != 0) {
      final unified = _find(_unified, value & 0xfffffc00, privileged);
      final insn = _find(_instruction, value & 0xfffffc00, privileged,
          instruction: true);
      if (unified >= 0) {
        final target = _unified[unified];
        _changing(target);
        target.low =
            (target.low & ~0x104) | (value & 0x100) | ((value >> 7) & 4);
      }
      if (insn >= 0) {
        final target = _instruction[insn];
        _changing(target);
        if (unified >= 0) {
          target.low = _unified[unified].low & 0x1ffffdda;
          target.assistance = _unified[unified].assistance;
        } else {
          target.low = (target.low & ~0x100) | (value & 0x100);
        }
      }
    } else {
      _changing(entry);
      entry.high = value & 0xfffffcff;
      entry.low = (entry.low & ~(instruction ? 0x100 : 0x104)) |
          (value & 0x100) |
          (instruction ? 0 : (value >> 7) & 4);
    }
  }
}
