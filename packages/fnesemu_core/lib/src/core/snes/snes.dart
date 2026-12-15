import 'dart:typed_data';

import '../../cdrom_drive.dart';
import '../../core.dart';
import '../../field_output.dart'
    show FieldOutputConfig, FieldOutputHandles, createFieldOutput;
import '../../pad_button.dart';
import '../../sram.dart';
import '../../types.dart';
import '../../util/disasm.dart';
import '../../util/int.dart';
import '../../util/state.dart';
import '../../video_debug.dart';
import 'component/apu.dart';
import 'component/bus.dart';
import 'component/cpu.dart';
import 'component/cpu_debug.dart';
import 'component/cx4_disasm.dart';
import 'component/dma.dart';
import 'component/pad.dart';
import 'component/ppu.dart';
import 'component/ppu_render.dart';
import 'component/spc700.dart';
import 'component/spc700_disasm.dart';
import 'component/superfx_disasm.dart';
import 'rom/snes_file.dart';

/// main class for SNES emulation.
///
/// 65816 CPU + bus (WRAM/ROM/SRAM) + DMA/HDMA + PPU (BG modes 0-4/7, OBJ,
/// windows, color math, mosaic) + SPC700/DSP audio (BRR, ADSR, noise,
/// simplified echo). Mode 5/6 hi-res is a documented approximation - see
/// ppu.dart/dsp.dart class docs for exact gaps (Gaussian interpolation,
/// FIR filter, EXTBG, direct color, vertical mosaic).
class Snes extends Core {
  @override
  bool get hasPatternTables => true;

  @override
  List<DebugVideoLayer> get videoLayers => ppu.debugVideoLayers;
  @override
  List<DebugPatternTable> get patternTables => ppu.debugPatternTables;

  Snes() : this._(Bus(), createFieldOutput());

  Snes._(this.bus, this._video)
      : cpu = Cpu(bus),
        ppu = Ppu(video: _video.producer),
        dma = Dma(bus),
        apu = Apu() {
    bus.pad.source = padPort;
    bus.ppu = ppu;
    bus.dma = dma;
    bus.apu = apu;
    bus.syncApu = _syncApuPreExec;
    bus.inHBlank = () => _nextScanlineCycle - cpu.cycle <= _cpuCyclesInHBlank;
    ppu.beam = () {
      final inLine = cpuCyclesInScanline - (_nextScanlineCycle - cpu.cycle);
      final dot = (inLine.clamp(0, cpuCyclesInScanline - 1) * 341) ~/
          cpuCyclesInScanline;
      return dot.shl16 | _scanline;
    };
  }

  final Bus bus;
  final Cpu cpu;
  final Ppu ppu;
  final FieldOutputHandles _video;

  @override
  List<FieldOutputConfig> get fieldOutputs => [_video.config];
  final Dma dma;
  final Apu apu;

  int _apuSyncCycle = 0;

  @pragma('vm:prefer-inline')
  void _syncApuPreExec() => _syncApuTo(_apuSyncCycle);

  @pragma('vm:prefer-inline')
  void _syncApuTo(int targetCycle) {
    final delta = targetCycle - _lastApuCycle;
    if (delta > 0) {
      apu.exec(delta, cpuClock);
      _lastApuCycle = targetCycle;
    }
  }

  // Nominal NTSC master clock. The CPU currently uses fixed six-clock cycles.
  static const masterClock = 21477270;
  static const cpuClock = masterClock ~/ 6; // Fixed CPU scheduling unit; memory wait states are not modeled.

  static const scanlinesInFrame_ = 262;
  static const cpuCyclesInScanline = cpuClock ~/ 60 ~/ scanlinesInFrame_;

  // hblank covers roughly the last 67 of the 341 dots of a scanline
  static const _cpuCyclesInHBlank = cpuCyclesInScanline * 67 ~/ 341;


  @override
  int get systemClockHz => masterClock;

  @override
  int get scanlinesInFrame => scanlinesInFrame_;

  @override
  int get clocksInScanline => cpuCyclesInScanline * 6;

  @override
  List<CpuInfo> get cpuInfos => [
        CpuInfo.ofM68(0, "65816"),
        CpuInfo.ofZ80(1, "SPC700"),
        if (bus.sa1 != null) CpuInfo.ofM68(2, "SA-1"),
        if (bus.superFx != null) CpuInfo.ofM68(2, "SuperFX"),
        if (bus.cx4 != null) CpuInfo.ofZ80(2, "Cx4"),
      ];

  /// The 65816 of debugger CPU [cpuNo]: the SA-1 for 2, else the main one.
  Cpu _cpu65816(int cpuNo) => cpuNo == 2 ? bus.sa1?.cpu ?? cpu : cpu;

  int _scanline = 0;
  int _frames = 0;
  int _nextScanlineCycle = 0;
  int _lastApuCycle = 0;
  int _nextAudioFlushCycle = 0;
  bool _timerFiredThisLine = false;

  void Function(AudioBuffer) _onAudio = (_) {};

  static const _stepContinues = 0;
  static const _stepRenderedLine = 1;
  static const _stepStopped = 2;

  /// exec 1 cpu instruction, advance the scanline counter / vblank when
  /// enough cycles have passed.
  @override
  ExecResult exec(bool _) {
    final status = _advance();
    return ExecResult(
        cpu.cycle * 6, status == _stepStopped, status == _stepRenderedLine);
  }

  @override
  ExecResult runFrame(int scanlines) {
    final c = cpu;
    final b = bus;
    final hasCoproc = b.sa1 != null || b.superFx != null;
    var rendered = false;
    while (scanlines > 0) {
      _apuSyncCycle = c.cycle;
      if (!c.exec()) return ExecResult(c.cycle * 6, true, false);
      if (hasCoproc) {
        b.sa1?.run(c.cycle);
        b.superFx?.run(c.cycle);
      }
      if (!_timerFiredThisLine &&
          b.timerEnabled &&
          b.timerReached(_scanline, _nextScanlineCycle - cpuCyclesInScanline,
              c.cycle, cpuCyclesInScanline)) {
        _timerFiredThisLine = true;
      }
      if (c.cycle >= _nextScanlineCycle) {
        _syncApuTo(c.cycle);
        if (c.cycle >= _nextAudioFlushCycle) {
          _nextAudioFlushCycle += cpuCyclesInScanline * 16;
          final buf = apu.flush();
          if (buf.isNotEmpty) {
            _onAudio(AudioBuffer(Apu.dspSampleHz, 2, buf));
          }
        }
        _finishScanline();
        rendered = true;
        scanlines--;
      } else {
        rendered = false;
      }
    }
    return ExecResult(c.cycle * 6, false, rendered);
  }

  // Returns one of the _step* codes without allocating an instruction result.
  @pragma('vm:prefer-inline')
  int _advance() {
    _apuSyncCycle = cpu.cycle;
    if (!cpu.exec()) return _stepStopped;
    bus.sa1?.run(cpu.cycle);
    bus.superFx?.run(cpu.cycle);

    if (!_timerFiredThisLine &&
        bus.timerEnabled &&
        bus.timerReached(_scanline, _nextScanlineCycle - cpuCyclesInScanline,
            cpu.cycle, cpuCyclesInScanline)) {
      _timerFiredThisLine = true;
    }

    if (cpu.cycle >= _nextScanlineCycle) {
      _syncApuTo(cpu.cycle);
      if (cpu.cycle >= _nextAudioFlushCycle) {
        _nextAudioFlushCycle += cpuCyclesInScanline * 16;
        final buf = apu.flush();
        if (buf.isNotEmpty) {
          _onAudio(AudioBuffer(Apu.dspSampleHz, 2, buf));
        }
      }
      _finishScanline();
      return _stepRenderedLine;
    }

    return _stepContinues;
  }

  void _finishScanline() {
    if (_scanline == 0) dma.hdmaInit();
    ppu.renderScanline(_scanline);
    // HDMA runs in this line's hblank, so it affects the following line
    if (_scanline <= ppu.displayLines) dma.hdmaScanline();
    _scanline++;
    _timerFiredThisLine = false;
    _nextScanlineCycle += cpuCyclesInScanline;

    if (_scanline == ppu.displayLines + 1) {
      ppu.onVBlank();
      bus.enterVBlank();
    } else if (_scanline >= scanlinesInFrame_) {
      _scanline = 0;
      ppu.oddField = !ppu.oddField;
      bus.leaveVBlank();
      if (++_frames % 60 == 0) bus.spc7110?.tickSecond();
    }
  }

  /// returns screen buffer as 256x224 rgba (modes 0/1/3 + sprites render;
  /// other modes show backdrop only - see Ppu's class doc)
  @override
  ImageBuffer imageBuffer() => ppu.picture;

  @override
  void onAudio(void Function(AudioBuffer) onAudio) {
    _onAudio = onAudio;
  }

  @override
  void reset() {
    _scanline = 0;
    _nextScanlineCycle = cpuCyclesInScanline;
    _lastApuCycle = 0;
    _apuSyncCycle = 0;
    _nextAudioFlushCycle = 0;
    _timerFiredThisLine = false;
    ppu.reset();
    dma.reset();
    apu.reset();
    bus.onReset();
  }

  @override
  List<PadControl> get controls => SnesPad.controls;

  @override
  void setCdromDrive(CdromDrive drive) {}

  @override
  void setBiosFiles(List<Uint8List> files) {}

  @override
  void dispose() {}

  static const _stateVersion = 1;

  int get _stateMedia => stateMediaHash(crc.codeUnits);

  @override
  int get stateMedia => _stateMedia;

  @override
  Uint8List saveState() {
    _syncApuTo(cpu.cycle);
    final w = StateWriter('snes', _stateVersion, _stateMedia,
        frame: elapsedFrames);
    w.section('snes');
    w.ints([_scanline, _frames, _nextScanlineCycle, _lastApuCycle, _nextAudioFlushCycle]);
    w.boolean(_timerFiredThisLine);
    cpu.saveState(w);
    bus.saveState(w);
    ppu.saveState(w);
    apu.saveState(w);
    w.section('snes-chips');
    w.boolean(bus.sdd1 != null);
    w.boolean(bus.sa1 != null);
    w.boolean(bus.superFx != null);
    w.boolean(bus.dsp1 != null);
    w.boolean(bus.cx4 != null);
    w.boolean(bus.spc7110 != null);
    bus.sdd1?.saveState(w);
    bus.sa1?.saveState(w);
    bus.superFx?.saveState(w);
    bus.dsp1?.saveState(w);
    bus.cx4?.saveState(w);
    bus.spc7110?.saveState(w);
    return w.take();
  }

  /// The header and media are validated before any component is applied, and the cartridge chip set must match before the chip sections are read; a failure after that leaves a partially restored core, so reset it before running again.
  @override
  void loadState(Uint8List state) {
    final s = StateReader(state, 'snes', _stateVersion, _stateMedia);
    s.section('snes');
    final v = s.fields(5, 'snes');
    final timerFired = s.boolean();
    cpu.loadState(s);
    bus.loadState(s);
    ppu.loadState(s);
    apu.loadState(s);
    s.section('snes-chips');
    final chips = [
      s.boolean(), s.boolean(), s.boolean(), s.boolean(), s.boolean(),
      s.boolean(),
    ];
    if (chips[0] != (bus.sdd1 != null) ||
        chips[1] != (bus.sa1 != null) ||
        chips[2] != (bus.superFx != null) ||
        chips[3] != (bus.dsp1 != null) ||
        chips[4] != (bus.cx4 != null) ||
        chips[5] != (bus.spc7110 != null)) {
      throw const StateMismatch('snes cartridge chips differ');
    }
    bus.sdd1?.loadState(s);
    bus.sa1?.loadState(s);
    bus.superFx?.loadState(s);
    bus.dsp1?.loadState(s);
    bus.cx4?.loadState(s);
    bus.spc7110?.loadState(s);
    s.end();
    _scanline = v[0];
    _frames = v[1];
    _nextScanlineCycle = v[2];
    _lastApuCycle = v[3];
    _apuSyncCycle = cpu.cycle;
    _nextAudioFlushCycle = v[4];
    _timerFiredThisLine = timerFired;
  }

  @override
  void setSram(Sram sram) {
    _sram = sram;
  }

  String crc = "";
  Sram _sram = Sram();

  // loads an .sfc/.smc rom image. throws if the header looks invalid.
  @override
  void setRom(Uint8List body) {
    final file = SnesFile()..load(body);
    crc = file.crc;
    bus.setRom(file);

    if (file.hasBattery && file.sramSize > 0) {
      _sram.init(crc, bus.sram);
      bus.sramRead = _sram.read8;
      bus.sramWrite = _sram.write8;
    }

    reset();
  }

  // ---------------------------------------------------------------- debug
  @override
  String dump(
      {bool showZeroPage = false,
      bool showSpriteVram = false,
      bool showStack = false,
      bool showApu = false}) {
    return cpu.dump(showStack: showStack);
  }

  @override
  (String, int) disasm(int cpuNo, int addr) {
    final gsu = bus.superFx;
    if (cpuNo == 2 && gsu != null) {
      addr &= 0xffffff;
      final bytes = [for (var i = 0; i < 5; i++) gsu.debugRead(addr + i)];
      final (text, length) = SuperFxDisasm.disasm(bytes, addr & 0xffff);
      final code = bytes.take(length).map((b) => b.x2).join(' ');
      return (formatDisasm(addr.x6, code, text, codeWidth: 11), length);
    }
    final cx4 = bus.cx4;
    if (cpuNo == 2 && cx4 != null) {
      addr &= 0xffff;
      final op = cx4.debugWord(addr);
      return (
        formatDisasm(addr.x4, op.x4, Cx4Disasm.disasm(op), codeWidth: 4),
        1
      );
    }
    if (cpuNo != 1) return _cpu65816(cpuNo).dumpDisasm(addr);
    addr &= 0xffff;
    final bytes = [for (var i = 0; i < 3; i++) _spcPeek(addr + i)];
    final (text, length) = Spc700Disasm.disasm(bytes, addr);
    final code = bytes.take(length).map((b) => b.x2).join(' ');
    return (formatDisasm(addr.x4, code, text, codeWidth: 8), length);
  }

  /// A byte of the sound CPU's address space without the side effects of
  /// its I/O registers.
  int _spcPeek(int addr) {
    final spc = apu.spc;
    addr &= 0xffff;
    if (addr >= 0xffc0 && spc.control & 0x80 != 0) return iplRom[addr - 0xffc0];
    return spc.ram[addr];
  }

  @override
  int programCounter(int cpuNo) {
    if (cpuNo == 1) return apu.spc.pc;
    if (cpuNo == 2 && bus.superFx != null) return bus.superFx!.debugPc;
    if (cpuNo == 2 && bus.cx4 != null) return bus.cx4!.debugPc;
    final regs = _cpu65816(cpuNo).regs;
    return regs.pbr.shl16 | regs.pc;
  }

  @override
  int stackPointer(int cpuNo) =>
      cpuNo == 1 ? 0x100 | apu.spc.sp : _cpu65816(cpuNo).regs.s;

  @override
  TraceLog trace(int cpuNo) {
    final gsu = bus.superFx;
    if (cpuNo == 2 && gsu != null) {
      final pc = gsu.debugPc;
      return TraceLog(pc, cpu.cycle * 6, disasm(2, pc).$1.padRight(40),
          gsu.debugRegisters, [pc, ...gsu.r]);
    }
    final cx4 = bus.cx4;
    if (cpuNo == 2 && cx4 != null) {
      final pc = cx4.debugPc;
      return TraceLog(pc, cpu.cycle * 6, disasm(2, pc).$1.padRight(36),
          cx4.debugRegisters, [pc]);
    }
    if (cpuNo == 2) return _cpu65816(2).trace();
    if (cpuNo != 1) return cpu.trace(clock: cpu.cycle * 6);
    final spc = apu.spc;
    return TraceLog(
        spc.pc,
        spc.cycle,
        disasm(1, spc.pc).$1.padRight(36),
        'a:${spc.a.x2} x:${spc.x.x2} y:${spc.y.x2} sp:${spc.sp.x2} '
            'psw:${spc.psw.x2}',
        [spc.pc, spc.a, spc.x, spc.y, spc.sp, spc.psw]);
  }

  @override
  List<int> get vram => const [];

  @override
  int read(int cpuNo, int addr) =>
      switch (cpuNo) {
        1 => _spcPeek(addr),
        2 => bus.superFx?.debugRead(addr) ??
            bus.cx4?.ram[addr % 0xc00] ??
            _cpu65816(2).peek(addr),
        _ => bus.read(addr),
      };

  @override
  ImageBuffer renderBg() => ImageBuffer.empty();

  @override
  ImageBuffer renderVram(bool useSecondBgColor, int paletteNo) =>
      ImageBuffer.empty();

  @override
  ImageBuffer renderColorTable(int paletteNo) => ImageBuffer.empty();

  @override
  List<String> spriteInfo() => const [];
}
