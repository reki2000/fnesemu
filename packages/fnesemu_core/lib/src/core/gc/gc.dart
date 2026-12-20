import 'dart:async';
import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../cdrom_drive.dart';
import '../../compute_sink.dart';
import '../../core.dart';
import '../../pad_button.dart';
import '../../sram.dart';
import '../../types.dart';
import '../../util/debug.dart';
import '../../util/int.dart';
import '../../util/jit_adapter.dart';
import '../../util/state.dart';
import 'boot.dart';
import 'bus.dart';
import 'cpu/disasm.dart';
import 'cpu/gekko.dart';
import 'cpu/mmu.dart';
import 'disc.dart';
import 'gx/gx.dart';
import 'gx/gx_compute.dart';
import 'io/ai.dart';
import 'io/di.dart';
import 'io/dsp.dart';
import 'io/exi.dart';
import 'io/pi.dart';
import 'io/si.dart';
import 'io/vi.dart';
import 'jit/gekko_jit.dart';

final _log = DebugLog('gc');

/// The GC core: a Gekko CPU interpreter with a recompiler, the
/// Flipper hardware registers and a high level boot that loads the
/// executable of the disc (or a DOL file) without the boot ROM.
///
/// Time is counted in CPU cycles at 486 MHz. The video interface runs
/// NTSC timing, 525 lines a frame of two fields; [scanlinesInFrame] is a
/// field.
class Gc extends Core {
  static const _lineClocks = Gekko.clockHz * 1001 ~/ 30000 ~/ GcVi.frameLines;

  final GcBus bus;
  final mmu = GekkoMmu();
  late final cpu = Gekko(bus, mmu, state: jit?.state);

  /// The recompiler, or null for the interpreter alone.
  final GekkoJit? jit;
  late final pi = GcPi((level) => cpu.externalInterrupt = level);
  late final vi = GcVi(bus, pi);
  late final di = GcDi(bus, pi);
  late final si = GcSi(pi, padPort);
  late final exi = GcExi(bus, pi);
  late final dsp = GcDsp(bus, pi);
  late final ai = GcAi(pi, dsp, () => cpu.clocks);
  late final gx = GcGx(bus, pi);

  Uint8List? _dol;
  GcDisc? _disc;
  GcDiscBoot? _boot;
  int _nextLine = _lineClocks;
  int _frame = 0;
  final _result = ExecResult(0, false, false);

  Gc({bool jit = const bool.fromEnvironment('JIT',
          defaultValue: defaultCoreJit)})
      : this._(jit ? GekkoJit.create() : null);

  Gc._(this.jit) : bus = GcBus(ram: jit?.ram) {
    jit?.attach(cpu, bus);
    bus.map(0x0c000000, gx.cp);
    bus.map(0x0c001000, gx.pe);
    bus.map(0x0c002000, vi);
    bus.map(0x0c003000, pi);
    bus.map(0x0c005000, dsp);
    bus.map(0x0c006000, di);
    bus.map(0x0c006400, si);
    bus.map(0x0c006800, exi);
    bus.map(0x0c006c00, ai);
    bus.map(0x0c008000, _GxPipe(gx));
    bus.efb = _GxEfb(gx);
    cpu.onWpar = gx.fifo.resetGather;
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
  Iterable<JitDiagnostics> get jitDiagnostics =>
      jit == null ? const [] : [jit!.diagnostics];
  @override
  bool get jitEnabled => jit?.native ?? false;
  @override
  bool get jitSuspended => jit?.suspended ?? false;
  @override
  set jitSuspended(bool value) => jit?.suspended = value;
  @override
  int get jitClocks => jit?.compiledClocks ?? 0;

  @override
  void dispose() {
    _gpu?.dispose();
    _gpu = null;
    jit?.dispose();
  }

  GxComputeSink? _gpu;
  ComputeSink? _computeSink;

  /// Renders the GX on [sink] when one is attached; otherwise the CPU
  /// renderer draws.
  @override
  set computeSink(ComputeSink? sink) {
    if (identical(sink, _computeSink)) return;
    _computeSink = sink;
    final old = _gpu;
    if (old != null) {
      old.detach(gx.raster.efb);
      old.dispose();
      _gpu = null;
    }
    gx.sink = gx.raster;
    if (sink == null) return;
    try {
      final gpu = GxComputeSink(bus.ram, gx.textures.tlutMemory, sink)
        ..attach(gx.raster.efb)
        ..deferXfb = sink.waits;
      vi.beforeScan = gx.syncRam;
      _gpu = gpu;
      gx.sink = gpu;
      _log.info('drawing on ${sink.name}');
    } catch (e) {
      _log.warn('no compute GX on ${sink.name}: $e');
    }
  }

  @override
  String get computeWaitReason => di.waitsForDrive ? 'disc' : 'efb copy';

  /// Also the sectors of a disc read that [runFrame] stopped for.
  @override
  Future<void>? computeWait() => di.driveWait() ?? _gpu?.computeWait;

  @override
  void setRom(Uint8List body) {
    _dol = body;
    _disc = _boot = null;
    _media = stateMediaHash(body);
    reset();
  }

  @override
  FutureOr<void> setCdromDrive(CdromDrive drive) async {
    final disc = await GcDisc.open(drive);
    if (disc == null) throw ArgumentError('not a GC disc');
    final boot = _boot = await GcBoot.readDisc(disc);
    _disc = disc;
    _dol = null;
    _media = stateMediaHashAll(
        stateMediaHash(boot.header), [stateMediaHash(boot.dolFile)]);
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
    gx.reset();
    ai.reset();
    _nextLine = _lineClocks;
    _frame = 0;
  }

  @override
  void reset() {
    // the compiled blocks and the code protection belong to the old memory
    jit?.reset();
    _resetDevices();
    final dol = _dol;
    if (dol != null) {
      GcBoot.dol(bus, cpu, dol);
    } else if (_boot != null) {
      GcBoot.disc(bus, cpu, _boot!);
    }
  }

  // save states

  static const _stateVersion = 1;

  /// The identity of the executable or of the disc (its header and main
  /// executable); a state keeps no disc data.
  int _media = 0;

  @override
  int get stateMedia => _media;

  /// Saves the CPU, the memory, the devices and the GX. With a compute GX
  /// that cannot wait (the Web), the EFB must be on the host: the first
  /// call starts to copy it and throws a [StateMismatch]; call again when
  /// [computeWait] has completed.
  @override
  Uint8List saveState() {
    final gpu = _gpu;
    if (gpu != null && !gpu.efbOnHost) {
      gpu.prefetchEfb();
      throw const StateMismatch('the EFB is being read from the GPU');
    }
    // the XFB copies that the compute GX has not delivered yet
    gx.syncRam();
    final w = StateWriter('gc', _stateVersion, _media, frame: elapsedFrames);
    w.section('gc');
    w.int64(_nextLine);
    w.int64(_frame);
    cpu.save(w);
    w.section('gc-memory');
    w.bytes(bus.ram);
    w.bytes(bus.lockedCache);
    pi.save(w);
    vi.save(w);
    di.save(w);
    si.save(w);
    exi.save(w);
    dsp.save(w);
    ai.save(w);
    gx.save(w);
    return w.take();
  }

  /// A state that fails after its header leaves the core partly loaded;
  /// reset it before running.
  @override
  void loadState(Uint8List state) {
    final s = StateReader(state, 'gc', _stateVersion, _media);
    // a deferred XFB copy must not land in the restored memory
    gx.syncRam();
    // compiled blocks and code protection belong to the replaced memory
    jit?.reset();
    s.section('gc');
    _nextLine = s.int64();
    _frame = s.int64();
    cpu.load(s);
    s.section('gc-memory');
    // in place: the recompiler shares the buffer
    s.bytesInto(bus.ram);
    s.bytesInto(bus.lockedCache);
    pi.load(s);
    vi.load(s);
    di.load(s);
    si.load(s);
    exi.load(s);
    dsp.load(s);
    ai.load(s);
    gx.load(s);
    s.end();
  }

  @override
  ExecResult exec(bool step) {
    final line = step ? _advance(cpu.clocks + 1) : _advance(_nextLine, true);
    _update(line);
    return _result;
  }

  /// Stops with [ExecResult.linesLeft] while a disc read waits for the
  /// drive: emulated time does not pass until the sectors are loaded
  /// ([computeWait]). [exec] cannot wait; there the read is retried as
  /// time passes. On a compute sink that does not wait (the Web) it also
  /// stops before the last line of the frame while copied bytes are on
  /// their way to the host, so that the frame ends with them in memory.
  @override
  ExecResult runFrame(int scanlines) {
    var line = false;
    while (scanlines > 0) {
      if (!di.retry() ||
          scanlines == 1 && (_gpu?.waitsForCompute ?? false)) {
        _update(line);
        return _result..linesLeft = scanlines;
      }
      line = _advance(_nextLine, true);
      if (cpu.stopReason != null) break;
      if (line) scanlines--;
    }
    _update(line);
    return _result;
  }

  /// Runs the CPU up to [until] (at most to the next line) and the devices
  /// for the same time, with [compiled] code where the recompiler can run
  /// it. Returns true when a line has passed.
  bool _advance(int until, [bool compiled = false]) {
    final before = cpu.clocks;
    if (until > _nextLine) until = _nextLine;
    final jit = compiled ? this.jit : null;
    if (until <= cpu.clocks) {
      cpu.step();
    } else if (jit == null) {
      cpu.run(until);
    } else {
      // Interrupts are taken between blocks: the run returns false when
      // one is pending, and the interpreter's step enters it.
      while (cpu.clocks < until && cpu.stopReason == null) {
        if (!jit.run(until)) cpu.step();
      }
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
    _result.linesLeft = 0;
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
    String h(int v) => v.hex.padLeft(8, '0');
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

/// The write-gather pipe at 0x0c008000: every store goes to the graphics
/// FIFO, whatever its offset.
/// The CPU window of the EFB at 0x08000000. A pixel is one 32-bit word;
/// a narrower read takes its part of the word (assumption: software
/// accesses the EFB with 32-bit loads and stores only).
class _GxEfb implements GcDevice {
  final GcGx gx;
  _GxEfb(this.gx);
  @override
  int read(int offset, int size) {
    final v = gx.efbRead(offset & ~3);
    if (size == 4) return v;
    final shift = (4 - size - (offset.mask2)) * 8;
    return v >> shift & (size == 1 ? 0xff : 0xffff);
  }

  @override
  void write(int offset, int size, int value) {
    if (size == 4) gx.efbWrite(offset, value);
  }
}

class _GxPipe implements GcDevice {
  final GcGx gx;
  _GxPipe(this.gx);
  @override
  int read(int offset, int size) => 0;
  @override
  void write(int offset, int size, int value) => gx.pipeWrite(size, value);
}
