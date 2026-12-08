import '../../../util/int.dart';
import '../../../util/state.dart';
import 'mapper.dart';
import 'mirror.dart';

// https://www.nesdev.org/wiki/MMC2
class MapperMMC2 extends Mapper {
  MapperMMC2() : this._('mmc2', 4);
  MapperMMC2._(this._section, int prgBanks)
      : _prgBanks = List.filled(prgBanks, 0);

  final String _section;
  final List<int> _prgBanks; // the last ones are fixed
  final _chrBanks = [0, 0, 0, 0]; // 0,1: 0xFD  2,3: 0xFE
  final _latch = [0, 0]; // latch = fd: 0,   fe: 2

  @override
  int get chrRomSizeK => 4;
  @override
  int get prgRomSizeK => 8;

  /// The address that a PPU read must match to switch a latch. The MMC2
  /// switches the first latch only at 0x0fd8 and 0x0fe8.
  int latchAddress(int addr) => addr & 0x1000 == 0 ? addr : addr & 0x1ff8;

  @override
  void init() {
    for (var i = 1; i < _prgBanks.length; i++) {
      _prgBanks[i] = prgRoms.length - _prgBanks.length + i;
    }
  }

  @override
  void saveMapperState(StateWriter w) {
    w.section(_section);
    w.ints(_prgBanks);
    w.ints(_chrBanks);
    w.ints(_latch);
  }

  @override
  void loadMapperState(StateReader s) {
    s.section(_section);
    s.intsInto(_prgBanks);
    s.intsInto(_chrBanks);
    s.intsInto(_latch);
  }

  @override
  void write(int addr, int data) {
    switch (addr & 0xf000) {
      case 0x6000:
      case 0x7000:
        writeSram(addr - 0x6000, data);
      case 0xa000:
        _prgBanks[0] = data.mask4;
      case 0xb000:
        _chrBanks[0] = data.mask5;
      case 0xc000:
        _chrBanks[2] = data.mask5;
      case 0xd000:
        _chrBanks[1] = data.mask5;
      case 0xe000:
        _chrBanks[3] = data.mask5;
      case 0xf000:
        mirror(data.bit0 ? Mirror.horizontal : Mirror.vertical);
    }
  }

  @override
  int read(int addr) {
    if (addr & 0xe000 == 0x6000) {
      return readSram(addr.mask13);
    }
    return prgRoms[_prgBanks[(addr - 0x8000).shr13]][addr.mask13];
  }

  @override
  int readVram(int addr) {
    switch (latchAddress(addr)) {
      case 0x0fd8:
        _latch[0] = 0;
      case 0x0fe8:
        _latch[0] = 2;
      case 0x1fd8:
        _latch[1] = 0;
      case 0x1fe8:
        _latch[1] = 2;
    }
    return peekVram(addr);
  }

  @override
  int peekVram(int addr, {bool sprite = false}) {
    final bank = addr.shr12.mask1;
    return chrRoms[_chrBanks[bank + _latch[bank]]][addr.mask12];
  }

  @override
  String dump() {
    final chrBanks = _chrBanks.map((i) => i.x2).join(" ");
    final prgBanks = _prgBanks.map((i) => i.x2).join(" ");
    return "rom: chr: $chrBanks prg: $prgBanks \n";
  }
}

// https://www.nesdev.org/wiki/MMC4
class MapperMMC4 extends MapperMMC2 {
  MapperMMC4() : super._('mmc4', 2);

  @override
  int get prgRomSizeK => 16;

  @override
  int latchAddress(int addr) => addr & 0x1ff8;

  @override
  int read(int addr) {
    if (addr & 0xe000 == 0x6000) {
      return readSram(addr.mask13);
    }
    return prgRoms[_prgBanks[(addr - 0x8000).shr14]][addr.mask14];
  }
}
