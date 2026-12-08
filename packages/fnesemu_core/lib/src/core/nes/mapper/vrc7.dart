import 'dart:typed_data';

import '../../../util/debug.dart';
import '../../../util/int.dart';
import '../../../util/state.dart';
import 'mapper.dart';
import 'mirror.dart';
import 'vrc7_apu.dart';
import 'vrc_irq.dart';

final _log = DebugLog('nes.mapper.vrc7');

// https://www.nesdev.org/wiki/VRC7
//
// iNES mapper 85. Both of VRC7a (A4: $x010) and VRC7b (A3: $x008) register
// layouts are accepted.
class MapperVrc7 extends Mapper {
  final Vrc7Apu _apu = Vrc7Apu();

  late final _irq = VrcIrq(holdIrq, countsCycles: true);

  // ram 8k 6000-7fff
  bool _ramEnabled = false;
  bool _chrRam = false;

  @override
  int get chrRomSizeK => 1;
  @override
  int get prgRomSizeK => 8;

  int _chrBankMask = 0;
  int _prgBankMask = 0;

  // ppu 8 x 1k banks
  final List<int> _chrBank = [0, 1, 2, 3, 4, 5, 6, 7];

  // cpu 4 x 8k banks (8000-9fff, a000-bfff, c000-dfff, e000-ffff)
  final List<int> _prgBank = List.filled(4, 0);

  @override
  void init() {
    if (chrRoms.isEmpty) {
      // chr ram 1k x 8
      chrRoms.addAll(List.generate(8, (i) => Uint8List(1024)));
      _chrRam = true;
    }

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

    _prgBank[0] = 0;
    _prgBank[1] = 0;
    _prgBank[2] = 0;
    _prgBank[3] = prgRoms.length - 1;

    _apu.reset();
  }

  @override
  void saveMapperState(StateWriter w) {
    w.section('vrc7');
    w.ints([
      _irq.latch, _irq.counter, _chrBankMask, _prgBankMask, _irq.prescaledClock, _irq.prevCycle
    ]);
    w.ints(_chrBank);
    w.ints(_prgBank);
    w.boolean(_irq.enabled);
    w.boolean(_irq.enabledAfterAcknowledge);
    w.boolean(_irq.modeCycle);
    w.boolean(_ramEnabled);
    w.boolean(_chrRam);
    if (_chrRam) {
      for (final bank in chrRoms) {
        w.bytes(bank);
      }
    }
    _apu.saveState(w);
  }

  @override
  void loadMapperState(StateReader s) {
    s.section('vrc7');
    final v = s.ints();
    if (v.length != 6) throw const StateMismatch('vrc7 state layout');
    _irq.latch = v[0];
    _irq.counter = v[1];
    _chrBankMask = v[2];
    _prgBankMask = v[3];
    _irq.prescaledClock = v[4];
    _irq.prevCycle = v[5];
    s.intsInto(_chrBank);
    s.intsInto(_prgBank);
    _irq.enabled = s.boolean();
    _irq.enabledAfterAcknowledge = s.boolean();
    _irq.modeCycle = s.boolean();
    _ramEnabled = s.boolean();
    _chrRam = s.boolean();
    if (_chrRam) {
      for (final bank in chrRoms) {
        s.bytesInto(bank);
      }
    }
    _apu.loadState(s);
  }

  @override
  void write(int addr, int data) {
    if (addr & 0xe000 == 0x6000) {
      if (_ramEnabled) {
        writeSram(addr.mask13, data);
      }
      return;
    }

    // audio registers: $9010 (address), $9030 (data)
    if (addr & 0xf030 == 0x9010) {
      return _apu.selectReg(data);
    }
    if (addr & 0xf030 == 0x9030) {
      return _apu.write(data);
    }

    // true if register is $x010 (VRC7a) or $x008 (VRC7b)
    final high = addr & 0x18 != 0;

    switch (addr & 0xf000) {
      case 0x8000:
        _prgBank[high ? 1 : 0] = data.mask6 & _prgBankMask;
        return;

      case 0x9000:
        if (!high) {
          _prgBank[2] = data.mask6 & _prgBankMask;
        }
        return;

      case 0xa000:
      case 0xb000:
      case 0xc000:
      case 0xd000:
        final bank = (addr.shr12 - 0x0a).shl1 + (high ? 1 : 0);
        _chrBank[bank] = data & _chrBankMask;
        return;

      case 0xe000:
        if (high) {
          _irq.latch = data;
        } else {
          _setControl(data);
        }
        return;

      case 0xf000:
        if (high) {
          _irq.acknowledge();
        } else {
          _irq.control(data);
        }
        return;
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
      return prgRoms[_prgBank[bank]][offset];
    }
    return 0xff;
  }

  @override
  int readVram(int addr) {
    final bank = addr.shr10;
    final offset = addr.mask10;

    return chrRoms[_chrBank[bank]][offset];
  }

  @override
  void writeVram(int addr, int data) {
    if (!_chrRam) {
      return;
    }

    final bank = addr.shr10;
    final offset = addr.mask10;

    chrRoms[_chrBank[bank]][offset] = data;
  }

  static final _mirrors = [
    Mirror.vertical,
    Mirror.horizontal,
    Mirror.oneScreenLow,
    Mirror.oneScreenHigh,
  ];

  // $E000: RS.. ..MM (R: WRAM enable, S: silence audio, M: mirroring)
  void _setControl(int data) {
    _ramEnabled = data.bit7;
    _apu.mute = data.bit6;
    mirror(_mirrors[data.mask2]);
  }




  @override
  void handleClock(int cycles) => _irq.clock(cycles);

  @override
  Float32List handleApu(int cycles) => _apu.exec(cycles);

  @override
  String dump() {
    final chrBanks = range(0, 8).map((i) => _chrBank[i].x2).toList().join(" ");
    final prgBanks = range(0, 4).map((i) => _prgBank[i].x2).toList().join(" ");

    return "rom: ${_irq.dump()}"
        "chr: $chrBanks prg: $prgBanks "
        "ram:${_ramEnabled ? '*' : ' '}"
        "\n"
        "apu: ${_apu.dump()}"
        "\n";
  }
}
