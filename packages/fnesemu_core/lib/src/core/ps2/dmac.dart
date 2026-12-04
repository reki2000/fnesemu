import 'dart:typed_data';

import 'bus.dart';
import 'gif.dart';
import 'state.dart';
import 'vif.dart';

/// A device on the other end of a DMA channel.
class DmaEndpoint {
  /// false while a source has nothing to give yet (the transfer waits)
  bool get hasData => true;

  /// false while a destination cannot take more (the transfer waits)
  bool get canPut => true;

  /// receives one quadword from memory
  void put(int low, int high) {}

  /// receives the tag quadword when the tag transfer enable bit is set
  void putTag(int low, int high) => put(low, high);

  /// supplies one quadword for memory
  void get(Int64List out) {
    out[0] = 0;
    out[1] = 0;
  }
}

class DmaChannel {
  int chcr = 0, madr = 0, qwc = 0, tadr = 0, asr0 = 0, asr1 = 0, sadr = 0;

  // a chain transfer that is in the middle of a packet transfers the rest
  // before it reads the tag at TADR; the packet may end the chain
  bool inPacket = false, packetEnds = false;

  void saveState(StateWriter w) {
    w.ints([chcr, madr, qwc, tadr, asr0, asr1, sadr]);
    w.boolean(inPacket);
    w.boolean(packetEnds);
  }

  void loadState(StateReader s) {
    final v = s.fields(7, 'dma channel');
    chcr = v[0];
    madr = v[1];
    qwc = v[2];
    tadr = v[3];
    asr0 = v[4];
    asr1 = v[5];
    sadr = v[6];
    inPacket = s.boolean();
    packetEnds = s.boolean();
  }
}

/// The EE DMA controller.
///
/// A transfer runs to completion when its channel is started, without bus
/// timing. Supported: normal mode, interleave mode for the scratchpad
/// channels, and source chain mode (tag IDs 0..7)
/// with the tag transfer enable bit.
///
/// Stall control: the stall source channel chosen by D_CTRL writes its MADR
/// to D_STADR as it moves data, and the stall drain channel waits in a REFS
/// packet while its MADR is at or after D_STADR, raising the stall interrupt.
/// A program without a source channel moves D_STADR itself. Whether a drain
/// in normal mode also waits is not documented, so it does not.
///
/// The memory FIFO (MFIFO) is a ring buffer in memory at D_RBOR, of the size
/// D_RBSR + 16. fromSPR writes into it, wrapping its MADR at the end, and the
/// drain channel (VIF1 or GIF, chosen by D_CTRL) reads its chain from it.
/// The drain waits when its TADR reaches the MADR of fromSPR (the ring is
/// empty), raising the MFIFO empty interrupt, and fromSPR resumes it.
///
/// SIF0 also supports destination chain mode, and waits for
/// its source to supply data (see [service]). The IPU channels wait for the
/// IPU FIFOs, and a source chain to the IPU resumes in its packet.
///
/// The GIF channel moves its data at once but finishes one bus clock per
/// quadword later, so that PATH3 stays busy while the GS would still take
/// the data (see [path3Busy]).
class Dmac {
  static const channelCount = 10;
  static const vif0 = 0, vif1 = 1, gif = 2, fromIpu = 3, toIpu = 4;
  static const sif0 = 5, sif1 = 6, sif2 = 7, fromSpr = 8, toSpr = 9;

  static const _channelBases = [
    0x8000, 0x9000, 0xa000, 0xb000, 0xb400, //
    0xc000, 0xc400, 0xc800, 0xd000, 0xd400
  ];
  static const _str = 1 << 8, _tie = 1 << 7, _tte = 1 << 6;
  static const _dmaEnable = 1;

  final Ps2Bus bus;
  final channels = List.generate(channelCount, (_) => DmaChannel());
  final endpoints = List<DmaEndpoint?>.filled(channelCount, null);

  int ctrl = 0, stat = 0, pcr = 0, sqwc = 0, rbsr = 0, rbor = 0, stadr = 0;
  int enabler = 0x1201;

  /// true when a register or a transfer changed the interrupt output
  bool dirty = false;

  /// the COP0 condition the EE tests with BC0F and BC0T: every channel
  /// selected in the low bits of D_PCR has its D_STAT interrupt bit set
  bool get cpCond0 => (~pcr | stat) & 0x3ff == 0x3ff;

  final _quad = Int64List(2);

  /// the SIF0 end tag was received and the channel finishes after its data
  bool _sif0End = false;
  bool _sif0Irq = false;

  /// quadwords moved by the GIF transfer that runs now
  int _moved = 0;

  /// bus clocks until the GIF channel finishes its moved data
  int _gifLeft = 0;
  bool _gifFinishing = false;

  /// called when the GIF channel finishes; VIF1 waits for this at FLUSHA
  void Function()? onPath3Idle;

  Dmac(this.bus);

  void saveState(StateWriter w) {
    w.section('dmac');
    for (final c in channels) {
      c.saveState(w);
    }
    w.ints(
        [ctrl, stat, pcr, sqwc, rbsr, rbor, stadr, enabler, _moved, _gifLeft]);
    w.typed(_quad);
    for (final b in [_sif0End, _sif0Irq, _gifFinishing]) {
      w.boolean(b);
    }
  }

  void loadState(StateReader s) {
    s.section('dmac');
    for (final c in channels) {
      c.loadState(s);
    }
    final v = s.fields(10, 'dmac');
    ctrl = v[0];
    stat = v[1];
    pcr = v[2];
    sqwc = v[3];
    rbsr = v[4];
    rbor = v[5];
    stadr = v[6];
    enabler = v[7];
    _moved = v[8];
    _gifLeft = v[9];
    s.typed(_quad);
    _sif0End = s.boolean();
    _sif0Irq = s.boolean();
    _gifFinishing = s.boolean();
    dirty = true;
  }

  static bool handles(int address) =>
      address >= 0x10008000 && address < 0x1000f000 ||
      address == 0x1000f520 ||
      address == 0x1000f590;

  /// the MFIFO empty bit of D_STAT
  static const _mfifoEmpty = 1 << 14;

  /// the stall bit of D_STAT
  static const _stall = 1 << 13;

  /// INT1 of the CPU: the channels, the stall and the MFIFO empty interrupt
  bool get asserted =>
      (stat & (stat >>> 16) & (0x3ff | _stall | _mfifoEmpty)) != 0;

  /// the stall source channel, or -1 if it is off
  int get _stallSource => switch ((ctrl >> 4) & 3) {
        1 => sif0,
        2 => fromSpr,
        3 => fromIpu,
        _ => -1
      };

  /// the stall drain channel, or -1 if it is off
  int get _stallDrain =>
      switch ((ctrl >> 6) & 3) { 1 => vif1, 2 => gif, 3 => sif1, _ => -1 };

  /// true when [c] of channel [ch] is in a REFS packet (the last tag in
  /// CHCR) that may not read at D_STADR yet
  bool _stalled(int ch, DmaChannel c) =>
      ch == _stallDrain &&
      (c.chcr >> 2) & 3 == 1 &&
      (c.chcr >>> 28) & 7 == 4 &&
      c.madr >= stadr;

  /// moves D_STADR to [address] and resumes the drain waiting for it
  void _setStadr(int address) {
    stadr = address;
    final d = _stallDrain;
    if (d >= 0 && channels[d].chcr & _str != 0 && ctrl & _dmaEnable != 0) {
      _run(d);
    }
  }

  /// the drain channel of the MFIFO, or -1 if it is off
  int get _drain => switch ((ctrl >> 2) & 3) { 2 => vif1, 3 => gif, _ => -1 };

  /// [address] wrapped into the MFIFO ring
  int _ring(int address) => rbor | (address & rbsr);

  /// true if the MADR of [ch] runs through the MFIFO ring
  bool _inRing(int ch) => ch == fromSpr ? _drain >= 0 : ch == _drain;

  int _channelOf(int address) {
    final base = address & 0xfc00;
    return _channelBases.indexOf(base);
  }

  int read(int address) {
    if (address == 0x1000f520) return enabler;
    if (address >= 0x1000e000) {
      switch (address & 0xff) {
        case 0x00:
          return ctrl;
        case 0x10:
          return stat;
        case 0x20:
          return pcr;
        case 0x30:
          return sqwc;
        case 0x40:
          return rbsr;
        case 0x50:
          return rbor;
        case 0x60:
          return stadr;
      }
      return 0;
    }
    final ch = _channelOf(address);
    if (ch < 0) return 0;
    final c = channels[ch];
    return switch (address & 0xf0) {
      0x00 => c.chcr,
      0x10 => c.madr,
      0x20 => c.qwc,
      0x30 => c.tadr,
      0x40 => c.asr0,
      0x50 => c.asr1,
      0x80 => c.sadr,
      _ => 0,
    };
  }

  void write(int address, int value) {
    value &= 0xffffffff;
    if (address == 0x1000f590) {
      enabler = value;
      return;
    }
    if (address >= 0x1000e000) {
      switch (address & 0xff) {
        case 0x00:
          ctrl = value;
        case 0x10:
          // low half: write 1 to clear; high half: write 1 to toggle
          final status = stat & 0xffff & ~value;
          final mask = ((stat >>> 16) ^ (value >>> 16)) & 0xffff;
          stat = status | (mask << 16);
          dirty = true;
        case 0x20:
          pcr = value;
        case 0x30:
          sqwc = value;
        case 0x40:
          rbsr = value;
        case 0x50:
          rbor = value;
        case 0x60:
          _setStadr(value);
      }
      return;
    }
    final ch = _channelOf(address);
    if (ch < 0) return;
    final c = channels[ch];
    switch (address & 0xf0) {
      case 0x00:
        // While a channel runs, only STR can be written (the EE manual
        // restricts the other fields to a stopped channel). A game that stops
        // a chain transfer with a plain STR=0 value and restarts it with the
        // CHCR it reads back relies on the mode bits surviving the stop.
        if (c.chcr & _str != 0) {
          if (value & _str == 0) c.chcr &= ~_str;
          return;
        }
        c.chcr = value;
        if (ch == sif0) _sif0End = _sif0Irq = false;
        if (value & _str != 0) _resume(c);
        if (value & _str != 0 && ctrl & _dmaEnable != 0) _run(ch);
      case 0x10:
        c.madr = value;
      case 0x20:
        c.qwc = value & 0xffff;
      case 0x30:
        c.tadr = value;
      case 0x40:
        c.asr0 = value;
      case 0x50:
        c.asr1 = value;
      case 0x80:
        c.sadr = value;
    }
  }

  /// A source chain started with a nonzero QWC takes the TAG field of CHCR
  /// as the last tag read: it transfers QWC quadwords from MADR first, and
  /// stops after them for REFE and END (ps2tek, DMA resuming). A program
  /// that suspends a transfer and starts it again relies on this.
  void _resume(DmaChannel c) {
    final chcr = c.chcr;
    if ((chcr >> 2) & 3 != 1 || c.qwc == 0) {
      c.inPacket = false;
      return;
    }
    final id = (chcr >>> 28) & 7;
    c
      ..inPacket = true
      ..packetEnds =
          id == 0 || id == 7 || (chcr & (1 << 31) != 0 && chcr & _tie != 0);
  }

  /// reads a quadword; bit 31 of [address] selects the scratchpad
  void _read(int address) {
    final a = address & 0x80000000 != 0
        ? Ps2Bus.scratchBase + (address & 0x3ff0)
        : address & 0x7ffffff0;
    _quad[0] = bus.readPhysical64(a);
    _quad[1] = bus.readPhysical64(a + 8);
  }

  void _write(int address, int low, int high) {
    final a = address & 0x80000000 != 0
        ? Ps2Bus.scratchBase + (address & 0x3ff0)
        : address & 0x7ffffff0;
    bus.writePhysical64(a, low);
    bus.writePhysical64(a + 8, high);
  }

  /// resumes a channel that is waiting for data from the IOP
  void service() {
    final c = channels[sif0];
    if (c.chcr & _str != 0 && ctrl & _dmaEnable != 0) _run(sif0);
    serviceIpu();
  }

  /// resumes the IPU channels that wait for the IPU FIFOs
  void serviceIpu() {
    if (ctrl & _dmaEnable == 0) return;
    if (channels[toIpu].chcr & _str != 0) _run(toIpu);
    if (channels[fromIpu].chcr & _str != 0) _run(fromIpu);
  }

  /// true while the GIF channel transfers
  bool get path3Busy => _gifFinishing;

  /// whether any DMA channel can advance now or GIF completion is pending
  bool get hasRunnableTransfer {
    if (_gifFinishing) return true;
    if (ctrl & _dmaEnable == 0) return false;
    final cs = channels;
    for (var i = 0; i < cs.length; i++) {
      if (cs[i].chcr & _str == 0) continue;
      if ((i == sif0 || i == fromIpu) && endpoints[i]?.hasData == false) {
        continue;
      }
      if (endpoints[i]?.canPut == false) continue;
      return true;
    }
    return false;
  }

  /// advances the GIF channel by [busClocks]
  void advance(int busClocks) {
    if (!_gifFinishing) return;
    _gifLeft -= busClocks;
    if (_gifLeft > 0) return;
    _gifFinishing = false;
    _finish(gif);
    onPath3Idle?.call();
  }

  /// resumes the channel [ch] when it waits for its destination
  void serviceChannel(int ch) {
    if (ctrl & _dmaEnable == 0) return;
    // the GIF chain already ended and only its completion is pending; going
    // on would read the tags after the one that stopped the transfer
    if (ch == gif && _gifFinishing) return;
    if (channels[ch].chcr & _str != 0) _run(ch);
  }

  void _run(int ch) {
    final c = channels[ch];
    if (ch == gif) _moved = 0;
    if (ch == fromSpr && _drain >= 0) c.madr = _ring(c.madr);
    switch ((c.chcr >> 2) & 3) {
      case 0:
        if (!_normal(ch, c)) return;
      case 1:
        if (ch == sif0) {
          if (!_destChain(ch, c)) return;
        } else if (!_chain(ch, c)) {
          return;
        }
      case 2:
        _interleave(ch, c);
    }
    if (ch == fromSpr && _drain >= 0) {
      _finish(ch);
      // the drain may wait for this data
      if (channels[_drain].chcr & _str != 0) _run(_drain);
      return;
    }
    if (ch == gif && _moved > 0) {
      _gifLeft = _moved;
      _gifFinishing = true;
      return;
    }
    _finish(ch);
  }

  void _finish(int ch) {
    channels[ch].chcr &= ~_str;
    stat |= 1 << ch;
    dirty = true;
  }

  /// true when the channel reads memory (VIF1 can also read from the GS)
  bool _fromMemory(int ch) {
    if (ch == vif1) return channels[ch].chcr & 1 != 0;
    return ch == vif0 || ch == gif || ch == toIpu || ch == sif1;
  }

  /// transfers one quadword in the direction of the channel; [spr] is the
  /// scratchpad address of the channel for the SPR channels
  void _move(int ch, DmaChannel c, int address) {
    if (ch == toSpr) {
      _read(address);
      _write(0x80000000 | c.sadr, _quad[0], _quad[1]);
      c.sadr = (c.sadr + 16) & 0x3ff0;
    } else if (ch == fromSpr) {
      _read(0x80000000 | c.sadr);
      _write(address, _quad[0], _quad[1]);
      c.sadr = (c.sadr + 16) & 0x3ff0;
    } else if (_fromMemory(ch)) {
      _read(address);
      endpoints[ch]?.put(_quad[0], _quad[1]);
    } else {
      final e = endpoints[ch];
      if (e == null) {
        _quad[0] = _quad[1] = 0;
      } else {
        e.get(_quad);
      }
      _write(address, _quad[0], _quad[1]);
    }
  }

  /// returns false when the transfer waits for its source
  bool _normal(int ch, DmaChannel c) {
    final source = ch == _stallSource;
    final start = c.madr;
    final done = _moveAll(ch, c);
    if (source && c.madr != start) _setStadr(c.madr);
    return done;
  }

  /// Gives the image data of a transfer to the GIF in bulk. Returns the
  /// quadwords moved, 0 when the next quadword goes through [_move].
  int _moveImage(DmaChannel c) {
    final e = endpoints[gif];
    if (e is! GifPath || c.madr & 0x80000000 != 0 || _inRing(gif)) return 0;
    if (gif == _stallDrain) return 0;
    final a = c.madr & 0x7ffffff0;
    final k = c.qwc;
    if (a + k * 16 > Ps2Bus.ramSize) return 0;
    return e.putImage(bus.ram32, a >> 2, k);
  }

  /// Gives quadwords of a VIF transfer directly from main RAM. Returns the
  /// quadwords moved, 0 when the next quadword goes through [_move].
  int _moveVif(int ch, DmaChannel c) {
    final e = endpoints[ch];
    if (e is! Vif ||
        !_fromMemory(ch) ||
        c.madr & 0x80000000 != 0 ||
        _inRing(ch) ||
        ch == _stallDrain) {
      return 0;
    }
    final a = c.madr & 0x7ffffff0;
    final k = c.qwc;
    if (a + k * 16 > Ps2Bus.ramSize) return 0;
    return e.putQuads(bus.ram32, a >> 2, k);
  }

  bool _moveAll(int ch, DmaChannel c) {
    // a zero count transfers 0x10000 quadwords on hardware; treat it as none
    while (c.qwc > 0) {
      if ((ch == sif0 || ch == fromIpu) && endpoints[ch]?.hasData == false) {
        return false;
      }
      if (endpoints[ch]?.canPut == false) return false;
      if (_stalled(ch, c)) {
        stat |= _stall;
        dirty = true;
        return false;
      }
      if (ch == gif && c.qwc > 1) {
        final k = _moveImage(c);
        if (k > 0) {
          _moved += k;
          c.madr += k * 16;
          c.qwc -= k;
          continue;
        }
      }
      if (ch == vif0 || ch == vif1) {
        final k = _moveVif(ch, c);
        if (k > 0) {
          c.madr += k * 16;
          c.qwc -= k;
          continue;
        }
      }
      _move(ch, c, c.madr);
      if (ch == gif) _moved++;
      c.madr += 16;
      // the end of the ring; a REF packet elsewhere does not reach it
      if (c.madr == rbor + rbsr + 16 && _inRing(ch)) c.madr = rbor;
      c.qwc--;
    }
    return true;
  }

  /// SIF0 destination chain: every packet starts with a tag from the source
  bool _destChain(int ch, DmaChannel c) {
    final e = endpoints[ch];
    if (e == null) return true;
    while (true) {
      if (c.qwc == 0 && !_sif0End) {
        if (!e.hasData) return false;
        e.get(_quad);
        final tag = _quad[0];
        c.chcr = (c.chcr & 0xffff) | (tag & 0xffff0000);
        c.qwc = tag & 0xffff;
        c.madr = (tag >>> 32) & 0x7ffffff0;
        final id = (tag >>> 28) & 7;
        _sif0End = id == 7;
        _sif0Irq = (tag >>> 31) & 1 != 0;
      }
      if (!_normal(ch, c)) return false;
      if (_sif0End || (_sif0Irq && c.chcr & _tie != 0)) {
        _sif0End = _sif0Irq = false;
        return true;
      }
      _sif0Irq = false;
    }
  }

  void _interleave(int ch, DmaChannel c) {
    final skip = sqwc & 0xff, size = (sqwc >>> 16) & 0xff;
    if (size == 0) return;
    while (c.qwc > 0) {
      final n = c.qwc < size ? c.qwc : size;
      for (var i = 0; i < n; i++) {
        _move(ch, c, c.madr);
        c.madr += 16;
      }
      c.qwc -= n;
      c.madr += skip * 16;
    }
  }

  /// returns false when the transfer waits for its destination
  bool _chain(int ch, DmaChannel c) {
    if (!_fromMemory(ch) && ch != fromSpr && ch != toSpr) return true;
    for (var packets = 0; packets < 0x100000; packets++) {
      if (c.inPacket) {
        if (!_normal(ch, c)) return false;
        c.inPacket = false;
        if (c.packetEnds) return true;
        continue;
      }
      if (ch == _drain) {
        c.tadr = _ring(c.tadr);
        if (c.tadr == channels[fromSpr].madr) {
          stat |= _mfifoEmpty;
          dirty = true;
          return false;
        }
      }
      _read(c.tadr);
      final tag = _quad[0];
      if (c.chcr & _tte != 0 && ch == toSpr) {
        // the scratchpad takes the whole tag quadword
        _write(0x80000000 | c.sadr, _quad[0], _quad[1]);
        c.sadr = (c.sadr + 16) & 0x3ff0;
      } else if (c.chcr & _tte != 0 && ch != fromSpr) {
        endpoints[ch]?.putTag(_quad[0], _quad[1]);
      }
      final qwc = tag & 0xffff;
      final id = (tag >>> 28) & 7;
      final irq = (tag >>> 31) & 1 != 0;
      final target = ((tag >>> 32) & 0x7fffffff) | ((tag >>> 63) << 31);
      c.chcr = (c.chcr & 0xffff) | ((tag & 0xffff0000));
      c.qwc = qwc;
      var next = c.tadr + 16;
      var end = false;
      switch (id) {
        case 0: // refe
          c.madr = target;
          end = true;
        case 1: // cnt
          c.madr = c.tadr + 16;
          next = c.madr + qwc * 16;
        case 2: // next
          c.madr = c.tadr + 16;
          next = target;
        case 3 || 4: // ref, refs
          c.madr = target;
        case 5: // call
          c.madr = c.tadr + 16;
          final asp = (c.chcr >> 4) & 3;
          if (asp >= 2) return true;
          final back = c.madr + qwc * 16;
          if (asp == 0) {
            c.asr0 = back;
          } else {
            c.asr1 = back;
          }
          c.chcr = (c.chcr & ~0x30) | ((asp + 1) << 4);
          next = target;
        case 6: // ret
          c.madr = c.tadr + 16;
          final asp = (c.chcr >> 4) & 3;
          if (asp == 0) {
            end = true;
          } else {
            next = asp == 1 ? c.asr0 : c.asr1;
            c.chcr = (c.chcr & ~0x30) | ((asp - 1) << 4);
          }
        default: // end
          c.madr = c.tadr + 16;
          end = true;
      }
      // the data after the tag is in the ring too
      if (ch == _drain && id != 0 && id != 3 && id != 4) {
        c.madr = _ring(c.madr);
      }
      // TADR moves on when the tag is read (the source chain table of
      // ps2tek), so a suspended transfer shows where it continues
      c.tadr = next;
      if (!_normal(ch, c)) {
        c
          ..inPacket = true
          ..packetEnds = end || (irq && c.chcr & _tie != 0);
        return false;
      }
      if (end || (irq && c.chcr & _tie != 0)) return true;
    }
    return true;
  }
}
