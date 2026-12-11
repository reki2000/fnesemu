import 'dart:typed_data';

import '../../../util/crc32.dart';
import '../../../util/state.dart';
import '../bus.dart';
import 'dsp_mixer.dart';
import 'dsp_task.dart';
import 'dsp_voices.dart';
import 'pi.dart';

// The DSP interface at 0x0c005000: the mailboxes between the CPU and the
// DSP, the control/status register, the ARAM and its DMA, and the audio
// DMA that feeds the audio interface.
//
// Sources: YAGCD (Yet Another GameCube Documentation), chapter 5.6 "DSP
// interface" and 6.2.8, and the local register digest. YAGCD itself marks
// several bits with "(?)". The DSP is not emulated as a processor: a
// [GcDspProgram] stands in for whatever runs on it.
//
// Documented behaviour:
// - mailbox to the DSP at 0x00/0x02, bit 31 (bit 15 of 0x00) shows that
//   the mail has not been taken yet; mailbox from the DSP at 0x04/0x06,
//   bit 31 shows that a mail is waiting.
// - CSR bits: 0 RES and 11 reset (YAGCD: "set bit0 and bit11" to reset the
//   DSP), 1 PIINT, 2 HALT, 3/5/7 AIDINT/ARINT/DSPINT (write 1 to clear),
//   4/6/8 their masks (a mask only gates the PI interrupt, not the status
//   bit), 9 ARAM DMA busy (software waits for it to clear).
// - ARAM DMA registers 0x20-0x2a, bit 15 of 0x28 = 1 reads from ARAM.
// - audio DMA registers 0x30/0x32 start, 0x36 bit 15 play + length / 32.
// - the task start mail sequence 0x80F3A001 (RAM address of the code),
//   0x80F3C002 (DSP address), 0x80F3A002 (length), 0x80F3B002 (ARAM/DRAM
//   address, "==0 ?"), 0x80F3D001 (init vector), each followed by its
//   value.
//
// Assumptions (not in the documentation that was used):
// - a mail to the DSP is taken at the next [GcDsp.tick] while the DSP is
//   not halted; the busy bit is visible until then.
// - bit 0 of CSR is a trigger and reads as zero; bit 11 reads back as
//   written. A reset empties both mailboxes and returns to the boot ROM.
// - writing PIINT is only counted ([GcDsp.piInterrupts]).
// - the ARAM DMA copies at once but completes after
//   [GcDsp.arDmaClocksPerByte] CPU clocks per byte; the registers keep the
//   written values afterwards.
// - 0x3a counts the 32-byte blocks left in the current audio buffer
//   (YAGCD calls it "bytes left").
// - AIDINT rises when a buffer finishes and the start/length registers are
//   loaded for the next one.
// - the right sample is the first halfword of a frame: the mixing
//   microcode of [GcDspListMixer] stores the channel it mixes surround
//   into with a positive sign first.

/// What [GcDsp] gives to the program running on the DSP.
abstract interface class GcDspHost {
  /// Puts [mail] in the mailbox to the CPU.
  void send(int mail);

  /// Sets DSPINT in CSR.
  void raiseDspInt();

  /// Ends the running task and installs the loader of the next one.
  void enterLoader();

  /// The main memory and the ARAM, for programs that do DMA.
  GcBus get bus;
  Uint8List get aram;
}

/// The code running on the DSP, modelled at a high level.
abstract class GcDspProgram {
  late GcDspHost host;

  /// Called with each mail the CPU sends, in order.
  void mail(int value);

  /// Advances the program by [cpuClocks] CPU clocks.
  void tick(int cpuClocks);

  /// Called when the program starts as the task [code].
  void start(GcDspMicrocode code) {}

  /// Saves program-specific state into [s].
  void save(StateWriter s) {}

  /// Restores program-specific state from [s].
  void load(StateReader s) {}
}

/// The microcode of the last task started through the boot ROM.
class GcDspMicrocode {
  /// The main memory address and the length in bytes of the code.
  final int address, length;

  /// The DSP address the code is loaded to, the ARAM/DRAM address of the
  /// fourth mail and the init vector.
  final int dspAddress, aramAddress, entry;

  /// The CRC32 of the code.
  final int hash;

  const GcDspMicrocode(this.address, this.length, this.dspAddress,
      this.aramAddress, this.entry, this.hash);

  @override
  String toString() => 'microcode ${address.toRadixString(16)}'
      '+${length.toRadixString(16)} crc ${hash.toRadixString(16)}'
      ' entry ${entry.toRadixString(16)}';
}

/// The DSP after a reset, before any microcode runs: it takes the task
/// start mail sequence and then starts the task.
///
/// YAGCD gives no mail that the DSP sends after a reset, so [resetMail]
/// is null unless the caller gives one (an assumption of the caller).
class GcDspBootRom extends GcDspProgram {
  static const tagCodeAddress = 0x80F3A001,
      tagDspAddress = 0x80F3C002,
      tagLength = 0x80F3A002,
      tagAramAddress = 0x80F3B002,
      tagEntry = 0x80F3D001;

  final int? resetMail;
  final void Function(GcDspMicrocode) onStart;

  /// The tag whose value comes next, or 0 when a tag is expected.
  int _tag = 0;
  int _code = 0, _dsp = 0, _length = 0, _aram = 0;
  bool _sentReset = false;

  /// Mails that are not part of the sequence, for the debugger.
  final ignored = <int>[];

  GcDspBootRom(this.onStart, {this.resetMail});

  @override
  void mail(int value) {
    switch (_tag) {
      case 0:
        switch (value) {
          case tagCodeAddress ||
                tagDspAddress ||
                tagLength ||
                tagAramAddress ||
                tagEntry:
            _tag = value;
          default:
            if (ignored.length < 256) ignored.add(value);
        }
        return;
      case tagCodeAddress:
        _code = value;
      case tagDspAddress:
        _dsp = value;
      case tagLength:
        _length = value;
      case tagAramAddress:
        _aram = value;
      case tagEntry:
        _tag = 0;
        onStart(_microcode(value));
        return;
    }
    _tag = 0;
  }

  GcDspMicrocode _microcode(int entry) {
    final ram = host.bus.ram;
    final start = (_code & 0x01ffffff).clamp(0, ram.length);
    final end = (start + _length).clamp(start, ram.length);
    final hash = crc32(Uint8List.sublistView(ram, start, end));
    return GcDspMicrocode(
        _code, end - start, _dsp & 0xffff, _aram, entry & 0xffff, hash);
  }

  @override
  void tick(int cpuClocks) {
    if (_sentReset) return;
    _sentReset = true;
    final m = resetMail;
    if (m != null) host.send(m);
  }

  @override
  void save(StateWriter s) {
    s.ints([_tag, _code, _dsp, _length, _aram]);
    s.boolean(_sentReset);
  }

  @override
  void load(StateReader s) {
    final f = s.fields(5, 'gc-dsp-boot');
    _tag = f[0];
    _code = f[1];
    _dsp = f[2];
    _length = f[3];
    _aram = f[4];
    _sentReset = s.boolean();
  }
}

/// The program kept when no registered program matches the microcode:
/// it records the mails and never replies.
class GcDspUnknownProgram extends GcDspProgram {
  final GcDspMicrocode? microcode;
  final mails = <int>[];

  GcDspUnknownProgram(this.microcode);

  @override
  void mail(int value) {
    if (mails.length >= 1024) mails.removeAt(0);
    mails.add(value);
  }

  @override
  void tick(int cpuClocks) {}

  @override
  void save(StateWriter s) => s.ints(mails);

  @override
  void load(StateReader s) {
    mails
      ..clear()
      ..addAll(s.ints());
  }
}

class GcDsp extends GcHalfDevice implements GcDspHost {
  static const aramSize = 0x1000000;

  /// CPU clocks per byte of ARAM DMA (assumed, about 120 MB/s).
  static const arDmaClocksPerByte = 4;

  static const _csrRes = 1 << 0,
      _csrPiInt = 1 << 1,
      _csrHalt = 1 << 2,
      _csrAidInt = 1 << 3,
      _csrAidMask = 1 << 4,
      _csrArInt = 1 << 5,
      _csrArMask = 1 << 6,
      _csrDspInt = 1 << 7,
      _csrDspMask = 1 << 8,
      _csrDmaBusy = 1 << 9,
      _csrReset = 1 << 11;
  static const _csrStatus = _csrAidInt | _csrArInt | _csrDspInt;

  @override
  final GcBus bus;
  final GcPi pi;

  @override
  final aram = Uint8List(aramSize);

  /// The programs by microcode CRC32.
  /// The voice engine of the 0xafbd7e95 task. It is kept across the
  /// program instances of the task, which a task switch recreates: the
  /// task manager of the CPU side saves and restores the DSP memory around
  /// a switch, so the setup of the task's command 0x81 stays. It is saved
  /// with the program of the task (not while the loader runs).
  final voiceEngine = GcDspVoiceEngine();

  late final programs = <int, GcDspProgram Function()>{
    // An audio mixing task of 0x1ec0 bytes (init vector 0x10, resume
    // vector 0x30). It takes the address of a command list of xxxx bytes
    // after a 0xBABExxxx mail, runs it ([GcDspListMixer]) and yields with
    // 0xDCD10002 when the list is done.
    0x8a7a05e2: () {
      GcDspListMixer? mixer;
      return GcDspTaskProgram(
          resumeVector: 0x30,
          request: 0xbabe,
          reply: GcDspTaskProgram.yieldMail,
          work: (host, length, address) =>
              (mixer ??= GcDspListMixer(host.bus, host.aram))
                  .run(address, length));
    },
    // A task of 0x160 bytes (init vector 0x10) that the memory card
    // library starts while it unlocks a card. It takes a buffer address
    // after a 0xFF00xxxx mail and sends 0xDCD10003 when done. Its result
    // is not computed: the card model does not check the unlock.
    0x201b5525: () => GcDspTaskProgram(
        resumeVector: -1,
        request: 0xff00,
        reply: GcDspTaskProgram.doneMail),
    // A task of 0x1ce0 bytes started at address 0. Its start sends
    // 0xDCD10000 with DSPINT like the tasks above, then 0xF3551111
    // without an interrupt; it acknowledges commands with 0xF355xxxx.
    // Its command 0x82 runs passes, the last of which is the point where
    // it can be switched (its jump table at DSP address 0x71). Its resume
    // vector 0x10 sends 0xDCD10001 alone. Its voices are mixed by
    // [GcDspVoiceEngine].
    0xafbd7e95: () => GcDspCommandTaskProgram(
        replyHigh: 0xf355,
        passCommand: 0x82,
        resumeVector: 0x10,
        startMails: const [0xf3551111],
        commandWork: voiceEngine),
  };

  /// The mail the boot ROM sends after a reset (see [GcDspBootRom]).
  ///
  /// Software waits for a mail after it releases the halt of a reset DSP,
  /// so the boot ROM must send one. YAGCD does not give the value; this is
  /// the value given by hobbyist documentation, an assumption. The software
  /// seen so far only waits for the mail and does not check its value.
  int? bootResetMail = 0x8071feed;

  GcDspMicrocode? lastMicrocode;
  late GcDspProgram program;

  /// The number of writes of PIINT.
  int piInterrupts = 0;

  // mailboxes
  final _toDsp = <int>[], _toCpu = <int>[];
  int _toDspHigh = 0, _toDspLast = 0, _toCpuLast = 0;

  int _csr = 0;

  // ARAM DMA
  int _arSize = 0, _arMode = 0, _arRefresh = 0;
  int _mmH = 0, _mmL = 0, _arH = 0, _arL = 0, _cntH = 0, _cntL = 0;
  int _arDmaLeft = 0;

  // audio DMA
  int _aiStartH = 0, _aiStartL = 0, _aiControl = 0;
  int _aiAddress = 0, _aiBlocksLeft = 0;

  GcDsp(this.bus, this.pi) {
    _install(GcDspBootRom(_startTask, resetMail: bootResetMail));
  }

  void reset() {
    voiceEngine.fields = List.filled(6, 0);
    aram.fillRange(0, aram.length, 0);
    lastMicrocode = null;
    piInterrupts = 0;
    _csr = 0;
    _arSize = _arMode = _arRefresh = 0;
    _mmH = _mmL = _arH = _arL = _cntH = _cntL = _arDmaLeft = 0;
    _aiStartH = _aiStartL = _aiControl = _aiAddress = _aiBlocksLeft = 0;
    _resetDsp();
    _update();
  }

  void save(StateWriter s) {
    s.section('gc-dsp');
    s.bytes(aram);
    s.ints(_toDsp);
    s.ints(_toCpu);
    s.ints([
      _toDspHigh,
      _toDspLast,
      _toCpuLast,
      _csr,
      _arSize,
      _arMode,
      _arRefresh,
      _mmH,
      _mmL,
      _arH,
      _arL,
      _cntH,
      _cntL,
      _arDmaLeft,
      _aiStartH,
      _aiStartL,
      _aiControl,
      _aiAddress,
      _aiBlocksLeft,
      piInterrupts,
    ]);
    s.boolean(program is GcDspBootRom);
    s.boolean(program is GcDspTaskLoader);
    final code = lastMicrocode;
    s.boolean(code != null);
    if (code != null) {
      s.ints([
        code.address,
        code.length,
        code.dspAddress,
        code.aramAddress,
        code.entry,
        code.hash,
      ]);
    }
    program.save(s);
  }

  void load(StateReader s) {
    s.section('gc-dsp');
    s.bytesInto(aram);
    _toDsp
      ..clear()
      ..addAll(s.ints());
    _toCpu
      ..clear()
      ..addAll(s.ints());
    final f = s.fields(20, 'gc-dsp');
    _toDspHigh = f[0];
    _toDspLast = f[1];
    _toCpuLast = f[2];
    _csr = f[3];
    _arSize = f[4];
    _arMode = f[5];
    _arRefresh = f[6];
    _mmH = f[7];
    _mmL = f[8];
    _arH = f[9];
    _arL = f[10];
    _cntH = f[11];
    _cntL = f[12];
    _arDmaLeft = f[13];
    _aiStartH = f[14];
    _aiStartL = f[15];
    _aiControl = f[16];
    _aiAddress = f[17];
    _aiBlocksLeft = f[18];
    piInterrupts = f[19];
    final isBoot = s.boolean();
    final isLoader = s.boolean();
    final hasCode = s.boolean();
    if (hasCode) {
      final m = s.fields(6, 'gc-dsp-microcode');
      lastMicrocode = GcDspMicrocode(m[0], m[1], m[2], m[3], m[4], m[5]);
    } else {
      lastMicrocode = null;
    }
    if (isBoot) {
      _install(GcDspBootRom(_startTask, resetMail: bootResetMail));
    } else if (isLoader) {
      _install(GcDspTaskLoader(_startTask));
    } else if (lastMicrocode != null) {
      _install(programs[lastMicrocode!.hash]?.call() ??
          GcDspUnknownProgram(lastMicrocode));
    } else {
      _install(GcDspUnknownProgram(null));
    }
    program.load(s);
    _update();
  }

  void _resetDsp() {
    _toDsp.clear();
    _toCpu.clear();
    _toDspHigh = _toDspLast = _toCpuLast = 0;
    _install(GcDspBootRom(_startTask, resetMail: bootResetMail));
  }

  void _install(GcDspProgram p) {
    p.host = this;
    program = p;
  }

  void _startTask(GcDspMicrocode code) {
    lastMicrocode = code;
    _install(programs[code.hash]?.call() ?? GcDspUnknownProgram(code));
    program.start(code);
  }

  @override
  void enterLoader() => _install(GcDspTaskLoader(_startTask));

  /// The mails waiting in each direction, for the debugger.
  List<int> get mailsToDsp => List.unmodifiable(_toDsp);
  List<int> get mailsToCpu => List.unmodifiable(_toCpu);

  @override
  void send(int mail) => _toCpu.add(mail & 0xffffffff);

  @override
  void raiseDspInt() {
    _csr |= _csrDspInt;
    _update();
  }

  void _update() {
    final s = _csr & _csrStatus;
    pi.set(GcIrq.dsp,
        s & (_csr >> 1) != 0); // each mask is one bit above its status
  }

  /// Advances the DSP, the ARAM DMA and the mailboxes by [cpuClocks].
  void tick(int cpuClocks) {
    if (_arDmaLeft > 0) {
      _arDmaLeft -= cpuClocks;
      if (_arDmaLeft <= 0) {
        _arDmaLeft = 0;
        _csr = _csr & ~_csrDmaBusy | _csrArInt;
        _update();
      }
    }
    if (_csr & _csrHalt != 0) return;
    if (_toDsp.isNotEmpty) {
      final mails = List.of(_toDsp);
      _toDsp.clear();
      for (final m in mails) {
        program.mail(m);
      }
    }
    program.tick(cpuClocks);
  }

  void _startArDma() {
    final mm = (_mmH << 16 | _mmL) & 0x03ffffe0;
    final ar = (_arH << 16 | _arL) & (aramSize - 1) & ~31;
    final length = ((_cntH & 0x7fff) << 16 | _cntL) & ~31;
    final ram = bus.ram;
    // copy what fits in both memories; ARAM addresses wrap
    final n = (mm + length).clamp(0, ram.length) - mm.clamp(0, ram.length);
    for (var i = 0; i < n; i++) {
      final a = (ar + i) & (aramSize - 1);
      if (_cntH & 0x8000 != 0) {
        ram[mm + i] = aram[a];
      } else {
        aram[a] = ram[mm + i];
      }
    }
    _csr |= _csrDmaBusy;
    _arDmaLeft = length == 0 ? 1 : length * arDmaClocksPerByte;
  }

  // audio DMA

  bool get aiDmaEnabled => _aiControl & 0x8000 != 0;

  void _aiLoad() {
    _aiAddress = (_aiStartH << 16 | _aiStartL) & 0x03ffffe0;
    _aiBlocksLeft = _aiControl & 0x7fff;
  }

  /// The next stereo frame of the audio DMA: the left sample in bits
  /// 16-31, the right one in bits 0-15, both as read from memory
  /// (big-endian). Returns 0 (silence) while the DMA is stopped.
  int pullFrame() {
    if (_aiControl & 0x8000 == 0) return 0;
    if (_aiBlocksLeft == 0) {
      _aiLoad();
      if (_aiBlocksLeft == 0) return 0;
    }
    final a = _aiAddress;
    final frame = a < GcBus.ramSize - 3 ? bus.read32(a) : 0;
    _aiAddress = a + 4;
    if (_aiAddress & 31 == 0 && --_aiBlocksLeft == 0) {
      _aiLoad();
      _csr |= _csrAidInt;
      _update();
    }
    return frame;
  }

  @override
  int readHalf(int offset) {
    switch (offset & 0x3fe) {
      case 0x00:
        return _toDspHigh & 0x7fff | (_toDsp.isNotEmpty ? 0x8000 : 0);
      case 0x02:
        return _toDspLast & 0xffff;
      case 0x04:
        return _toCpu.isNotEmpty
            ? _toCpu.first >> 16 | 0x8000
            : _toCpuLast >> 16 & 0x7fff;
      case 0x06:
        if (_toCpu.isEmpty) return _toCpuLast & 0xffff;
        _toCpuLast = _toCpu.removeAt(0);
        return _toCpuLast & 0xffff;
      case 0x0a:
        return _csr;
      case 0x12:
        return _arSize;
      case 0x16:
        // bit 0 reads as set once the ARAM controller is ready; software
        // polls it before it sizes the ARAM. The controller is taken as
        // ready at once (the delay of the console is not known).
        return _arMode | 1;
      case 0x1a:
        return _arRefresh;
      case 0x20:
        return _mmH;
      case 0x22:
        return _mmL;
      case 0x24:
        return _arH;
      case 0x26:
        return _arL;
      case 0x28:
        return _cntH;
      case 0x2a:
        return _cntL;
      case 0x30:
        return _aiStartH;
      case 0x32:
        return _aiStartL;
      case 0x36:
        return _aiControl;
      case 0x3a:
        return _aiBlocksLeft;
      default:
        return 0;
    }
  }

  @override
  void writeHalf(int offset, int value) {
    value &= 0xffff;
    switch (offset & 0x3fe) {
      case 0x00:
        _toDspHigh = value;
      case 0x02:
        _toDspLast = _toDspHigh << 16 | value;
        _toDsp.add(_toDspLast);
      case 0x0a:
        _writeCsr(value);
      case 0x12:
        _arSize = value;
      case 0x16:
        _arMode = value;
      case 0x1a:
        _arRefresh = value;
      case 0x20:
        _mmH = value;
      case 0x22:
        _mmL = value;
      case 0x24:
        _arH = value;
      case 0x26:
        _arL = value;
      case 0x28:
        _cntH = value;
      case 0x2a:
        _cntL = value;
        _startArDma();
      case 0x30:
        _aiStartH = value;
      case 0x32:
        _aiStartL = value;
      case 0x36:
        final was = _aiControl & 0x8000;
        _aiControl = value;
        if (value & 0x8000 != 0 && was == 0) _aiLoad();
    }
  }

  void _writeCsr(int value) {
    if (value & _csrPiInt != 0) piInterrupts++;
    if (value & _csrRes != 0) _resetDsp();
    const kept = _csrHalt | _csrAidMask | _csrArMask | _csrDspMask | _csrReset;
    _csr = _csr & (_csrStatus | _csrDmaBusy) & ~(value & _csrStatus) |
        value & kept;
    _update();
  }
}
