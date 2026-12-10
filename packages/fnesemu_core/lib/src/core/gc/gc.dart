import 'dart:async';
import 'dart:typed_data';

import '../../cdrom_drive.dart';
import '../../core.dart';
import '../../pad_button.dart';
import '../../sram.dart';
import '../../types.dart';
import '../../util/debug.dart';
import 'boot.dart';
import 'bus.dart';
import 'cpu/disasm.dart';
import 'cpu/gekko.dart';
import 'cpu/mmu.dart';
import 'disc.dart';
import 'io/ai.dart';
import 'io/di.dart';
import 'io/dsp.dart';
import 'io/exi.dart';
import 'io/pi.dart';
import 'io/si.dart';
import 'io/vi.dart';

/// The GameCube core: a Gekko CPU interpreter, the Flipper hardware
/// registers and a high level boot that loads the executable of the disc
/// (or a DOL file) without the boot ROM.
///
/// Time is counted in CPU cycles at 486 MHz. The video interface runs
/// NTSC timing, 525 lines a frame of two fields; [scanlinesInFrame] is a
/// field.
class Gc extends Core {
  static const _lineClocks = Gekko.clockHz * 1001 ~/ 30000 ~/ GcVi.frameLines;

  final bus = GcBus();
  final mmu = GekkoMmu();
  late final cpu = Gekko(bus, mmu);
  late final pi = GcPi((level) => cpu.externalInterrupt = level);
  late final vi = GcVi(bus, pi);
  late final di = GcDi(bus, pi);
  late final si = GcSi(pi, padPort);
  late final exi = GcExi(bus, pi);
  late final dsp = GcDsp(bus, pi);
  late final ai = GcAi(pi, dsp);

  Uint8List? _dol;
  GcDisc? _disc;
  GcDiscBoot? _boot;
  int _nextLine = _lineClocks;
  int _frame = 0;
  final _result = ExecResult(0, false, false);

  Gc() {
    bus.map(0x0c002000, vi);
    bus.map(0x0c003000, pi);
    bus.map(0x0c005000, dsp);
    bus.map(0x0c006000, di);
    bus.map(0x0c006400, si);
    bus.map(0x0c006800, exi);
    bus.map(0x0c006c00, ai);
  }

  @override
  int get systemClockHz => Gekko.clockHz;
  @override
  int get scanlinesInFrame => 262;
  @override
  int get clocksInScanline => _lineClocks;
  @override
  List<CpuInfo> get cpuInfos => const [CpuInfo(0, 'Gekko', 32)];
  @override
  int get cpuClocks => cpu.clocks;

  @override
  void setRom(Uint8List body) {
    _dol = body;
    _disc = _boot = null;
    reset();
  }

  @override
  FutureOr<void> setCdromDrive(CdromDrive drive) async {
    final disc = await GcDisc.open(drive);
    if (disc == null) throw ArgumentError('not a GameCube disc');
    _boot = await GcBoot.readDisc(disc);
    _disc = disc;
    _dol = null;
    reset();
  }

  @override
  void setSram(Sram sram) => exi.setSram(sram);

  void _resetDevices() {
    bus.reset();
    pi.reset();
    vi.reset();
    di.disc = _disc;
    di.reset();
    si.reset();
    exi.reset();
    dsp.reset();
    ai.reset();
    _nextLine = _lineClocks;
    _frame = 0;
  }

  @override
  void reset() {
    _resetDevices();
    final dol = _dol;
    if (dol != null) {
      GcBoot.dol(bus, cpu, dol);
    } else if (_boot != null) {
      GcBoot.disc(bus, cpu, _boot!);
    }
  }

  @override
  ExecResult exec(bool step) {
    final line = _advance(step ? cpu.clocks + 1 : _nextLine);
    _update(line);
    return _result;
  }

  @override
  ExecResult runFrame(int scanlines) {
    var line = false;
    while (scanlines > 0) {
      line = _advance(_nextLine);
      if (cpu.stopReason != null) break;
      if (line) scanlines--;
    }
    _update(line);
    return _result;
  }

  /// Runs the CPU up to [until] (at most to the next line) and the devices
  /// for the same time. Returns true when a line has passed.
  bool _advance(int until) {
    final before = cpu.clocks;
    if (until > _nextLine) until = _nextLine;
    if (until <= cpu.clocks) {
      cpu.step();
    } else {
      cpu.run(until);
    }
    final elapsed = cpu.clocks - before;
    di.tick(elapsed);
    dsp.tick(elapsed);
    ai.tick(elapsed);
    if (cpu.clocks < _nextLine) return false;
    _nextLine += _lineClocks;
    if (vi.nextLine()) {
      si.vblank();
      _frame++;
    }
    return true;
  }

  void _update(bool line) {
    debugStatus.clock = cpu.clocks;
    debugStatus.frame = _frame;
    debugStatus.scanline = vi.line;
    debugStatus.pc = cpu.pc;
    _result.elapsedClocks = cpu.clocks;
    _result.stopped = cpu.stopReason != null;
    _result.scanlineRendered = line;
  }

  @override
  ImageBuffer imageBuffer() => vi.image();

  @override
  void onAudio(void Function(AudioBuffer) onAudio) => ai.onAudio = onAudio;

  @override
  List<PadControl> get controls => const [
        ...PadControl.directions,
        PadControl(PadButton('A'), PadSlot.south),
        PadControl(PadButton('B'), PadSlot.west),
        PadControl(PadButton('X'), PadSlot.east),
        PadControl(PadButton('Y'), PadSlot.north),
        PadControl(PadButton('Z'), PadSlot.r1),
        PadControl(PadButton('L'), PadSlot.l2),
        PadControl(PadButton('R'), PadSlot.r2),
        PadControl(PadButton('Start'), PadSlot.start),
      ];

  @override
  List<PadAxis> get axes => const [
        PadAxis.leftX,
        PadAxis.leftY,
        PadAxis.rightX,
        PadAxis.rightY,
      ];

  // debugging

  @override
  int programCounter(int cpuNo) => cpu.pc;
  @override
  int stackPointer(int cpuNo) => cpu.r[1];

  @override
  (String, int) disasm(int cpuNo, int addr) {
    final pa = mmu.instruction(addr);
    return (gekkoDisasm(pa < 0 ? 0 : bus.read32(pa), addr), 4);
  }

  @override
  int read(int cpuNo, int addr) {
    final pa = mmu.data(addr);
    return pa < 0 ? 0 : bus.read8(pa);
  }

  @override
  String dump(
      {bool showZeroPage = false,
      bool showSpriteVram = false,
      bool showStack = false,
      bool showApu = false}) {
    String h(int v) => v.toRadixString(16).padLeft(8, '0');
    final b = StringBuffer()
      ..writeln('pc:${h(cpu.pc)} lr:${h(cpu.lr)} ctr:${h(cpu.ctr)} '
          'msr:${h(cpu.msr)} cr:${h(cpu.cr)} xer:${h(cpu.xer)}');
    for (var i = 0; i < 32; i += 8) {
      b.writeln([for (var j = i; j < i + 8; j++) 'r$j:${h(cpu.r[j])}']
          .join(' '));
    }
    b.writeln('pi cause:${h(pi.cause)} mask:${h(pi.mask)} vi line:${vi.line}');
    if (cpu.stopReason != null) b.writeln('stopped: ${cpu.stopReason}');
    if (bus.unmapped.isNotEmpty) {
      b.writeln('unmapped: ${bus.unmapped.entries.take(8).map(
            (e) => '${h(e.key)}x${e.value}').join(' ')}');
    }
    return b.toString();
  }
}
