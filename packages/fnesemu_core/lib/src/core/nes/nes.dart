import 'dart:math';
import 'dart:typed_data';

import '../../cdrom_drive.dart';
import '../../core.dart';
import '../../pad_button.dart';
import '../../sram.dart';
import '../../types.dart';
import '../../util/crc32.dart';
import '../../util/int.dart';
import '../../util/state.dart';
import '../../util/uint8list.dart';
import '../../video_debug.dart';
import 'component/apu.dart';
import 'component/apu_debug.dart';
import 'component/bus.dart';
import 'component/chr_rom_debug.dart';
import 'component/cpu.dart';
import 'component/cpu_debug.dart';
import 'component/ppu.dart';
import 'component/ppu_debug.dart';
import 'component/video_debug.dart';
import 'constants.dart' as hardware;
import 'fds/fds_bios.dart';
import 'fds/fds_image.dart';
import 'fds/fds_mapper.dart';
import 'mapper/mapper_factory.dart';
import 'mapper/mirror.dart';
import 'rom/nes_file.dart';

/// main class for NES emulation. integrates cpu/ppu/apu/bus/pad control
class Nes extends Core {
  @override
  bool get hasPatternTables => true;

  @override
  List<DebugVideoLayer> get videoLayers => bus.ppu.debugVideoLayers;
  @override
  List<DebugPatternTable> get patternTables => bus.ppu.debugPatternTables;

  final bool diskSystem;
  Nes({this.diskSystem = false}) {
    bus = Bus(padPort);
    cpu = Cpu(bus);
    ppu = Ppu(bus);
    apu = Apu(bus);
  }

  late final Ppu ppu;
  late final Apu apu;
  late final Cpu cpu;
  late final Bus bus;

  static const cpuClock = hardware.cpuClock;

  static const apuClock = hardware.apuClock;

  static const scanlinesInFrame_ = hardware.scanlinesInFrame;

  static const cpuCyclesInScanline = hardware.cpuCyclesInScanline;

  static const imageWidth = hardware.imageWidth;
  static const imageHeight = hardware.imageHeight;

  @override
  int get scanlinesInFrame => scanlinesInFrame_;

  @override
  int get clocksInScanline => cpuCyclesInScanline;

  @override
  int get clocksPerFrame => clocksInScanline * scanlinesInFrame;

  @override
  int get systemClockHz => cpuClock;

  @override
  get cpuInfos => [CpuInfo.of6502(0, "6502")];

  int _nextPpuCycle = 0;
  int _nextApuCycle = 0;

  void Function(AudioBuffer) _onAudio = (_) {};

  static const _stepContinues = 0;
  static const _stepRenderedLine = 1;
  static const _stepStopped = 2;

  /// exec 1 cpu instruction and render PPU / APU is enough cycles passed
  /// returns current CPU cycle and bool - false when unimplemented instruction is found
  @override
  ExecResult exec(bool _) {
    final status = _advance();
    return ExecResult(
        cpu.cycle, status == _stepStopped, status == _stepRenderedLine);
  }

  @override
  ExecResult runFrame(int scanlines) {
    var rendered = false;
    while (scanlines > 0) {
      final status = _advance();
      if (status == _stepStopped) return ExecResult(cpu.cycle, true, false);
      rendered = status == _stepRenderedLine;
      if (rendered) scanlines--;
    }
    return ExecResult(cpu.cycle, false, rendered);
  }

  // Returns one of the _step* codes without allocating an instruction result.
  @pragma('vm:prefer-inline')
  int _advance() {
    if (!cpu.exec()) return _stepStopped;
    _diskMapper?.handleClock(cpu.cycle);

    bool rendered = false;
    if (cpu.cycle >= _nextPpuCycle) {
      ppu.exec();
      bus.mapper.handleClock(cpu.cycle);
      _nextPpuCycle += cpuCyclesInScanline;
      rendered = true;
    }

    if (cpu.cycle >= _nextApuCycle) {
      final apuBuf = apu.exec(cpuCyclesInScanline * 16);
      final auxBuf = bus.mapper.handleApu(cpuCyclesInScanline * 16);
      _nextApuCycle += cpuCyclesInScanline * 16;
      if (diskSystem) _pollFlipDisk();

      _pushApuBuffer(apuBuf, auxBuf);
    }

    return rendered ? _stepRenderedLine : _stepContinues;
  }

  // returns audio buffer as float32 with (1.78M/2) Hz * 1/60 samples
  void _pushApuBuffer(Float32List apuBuf, Float32List auxBuf) {
    if (auxBuf.isEmpty) {
      _onAudio(AudioBuffer(apuClock, 1, apuBuf));
      return;
    }

    // when mapper has an aux buffer, mix with apu buffer
    final buf = Float32List(auxBuf.length);

    // mix apu.buffer + aux with normalization
    var maxVolume = 1.0;
    for (int i = 0; i < auxBuf.length; i++) {
      maxVolume = max(maxVolume, (auxBuf[i] + apuBuf[i]).abs());
    }

    for (int i = 0; i < buf.length; i++) {
      buf[i] = (auxBuf[i] + apuBuf[i]) / maxVolume;
    }

    _onAudio(AudioBuffer(apuClock, 1, buf));
    return;
  }

  /// returns screen buffer as 250 240 argb
  @override
  ImageBuffer imageBuffer() {
    return ImageBuffer(imageWidth, imageHeight, ppu.buffer);
  }

  @override
  void onAudio(void Function(AudioBuffer) onAudio) {
    _onAudio = onAudio;
  }

  /// handles reset button events
  @override
  void reset() {
    _flipDiskHeld = false;
    _nextPpuCycle = cpuCyclesInScanline;
    _nextApuCycle = scanlinesInFrame * cpuCyclesInScanline;
    bus.onReset();
  }

  // Flips the disk side once per press of the flip key, sampled once a frame.
  void _pollFlipDisk() {
    if (!padPort.isPressed(0, flipDisk)) {
      _flipDiskHeld = false;
      return;
    }
    if (_flipDiskHeld) return;
    _flipDiskHeld = true;
    final mapper = _diskMapper;
    final side = mapper?.selectedSide;
    if (mapper != null && side != null && (side ^ 1) < mapper.sideCount) {
      mapper.selectSide(side ^ 1);
    }
  }

  @override
  void setCdromDrive(CdromDrive drive) {}

  @override
  void setBiosFiles(List<Uint8List> files) {
    if (!diskSystem) return;
    if (files.length != 1) {
      throw ArgumentError('FDS requires one BIOS image (raw 8 KiB or iNES)');
    }
    _bios = decodeFdsBios(files.single);
    _configureDisk(null);
  }

  Uint8List? _bios;
  FdsMapper? _diskMapper;
  static const flipDisk = PadButton('Flip Disk');
  bool _flipDiskHeld = false;
  // The joypad buttons with the R slot (index 17) replaced: R flips the
  // disk.
  late final _diskButtons = List.of(bus.joypad.buttons)..[17] = flipDisk;

  void _configureDisk(Uint8List? image) {
    final bios = _bios;
    if (bios == null) {
      throw StateError('Set the FDS BIOS before loading a disk');
    }
    final surfaces =
        image == null ? <Uint8List>[] : FdsImage.parse(image).surfaces();
    final offsets = <int>[];
    var offset = 0;
    for (final surface in surfaces) {
      offsets.add(offset);
      offset += surface.length;
    }
    final mapper =
        FdsMapper(bios, offsets, surfaces.map((side) => side.length).toList())
          ..mirror = bus.mirror
          ..holdIrq = ((hold) => hold ? bus.holdIrq() : bus.releaseIrq());
    if (image != null) {
      crc = crc32Hex(image);
      _sram.init(StorageKey.of('fds', StorageKey.sram, crc),
          Uint8ListEx.join(surfaces));
      if (_sram.data.length != offset) {
        throw StateError('Saved FDS image has an invalid size');
      }
      mapper.setSramRw(_sram.read8, _sram.write8);
    }
    bus.mapper = mapper;
    _diskMapper = mapper;
    _mapperId = -1;
    reset();
  }

  @override
  void dispose() {}

  static const _stateVersion = 2;

  int _mapperId = -1;

  // The media identity folds the ROM or disk CRC the loader computed, the disk system mode, the iNES mapper number, the BIOS and the cartridge bank layout, so a state only loads on the same media and configuration.
  int get _stateMedia {
    var hash = stateMediaHash(crc.codeUnits);
    hash = stateMediaHashAll(hash, [
      diskSystem ? 1 : 0,
      _mapperId,
      bus.mapper.prgRoms.length,
      bus.mapper.chrRoms.length,
      for (final bank in bus.mapper.prgRoms) bank.length,
      for (final bank in bus.mapper.chrRoms) bank.length,
    ]);
    if (_bios != null) hash = stateMediaHashAll(hash, [stateMediaHash(_bios!)]);
    final disk = _diskMapper;
    if (disk != null) {
      hash = stateMediaHashAll(hash, disk.sideOffsets);
      hash = stateMediaHashAll(hash, disk.sideLengths);
    }
    return hash;
  }

  // The cartridge RAM behind the mapper callbacks: its size is the mapper default, which the loader also used for the battery-backed store.
  int get _sramSize => bus.mapper.defaultSram().length;

  @override
  Uint8List saveState() {
    final w = StateWriter('nes', _stateVersion, _stateMedia);
    w.section('nes');
    w.ints([_nextPpuCycle, _nextApuCycle]);
    w.boolean(_flipDiskHeld);
    cpu.saveState(w);
    bus.saveState(w);
    ppu.saveState(w);
    apu.saveState(w);
    bus.mapper.saveState(w);
    if (!diskSystem) {
      final mapper = bus.mapper;
      w.bytes(List.generate(_sramSize, mapper.readSram));
    }
    return w.take();
  }

  /// The header and media are validated before any component is applied; a failure after that leaves a partially restored core, so reset it before running again.
  @override
  void loadState(Uint8List state) {
    final s = StateReader(state, 'nes', _stateVersion, _stateMedia);
    s.section('nes');
    final clocks = s.ints();
    if (clocks.length != 2) throw const StateMismatch('nes state layout');
    final flipDiskHeld = s.boolean();
    cpu.loadState(s);
    bus.loadState(s);
    ppu.loadState(s);
    apu.loadState(s);
    bus.mapper.loadState(s);
    if (!diskSystem) {
      final data = s.bytes();
      if (data.length != _sramSize) {
        throw const StateMismatch('nes sram size');
      }
      final mapper = bus.mapper;
      for (var i = 0; i < data.length; i++) {
        mapper.writeSram(i, data[i]);
      }
    }
    s.end();
    _nextPpuCycle = clocks[0];
    _nextApuCycle = clocks[1];
    _flipDiskHeld = flipDiskHeld;
  }

  @override
  void setSram(Sram sram) {
    _sram = sram;
  }

  @override
  List<PadButton> get buttons => diskSystem ? _diskButtons : bus.joypad.buttons;

  // ROM CRC
  String crc = "";
  Sram _sram = Sram();

  // loads an iNES format rom file.
  // throws exception if the mapper type of the rom file is not supported.
  @override
  void setRom(Uint8List body) {
    if (diskSystem) {
      _configureDisk(body);
      return;
    }
    final nesFile = NesFile();
    nesFile.load(body);
    crc = nesFile.crc;
    _mapperId = nesFile.mapper;
    final hasBatteryBackup = nesFile.hasBatteryBackup;

    bus.mirror(nesFile.mirrorVertical ? Mirror.vertical : Mirror.horizontal);

    bus.mapper = MapperFactory.of(nesFile.mapper)
      ..setRom(Uint8ListEx.join(nesFile.character),
          Uint8ListEx.join(nesFile.program))
      ..mirror = bus.mirror
      ..holdIrq = ((hold) => hold ? bus.holdIrq() : bus.releaseIrq());

    if (hasBatteryBackup) {
      _sram.init(
          StorageKey.of("nes", StorageKey.sram, crc), bus.mapper.defaultSram());
      bus.mapper.setSramRw(_sram.read8, _sram.write8);
    } else {
      final sram = Uint8List(32 * 1024);
      bus.mapper.setSramRw((addr) => sram[addr.mask15], (addr, value) {
        sram[addr.mask15] = value;
      });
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
    final cpuDump = cpu.dump(showRegs: true);
    final dump = "${cpuDump.substring(0, 48)}"
        "${cpuDump.substring(48)}\n"
        "${cpu.dump(showIRQVector: true, showStack: showStack, showZeroPage: showZeroPage)}"
        "${ppu.dump(showSpriteVram: showSpriteVram)}"
        "${showApu ? apu.dump() : ""}"
        "${bus.mapper.dump()}";
    return dump;
    // return '${fps.toStringAsFixed(2)}fps';
  }

  // debug: returns dis-assembled 6502 instruction in [String nmemonic, int nextAddr]
  @override
  (String, int) disasm(int _, int addr) => cpu.dumpDisasm(addr);

  // debug: returns PC register
  @override
  int programCounter(int _) => cpu.regs.pc;

  // debug: returns SP register
  @override
  int stackPointer(int _) => cpu.regs.s;

  // debug: set debug logging
  @override
  TraceLog trace(int _) => cpu.trace();

  // debug: dump vram
  @override
  List<int> get vram => bus.vram;

  // debug: read mem
  @override
  int read(int _, int addr) => bus.read(addr);

  // debug: returns CHR ROM rendered image with 8x8 x 16x16 x 2(=128x256) x 2(chr/obj) ARGB format.
  @override
  ImageBuffer renderBg() => ChrRomDebugger.renderChrRom(bus.ppu.readVram);

  @override
  ImageBuffer renderVram(bool useSecondBgColor, int paletteNo) =>
      ImageBuffer(0, 0, Uint32List(0));

  @override
  ImageBuffer renderColorTable(int paletteNo) =>
      ImageBuffer(0, 0, Uint32List(0));

  @override
  List<String> spriteInfo() => List.empty();
}
