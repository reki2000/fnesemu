import 'dart:typed_data';

import '../../util/debug.dart';
import '../../util/decoded_code_map.dart';
import '../../util/int.dart';
import 'cdrom.dart';
import 'dma.dart';
import 'gpu/gpu.dart';
import 'interrupt.dart';
import 'mdec.dart';
import 'r3000/r3000.dart';
import 'serial.dart';
import 'spu/spu.dart';
import 'state.dart';
import 'timer.dart';

final _log = DebugLog('ps.bus');

class Bus implements BusR3000 {
  late final Gpu gpu;
  late final R3000 cpu;
  late final Serial serial;
  late final Spu spu;
  late final TimerController timer;
  late final Cdrom cdrom;
  late final Mdec mdec;
  late final Dma dma;
  late final InterruptController interrupt;

  /// [mem], [rom] and [scratchPad] place the memory in buffers shared with
  /// a recompiler; [scratchPad] may be longer than its 1KiB
  Bus({Uint8List? mem, Uint8List? rom, Uint8List? scratchPad})
      : this._(
            mem == null
                ? Uint32List(512 * 1024)
                : Uint32List.sublistView(mem),
            mem,
            rom ?? Uint8List(1024 * 512),
            scratchPad == null
                ? Uint32List(256)
                : Uint32List.sublistView(scratchPad),
            scratchPad);

  // Without a shared buffer the words own the RAM and the scratchpad: most
  // accesses are 32-bit, and the Web reads a view more slowly than the list
  // it is a view of.
  Bus._(this.mem32, Uint8List? mem, this.rom, this.scratchPad32,
      Uint8List? scratchPad)
      : mem = mem ?? mem32.buffer.asUint8List(),
        rom32 = Uint32List.sublistView(rom),
        scratchPad = scratchPad ?? scratchPad32.buffer.asUint8List();

  final Uint8List mem;
  final Uint32List mem32;

  /// the decoded code of the block interpreter, told of every ram write
  DecodedCodeMap? decodedCode;
  late final Uint16List mem16 = Uint16List.sublistView(mem);
  static const mem32Mask = 0x7ffff;

  final Uint8List rom;
  final Uint32List rom32;
  static const rom32Mask = 0x1ffff;

  final Uint8List scratchPad;
  final Uint32List scratchPad32;
  late final Uint16List scratchPad16 = Uint16List.sublistView(scratchPad);
  static const scratchPad32Mask = 0x3ff;
  bool useScratchPad = false;

  final segMask = Uint32List.fromList([32, 32, 32, 32, 31, 29, 32, 32]
      .map((e) => (1 << e) - 1)
      .toList(growable: false));

  static const _scratchPadStart = 0x1f800000;
  static const _scratchPadEnd = 0x1f800400;

  void reset() {
    interrupt.reset();
    dma.reset();
    timer.reset();
    gpu.reset();
    serial.reset();
    spu.reset();
    cdrom.reset();
    mdec.reset();
  }

  /// Saves only the memory this bus owns; the devices wired into it are saved by the core in their own sections, and the BIOS ROM is media.
  void saveState(StateWriter w) {
    w.section('ps-bus');
    w.bytes(mem);
    w.bytes(scratchPad);
    w.boolean(useScratchPad);
  }

  void loadState(StateReader s) {
    s.section('ps-bus');
    s.bytesInto(mem);
    s.bytesInto(scratchPad);
    useScratchPad = s.boolean();
  }

  @override
  int read8(int addr) {
    final offset = addr & 0x1fffffff;
    return switch (offset) {
      < 0x800000 => mem[offset & 0x1fffff],
      >= 0x1fc00000 && < 0x1fe00000 => rom[(offset - 0x1fc00000) & 0x7ffff],
      _ => _read8Full(addr),
    };
  }

  int _read8Full(int addr) {
    final offset = addr & segMask[addr.shr29];
    const sig = "read8";

    if (offset >= _scratchPadStart && offset < _scratchPadEnd) {
      // Within this range, bit 29 identifies the unsupported KSEG1 alias.
      if (addr.bit29) return _unimpl(sig, "scratchpad alias", addr);
      return useScratchPad ? scratchPad[offset - _scratchPadStart] : 0xff;
    }

    return switch (offset & ~0x03) {
      >= 0x1f000000 && < 0x1f000100 =>
        _unimpl(sig, "expansion rom header", addr),
      >= 0x1f000400 && < 0x1f008000 => _unimpl(sig, "expansion 1", addr),
      0x1f801000 => 0x1f000000.byteAt(offset),
      0x1f801004 => 0x1f002000.byteAt(offset),
      0x1f801008 => 0x0013243F.byteAt(offset),
      0x1f80100c => 0x00003022.byteAt(offset),
      0x1f801010 => 0x0013243f.byteAt(offset),
      0x1f801014 => 0x200931e1.byteAt(offset),
      0x1f801018 => 0x00020843.byteAt(offset),
      0x1f80101c => 0x00070777.byteAt(offset),
      // pop rx fifo only once for 16/32bit access
      0x1f801040 => offset.mask2 == 0 ? serial.readData() : 0,
      0x1f801044 => serial.readStatus().byteAt(offset),
      >= 0x1f801048 && < 0x1f801050 => switch (offset & 0x1ffe) {
          0x1048 => serial.readMode().byteAt(offset.mask1),
          0x104a => serial.readControl().byteAt(offset.mask1),
          0x104e => serial.readBaudrate().byteAt(offset.mask1),
          _ => _unimpl(sig, "serial", addr),
        },
      0x1f801060 => 0x00000B88.byteAt(offset), // memory control: joypad ports
      0x1f801070 => interrupt.status.byteAt(offset),
      0x1f801074 => interrupt.mask.byteAt(offset),
      >= 0x1f801080 && < 0x1f8010f0 => switch (offset & 0x0c) {
          0x00 => dma.channels[offset.shr4.mask3].startAddr.byteAt(offset),
          0x04 => dma.channels[offset.shr4.mask3].blockCtrl.byteAt(offset),
          0x08 => dma.channels[offset.shr4.mask3].channelCtrl.byteAt(offset),
          _ => _unimpl(sig, "dma", addr)
        },
      0x1f8010f0 => dma.control.byteAt(offset),
      0x1f8010f4 => dma.interrupt.byteAt(offset),
      >= 0x1f801100 && < 0x1f801130 => switch (offset & 0x0e) {
          0x00 => timer.counter(offset.shr4.mask2).byteAt(offset),
          // reached flags (bit11-12) are cleared after reading the upper byte
          0x04 => timer
              .mode(offset.shr4.mask2, clearFlags: offset.mask2 == 1)
              .byteAt(offset),
          0x08 => timer.target(offset.shr4.mask2).byteAt(offset),
          _ => 0,
        },
      >= 0x1f801c00 && < 0x1f801ec0 => switch (offset & 0x1ffe) {
          >= 0x1c00 && < 0x1d80 => spu
              .readVoice(offset & 0x0e, offset.shr4.mask5)
              .byteAt(offset.mask1),
          >= 0x1d88 && < 0x1d90 => 0, // key on/off write only
          0x1d98 || 0x1d9a => spu.reverb.getReverbEnabled().byteAt(offset),
          0x1d94 || 0x1d96 => spu.noiseFlags.byteAt(offset),
          0x1d90 || 0x1d92 => spu.pitchModulation.byteAt(offset),
          0x1d9c => spu.endx.byteAt(offset.mask1), // spu endx
          0x1da4 => spu.irqAddr.byteAt(offset.mask1), // spu irq address
          0x1da6 => spu.fifoAddr.byteAt(offset.mask1), // spu dma start address
          0x1daa => spu.control.byteAt(offset.mask1), // spu control
          0x1dac => spu.fifoType.byteAt(offset.mask1), // spu ram ctrl
          0x1dae => spu.status.byteAt(offset.mask1), // spu status
          0x1db8 => spu.mainVolumeLeft.byteAt(offset.mask1),
          0x1dba => spu.mainVolumeRight.byteAt(offset.mask1),
          >= 0x1e00 && < 0x1ec0 => spu
              .readVoice(offset & 0x02, offset.shr2.mask5)
              .byteAt(offset.mask1),
          _ => _unimpl(sig, "spu", addr),
        },
      0x1f801800 => cdrom.readPort8(offset.mask2),
      >= 0x1f802000 && < 0x1f802100 => _unimpl(sig, "expansion 2", addr),
      >= 0x1fa00000 && < 0x1fc00000 => _unimpl(sig, "expansion 3", addr),
      _ => _unimpl(sig, "unknown", addr),
    };
  }

  /// the same as two read8, with fast paths of aligned ram, rom and
  /// scratchpad accesses
  @override
  @pragma('vm:unsafe:no-bounds-checks')
  int read16(int addr) {
    if (!addr.bit0) {
      final offset = addr & 0x1fffffff;
      if (offset < 0x800000) {
        return mem16[(offset & 0x1fffff).shr1];
      }
      final offset2 = addr & segMask[addr.shr29.mask3];
      if (offset2 >= _scratchPadStart && offset2 < _scratchPadEnd) {
        if (addr.bit29) return _unimpl("read16", "scratchpad alias", addr);
        return useScratchPad
            ? scratchPad16[(offset2 - _scratchPadStart).shr1]
            : 0xffff;
      }
    }
    return read8(addr) | read8(addr.inc).shl8;
  }

  @override
  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  int read32(int addr) {
    final offset = addr & 0x1fffffff;
    return switch (offset) {
      < 0x800000 => mem32[offset.shr2 & mem32Mask],
      >= 0x1fc00000 && < 0x1fe00000 =>
        rom32[(offset - 0x1fc00000).shr2 & rom32Mask],
      _ => _read32Full(addr),
    };
  }

  int _read32Full(int addr) {
    final offset = addr & segMask[addr.shr29];
    const sig = "read32";

    if (offset >= _scratchPadStart && offset < _scratchPadEnd) {
      if (addr.bit29) return _unimpl(sig, "scratchpad alias", addr);
      if (offset.mask2 == 0) {
        return useScratchPad
            ? scratchPad32[(offset - _scratchPadStart).shr2]
            : 0xffffffff;
      }
    }

    return switch (offset) {
      0x1f801810 => gpu.readReg(), // gpu read
      0x1f801814 => gpu.readStat(), // gpu status
      0x1f801820 => mdec.readData(), // mdec data
      0x1f801824 => mdec.readStatus(), // mdec status
      >= 0x1fbfff00 && < 0x1fc00000 =>
        0, // before bios rom, to avoid disassembler access error
      _ => addr == 0xfffe0130 // cache control
          ? _unimpl(sig, "cache control", addr)
          : read16(addr) | read16(addr.inc2).shl16,
    };
  }

  @override
  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void write8(int addr, int v) {
    final offset = addr & segMask[addr.shr29];
    if (offset < 0x00800000) {
      // The mask is needed on the Web, where a byte view of a buffer of
      // words stores the value without truncating it to a byte.
      mem[offset & 0x1fffff] = v & 0xff;
      decodedCode?.write(offset, 1);
      return;
    }
    _write8Full(addr, offset, v);
  }

  void _write8Full(int addr, int offset, int v) {
    const sig = "write8";

    return switch (offset) {
      >= 0x1f000000 && < 0x1f008000 =>
        _unimpl(sig, "expansion 1", addr, value: v),
      >= _scratchPadStart && < _scratchPadEnd => addr.bit29
          ? _unimpl(sig, "scratchpad alias", addr, value: v)
          : useScratchPad
              ? scratchPad[offset - _scratchPadStart] = v & 0xff
              : 0,
      >= 0x1f801000 && < 0x1f802000 => switch (offset & 0x1ffc) {
          >= 0x1000 && < 0x1040 => 0, // memory control
          0x1040 => serial.writeData(v),
          >= 0x1050 && < 0x1070 => 0, // memory control
          0x10f0 => dma.control = dma.control.replaceByteAt(offset, v),
          0x10f4 => dma.setInterrupt(offset.mask2, v),
          0x1800 => cdrom.writePort8(offset.mask2, v),
          _ => _unimpl(sig, "I/O", addr, value: v)
        },
      0x1f802041 => _log.debugc(() => "post: $v"),
      >= 0x1f802000 && < 0x1f802100 =>
        _unimpl(sig, "expansion 2", addr, value: v), // expansion 2
      >= 0x1fc00000 && < 0x1fe00000 => 0, // bios rom
      _ => _unimpl(sig, "-", addr, value: v),
    };
  }

  @override
  @pragma('vm:unsafe:no-bounds-checks')
  void write16(int addr, int v) {
    final offset = addr & segMask[addr.shr29];
    const sig = "write16";

    // fast paths of the two write8 below for aligned ram and scratchpad
    if (!addr.bit0) {
      if (offset < 0x00800000) {
        mem16[(addr & 0x1fffff).shr1] = v & 0xffff;
        decodedCode?.write(addr, 2);
        return;
      }
      if (offset >= _scratchPadStart && offset < _scratchPadEnd) {
        if (addr.bit29) {
          _unimpl(sig, "scratchpad alias", addr, value: v);
          return;
        }
        if (useScratchPad) {
          scratchPad16[(offset - _scratchPadStart).shr1] = v & 0xffff;
        }
        return;
      }
    }

    return switch (offset) {
      >= 0x1f801070 && < 0x1f801078 => switch (offset.mask13) {
          0x1070 => interrupt.ackIrq(v),
          0x1074 => interrupt.mask = v.mask16,
          _ => 0,
        },
      >= 0x1f801048 && < 0x1f801050 => switch (offset.mask13) {
          0x1048 => serial.writeMode(v),
          0x104a => serial.writeControl(v),
          0x104e => serial.writeBaudrate(v),
          _ => _unimpl(sig, "serial", addr, value: v),
        },
      >= 0x1f801100 && < 0x1f801130 => switch (offset & 0x0e) {
          0x00 => timer.setCounter(offset.shr4.mask2, v),
          0x02 => 0, // garbage
          0x04 => timer.setMode(offset.shr4.mask2, v),
          0x06 => 0, // garbage
          0x08 => timer.setTarget(offset.shr4.mask2, v),
          _ => _unimpl(sig, "timer", addr, value: v),
        },
      >= 0x1f801c00 && < 0x1f801ec0 => switch (offset.mask13) {
          >= 0x1c00 && < 0x1d80 =>
            spu.writeVoice(offset & 0x0e, offset.shr4.mask5, v),
          0x1d80 => spu.mainVolumeLeft = v,
          0x1d82 => spu.mainVolumeRight = v,
          0x1d84 => spu.reverb.setOutputVolume(0, v),
          0x1d86 => spu.reverb.setOutputVolume(1, v),
          0x1d88 => spu.keyOn(v),
          0x1d8a => spu.keyOn(v.shl16),
          0x1d8c => spu.keyOff(v),
          0x1d8e => spu.keyOff(v.shl16),
          0x1d90 => spu.setPitchModulation(spu.pitchModulation.setL16(v)),
          0x1d92 => spu.setPitchModulation(spu.pitchModulation.setH16(v)),
          0x1d94 => spu.setNoiseFlags(spu.noiseFlags.setL16(v)),
          0x1d96 => spu.setNoiseFlags(spu.noiseFlags.setH16(v)),
          0x1d98 => spu.reverb
              .setReverbEnabled(spu.reverb.getReverbEnabled().setL16(v)),
          0x1d9a => spu.reverb
              .setReverbEnabled(spu.reverb.getReverbEnabled().setH16(v)),
          0x1d9c => 0,
          0x1d9e => 0,
          0x1da2 => spu.reverb.setBaseAddr(v.shl3), // work address
          0x1da4 => spu.setIrqAddr(v), // irq address
          0x1da6 => spu.setFifoAddr(v), // dma start address
          0x1da8 => spu.writeFifo16(v), // sound ram
          0x1daa => spu.writeCtrl(v), // spu ctrl
          0x1dac => spu.fifoType = v, // spu ram ctrl
          0x1db0 => spu.cdAudioInputLeft = v,
          0x1db2 => spu.cdAudioInputRight = v,
          0x1db4 => spu.externalInputLeft = v,
          0x1db6 => spu.externalInputRight = v,
          0x1db8 => spu.mainVolumeLeft = v, // read only by design
          0x1dba => spu.mainVolumeRight = v, // read only by design
          >= 0x1d80 && < 0x1dc0 => 0,
          >= 0x1dc0 && < 0x1e00 => spu.reverb.write16(offset, v),
          _ => _unimpl(sig, "spu control", addr, value: v),
        },
      _ => _write16Bytes(addr, v),
    };
  }

  /// Writes the halfword [v] as two bytes.
  void _write16Bytes(int addr, int v) {
    write8(addr, v.mask8);
    write8(addr.inc, v.shr8.mask8);
  }

  @override
  @pragma('vm:prefer-inline')
  @pragma('vm:unsafe:no-bounds-checks')
  void write32(int addr, int v) {
    final offset = addr & 0x1fffffff;
    if (offset < 0x800000) {
      mem32[offset.shr2 & mem32Mask] = v;
      decodedCode?.write(offset, 4);
      return;
    }
    _write32Full(addr, v);
  }

  @pragma('vm:unsafe:no-bounds-checks')
  void _write32Full(int addr, int v) {
    final offset = addr & segMask[addr.shr29];
    const sig = "write32";

    // fast path of the write16/write8 below
    if (offset >= _scratchPadStart && offset < _scratchPadEnd) {
      if (addr.bit29) {
        _unimpl(sig, "scratchpad alias", addr, value: v);
        return;
      }
      if (offset.mask2 == 0) {
        if (useScratchPad) {
          scratchPad32[(offset - _scratchPadStart).shr2] = v;
        }
        return;
      }
    }

    return switch (offset) {
      >= 0x1f801080 && < 0x1f8010f0 => switch (offset & 0x0c) {
          0x00 => dma.channels[offset.shr4.mask3].startAddr = v,
          0x04 => dma.channels[offset.shr4.mask3].blockCtrl = v,
          0x08 => dma.setChannelCtrl(offset.shr4.mask3, v),
          _ => _unimpl(sig, "dma", addr, value: v)
        },
      0x1f801810 => gpu.writeGp0(v), // gp0
      0x1f801814 => gpu.writeGp1(v), // gp1
      0x1f801820 => mdec.writeCommand(v), // mdec command
      0x1f801824 => mdec.writeControl(v), // mdec control
      _ => addr == 0xfffe0130 // cache control
          ? useScratchPad = v.bit3 && v.bit7
          : _write32Halfwords(addr, v),
    };
  }

  /// Writes the word [v] as two halfwords.
  void _write32Halfwords(int addr, int v) {
    write16(addr, v.mask16);
    write16(addr.inc2, v.shr16.mask16);
  }

  void setIrq(int irqNo) {
    interrupt.setIrq(irqNo);
  }

  int _unimpl(String op, String device, int addr, {int value = 0}) {
    _log.debug('====================================================');
    _log.debugc(() => '$op: unknown ${addr.x8} <= ${value.x8} $device');
    _log.debug('====================================================');
    return 0;
  }
}

extension _IntExt on int {
  int byteAt(int n) => shr(n.mask2.shl3).mask8;
  int replaceByteAt(int n, int v) =>
      this & ~0xff.shl(n.mask2.shl3) | v.mask8.shl(n.mask2.shl3);
}
