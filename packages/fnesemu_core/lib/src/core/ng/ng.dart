import 'dart:typed_data';

import '../../components/m68k/cpu.dart';
import '../../components/m68k/disasm.dart';
import '../../components/z80/z80.dart';
import '../../components/z80/z80_disasm.dart';
import '../../core.dart';
import '../../pad_button.dart';
import '../../sram.dart';
import '../../types.dart';
import '../../util/debug.dart';
import '../../util/disasm.dart';
import '../../util/int.dart';
import '../../util/state.dart';
import 'bus_m68.dart';
import 'bus_z80.dart';
import 'lspc.dart';
import 'pad.dart';
import 'rom.dart';
import 'rtc.dart';
import 'ym2610.dart';

final _log = DebugLog('ng');

/// Cartridge core for unencrypted cartridges (`.neo`).
///
/// Clock domains (derived from the 24 MHz master clock):
///   - 68000 main CPU: 12 MHz (`systemClockHz`)
///   - Z80 sound CPU:   4 MHz (1/3 of M68K)
///   - YM2610 OPNB:     8 MHz (2/3 of M68K)
///   - LSPC2 pixel:     6 MHz (1/2 of M68K, 384x264 frame -> ~59.19 Hz)
class Ng extends Core {
  static const stateVersion = 1;
  static const masterClockHz = 24000000;
  static const m68ClockHz = masterClockHz ~/ 2; // 12 MHz
  static const z80ClockHz = masterClockHz ~/ 6; // 4 MHz
  static const ymClockHz = masterClockHz ~/ 3; // 8 MHz
  static const _watchdogLines = 8 * Lspc.totalScanlines;

  final bool arcadeMode;

  final pad = NgPad();
  final lspc = Lspc();
  final ym2610 = Ym2610();
  final rtc = Upd4990a();
  late final NgZ80Bus busZ80;
  late final NgM68Bus busM68;
  late final M68 cpuM68;
  late final Z80 cpuZ80;

  NgRom? _rom;
  NgBios? _bios;
  Sram? _sram;
  void Function(AudioBuffer) _onAudio = (_) {};

  int _clocks = 0;
  int _nextScanClock = Lspc.m68kClocksPerLine;
  int _lastSubClock = 0;
  int _ymRem = 0; // remainder numerator for M68K * 2 / 3

  // Execution flags matching the pattern in other dual-CPU cores.
  static const _fExecuted0 = 0x01;
  static const _fExecuted1 = 0x02;
  static const _fStopped = 0x04;
  static const _fScanline = 0x08;

  Ng({this.arcadeMode = true}) {
    pad.source = padPort;
    busZ80 = NgZ80Bus();
    busM68 = NgM68Bus(
      pad: pad,
      lspc: lspc,
      z80Bus: busZ80,
      rtc: rtc,
      arcadeMode: arcadeMode,
    );
    cpuM68 = M68(busM68);
    cpuZ80 = Z80(busZ80);

    busZ80.cpu = cpuZ80;
    busZ80.ym2610 = ym2610;

    lspc.onIrq = cpuM68.interrupt;
    lspc.onClearIrq = cpuM68.clearInterrupt;

    ym2610.onIrq = (asserted) {
      if (asserted) {
        cpuZ80.assertInt();
      } else {
        cpuZ80.deassertInt();
      }
    };
  }

  @override
  int get systemClockHz => m68ClockHz;

  @override
  int get scanlinesInFrame => Lspc.totalScanlines;

  @override
  int get clocksInScanline => Lspc.m68kClocksPerLine;

  @override
  List<PadControl> get controls => NgPad.controls;

  @override
  List<CpuInfo> get cpuInfos => [
        CpuInfo.ofM68(0, '68000'),
        CpuInfo.ofZ80(1, 'Z80'),
      ];

  @override
  int get stateMedia => _rom?.mediaHash ?? 0;

  @override
  void onAudio(void Function(AudioBuffer) onAudio) {
    _onAudio = onAudio;
  }

  @override
  void setSram(Sram sram) {
    _sram = sram;
    _loadPersistentRam();
  }

  void _loadPersistentRam() {
    final sram = _sram;
    if (sram == null || !arcadeMode) return;
    if (sram.data.isEmpty) {
      sram.init('ng', Uint8List(busM68.backupRam.length));
      return;
    }
    final len = sram.data.length < busM68.backupRam.length
        ? sram.data.length
        : busM68.backupRam.length;
    for (var i = 0; i < len; i++) {
      busM68.backupRam[i] = sram.read8(i);
    }
  }

  void _savePersistentRam() {
    final sram = _sram;
    if (sram == null || !arcadeMode) return;
    if (sram.data.isEmpty) {
      sram.init('ng', Uint8List.fromList(busM68.backupRam));
      return;
    }
    final len = busM68.backupRam.length < sram.data.length
        ? busM68.backupRam.length
        : sram.data.length;
    for (var i = 0; i < len; i++) {
      sram.write8(i, busM68.backupRam[i]);
    }
  }

  @override
  void setBiosFiles(List<Uint8List> files) {
    if (files.isEmpty) {
      _bios = null;
      busM68.biosRom = Uint8List(0);
      lspc.boardFixRom = null;
      lspc.setLoRom(null);
      busZ80.boardSm1Rom = null;
      return;
    }
    final bios = NgBios.fromFiles(files);
    _bios = bios;
    busM68.biosRom = bios.mainBios;
    lspc.boardFixRom = bios.sfix;
    lspc.setLoRom(bios.loRom);
    busZ80.boardSm1Rom = bios.sm1;
  }

  /// Installs a parsed [NgBios] directly (useful when filenames are known).
  void setBios(NgBios bios) {
    _bios = bios;
    busM68.biosRom = bios.mainBios;
    lspc.boardFixRom = bios.sfix;
    lspc.setLoRom(bios.loRom);
    busZ80.boardSm1Rom = bios.sm1;
  }

  @override
  void setRom(Uint8List body) {
    final rom = NgRom.fromNeo(body);
    _rom = rom;
    busM68.pRom = rom.pRom;
    lspc.cRom = rom.cRom;
    lspc.sRom = rom.sRom;
    busZ80.cartMRom = rom.mRom;
    ym2610.v1Rom = rom.v1Rom;
    ym2610.v2Rom = rom.v2Rom;
    _loadPersistentRam();
    reset();
  }

  @override
  void reset() {
    rtc.reset();
    _resetHardware();
    _clocks = 0;
    _nextScanClock = Lspc.m68kClocksPerLine;
    _lastSubClock = 0;
  }

  void _resetHardware() {
    lspc.reset();
    ym2610.reset();
    busZ80.reset();
    busM68.reset();

    // When booting without an external BIOS ROM, map cartridge vectors and
    // ROMs directly so standalone/homebrew images and unit tests boot cleanly.
    if (_bios == null) {
      busM68.useBiosVectors = false;
      lspc.useBoardFix = false;
      busZ80.useBoardRom = false;
    }

    cpuM68.reset();
    cpuZ80.reset();
    _ymRem = 0;
  }

  @override
  ImageBuffer imageBuffer() => lspc.imageBuffer();

  @override
  ExecResult exec(bool step) => _result(_step(step));

  @override
  ExecResult runFrame(int scanlines) {
    var flags = 0;
    var lines = 0;
    while (lines < scanlines) {
      flags = _step(false);
      if ((flags & _fStopped) != 0) break;
      if ((flags & _fScanline) != 0) lines++;
    }
    return _result(flags);
  }

  ExecResult _result(int flags) {
    final result = ExecResult(
      _clocks,
      (flags & _fStopped) != 0,
      (flags & _fScanline) != 0,
    );
    result.executed0 = (flags & _fExecuted0) != 0;
    result.executed1 = (flags & _fExecuted1) != 0;
    return result;
  }

  int _step(bool step) {
    var flags = 0;
    final target = _clocks;

    // 68000 runs at 12 MHz (1:1 with _clocks).
    while (target >= cpuM68.clocks) {
      if (!cpuM68.exec()) {
        _log.warnc(() => 'm68000 unimplemented instruction at ${cpuM68.pc}');
        flags |= _fStopped;
        break;
      }
      flags |= _fExecuted0;
      if (step) break;
    }

    // Z80 runs at 4 MHz (1:3 relative to M68K clocks).
    while (target >= cpuZ80.cycles * 3) {
      if (!cpuZ80.exec()) {
        _log.warnc(() => 'z80 unimplemented instruction at ${cpuZ80.r.pc}');
        flags |= _fStopped;
        break;
      }
      flags |= _fExecuted1;
      if (step) break;
    }

    // Advance LSPC raster timer, RTC pulse, and YM2610 in lockstep.
    final deltaM68 = target - _lastSubClock;
    if (deltaM68 > 0) {
      _lastSubClock = target;
      lspc.advanceTimer(deltaM68);
      rtc.advance(deltaM68);
      final ymNum = deltaM68 * 2 + _ymRem;
      final ymCycles = ymNum ~/ 3;
      _ymRem = ymNum % 3;
      if (ymCycles > 0) {
        ym2610.advance(ymCycles);
      }
    }

    if (target >= _nextScanClock) {
      _nextScanClock += Lspc.m68kClocksPerLine;
      final frameDone = lspc.renderLine();
      if (frameDone) {
        _flushAudio();
        _savePersistentRam();
      }
      if (arcadeMode && ++busM68.watchdog == _watchdogLines) {
        _flushAudio();
        final line = lspc.scanline;
        _resetHardware();
        // Keep the caller's scanline and clock timeline through a reset.
        lspc.scanline = line;
        cpuM68.clocks = target + 12;
        cpuZ80.cycles = (target + 12) ~/ 3;
      }
      flags |= _fScanline;
    }

    _clocks = target + 12;
    return flags;
  }

  void _flushAudio() {
    final samples = ym2610.takeSamples();
    if (samples.isEmpty) return;
    _onAudio(AudioBuffer(Ym2610.sampleHz, 2, samples));
  }

  // ---- Save states ----

  @override
  Uint8List saveState() {
    final w =
        StateWriter('ng', stateVersion, stateMedia, frame: elapsedFrames);
    cpuM68.saveState(w);
    cpuZ80.saveState(w);
    busM68.saveState(w);
    busZ80.saveState(w);
    lspc.saveState(w);
    ym2610.saveState(w);
    rtc.saveState(w);
    w.section('ng.timing');
    w.int64(_clocks);
    w.int64(_nextScanClock);
    w.int64(_lastSubClock);
    w.int32(_ymRem);
    return w.take();
  }

  @override
  void loadState(Uint8List state) {
    final s = StateReader(state, 'ng', stateVersion, stateMedia);
    cpuM68.loadState(s);
    cpuZ80.loadState(s);
    busM68.loadState(s);
    busZ80.loadState(s);
    lspc.loadState(s);
    ym2610.loadState(s);
    rtc.loadState(s);
    s.section('ng.timing');
    _clocks = s.int64();
    _nextScanClock = s.int64();
    _lastSubClock = s.int64();
    _ymRem = s.int32();
    elapsedFrames = s.frame;
  }

  // ---- Debugger hooks ----

  @override
  int programCounter(int cpuNo) => cpuNo == 1 ? cpuZ80.r.pc : cpuM68.pc;

  @override
  int stackPointer(int cpuNo) => cpuNo == 1 ? cpuZ80.r.sp : cpuM68.a[7];

  @override
  int read(int cpuNo, int addr) =>
      cpuNo == 1 ? busZ80.read(addr) : busM68.read8(addr);

  @override
  String dump(
          {bool showZeroPage = false,
          bool showSpriteVram = false,
          bool showStack = false,
          bool showApu = false}) =>
      '${cpuM68.dump()}\n${cpuZ80.dump()}';

  @override
  (String, int) disasm(int cpuNo, int addr) {
    if (cpuNo == 1) {
      final data = List.generate(4, (i) => busZ80.read((addr + i).mask16),
          growable: false);
      try {
        final (inst, next) = Z80Disasm.disasm(data, addr);
        final dataHex = data.take(next).map((v) => v.x2).join(' ');
        return (formatDisasm(addr.x4, dataHex, inst, codeWidth: 11), next);
      } catch (e) {
        return (formatDisasm(addr.x4, data.first.x2, '[$e]', codeWidth: 11), 1);
      }
    }
    final data = List.generate(6, (i) => busM68.read16((addr + i * 2).mask24),
        growable: false);
    try {
      final (inst, next) = Disasm().disasm(data, addr);
      final dataHex = data.take(next).map((v) => v.x4).join(' ');
      return (formatDisasm(addr.x6, dataHex, inst, codeWidth: 29), next * 2);
    } catch (e) {
      return (formatDisasm(addr.x6, data.first.x4, '[$e]', codeWidth: 29), 2);
    }
  }
}
