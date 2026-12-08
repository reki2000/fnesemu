import '../../../util/debug.dart';
import '../../../util/int.dart';
import '../../../util/state.dart';
import 'mapper.dart';
import 'mirror.dart';
import 'vrc_irq.dart';

final _log = DebugLog('nes.mapper.vrc4');

// https://www.nesdev.org/wiki/VRC2_and_VRC4
class MapperVrc4 extends Mapper {
  late final _irq = VrcIrq(holdIrq);

  // ram 8k
  bool _ramEnabled = true;

  @override
  int get chrRomSizeK => 1;
  @override
  int get prgRomSizeK => 8;

  int _chrBankMask = 0;
  int _prgBankMask = 0;

  // ppu 8 x 1k banks
  final List<int> _chrBank = [0, 1, 2, 3, 4, 5, 6, 7];

  // cpu 4 x 8k banks (8000-9fff, a000-bfff, c000-dfff, e000-ffff)
  // each item points one of _progBank0, _progBank2ndLast, _progBankA0
  final List<List<int>> _prgBank = List.filled(4, []);

  final _prgBank0 = [0]; // for 8000-9fff or c000-dfff
  final _prgBank2ndLast = [0]; // for 8000-9fff or c000-dfff
  final _prgBankA000 = [0]; // for a000-bfff

  @override
  void init() {
    _chrBankMask = chrRoms.length - 1;
    if (chrRoms.length & _chrBankMask != 0) {
      _log.warnc(() => "invalid chr rom size: ${chrRoms.length}k");
      return;
    }

    _prgBankMask = prgRoms.length - 1;
    if (_prgBankMask & prgRoms.length != 0) {
      _log.warnc(() => "invalid prg rom size: ${prgRoms.length}k");
      return;
    }

    _prgBank2ndLast[0] = prgRoms.length - 2;
    _prgBank[0] = _prgBank0; // 0x8000-0x9fff
    _prgBank[1] = _prgBankA000; // 0xa000-0xbfff
    _prgBank[2] = _prgBank2ndLast; // 0xc000-0xdfff
    _prgBank[3] = [prgRoms.length - 1]; // 0xe000-0xffff
  }

  // The two swappable PRG slots point at the register lists, so the state stores which list each slot uses and restores the same sharing.
  @override
  void saveMapperState(StateWriter w) {
    w.section('vrc4');
    w.ints([
      _irq.latch, _irq.counter, _chrBankMask, _prgBankMask, _irq.prescaledClock, //
      _irq.prevCycle, _prgBank0[0], _prgBankA000[0], _prgBank2ndLast[0], _prgBank[3][0]
    ]);
    w.ints(_chrBank);
    w.boolean(_irq.enabled);
    w.boolean(_irq.enabledAfterAcknowledge);
    w.boolean(_irq.modeCycle);
    w.boolean(_ramEnabled);
    w.boolean(identical(_prgBank[0], _prgBank2ndLast));
  }

  @override
  void loadMapperState(StateReader s) {
    s.section('vrc4');
    final v = s.ints();
    if (v.length != 10) throw const StateMismatch('vrc4 state layout');
    _irq.latch = v[0];
    _irq.counter = v[1];
    _chrBankMask = v[2];
    _prgBankMask = v[3];
    _irq.prescaledClock = v[4];
    _irq.prevCycle = v[5];
    _prgBank0[0] = v[6];
    _prgBankA000[0] = v[7];
    _prgBank2ndLast[0] = v[8];
    s.intsInto(_chrBank);
    _irq.enabled = s.boolean();
    _irq.enabledAfterAcknowledge = s.boolean();
    _irq.modeCycle = s.boolean();
    _ramEnabled = s.boolean();
    final swapped = s.boolean();
    _prgBank[0] = swapped ? _prgBank2ndLast : _prgBank0;
    _prgBank[1] = _prgBankA000;
    _prgBank[2] = swapped ? _prgBank0 : _prgBank2ndLast;
    _prgBank[3] = [v[9]];
  }

  @override
  void write(addr, data) {
    if ((addr & 0xe000 == 0x6000) && _ramEnabled) {
      writeSram(addr.mask13, data);
      return;
    }

    writeExt(addr, data);
  }

  // overriden in subclasses, which calls writeReg with mapped `reg`
  void writeExt(addr, data) {}

  void writeReg(int addr, int reg, int data) {
    switch (addr & 0xf000) {
      case 0x9000:
        switch (reg) {
          case 2:
            return _setControl(data);
          default:
            return _setMirror(data);
        }

      case 0x8000:
        _prgBank0[0] = data & _prgBankMask;
        break;
      case 0xa000:
        _prgBankA000[0] = data & _prgBankMask;
        break;

      case 0xb000:
      case 0xc000:
      case 0xd000:
      case 0xe000:
        final bank = (addr.shr12 - 0x0b).shl1;
        switch (reg) {
          case 0:
            return _setChrLow(bank, data);
          case 1:
            return _setChrHigh(bank, data);
          case 2:
            return _setChrLow(bank + 1, data);
          case 3:
            return _setChrHigh(bank + 1, data);
        }
        break;

      case 0xf000:
        switch (reg) {
          case 0:
            return _irq.setLatch(_irq.latch.set4Bit(data));
          case 1:
            return _irq.setLatch(_irq.latch.set4Bit(data, lsbPosition: 4));
          case 2:
            return _irq.control(data);
          case 3:
            return _irq.acknowledge();
        }
        break;
    }
  }

  @override
  int read(int addr) {
    final bank = addr.shr13.mask2;
    final offset = addr.mask13;

    if ((addr & 0xe000) == 0x6000) {
      return _ramEnabled ? readSram(offset) : 0xff;
    }
    if (addr & 0x8000 == 0x8000) {
      return prgRoms[_prgBank[bank][0]][offset];
    }
    return 0xff;
  }

  @override
  int readVram(int addr) {
    final bank = addr.shr10; // 1 1100 0000 0000
    final offset = addr.mask10;

    return chrRoms[_chrBank[bank] & _chrBankMask][offset];
  }

  static final _mirrors = [
    Mirror.vertical,
    Mirror.horizontal,
    Mirror.oneScreenLow,
    Mirror.oneScreenHigh
  ];

  void _setMirror(int data) {
    mirror(_mirrors[data.mask2]);
  }

  void _setControl(int data) {
    _ramEnabled = data.bit0;

    if (data.bit1) {
      _prgBank[0] = _prgBank2ndLast;
      _prgBank[2] = _prgBank0;
    } else {
      _prgBank[0] = _prgBank0;
      _prgBank[2] = _prgBank2ndLast;
    }
  }

  void _setChrLow(int bank, int data) {
    _chrBank[bank] = (_chrBank[bank] & 0x1f0) | data.mask4;
  }

  void _setChrHigh(int bank, int data) {
    _chrBank[bank] = _chrBank[bank].mask4 | data.mask5.shl4;
  }




  @override
  void handleClock(int cycles) => _irq.clock(cycles);

  @override
  String dump() {
    final chrBanks = range(0, 8).map((i) => _chrBank[i].x2).toList().join(" ");
    final prgBanks =
        range(0, 4).map((i) => _prgBank[i][0].x2).toList().join(" ");

    return "rom: ${_irq.dump()}"
        "chr: $chrBanks prg: $prgBanks "
        "ram:${_ramEnabled ? '*' : ' '}"
        "\n";
  }
}

class MapperVrc4a4c extends MapperVrc4 {
  // VRC4a +0x00, +0x02, +0x04, +0x06
  // VRC4c +0x00, +0x40, +0x80, +0xc0
  @override
  void writeExt(addr, data) {
    switch (addr & 0x0fff) {
      case 0x00:
        return writeReg(addr, 0, data);
      case 0x02:
      case 0x40:
        return writeReg(addr, 1, data);
      case 0x04:
      case 0x80:
        return writeReg(addr, 2, data);
      case 0x06:
      case 0xc0:
        return writeReg(addr, 3, data);
    }
  }
}

class MapperVrc4f4e extends MapperVrc4 {
  // VRC4f +0x00, +0x01, +0x02, +0x03
  // VRC4e +0x00, +0x04, +0x08, +0x0c
  @override
  void writeExt(addr, data) {
    switch (addr & 0x0fff) {
      case 0x00:
        return writeReg(addr, 0, data);
      case 0x01:
      case 0x04:
        return writeReg(addr, 1, data);
      case 0x02:
      case 0x08:
        return writeReg(addr, 2, data);
      case 0x03:
      case 0x0c:
        return writeReg(addr, 3, data);
    }
  }
}

class MapperVrc4b4d extends MapperVrc4 {
  // VRC4b +0x00, +0x02, +0x01, +0x03
  // VRC4d +0x00, +0x08, +0x04, +0x0c
  @override
  void writeExt(addr, data) {
    switch (addr & 0x0fff) {
      case 0x00:
        return writeReg(addr, 0, data);
      case 0x02:
      case 0x08:
        return writeReg(addr, 1, data);
      case 0x01:
      case 0x04:
        return writeReg(addr, 2, data);
      case 0x03:
      case 0x0c:
        return writeReg(addr, 3, data);
    }
  }
}
