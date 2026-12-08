import 'dart:typed_data';

import '../../cdrom_drive.dart';
import '../../components/arm7/disasm.dart';
import '../../core.dart';
import '../../pad_button.dart';
import '../../sram.dart';
import '../../trace_flow.dart';
import '../../types.dart';
import '../../util/disasm.dart';
import '../../util/int.dart';
import '../../util/jit_adapter.dart';
import '../../util/state.dart';
import '../../video_debug.dart';
import 'arm7tdmi/arm7.dart';
import 'arm_jit.dart';
import 'bus.dart';
import 'irq.dart';
import 'pad.dart';
import 'ppu.dart';

/// gba core.
///
/// Stage 1: integrates ARM7TDMI + memory bus into the Core abstraction and
/// produces a (blank) 240x160 frame. CPU decode, PPU and APU are added in
/// later stages.
class Gba extends Core {
  @override
  bool get hasPatternTables => true;

  @override
  List<DebugVideoLayer> get videoLayers => ppu.debugVideoLayers;
  @override
  List<DebugPatternTable> get patternTables => ppu.debugPatternTables;

  late final Bus bus;
  late final Arm7 cpu;
  late final Ppu ppu;
  final GbaJit? _jit;

  /// Whether this core executes compiled code: false when no JIT was
  /// requested or the host has no recompiler.
  bool get jitActive => _jit != null;

  @override
  bool get jitEnabled => _jit?.native ?? false;
  @override
  bool get jitSuspended => _jit?.suspended ?? false;
  @override
  set jitSuspended(bool value) => _jit?.suspended = value;

  static const screenWidth = 240;
  static const screenHeight = 160;

  // GBA system clock 16.78MHz
  static const _clockHz = 16 * 1024 * 1024; // 16777216
  static const _cyclesPerScanline = 1232;
  static const _hblankStart = 960; // cycles into the line where HBlank begins
  static const _scanlines = 228; // 160 visible + 68 vblank

  Gba(
      {bool jit = const bool.fromEnvironment('GBA_JIT',
          defaultValue: defaultCoreJit)})
      : _jit = jit ? GbaJit.create() : null {
    bus = Bus(ewram: _jit?.ewram, iwram: _jit?.iwram);
    bus.pad.source = padPort;
    _jit?.attach(bus);
    cpu = Arm7(bus, registers: _jit?.registers);
    ppu = Ppu(bus);
  }

  /// when the BIOS is set, reset() boots from the BIOS reset vector instead
  /// of the HLE boot.
  @override
  void setBiosFiles(List<Uint8List> files) {
    if (files.isNotEmpty) {
      bus.loadBios(files.first);
    }
  }


  @override
  int get systemClockHz => _clockHz;

  @override
  int get scanlinesInFrame => _scanlines;

  @override
  int get clocksInScanline => _cyclesPerScanline;

  @override
  List<CpuInfo> get cpuInfos => [const CpuInfo(0, "ARM7TDMI", 32)];

  int _clocks = 0;
  int _nextEventClock = 0; // next HBlank start or line end
  bool _inHblank = false;
  int _scanline = 0;

  static const _visibleLines = 160;

  @override
  ExecResult exec(bool step) {
    // Advancing also updates _rendered; capture the result after that update.
    final elapsedClocks = _advanceClocks(singleStep: step);
    return ExecResult(elapsedClocks, false, _rendered);
  }

  bool _rendered = false;

  @override
  ExecResult runFrame(int scanlines) {
    var rendered = false;
    while (scanlines > 0) {
      _advanceClocks();
      rendered = _rendered;
      if (rendered) scanlines--;
    }
    return ExecResult(_clocks, false, rendered);
  }

  @pragma('vm:prefer-inline')
  int _advanceClocks({bool singleStep = false}) {
    _rendered = false;

    final int consumed;
    if (bus.halted && !bus.irq.anyPending) {
      // CPU is halted: fast-forward to the next display event so the timing
      // IRQs (VBlank/HBlank/VCount/Timer) have a chance to fire and wake it.
      consumed = (_nextEventClock - _clocks).clamp(1, _cyclesPerScanline);
    } else {
      bus.halted = false;
      final jit = _jit;
      if (jit != null && !singleStep && !bus.irq.pending) {
        // Compiled code runs up to the next display event, so timers
        // and event boundaries keep their exact clocks; a zero return
        // (an exit the interpreter must handle first) steps instead.
        final budget = _nextEventClock - _clocks;
        final spent = budget > 0 ? jit.run(cpu, budget) : 0;
        consumed = spent > 0 ? spent : _step();
      } else {
        consumed = singleStep ? cpu.step() : _step();
      }
    }

    _clocks += consumed;
    bus.timers.tick(consumed);

    while (_clocks >= _nextEventClock) {
      if (!_inHblank) {
        _inHblank = true;
        _nextEventClock += _cyclesPerScanline - _hblankStart;
        _startHblank();
      } else {
        _inHblank = false;
        _nextEventClock += _hblankStart;
        _endScanline();
        _rendered = true;
      }
    }

    if (bus.irq.pending) cpu.irq();

    return _clocks;
  }

  // A loop that only waits for an event, such as one that polls IF or
  // VCOUNT, comes back to the same instruction with the same registers
  // and has made no timed I/O access in between. It would repeat until
  // the next display event or timer interrupt changes what it reads,
  // so the time runs to that point instead.
  static const _idleWindow = 128;
  int _idlePc = -1;
  int _idleClock = 0;
  int _idleCpsr = 0;
  final _idleRegs = Uint32List(16);

  int _step() {
    final regs = cpu.regs, r = regs.r, pc = r[15];
    if (_clocks - _idleClock <= _idleWindow) {
      if (pc != _idlePc) return cpu.step();
      if (!bus.timedIo && regs.cpsr == _idleCpsr && _sameRegisters(r)) {
        final toEvent = _nextEventClock - _clocks;
        final toTimer = bus.timers.cyclesToOverflow();
        final skip = toTimer < toEvent ? toTimer : toEvent;
        if (skip > 0) {
          // the loop runs again after the event before it can be skipped
          _idlePc = -1;
          return skip;
        }
      }
    }
    _idlePc = pc;
    _idleClock = _clocks;
    _idleCpsr = regs.cpsr;
    _idleRegs.setAll(0, r);
    bus.timedIo = false;
    return cpu.step();
  }

  bool _sameRegisters(Uint32List r) {
    final saved = _idleRegs;
    for (var i = 0; i < 16; i++) {
      if (r[i] != saved[i]) return false;
    }
    return true;
  }

  // HBlank of the current line: DISPSTAT flag, interrupt, render and DMA.
  // The flag stays set until the line ends so that it can be polled.
  void _startHblank() {
    final line = _scanline;
    bus.hblank = true;
    if (bus.hblankIrqEnabled) bus.irq.raise(IrqBit.hblank);
    if (line < _visibleLines) {
      _renderScanline(line);
      bus.dma.onHBlank();
    }
  }

  // advance the display to the next scanline, updating DISPSTAT flags and
  // firing the VBlank/VCount interrupts and DMA triggers.
  void _endScanline() {
    _scanline++;
    if (_scanline >= _scanlines) _scanline = 0;
    bus.vcount = _scanline;
    bus.hblank = false;

    // VBlank flag covers lines 160..226 (not the last line).
    bus.vblank = _scanline >= _visibleLines && _scanline < _scanlines - 1;
    if (_scanline == _visibleLines) {
      if (bus.vblankIrqEnabled) bus.irq.raise(IrqBit.vblank);
      bus.dma.onVBlank();
    }

    // VCount match.
    if (_scanline == bus.vcountSetting && bus.vcountIrqEnabled) {
      bus.irq.raise(IrqBit.vcount);
    }

    _renderAudio();
  }

  // accumulate APU samples and push a stereo buffer once it fills up.
  final _audio = Float32List(2048 * 2); // interleaved L,R
  int _audioIndex = 0;

  void _renderAudio() {
    final samples =
        _clocks * bus.apu.sampleHz ~/ _clockHz - bus.apu.elapsedSamples;
    if (samples <= 0) return;

    if (_audioIndex + samples * 2 >= _audio.length) {
      _onAudio(
          AudioBuffer(bus.apu.sampleHz, 2, _audio.sublist(0, _audioIndex)));
      _audioIndex = 0;
    }

    final rendered = bus.apu.render(samples);
    for (int i = 0; i < rendered.length; i++) {
      _audio[_audioIndex++] = rendered[i];
    }
  }

  void _renderScanline(int line) => ppu.renderLine(line);

  @override
  ImageBuffer imageBuffer() => ppu.imageBuffer;

  void Function(AudioBuffer) _onAudio = (_) {};

  @override
  void onAudio(void Function(AudioBuffer) onAudio) => _onAudio = onAudio;

  Sram _sram = Sram();

  @override
  void setCdromDrive(CdromDrive drive) {}

  @override
  void dispose() => _jit?.dispose();

  @override
  void setSram(Sram sram) => _sram = sram;

  @override
  void reset() {
    bus.onReset();
    ppu.reset();
    // With a real BIOS, boot from the reset vector; otherwise HLE the boot so
    // the cartridge entry runs directly.
    if (bus.biosLoaded) {
      cpu.reset();
    } else {
      cpu.resetHle();
    }
    _clocks = 0;
    _idlePc = -1;
    _nextEventClock = _hblankStart;
    _inHblank = false;
    _scanline = 0;
  }

  static const _stateVersion = 1;

  /// The cartridge ROM and, when one is loaded, the BIOS bytes.
  int get _media {
    var h = stateMediaHash(bus.cart.rom);
    h = stateMediaHashAll(h, [bus.biosLoaded ? 1 : 0, bus.cart.backup.type.index]);
    if (bus.biosLoaded) h = stateMediaHashAll(h, bus.bios);
    return h;
  }

  @override
  int get stateMedia => _media;

  @override
  Uint8List saveState() {
    if (bus.cart.rom.isEmpty) {
      throw const StateMismatch('GBA state requires a cartridge');
    }
    final w = StateWriter('gba', _stateVersion, _media,
        frame: elapsedFrames);
    w.section('gba');
    w.ints([_clocks, _nextEventClock, _scanline, _audioIndex]);
    w.boolean(_inHblank);
    w.boolean(_rendered);
    w.bytes(_audio.buffer.asUint8List(_audio.offsetInBytes, _audio.lengthInBytes));
    cpu.saveState(w);
    bus.saveState(w);
    ppu.saveState(w);
    return w.take();
  }

  /// The whole state is first read into throwaway components, so a state that fails validation leaves this core unchanged; only a state that parses completely is read again into the live components.
  @override
  void loadState(Uint8List state) {
    if (bus.cart.rom.isEmpty) {
      throw const StateMismatch('GBA state requires a cartridge');
    }
    final stagedBus = Bus();
    stagedBus.cart.backup.init(bus.cart.backup.type, Sram(), 'gba-state-stage');
    final stagedAudio = Float32List(_audio.length);
    _restore(StateReader(state, 'gba', _stateVersion, _media), Arm7(stagedBus), stagedBus, Ppu(stagedBus), stagedAudio);
    _restore(StateReader(state, 'gba', _stateVersion, _media), cpu, bus, ppu, _audio);
  }

  // Reads one state body into [cpu], [bus], [ppu] and [audio] and applies the core scheduling fields of this instance only when [bus] is the live bus.
  void _restore(StateReader s, Arm7 cpu, Bus bus, Ppu ppu, Float32List audio) {
    final live = identical(bus, this.bus);
    s.section('gba');
    final v = s.ints();
    if (v.length != 4) throw const StateMismatch('gba core state layout');
    final inHblank = s.boolean();
    final rendered = s.boolean();
    s.bytesInto(audio.buffer.asUint8List(audio.offsetInBytes, audio.lengthInBytes));
    cpu.loadState(s);
    bus.loadState(s);
    ppu.loadState(s);
    s.end();
    if (live) {
      _clocks = v[0];
      _idlePc = -1;
      _nextEventClock = v[1];
      _scanline = v[2];
      _audioIndex = v[3];
      _inHblank = inHblank;
      _rendered = rendered;
    }
  }

  @override
  List<PadControl> get controls => Pad.controls;

  @override
  void setRom(Uint8List body) {
    bus.cart.load(body);
    bus.cart.initBackup(_sram);
    _jit?.mapRom();
    reset();
  }

  @override
  String dump(
      {bool showZeroPage = false,
      bool showSpriteVram = false,
      bool showStack = false,
      bool showApu = false}) {
    return "${cpu.dump()}\ntitle:${bus.cart.title} code:${bus.cart.gameCode} "
        "save:${bus.cart.backup.type.name}\n"
        "clk:$_clocks line:$_scanline vcnt:${bus.vcount} "
        "ie:${bus.irq.ie.x4} if:${bus.irq.if_.x4} ime:${bus.irq.ime} "
        "halt:${bus.halted}";
  }

  @override
  (String, int) disasm(int cpuNo, int addr) {
    final thumb = cpu.regs.thumb;
    if (thumb) {
      final aligned = addr & ~1;
      final op = bus.read16(aligned);
      if (op & 0xf800 == 0xf000) {
        final next = bus.read16(aligned + 2);
        if (next & 0xf800 == 0xf800) {
          return (
            formatDisasm(addr.x8, '${op.x4} ${next.x4}',
                Arm7Disasm.thumb(op, aligned, nextHalfword: next),
                codeWidth: 9),
            4
          );
        }
      } else if (op & 0xf800 == 0xf800) {
        final previous = bus.read16(aligned - 2);
        if (previous & 0xf800 == 0xf000) {
          return (
            formatDisasm(addr.x8, op.x4,
                Arm7Disasm.thumb(previous, aligned - 2, nextHalfword: op),
                codeWidth: 9),
            2
          );
        }
      }
      return (
        formatDisasm(addr.x8, op.x4, Arm7Disasm.thumb(op, addr), codeWidth: 9),
        2
      );
    }
    final op = bus.read32(addr & ~3);
    return (
      formatDisasm(addr.x8, op.x8, Arm7Disasm.arm(op, addr), codeWidth: 9),
      4
    );
  }

  @override
  int programCounter(int cpuNo) => cpu.regs.pc;

  @override
  int stackPointer(int cpuNo) => cpu.regs.r[13];

  @override
  TraceLog trace(int cpuNo) => TraceLog(
        cpu.regs.pc,
        cpu.cycles,
        disasm(0, cpu.regs.pc).$1.padRight(32),
        cpu.dump().replaceAll("\n", " "),
        [...cpu.regs.r, cpu.regs.cpsr],
        flow: traceArmFlow(
            cpu.regs.cpsr & 32 != 0
                ? bus.read16(cpu.regs.pc)
                : bus.read32(cpu.regs.pc),
            cpu.regs.pc,
            cpu.regs.cpsr,
            cpu.regs.r),
      );

  @override
  List<int> get vram => bus.vram;

  @override
  int read(int cpuNo, int addr) => bus.read8(addr);

  @override
  ImageBuffer renderBg() => ImageBuffer.empty();

  @override
  ImageBuffer renderColorTable(int paletteNo) => ppu.renderColorTable();

  @override
  ImageBuffer renderVram(bool useSecondBgColor, int paletteNo) =>
      ppu.renderVram(useSecondBgColor, paletteNo);

  @override
  List<String> spriteInfo() => ppu.spriteInfo();
}
