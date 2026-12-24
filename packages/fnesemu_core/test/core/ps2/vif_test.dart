import 'dart:typed_data';
import 'package:fnesemu_core/src/core/ps2/bus.dart';
import 'package:fnesemu_core/src/core/ps2/ee_io.dart';
import 'package:fnesemu_core/src/core/ps2/gs/gs.dart';
import 'package:fnesemu_core/src/core/ps2/r5900/r5900.dart';
import 'package:fnesemu_core/src/core/ps2/state.dart';
import 'package:test/test.dart';

import '../../support/aggregated_cases.dart';

const _upperNop = 0x000002ff, _lowerNop = 0x8000033c;

(Ps2Bus, EeIo) _setup() {
  final bus = Ps2Bus();
  final io = EeIo(bus);
  bus.io = io;
  return (bus, io);
}

/// feeds 32-bit words to a VIF through its FIFO window
void _send(Ps2Bus bus, int fifo, List<int> words) {
  final padded = [...words];
  while (padded.length % 4 != 0) {
    padded.add(0);
  }
  for (var i = 0; i < padded.length; i += 4) {
    bus.write64(fifo, padded[i] | (padded[i + 1] << 32));
    bus.write64(fifo + 8, padded[i + 2] | (padded[i + 3] << 32));
  }
}

void main() {
  final agg = AggregatedCases();


  const fifo1 = 0x10005000;

  agg.add('UNPACK V4-32 writes vectors to VU1 data memory', () {
    final (bus, io) = _setup();
    _send(bus, fifo1, [
      0x6c000000 | (2 << 16), // UNPACK V4-32, num 2, address 0
      1, 2, 3, 4, 5, 6, 7, 8,
    ]);
    expect(io.vu1.data.sublist(0, 8), [1, 2, 3, 4, 5, 6, 7, 8]);
  });

  agg.add('UNPACK S-8 signed replicates a byte', () {
    final (bus, io) = _setup();
    _send(bus, fifo1, [0x62000000 | (1 << 16) | 4, 0xff]);
    expect(io.vu1.data.sublist(16, 20), List.filled(4, 0xffffffff));
  });

  agg.add('UNPACK formats, modes, masks and skipping writes match a model', () {
    const rowInit = [0x10, 0xfffffff0, 0x7fffffff, 3];
    const colInit = [0xa0000001, 0xa0000002, 0xa0000003, 0xa0000004];
    for (final fmt in [0, 1, 2, 4, 5, 6, 8, 9, 10, 12, 13, 14]) {
      for (final unsigned in [false, true]) {
        for (final mode in [0, 1, 2]) {
          for (final (cl, wl, mask) in [
            for (final cycle in [(1, 1), (4, 4), (3, 2)])
              // without and with a mask that all vectors of a cycle share,
              // with one that takes COL, and with one for each vector
              for (final mask in [0, 0x4d4d4d4d, 0x2c2c2c2c, 0x1b72e4c9])
                (cycle.$1, cycle.$2, mask),
          ]) {
            final (bus, io) = _setup();
            io.vu1.data.fillRange(0, 64, 0xdeadbeef);
            final comps = (fmt >> 2) + 1, bits = 32 >> (fmt & 3);
            const num = 5;
            final words = List<int>.generate(
                (num * comps * bits + 31) >> 5,
                (k) => (0x9e3779b9 * (k + 1) + fmt * 0x01010101) & 0xffffffff);
            _send(bus, fifo1, [
              0x30000000, ...rowInit, // STROW
              0x31000000, ...colInit, // STCOL
              0x20000000, mask, // STMASK
              0x05000000 | mode, // STMOD
              0x01000000 | wl << 8 | cl, // STCYCL
              ((mask == 0 ? 0x60 : 0x70) | fmt) << 24 |
                  num << 16 | (unsigned ? 1 << 14 : 0),
              ...words,
            ]);
            final expected = List<int>.filled(64, 0xdeadbeef);
            final row = List.of(rowInit);
            var pos = 0;
            int element() {
              var v = (words[pos >> 5] >>> (pos & 31)) &
                  (bits == 32 ? 0xffffffff : (1 << bits) - 1);
              if (bits < 32 && !unsigned) v = v.toSigned(bits) & 0xffffffff;
              pos += bits;
              return v;
            }

            for (var i = 0; i < num; i++) {
              final dest = (i ~/ wl) * cl + i % wl;
              final e = [for (var c = 0; c < comps; c++) element()];
              for (var c = 0; c < 4; c++) {
                final field = mask >> 8 * (i % wl) + 2 * c & 3;
                if (field == 3) continue;
                var v = comps == 1 ? e[0] : (c < comps ? e[c] : 0);
                if (field == 1) {
                  v = row[c];
                } else if (field == 2) {
                  v = colInit[i % wl];
                } else {
                  if (mode != 0) v = (v + row[c]) & 0xffffffff;
                  if (mode == 2) row[c] = v;
                }
                expected[dest * 4 + c] = v;
              }
            }
            expect(io.vu1.data.sublist(0, 64), expected,
                reason: 'fmt $fmt unsigned $unsigned mode $mode cl $cl wl $wl '
                    'mask $mask');
            expect(io.vif1.row, row, reason: 'row of fmt $fmt mode $mode');
          }
        }
      }
    }
  });

  agg.add('a filling write reads CL of WL vectors and fills the rest', () {
    final (bus, io) = _setup();
    _send(bus, fifo1, [
      0x30000000, 9, 9, 9, 9, // STROW 9
      0x20000000, 0x5500, // STMASK: the second vector of a cycle takes ROW
      0x01000201, // STCYCL CL 1, WL 2
      0x7c040000, // UNPACK V4-32 with mask, num 4, address 0
      1, 2, 3, 4, 5, 6, 7, 8,
      0x07000003, // MARK 3 follows the two data vectors
    ]);
    expect(io.vu1.data.sublist(0, 16), [
      1, 2, 3, 4, 9, 9, 9, 9, //
      5, 6, 7, 8, 9, 9, 9, 9,
    ]);
    expect(io.vif1.mark, 3);
  });

  agg.add('an interrupt bit raises VIF1 and stalls the next code until STC', () {
    final (bus, io) = _setup();
    _send(bus, fifo1, [
      0x81000101, // STCYCL 1, 1 with the interrupt bit
      0x07000005, // MARK 5 runs during the stall
      0x01000404, // STCYCL 4, 4 waits
    ]);
    expect(io.intc.stat & (1 << 5), isNot(0));
    expect(io.vif1.mark, 5);
    expect(io.vif1.cl, 1);
    expect(bus.read32(0x10003c00) & 0xc00, 0xc00);
    bus.write32(0x10003c10, 8); // FBRST: STC
    expect(io.vif1.cl, 4);
    expect(bus.read32(0x10003c00) & 0xc00, 0);
  });

  agg.add('STP stalls after the current code and FBK at once', () {
    final (bus, io) = _setup();
    bus.write32(0x10003c10, 4); // STP while idle
    _send(bus, fifo1, [0x07000001]);
    expect(io.vif1.mark, 0);
    expect(bus.read32(0x10003c00) & 0x300, 0x100);
    bus.write32(0x10003c10, 8);
    expect(io.vif1.mark, 1);
    bus.write32(0x10003c10, 2); // FBK
    _send(bus, fifo1, [0x07000002]);
    expect(io.vif1.mark, 1);
    expect(bus.read32(0x10003c00) & 0x300, 0x200);
    bus.write32(0x10003c10, 8);
    expect(io.vif1.mark, 2);
  });

  agg.add('an undefined code stalls with ER1 unless ME1 is set', () {
    final (bus, io) = _setup();
    _send(bus, fifo1, [0x08000000, 0x07000003]);
    expect(io.vif1.mark, 0);
    expect(bus.read32(0x10003c00) & (1 << 13), isNonZero);
    bus.write32(0x10003c10, 8);
    expect(io.vif1.mark, 3);
    bus.write32(0x10003c20, 4); // ME1
    _send(bus, fifo1, [0x08000000, 0x07000004]);
    expect(io.vif1.mark, 4);
  });


  agg.add('MSKPATH3 sets the PATH3 mask of the GIF', () {
    final (bus, io) = _setup();
    _send(bus, fifo1, [0x06008000]);
    expect(bus.read32(0x10003020) & 2, 2);
    _send(bus, fifo1, [0x06000000]);
    expect(bus.read32(0x10003020) & 2, 0);
  });


  agg.add('MPG loads microcode and MSCAL runs it', () {
    final (bus, io) = _setup();
    // program: ADDx vf1 = vf0 + vf0 (upper, E bit) is overkill; use a plain
    // pair that terminates immediately via the E bit
    _send(bus, fifo1, [
      0x4a000000 | (2 << 16), // MPG, 2 doublewords at address 0
      _lowerNop, _upperNop | (1 << 30),
      _lowerNop, _upperNop,
      0x14000000, // MSCAL 0
    ]);
    expect(io.vu1.readMicro(0), _lowerNop);
    expect(io.vu1.readMicro(1), _upperNop | (1 << 30));
  });

  agg.add('COP2 moves between GPRs, VU0 registers and control registers', () {
    final bus = Ps2Bus();
    final io = EeIo(bus);
    bus.io = io;
    final cpu = R5900(bus)..vu0 = io.vu0;
    cpu.gpr[2 * 8] = 0x1111111122222222;
    cpu.gpr[2 * 8 + 1] = 0x3333333344444444;
    // QMTC2 t0, vf5 ; QMFC2 t1, vf5 ; CTC2 t0, vi3 ; CFC2 t2, vi3
    int cop2(int rs, int rt, int rd) =>
        (0x12 << 26) | (rs << 21) | (rt << 16) | (rd << 11);
    final code = [
      cop2(5, 8, 5),
      cop2(1, 9, 5),
      cop2(6, 8, 3),
      cop2(2, 10, 3),
    ];
    for (var i = 0; i < code.length; i++) {
      bus.write32(i * 4, code[i]);
    }
    cpu.pc = 0;
    cpu.nextPc = 4;
    for (var i = 0; i < code.length; i++) {
      cpu.step();
    }
    expect(io.vu0.vf.sublist(20, 24),
        [0x22222222, 0x11111111, 0x44444444, 0x33333333]);
    expect(cpu.gpr[2 * 9], 0x1111111122222222);
    expect(io.vu0.vi[3], 0x2222);
    expect(cpu.gpr[2 * 10], 0x2222);
  });

  agg.add('VIF putQuads matches quad-by-quad put across UNPACK formats and stalls', () {
    final (_, refIo) = _setup();
    final (_, bulkIo) = _setup();
    final words = Uint32List.fromList([
      // V4-32, 2 vectors at 1023 (wraps VU1 data memory)
      0x6c0203ff,
      0x11111111, 0x22222222, 0x33333333, 0x44444444,
      0x55555555, 0x66666666, 0x77777777, 0x88888888,
      // V4-16 signed, 2 vectors at 4
      0x6d020004,
      0xfff00010, 0x80007fff, 0x0001ffff, 0x1234abcd,
      // V4-8 unsigned, 2 vectors at 8
      0x6e024008,
      0x80ff0102, 0x030405fe,
      // Interrupt bit on MARK mid-quadword, followed by MARK 0x55
      0x87000011, 0x07000022, 0x00000000, 0x00000000,
    ]);
    final quads = words.length >> 2;
    for (var q = 0; q < quads; q++) {
      final i = q * 4;
      refIo.vif1.put(
        words[i] | (words[i + 1] << 32),
        words[i + 2] | (words[i + 3] << 32),
      );
    }
    var off = 0;
    var left = quads;
    while (left > 0) {
      final moved = bulkIo.vif1.putQuads(words, off, left);
      if (moved == 0) {
        bulkIo.vif1.put(
          words[off] | (words[off + 1] << 32),
          words[off + 2] | (words[off + 3] << 32),
        );
        off += 4;
        left--;
      } else {
        off += moved * 4;
        left -= moved;
      }
    }
    expect(bulkIo.vu1.data, refIo.vu1.data);
    expect(bulkIo.vif1.stat, refIo.vif1.stat);
    expect(bulkIo.vif1.mark, refIo.vif1.mark);
    // Resume after STC and verify held words drain identically.
    refIo.vif1.write(0x10, 8);
    bulkIo.vif1.write(0x10, 8);
    expect(bulkIo.vif1.stat, refIo.vif1.stat);
    expect(bulkIo.vif1.mark, refIo.vif1.mark);
  });

  agg.add('uniform masked UNPACK fast path matches quad-by-quad put', () {
    final refIo = EeIo(Ps2Bus());
    final bulkIo = EeIo(Ps2Bus());
    for (final io in [refIo, bulkIo]) {
      for (var i = 0; i < 64; i++) {
        io.vu1.data[i] = 0x55aa0000 + i;
      }
    }
    // STROW, STCOL, STMASK (m0=data, m1=row, m2=col, m3=skip -> 0xe4 = 0b11_10_01_00),
    // STCYCL wl=1 cl=1, masked V3-16 signed (cmd=0x79) and V2-8 signed (cmd=0x76).
    final words = Uint32List.fromList([
      0x30000000, 0x11111111, 0x22222222, 0x33333333, 0x44444444,
      0x31000000, 0xaaaa0000, 0xbbbb0001, 0xcccc0002, 0xdddd0003,
      0x20000000, 0xe4e4e4e4,
      0x01000101,
      0x79020000, 0xfff00010, 0x80007fff, 0x0001ffff,
      0x76020004, 0x80ff01fe,
      0x00000000, 0x00000000,
    ]);
    final quads = words.length >> 2;
    for (var q = 0; q < quads; q++) {
      final i = q * 4;
      refIo.vif1.put(
        words[i] | (words[i + 1] << 32),
        words[i + 2] | (words[i + 3] << 32),
      );
    }
    expect(bulkIo.vif1.putQuads(words, 0, quads), quads);
    expect(bulkIo.vu1.data, refIo.vu1.data);
    // Verify specific lanes: x=data, y=row[1], z=col[0], w=unchanged (skip).
    expect(bulkIo.vu1.data[0], 0x00000010);
    expect(bulkIo.vu1.data[1], 0x22222222);
    expect(bulkIo.vu1.data[2], 0xaaaa0000);
    expect(bulkIo.vu1.data[3], 0x55aa0003);
    expect(bulkIo.vu1.data[4], 0xffff8000);
    expect(bulkIo.vu1.data[16], 0xfffffffe);
    expect(bulkIo.vu1.data[19], 0x55aa0013);
  });

  agg.add('DIRECT and DIRECTHL bulk image transfers match quad-by-quad put', () {
    Uint32List makePayload({required bool hl, required bool withSignals}) {
      final out = <int>[];
      void q64(int lo, int hi) {
        out.addAll([lo & 0xffffffff, lo >>> 32, hi & 0xffffffff, hi >>> 32]);
      }

      // Build GIF packet:
      // 1. A+D tag (4 regs): BITBLTBUF (4x4 CT32 at block 0, bw=1), TRXPOS (0,0),
      //    TRXREG (4x4), TRXDIR (0 = host->local)
      final adQuads = withSignals ? 7 : 5;
      final img1Quads = 4; // 4 quads = 16 CT32 pixels = 4x4
      final trailingQuads = 2; // A+D tag + FINISH (0x61)
      final totalGifQuads = adQuads + 1 + img1Quads + trailingQuads;
      // 3 NOPs + DIRECT/DIRECTHL(totalGifQuads) so DIRECT payload is quad-aligned.
      final cmd = (hl ? 0x51000000 : 0x50000000) | totalGifQuads;
      out.addAll([0, 0, 0, cmd]);

      // A+D tag: NLOOP = adQuads - 1, EOP = 0, FLG = PACKED (0), NREG = 1, REGS = 0xe (A+D)
      q64((adQuads - 1) | (1 << 60), 0xe);
      if (withSignals) {
        q64(0x0000000100000001, 0x60); // 1st SIGNAL
        q64(0x0000000200000002, 0x60); // 2nd SIGNAL -> GS stops
      }
      q64(1 << 48, 0x50); // BITBLTBUF: dbp=0, dbw=1, dpsm=0 (CT32)
      q64(0, 0x51); // TRXPOS: dx=0, dy=0
      q64(4 | (4 << 32), 0x52); // TRXREG: 4x4
      q64(0, 0x53); // TRXDIR: host->local

      // IMAGE tag: NLOOP = 4, EOP = 0, FLG = IMAGE (2)
      q64(img1Quads | (2 << 58), 0);
      for (var i = 0; i < img1Quads; i++) {
        out.addAll([0x1000 + i * 4, 0x1001 + i * 4, 0x1002 + i * 4, 0x1003 + i * 4]);
      }

      // Trailing A+D tag: NLOOP = 1, EOP = 1, FLG = PACKED, NREG = 1, REGS = 0xe (FINISH)
      q64(1 | (1 << 15) | (1 << 60), 0xe);
      q64(0, 0x61); // FINISH
      return Uint32List.fromList(out);
    }

    for (final hl in [false, true]) {
      for (final withSignals in [false, true]) {
        for (final useResident in [false, true]) {
          final refIo = EeIo(Ps2Bus());
          final bulkIo = EeIo(Ps2Bus());
          final refSink = useResident ? _UploadRecorder() : null;
          final bulkSink = useResident ? _UploadRecorder() : null;
          refIo.gs.residentSink = refSink;
          bulkIo.gs.residentSink = bulkSink;

          final refWords = makePayload(hl: hl, withSignals: withSignals);
          final bulkWords = Uint32List.fromList(refWords);
          final totalQuads = refWords.length >> 2;

          for (var q = 0; q < totalQuads; q++) {
            final i = q * 4;
            refIo.vif1.put(
              refWords[i] | (refWords[i + 1] << 32),
              refWords[i + 2] | (refWords[i + 3] << 32),
            );
          }

          // Feed bulkIo in two chunks split mid-image to test partial + remainder + next tag.
          final split = totalQuads - 4;
          expect(bulkIo.vif1.putQuads(bulkWords, 0, split), split);
          expect(bulkIo.vif1.putQuads(bulkWords, split * 4, totalQuads - split),
              totalQuads - split);

          // Mutate DMA source buffer immediately after transfer to ensure no aliasing.
          bulkWords.fillRange(0, bulkWords.length, 0xdeadbeef);

          expect(bulkIo.vif1.stat, refIo.vif1.stat);
          expect(bulkIo.gif.path2.busy, refIo.gif.path2.busy);
          expect(bulkIo.gif.path2.lastEop, refIo.gif.path2.lastEop);
          expect(bulkIo.gif.path2.loopsLeft, refIo.gif.path2.loopsLeft);

          if (withSignals) {
            // Mid-hold saveState bytes must be identical between quad-by-quad and bulk.
            Uint8List save(Gs gs) {
              final w = StateWriter('t', 1, 0);
              gs.saveState(w);
              return w.take();
            }
            final refState = save(refIo.gs);
            final bulkState = save(bulkIo.gs);
            expect(bulkState, refState);

            // Clear SIGNAL twice to resume everything on both instances.
            refIo.gs.writePrivileged(0x12001000, Gs.csrSignal);
            refIo.gs.writePrivileged(0x12001000, Gs.csrSignal);
            bulkIo.gs.writePrivileged(0x12001000, Gs.csrSignal);
            bulkIo.gs.writePrivileged(0x12001000, Gs.csrSignal);
          }

          expect(bulkIo.gs.csr, refIo.gs.csr);
          if (useResident) {
            expect(bulkSink!.words, refSink!.words);
            expect(bulkSink.words.length, 16);
          } else {
            expect(bulkIo.gs.mem.words, refIo.gs.mem.words);
          }
        }
      }
    }

    // Also verify gsCommandRecorder sees identical events on bulk vs quad-by-quad.
    final refEvents = <String>[];
    final bulkEvents = <String>[];
    final payload = makePayload(hl: false, withSignals: false);
    final totalQuads = payload.length >> 2;
    try {
      final refIo = EeIo(Ps2Bus())..gs.residentSink = _UploadRecorder();
      gsCommandRecorder = (op, reg, val) => refEvents.add('$op:$reg:$val');
      for (var q = 0; q < totalQuads; q++) {
        final i = q * 4;
        refIo.vif1.put(
          payload[i] | (payload[i + 1] << 32),
          payload[i + 2] | (payload[i + 3] << 32),
        );
      }

      final bulkIo = EeIo(Ps2Bus())..gs.residentSink = _UploadRecorder();
      gsCommandRecorder = (op, reg, val) => bulkEvents.add('$op:$reg:$val');
      expect(bulkIo.vif1.putQuads(payload, 0, totalQuads), totalQuads);
    } finally {
      gsCommandRecorder = null;
    }
    expect(bulkEvents, refEvents);

    // Partial resume (re-stop at a 3rd SIGNAL), then more bulk image data while
    // still stopped, then saveState/loadState and final resume.
    final refIo = EeIo(Ps2Bus());
    final bulkIo = EeIo(Ps2Bus());
    final refSink = _UploadRecorder();
    final bulkSink = _UploadRecorder();
    refIo.gs.residentSink = refSink;
    bulkIo.gs.residentSink = bulkSink;
    for (final io in [refIo, bulkIo]) {
      io.gs.writeRegister(0x60, 0x0000000100000001); // 1st SIGNAL
      io.gs.writeRegister(0x60, 0x0000000200000002); // 2nd SIGNAL -> stopped
      io.gs.writeRegister(0x50, 1 << 48);
      io.gs.writeRegister(0x51, 0);
      io.gs.writeRegister(0x52, 4 | (4 << 32));
      io.gs.writeRegister(0x53, 0);
    }
    final part1 = Uint32List.fromList([for (var i = 0; i < 8; i++) 0x2000 + i]);
    final part2 = Uint32List.fromList([for (var i = 0; i < 8; i++) 0x3000 + i]);
    for (var q = 0; q < 2; q++) {
      final i = q * 4;
      refIo.gs.hostQuad(part1[i] | (part1[i + 1] << 32), part1[i + 2] | (part1[i + 3] << 32));
    }
    expect(bulkIo.gs.hostQuads(part1, 0, 2), isTrue);
    for (final io in [refIo, bulkIo]) {
      io.gs.writeRegister(0x60, 0x0000000300000003); // 3rd SIGNAL -> will re-stop
    }
    // Clear 1st SIGNAL -> replays 2nd SIGNAL + setup + part1, then re-stops at 3rd SIGNAL!
    refIo.gs.writePrivileged(0x12001000, Gs.csrSignal);
    bulkIo.gs.writePrivileged(0x12001000, Gs.csrSignal);
    expect(bulkSink.words, refSink.words);
    expect(bulkSink.words.length, 8);
    // Append part2 while still stopped after partial resume.
    for (var q = 0; q < 2; q++) {
      final i = q * 4;
      refIo.gs.hostQuad(part2[i] | (part2[i + 1] << 32), part2[i + 2] | (part2[i + 3] << 32));
    }
    expect(bulkIo.gs.hostQuads(part2, 0, 2), isTrue);
    part2.fillRange(0, part2.length, 0); // mutate source
    // Save state mid-hold after partial resume and verify bit-exact match.
    Uint8List saveGs(Gs gs) {
      final w = StateWriter('t', 1, 0);
      gs.saveState(w);
      return w.take();
    }
    final bulkSaved = saveGs(bulkIo.gs);
    expect(bulkSaved, saveGs(refIo.gs));
    // Restore into a fresh Gs and finish resuming.
    final restored = EeIo(Ps2Bus());
    final restoredSink = _UploadRecorder()..beginUpload(0, 0, 1, 0, 0, 2, 4);
    restored.gs
      ..residentSink = restoredSink
      ..loadState(StateReader(bulkSaved, 't', 1, 0))
      ..writePrivileged(0x12001000, Gs.csrSignal)
      ..writePrivileged(0x12001000, Gs.csrSignal);
    refIo.gs
      ..writePrivileged(0x12001000, Gs.csrSignal)
      ..writePrivileged(0x12001000, Gs.csrSignal);
    bulkIo.gs
      ..writePrivileged(0x12001000, Gs.csrSignal)
      ..writePrivileged(0x12001000, Gs.csrSignal);
    expect(bulkSink.words, refSink.words);
    expect(bulkSink.words.length, 16);
    expect(restoredSink.words, refSink.words.sublist(8));
  });

  agg.run();
}

class _UploadRecorder implements GsResidentSink {
  final words = <int>[];
  int _left = 0;

  @override
  void beginUpload(int psm, int base, int bufferWidth, int x, int y, int width, int height) {
    _left = width * height;
  }

  @override
  bool uploadWord(int word) {
    if (_left <= 0) return true;
    words.add(word & 0xffffffff);
    return --_left == 0;
  }

  @override
  bool uploadWords(Uint32List src, int start, int count) {
    final take = count < _left ? count : _left;
    for (var i = 0; i < take; i++) {
      words.add(src[start + i]);
    }
    _left -= take;
    return _left == 0;
  }

  @override
  void loadClutBlock(int start, int count, GsClutTable table) {}
  @override
  void copyLocal(int bitbltbuf, int trxpos, int trxreg) {}
  @override
  void beginDownload(int psm, int base, int bufferWidth, int x, int y, int width, int height) {}
  @override
  void vblank(int field) {}
  @override
  void primitive(int type, int attrs, List<GsVertex> vertices) {}
}
