import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../cdrom_drive.dart';
import '../../components/m68k/cpu.dart';
import '../../components/m68k/disasm.dart';
import '../../components/sn76489/sn76489.dart';
import '../../components/z80/z80.dart';
import '../../components/z80/z80_disasm.dart';
import '../../core.dart';
import '../../field_output.dart' show FieldOutputConfig, createFieldOutput;
import '../../pad_button.dart';
import '../../sram.dart';
import '../../trace_flow.dart';
import '../../types.dart';
import '../../util/debug.dart';
import '../../util/disasm.dart';
import '../../util/double.dart';
import '../../util/int.dart';
import '../../util/jit_adapter.dart';
import '../../util/state.dart';
import '../../video_debug.dart';
import '32x/bus_m68.dart';
import '32x/md_32x.dart';
import '32x/sh2/sh2.dart';
import '32x/video.dart';
import 'bus_m68.dart';
import 'bus_z80.dart';
import 'cd/md_cdrom.dart';
import 'vdp.dart';
import 'vdp_debug.dart';
import 'vdp_renderer.dart';
import 'ym2612.dart';

final _log = DebugLog('md');

// signature bytes, as character codes
const mdBootSignature = '\x53\x45\x47\x41\x20\x42\x4f\x4f\x54';

class Md extends Core {
  @override
  bool get hasPatternTables => true;

  @override
  List<DebugVideoLayer> get videoLayers => [
        ...vdp.debugVideoLayers,
        if (expansion != null)
          DebugVideoLayer('32X Framebuffer', (_) {
            final source = expansion!.video, copy = ExpansionVideo();
            copy.frames[0].setAll(0, source.frames[0]);
            copy.frames[1].setAll(0, source.frames[1]);
            copy.palette.setAll(0, source.palette);
            copy.mode = source.mode;
            copy.shift = source.shift;
            copy.displayBank = source.displayBank;
            final blank = Uint32List(320 * 224),
                transparent = Uint8List(320 * 224);
            for (var y = 0; y < 224; y++) {
              copy.renderLine(y, blank, transparent, 320);
            }
            return DebugRaster(ImageBuffer(320, 224, copy.output));
          }, kind: DebugLayerKind.framebuffer),
      ];
  @override
  List<DebugPatternTable> get patternTables => vdp.debugPatternTables;

  MdCdrom? get cdrom => busM68.cdrom;
  final bool cdBoot;
  final bool expansionBoot;
  final bool sh2Jit;
  final int sh2SliceClocks;
  @override
  Iterable<JitDiagnostics> get jitDiagnostics sync* {
    for (final cpu in expansion?.cpus ?? const []) {
      if (cpu.jit != null) yield cpu.jit!.diagnostics;
    }
  }

  @override
  bool get jitEnabled =>
      expansion?.cpus.any((cpu) => cpu.jit?.native == true) ?? false;
  @override
  bool get jitSuspended =>
      expansion?.cpus.any((cpu) => cpu.jit?.suspended ?? false) ?? false;
  @override
  set jitSuspended(bool value) {
    for (final cpu in expansion?.cpus ?? const []) {
      cpu.jit?.suspended = value;
    }
  }

  @override
  int get cpuClocks =>
      expansion?.cpus.fold<int>(0, (sum, cpu) => sum + cpu.clocks) ?? 0;
  @override
  int get jitClocks =>
      expansion?.cpus
          .fold<int>(0, (sum, cpu) => sum + (cpu.jit?.compiledClocks ?? 0)) ??
      0;

  Md32x? get expansion =>
      busM68 is Md32xBus ? (busM68 as Md32xBus).adapter : null;
  int get _shCpuBase => cdrom == null ? 2 : 3;
  bool _isShCpu(int no) =>
      expansion != null && no >= _shCpuBase && no < _shCpuBase + 2;
  Sh2 _shCpu(int no) => expansion!.cpus[no - _shCpuBase];

  void setExpansionBootRoms(
      {required Uint8List main,
      required Uint8List master,
      required Uint8List slave}) {
    _attach32x();
    expansion!.setBootRoms(main: main, master: master, slave: slave);
  }

  CdromDrive? _disc;
  Sram? _sram;

  late final M68 cpuM68;
  late final Z80 cpuZ80;

  late final BusZ80 busZ80;
  late BusM68 busM68;

  final _video = createFieldOutput(fill: 0);
  late final vdp = Vdp(video: _video.producer);

  @override
  List<FieldOutputConfig> get fieldOutputs => [_video.config];
  final psg = Sn76489();
  final fm = Ym2612();

  static const masterClockNtscHz = 53693175;
  static const masterClockPalHz = 53203424;
  static const masterClockHz = masterClockNtscHz;

  static const m68ClockHz = masterClockHz ~/ 7;
  static const z80ClockHz = masterClockHz ~/ 15;

  static const _regionDomestic = 0x00;
  static const _regionOversea = 0x80;
  static const _regionOverseaPal = 0xc0;


  @override
  int get systemClockHz => m68ClockHz;

  @override
  int get scanlinesInFrame => Vdp.height + Vdp.retrace;

  @override
  int get clocksInScanline => m68ClockHz ~/ 59.97 ~/ scanlinesInFrame;

  @override
  get cpuInfos => [
        CpuInfo.ofM68(0, "68000"),
        CpuInfo.ofZ80(1, "Z80"),
        if (cdrom != null) CpuInfo.ofM68(2, "MD CD-ROM 68000"),
        if (expansion != null) CpuInfo(_shCpuBase, "SH-2 master", 32),
        if (expansion != null) CpuInfo(_shCpuBase + 1, "SH-2 slave", 32),
      ];

  Md(
      {this.cdBoot = false,
      this.expansionBoot = false,
      this.sh2Jit = const bool.fromEnvironment('SH2_JIT_32X',
          defaultValue: defaultCoreJit),
      this.sh2SliceClocks = 64}) {
    if (sh2SliceClocks <= 0) {
      throw RangeError.value(sh2SliceClocks, 'sh2SliceClocks');
    }
    busM68 = BusM68();
    busM68.pad.source = padPort;
    if (expansionBoot) {
      busM68 =
          Md32xBus(Md32x(jit: sh2Jit, sliceClocks: sh2SliceClocks), busM68);
    }
    busZ80 = BusZ80();

    cpuM68 = M68(busM68);
    cpuZ80 = Z80(busZ80);

    busM68.cpu = cpuM68;
    busM68.busZ80 = busZ80;
    busM68.vdp = vdp;
    busM68.psg = psg;
    busM68.fm = fm;

    vdp.bus = busM68;
    vdp.busZ80 = busZ80;

    busZ80.cpu = cpuZ80;
    busZ80.busM68 = busM68;
    busZ80.psg = psg;
    busZ80.ym2612 = fm;
  }

  void _attach32x() {
    if (expansion != null) return;
    final adapter = Md32x(jit: sh2Jit, sliceClocks: sh2SliceClocks)
      ..setRom(busM68.rom.rom);
    _replaceMainBus(Md32xBus(adapter, busM68));
  }

  void _replaceMainBus(BusM68 next) {
    next.region = busM68.region;
    next.cdrom = busM68.cdrom;
    next.cpu = cpuM68;
    next.busZ80 = busZ80;
    next.vdp = vdp;
    next.psg = psg;
    next.fm = fm;
    busM68 = next;
    cpuM68.bus = next;
    vdp.bus = next;
    busZ80.busM68 = next;
  }

  int _clocks = 0;
  int _nextScanClock = 0;

  bool _waitHBlank = false;

  // flags returned by _step
  static const _fExecuted0 = 0x01;
  static const _fExecuted1 = 0x02;
  static const _fExecuted2 = 0x04;
  static const _fStopped = 0x08;
  static const _fScanline = 0x10;
  static const _fMaster = 0x20;
  static const _fSlave = 0x40;

  ExecResult _result(int flags) {
    final result =
        ExecResult(_clocks, flags & _fStopped != 0, flags & _fScanline != 0);
    result.executed0 = flags & _fExecuted0 != 0;
    result.executed1 = flags & _fExecuted1 != 0;
    if (cdrom != null) result.executed2 = flags & _fExecuted2 != 0;
    if (expansion != null) {
      result.setExecuted(_shCpuBase, flags & _fMaster != 0);
      result.setExecuted(_shCpuBase + 1, flags & _fSlave != 0);
    }
    return result;
  }

  /// exec 1 cpu instruction and render VDO / FM-PSG if enough cycles passed
  /// returns current CPU cycle and bool - false when unimplemented instruction is found
  @override
  ExecResult exec(bool step) => _result(_step(step));

  /// runs until [scanlines] scanlines are rendered, the same as exec(false)
  /// called until it renders [scanlines] scanlines
  @override
  ExecResult runFrame(int scanlines) {
    int flags = 0;
    int lines = 0;
    while (lines < scanlines) {
      flags = _step(false);
      if (flags & _fStopped != 0) break;
      if (flags & _fScanline != 0) lines++;
    }
    return _result(flags);
  }

  // m68 clock at which the z80 runs its next instruction, cached for the
  // z80 cycles it was calculated for
  int _z80DueCycles = -1;
  double _z80DueClock = 0;

  @pragma('vm:prefer-inline')
  double _z80Due(int cycles) {
    if (cycles != _z80DueCycles) {
      _z80DueCycles = cycles;
      _z80DueClock = m68ClockHz * cycles / z80ClockHz;
    }
    return _z80DueClock;
  }

  int _step(bool step) {
    int flags = 0;
    final m68 = cpuM68;
    final clocks = _clocks;

    while (clocks >= m68.clocks) {
      if (!m68.exec()) {
        _log.warnc(() => "m68000 unimplemented instruction at ${m68.pc.x6}");
        flags |= _fStopped;
        break;
      }

      flags |= _fExecuted0;

      if (step) {
        break;
      }
    }

    final z80 = cpuZ80;
    while (clocks >= _z80Due(z80.cycles)) {
      if (!z80.exec()) {
        _log.warnc(() => "z80 unimplemented instruction at ${z80.r.pc.x4}");
        flags |= _fStopped;
        break;
      }

      flags |= _fExecuted1;

      if (step) {
        break;
      }
    }

    final cd = cdrom;
    if (cd != null) {
      final before = cd.cpu.clocks;
      if (!cd.advance(clocks, m68ClockHz, step: step)) {
        flags |= _fStopped;
      }
      if (cd.running && cd.cpu.clocks != before) flags |= _fExecuted2;
    }

    final adapter = expansion;
    if (adapter != null) {
      final (ok, master, slave) =
          adapter.advance(clocks, m68ClockHz, step: step);
      if (master) flags |= _fMaster;
      if (slave) flags |= _fSlave;
      if (!ok) {
        flags |= _fStopped;
      }
    }

    if (clocks >= _nextScanClock) {
      // video rendering
      _nextScanClock += clocksInScanline;
      vdp.trackOpacity = adapter?.enabled == true && adapter?.released == true;
      vdp.renderLine();
      adapter?.beginLine((vdp.vCounter - 2));
      if (vdp.trackOpacity) {
        adapter!.video
            .renderLine((vdp.vCounter - 2), vdp.linearBuffer, vdp.opaque, vdp.width);
      }

      // raise h/v interrupts right after the line is rendered, so that the
      // handler has a whole line to update the vdp before the next line is
      // drawn (e.g. per-line vscroll changes by h-int)
      vdp.finishLine();
      _waitHBlank = true;
      flags |= _fScanline;

      // audio rendering
      _renderAudio();
    }

    if (_waitHBlank && clocks >= _nextScanClock - 36) {
      vdp.startHBlank();
      if (vdp.trackOpacity) adapter!.video.hblank = true;
      _waitHBlank = false;
    }

    _clocks = clocks + 12;

    return flags;
  }

  final _fmBuffer = Float32List(250 * 2); // about 5ms: stereo 50kHz * 2ch
  final _psgBuffer = Float32List(250 * 5); // about 5ms + headroom
  int _fmBufferIndex = 0;
  int _psgBufferIndex = 0;

  void _renderAudio() {
    // calculate how many samples to render
    final fmSamples = _clocks * fm.sampleHz ~/ m68ClockHz - fm.elapsedSamples;
    final psgSamples =
        _clocks * psg.sampleHz ~/ m68ClockHz - psg.elapsedSamples;

    // when buffer is full, push current buffer to audio callback
    if (_fmBufferIndex + fmSamples * 2 >= _fmBuffer.length) {
      final out = Float32List(_fmBufferIndex);

      // mix resampled psgBuffer + fmBuffer
      for (int i = 0; i < _fmBufferIndex; i += 2) {
        final psgIndex = i.shr1 * psg.sampleHz ~/ fm.sampleHz;
        final psgVal = _psgBuffer[psgIndex.clip(0, _psgBufferIndex - 1)] / 4;

        final mixL = psgVal + _fmBuffer[i + 0] * 2;
        final mixR = psgVal + _fmBuffer[i + 1] * 2;
        out[i + 0] = mixL.clip(-1, 1);
        out[i + 1] = mixR.clip(-1, 1);
      }

      _onAudio(AudioBuffer(fm.sampleHz, 2, out));

      _fmBufferIndex = 0;
      _psgBufferIndex = 0;
    }

    // add rendered audio to buffer
    psg.renderTo(_psgBuffer, _psgBufferIndex, psgSamples);
    _psgBufferIndex += psgSamples;
    final rendered = fm.render(fmSamples);
    final adapter = expansion;
    final cd = cdrom;
    final outputHz = fm.sampleHz;
    if (adapter == null || !adapter.enabled || !adapter.released) {
      for (int i = 0; i < rendered.length; i += 2) {
        var left = 0.0, right = 0.0;
        if (cd != null) {
          cd.sample(outputHz);
          left = cd.sampleLeft;
          right = cd.sampleRight;
        }
        _fmBuffer[_fmBufferIndex++] = rendered[i] + left / 2;
        _fmBuffer[_fmBufferIndex++] = rendered[i + 1] + right / 2;
      }
      return;
    }
    final pwm = adapter.pwm;
    for (int i = 0; i < rendered.length; i += 2) {
      var left = 0.0, right = 0.0;
      if (cd != null) {
        cd.sample(outputHz);
        left = cd.sampleLeft;
        right = cd.sampleRight;
      }
      pwm.sample();
      _fmBuffer[_fmBufferIndex++] = rendered[i] + (left + pwm.sampleLeft) / 2;
      _fmBuffer[_fmBufferIndex++] =
          rendered[i + 1] + (right + pwm.sampleRight) / 2;
    }
  }

  /// returns screen buffer as hSize x vSize argb
  @override
  ImageBuffer imageBuffer() {
    if (expansion?.enabled == true && expansion?.released == true) {
      // the composite of the expansion is shown by reference, as the
      // progressive picture of an output of its own; the picture of the VDP
      // stays what the state of the VDP holds
      final output = expansion!.video.output;
      if (!identical(_compositeSource, output)) {
        _compositeSource = output;
        _composite.producer.publishPicture(ImageBuffer(320, 224, output));
      }
      return _composite.producer.picture!;
    }
    return vdp.imageBuffer;
  }

  final _composite = createFieldOutput();
  Uint32List? _compositeSource;

  // call this after rendering audio
  void Function(AudioBuffer) _onAudio = (_) {};

  // set audio callback. used by CoreController
  @override
  void onAudio(void Function(AudioBuffer) onAudio) {
    _onAudio = onAudio;
  }

  /// md cdrom: the cdrom bios. 32x: the boot roms of the 68000, the master
  /// and the slave sh-2, told apart by their sizes
  @override
  void setBiosFiles(List<Uint8List> files) {
    if (files.isEmpty) {
      return;
    }

    if (cdBoot) {
      setRom(files.first);
    } else if (expansionBoot) {
      if (files.length != 3) {
        throw ArgumentError("32x requires 3 boot roms: ${files.length} given");
      }
      final sorted = [...files]..sort((a, b) => a.length - b.length);
      setExpansionBootRoms(
          main: sorted[0], slave: sorted[1], master: sorted[2]);
    }
  }

  @override
  void setCdromDrive(CdromDrive drive) {
    _disc = drive;
    cdrom?.setDisc(drive);
  }

  @override
  void dispose() => expansion?.dispose();

  @override
  void setSram(Sram sram) {
    _sram = sram;
    cdrom?.setSram(sram);
  }

  // version 4: the 32X on-chip SH-2 state moved to the shared list-based layout
  static const _stateVersion = 4;

  String get _stateCore =>
      cdrom != null ? 'mdcd' : (expansion == null ? 'md' : '32x');

  int get _stateMedia {
    final cd = cdrom;
    if (cd != null) {
      // the BIOS and the table of contents of the disc
      final toc = cd.drive.disc.status.toc;
      var hash = stateMediaHash(cd.bios);
      hash = stateMediaHashAll(hash, [toc.totalSectors, toc.tracks.length]);
      for (final track in toc.tracks) {
        hash = stateMediaHashAll(hash, [
          track.number, track.isAudio ? 1 : 0, track.startLba, track.sectors
        ]);
      }
      return hash;
    }
    final w = StateWriter('md-media', 1, stateMediaHash(busM68.rom.rom));
    final adapter = expansion;
    w.boolean(adapter != null);
    if (adapter != null) {
      w.bytes(adapter.mainBoot);
      w.bytes(adapter.masterBoot);
      w.bytes(adapter.slaveBoot);
      w.boolean(adapter.biosLoaded);
      w.int64(sh2SliceClocks);
    }
    return stateMediaHash(w.take());
  }

  @override
  int get stateMedia => _stateMedia;

  @override
  Uint8List saveState() {
    final w = StateWriter(_stateCore, _stateVersion, _stateMedia,
        frame: elapsedFrames);
    w.section('md');
    w.ints([
      _clocks,
      _nextScanClock,
      _fmBufferIndex,
      _psgBufferIndex,
      _z80DueCycles
    ]);
    w.boolean(_waitHBlank);
    w.float64(_z80DueClock);
    w.floats(_fmBuffer);
    w.floats(_psgBuffer);
    busM68.saveState(w);
    busZ80.saveState(w);
    cpuM68.saveState(w);
    cpuZ80.saveState(w);
    vdp.saveState(w);
    fm.saveState(w);
    psg.saveState(w);
    expansion?.saveState(w);
    cdrom?.saveState(w);
    return w.take();
  }

  /// A failure after header validation leaves a partially restored core;
  /// reset it before running again.
  @override
  void loadState(Uint8List state) {
    final s = StateReader(state, _stateCore, _stateVersion, _stateMedia);
    s.section('md');
    final clocks = List<int>.filled(5, 0);
    s.intsInto(clocks);
    _clocks = clocks[0];
    _nextScanClock = clocks[1];
    _fmBufferIndex = clocks[2];
    _psgBufferIndex = clocks[3];
    _z80DueCycles = clocks[4];
    _waitHBlank = s.boolean();
    _z80DueClock = s.float64();
    void floatsInto(Float32List target) {
      final values = s.floats();
      if (values.length != target.length) {
        throw const StateMismatch('different MD audio buffer length');
      }
      target.setAll(0, values);
    }

    floatsInto(_fmBuffer);
    floatsInto(_psgBuffer);
    busM68.loadState(s);
    busZ80.loadState(s);
    cpuM68.loadState(s);
    cpuZ80.loadState(s);
    vdp.loadState(s);
    fm.loadState(s);
    psg.loadState(s);
    expansion?.loadState(s);
    cdrom?.loadState(s);
    s.end();
  }

  /// handles reset button events
  @override
  void reset() {
    cdrom?.reset();
    expansion?.reset();
    busM68.onReset();
    busZ80.onReset();
    _clocks = 0;
    _nextScanClock = 0;
    _waitHBlank = false;
    _fmBufferIndex = _psgBufferIndex = 0;
  }

  @override
  List<PadControl> get controls => busM68.pad.controls;

  // ROM CRC
  String crc = "";

  // loads an .gen format rom file.
  @override
  void setRom(Uint8List body) {
    if (cdBoot ||
        (body.length == 0x20000 &&
            String.fromCharCodes(body.sublist(0x100, 0x180))
                .contains(mdBootSignature))) {
      final cd = MdCdrom(body);
      busM68.cdrom = cd;
      if (_disc != null) cd.setDisc(_disc!);
      if (_sram != null) cd.setSram(_sram!);
    } else {
      busM68.cdrom = null;
      busM68.rom.load(body);
      final isExpansion = body.length >= 0x110 &&
          String.fromCharCodes(body.sublist(0x100, 0x110)).contains('32X');
      if (expansionBoot || isExpansion) {
        _attach32x();
        expansion!.setRom(body);
      } else {
        if (expansion != null) {
          _replaceMainBus(
              BusM68(ram: busM68.ram, pad: busM68.pad, rom: busM68.rom));
        }
      }
    }

    // check ROM region
    final r0 = String.fromCharCode(body[0x1f0]);
    final r1 = String.fromCharCode(body[0x1f1]);
    final r2 = String.fromCharCode(body[0x1f2]);

    final newStyleIndex = "0123456789ABCD F".indexOf(r0);
    if (newStyleIndex != -1) {
      if (newStyleIndex.bit0) {
        busM68.region = _regionDomestic;
      } else if (newStyleIndex.bit2) {
        busM68.region = _regionOversea;
      } else if (newStyleIndex.bit3) {
        busM68.region = _regionOverseaPal;
      } else {
        busM68.region = _regionOversea;
      }
    } else if ("$r0$r1$r2".contains("J")) {
      busM68.region = _regionDomestic;
    } else if ("$r0$r1$r2".contains("U")) {
      busM68.region = _regionOversea;
    } else if ("$r0$r1$r2".contains("E")) {
      busM68.region = _regionOverseaPal;
    } else {
      // an unknown or blank region field: run as an overseas NTSC machine
      busM68.region = _regionOversea;
    }

    reset();
  }

  /// debug: returns the emulator's internal status report
  @override
  String dump(
      {bool showZeroPage = false,
      bool showSpriteVram = false,
      bool showStack = false,
      bool showApu = false}) {
    final regM68 = "${cpuM68.dump()} cl:${cpuM68.clocks.format3}";
    final (asmM68, _) = disasmM68(cpuM68.pc);
    final stackM68 =
        List.generate(16, (i) => busM68.ram[0xfff0 + i].x2, growable: false)
            .join(" ");

    final (asmZ80, _) = disasmZ80(cpuZ80.r.pc);
    final regZ80 = "${cpuZ80.dump()} cl:${cpuZ80.cycles.format3}";
    final bus =
        "bus: region:${busM68.region.x2} z80bank:${busZ80.bank.x6} clc:$_clocks";

    final vdpRegs = vdp.dump();

    final ym2612Stat = fm.dump();
    final psgStat = psg.dump();

    final cdStat = cdrom == null
        ? ""
        : "\n\nMD CD-ROM: ${cdrom!.cpu.dump()}\nCDD status:${cdrom!.drive.status.x2} lba:${cdrom!.drive.lba} running:${cdrom!.running}";

    return "$asmM68\n$regM68 v:${vdp.vCounter}\n$stackM68\n\n$asmZ80\n$regZ80\n\n$bus\n$vdpRegs\n$ym2612Stat\n$psgStat$cdStat${expansion == null ? "" : "\nMD 32x: ${expansion!.stoppedReason ?? 'running'}\n${expansion!.cpus[0].dump()}\n${expansion!.cpus[1].dump()}"}";
  }

  (String, int) disasmZ80(int addr) {
    final data = List.generate(4, (i) => busZ80.read((addr + i).mask16),
        growable: false);
    try {
      final (inst, next) = Z80Disasm.disasm(data, addr);

      final dataHex = data.take(next).map((value) => value.x2).join(' ');
      return (formatDisasm(addr.x4, dataHex, inst, codeWidth: 11), next);
    } catch (e) {
      return (formatDisasm(addr.x4, data.first.x2, '[$e]', codeWidth: 11), 1);
    }
  }

  (String, int) disasmM68(int addr, {bool subCpu = false}) {
    final bus = subCpu ? cdrom!.bus : busM68;
    final data = List.generate(6, (i) => bus.read16((addr + i * 2).mask24),
        growable: false);
    try {
      final (inst, next) = Disasm().disasm(data, addr);
      return (
        formatDisasm(addr.x6, data.take(next).map((v) => v.x4).join(' '), inst,
            codeWidth: 29),
        next * 2
      );
    } catch (e) {
      return (formatDisasm(addr.x6, data.first.x4, '[$e]', codeWidth: 29), 2);
    }
  }

  // debug: returns dis-assembled instruction in [String nmemonic, int nextAddr]
  @override
  (String, int) disasm(int cpuNo, int addr) {
    if (_isShCpu(cpuNo)) {
      final op = _shCpu(cpuNo).bus.read16(addr);
      return (
        formatDisasm(addr.x8, op.x4, Sh2.disasm(op, addr), codeWidth: 4),
        2
      );
    }
    return cpuNo == 0
        ? disasmM68(addr)
        : cpuNo == 2
            ? disasmM68(addr, subCpu: true)
            : disasmZ80(addr);
  }

  // debug: returns PC register
  @override
  int programCounter(int cpuNo) => _isShCpu(cpuNo)
      ? _shCpu(cpuNo).pc
      : cpuNo == 0
          ? cpuM68.pc
          : cpuNo == 2
              ? cdrom!.cpu.pc
              : cpuZ80.r.pc;

  // debug: returns SP register
  @override
  int stackPointer(int cpuNo) => _isShCpu(cpuNo)
      ? _shCpu(cpuNo).r[15]
      : cpuNo == 0
          ? cpuM68.a[7]
          : cpuNo == 2
              ? cdrom!.cpu.a[7]
              : cpuZ80.r.sp;

  // debug: set debug logging
  @override
  TraceLog trace(int cpuNo) {
    final pc = programCounter(cpuNo);
    int word(int address) =>
        read(cpuNo, address) << 8 | read(cpuNo, address + 1);
    final flow = _isShCpu(cpuNo)
        ? traceSh2Flow(word(pc), pc)
        : cpuNo == 1
            ? traceZ80Flow(read(cpuNo, pc), pc, cpuZ80.r.af & 255,
                operand: read(cpuNo, (pc + 1) & 0xffff) |
                    read(cpuNo, (pc + 2) & 0xffff) << 8,
                second: read(cpuNo, (pc + 1) & 0xffff))
            : traceM68kFlow(word(pc), pc, extension: word(pc + 2));
    return _trace(cpuNo).withFlow(flow);
  }

  TraceLog _trace(int cpuNo) {
    if (_isShCpu(cpuNo)) {
      final cpu = _shCpu(cpuNo);
      return TraceLog(cpu.pc, cpu.clocks, disasm(cpuNo, cpu.pc).$1, cpu.dump(),
          [...cpu.r, cpu.sr, cpu.gbr, cpu.vbr, cpu.pr, cpu.mach, cpu.macl]);
    }
    return cpuNo == 2
        ? TraceLog(
            cdrom!.cpu.pc,
            cdrom!.cpu.clocks,
            disasmM68(cdrom!.cpu.pc, subCpu: true).$1.padRight(44),
            cdrom!.cpu.dump().replaceAll("\n", " "), [
            for (int i = 0; i < 8; i++) cdrom!.cpu.a[i],
            ...cdrom!.cpu.d,
            cdrom!.cpu.sr
          ])
        : cpuNo == 0
            ? TraceLog(
                cpuM68.pc,
                cpuM68.clocks,
                disasmM68(cpuM68.pc).$1.padRight(44),
                cpuM68.dump().replaceAll("\n", " "), [
                for (int i = 0; i < 8; i++) cpuM68.a[i],
                ...cpuM68.d,
                cpuM68.sr
              ])
            : TraceLog(cpuZ80.r.pc, cpuZ80.cycles, disasmZ80(cpuZ80.r.pc).$1,
                cpuZ80.dump().replaceAll("\n", " "), [
                cpuZ80.r.af,
                cpuZ80.r.bc,
                cpuZ80.r.de,
                cpuZ80.r.hl,
                cpuZ80.r.af2,
                cpuZ80.r.bc2,
                cpuZ80.r.de2,
                cpuZ80.r.hl2,
                cpuZ80.r.ix,
                cpuZ80.r.iy,
                cpuZ80.r.sp
              ]);
  }

  // debug: dump vram
  @override
  List<int> get vram => vdp.vram;

  // debug: read mem
  @override
  int read(int cpuNo, int addr) => _isShCpu(cpuNo)
      ? _shCpu(cpuNo).bus.read8(addr)
      : cpuNo == 0
          ? busM68.read8(addr)
          : cpuNo == 2
              ? cdrom!.bus.read8(addr)
              : busZ80.read(addr);

  // debug: render BG
  @override
  ImageBuffer renderBg() => vdp.renderBg();

  @override
  ImageBuffer renderVram(bool useSecondBgColor, int paletteNo) =>
      vdp.renderVram(useSecondBgColor, paletteNo);

  @override
  ImageBuffer renderColorTable(int paletteNo) =>
      vdp.renderColorTable(paletteNo);

  @override
  List<String> spriteInfo() => vdp.debugSpriteInfo();
}
