import 'dart:math' as math;
import 'dart:typed_data';

import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

import '../../compute_sink.dart';
import '../../core.dart';
import '../../pad_button.dart';
import '../../sram.dart';
import '../../state.dart';
import '../../trace_flow.dart';
import '../../types.dart';
import '../../util/debug.dart';
import '../../util/disasm.dart';
import '../../util/int.dart';
import '../../util/jit_adapter.dart';
import '../../util/register_dump.dart';
import '../../video_debug.dart';
import 'audio.dart';
import 'bus.dart';
import 'cpu.dart';
import 'decoded_block_runner.dart';
import 'disasm.dart';
import 'graphics.dart';
import 'jit/n64_jit.dart';
import 'rom.dart';

/// N64 core with recompilation, CPU fallback and graphics/audio HLE.
class N64 extends Core {
  @override
  List<DebugVideoLayer> get videoLayers => [
        DebugVideoLayer('VI Framebuffer', _debugFramebuffer,
            hasMap: true, kind: DebugLayerKind.framebuffer)
      ];
  DebugRaster _debugFramebuffer(bool map) {
    if (map) graphics.syncCompute();
    final image = bus.image();
    if (!map) return DebugRaster.copy(image);
    final stride = bus.vi[2] & 0xfff, mode = bus.vi[0] & 3;
    if (stride == 0 || mode < 2) return DebugRaster.copy(image);
    final canvas = DebugCanvas(stride, image.height);
    final origin = bus.vi[1] & 0xffffff, bytes = mode == 2 ? 2 : 4;
    for (var y = 0; y < image.height; y++)
      for (var x = 0; x < stride; x++) {
        final a = origin + (y * stride + x) * bytes;
        if (a + bytes > bus.ram.length) continue;
        if (bytes == 4) {
          canvas.pixels[y * stride + x] = 0xff000000 |
              bus.ram[a] |
              bus.ram[a + 1] << 8 |
              bus.ram[a + 2] << 16;
        } else {
          final c = bus.ram[a] << 8 | bus.ram[a + 1];
          int expand(int n) => (n << 3) | (n >> 2);
          canvas.pixels[y * stride + x] = 0xff000000 |
              expand((c >> 11) & 31) |
              expand((c >> 6) & 31) << 8 |
              expand((c >> 1) & 31) << 16;
        }
      }
    canvas.viewport(0, 0, image.width, image.height);
    return canvas.raster();
  }

  final N64Bus bus;
  late final Vr4300 cpu;
  final N64Jit? jit;
  N64DecodedBlockRunner? blockRunner;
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
  int get cpuClocks => cpu.clocks;
  @override
  int get jitClocks => jit?.compiledClocks ?? 0;
  late final graphics = N64Graphics(bus);
  late final audio = N64Audio(bus);
  /// On the Web the default stays off even with WASM_JIT, as the decoded block
  /// runner is faster there than the Wasm JIT.
  N64(
      {bool jit = const bool.fromEnvironment('JIT',
          defaultValue: defaultCoreJit && !coreOnWeb),
      bool jitStatistics = const bool.fromEnvironment('N64_JIT_STATS'),
      int? compileThreshold,
      int? maxBlockInstructions,
      bool jitCop1 = true,
      bool jitNativeFpu = true,
      bool jitFpu = false,
      bool inlineJumps = false})
      : this._(jit
            ? N64Jit.create(
                compileThreshold: compileThreshold,
                statistics: jitStatistics,
                maxBlockInstructions: maxBlockInstructions,
                fpuHelpers: jitFpu,
                cop1: jitCop1,
                nativeFpu: jitCop1 && jitNativeFpu,
                inlineJumps: inlineJumps)
            : null);

  N64._(this.jit) : bus = N64Bus(ram: jit?.ram) {
    bus.pad = padPort;
    cpu = Vr4300(bus, registers: jit?.regs, fpu: jit?.fpu);
    jit?.attach(cpu, bus);
    if (jit == null) {
      blockRunner = N64DecodedBlockRunner(cpu, bus);
    }
    bus.onRdramWatch = jit?.watchRdram;
    bus.onRdramUnwatch = jit?.unwatchRdram;
    bus.onDp = (start, end) => graphics.commands(start, end, defer: true);
    bus.onTask = () {
      final task = ByteData.sublistView(bus.sp, 0xfc0);
      final type = task.getUint32(0);
      if (type == 1) {
        graphics.task(task.getUint32(48) & 0x7fffff, task.getUint32(52),
            task.getUint32(24) & 0x7fffff, task.getUint32(28), defer: true);
      } else if (type == 2) {
        audio.task(task.getUint32(48) & 0x7fffff, task.getUint32(52),
            ucodeData: task.getUint32(24) & 0x7fffff);
      } else if (type == 4 && _initializationTask(task)) {
        // The recognized task has completed without a display or audio list.
      } else {
        throw UnsupportedError('RSP task type $type');
      }
    };
  }
  // This tiny startup microcode stores v12[0..7] to DMEM+8, sets SIG2,
  // then BREAKs. HLE has no vector register state; use zero for the cold
  // register contents. Match instructions rather than treating JPEG tasks
  // (which also use type 4) as empty tasks.
  bool _initializationTask(ByteData task) {
    final code = task.getUint32(16) & 0x1fffffff;
    final data = task.getUint32(24) & 0x1fffffff;
    if (task.getUint32(20) != 0x20 ||
        task.getUint32(28) != 8 ||
        task.getUint32(52) != 0 ||
        code + 32 > bus.ram.length ||
        data + 8 > bus.ram.length) {
      return false;
    }
    const instructions = [0xe80c2001, 0x34014000, 0x40812000, 0x0000000d];
    for (var i = 0; i < instructions.length; i++) {
      if (bus.ramRead(code + i * 4, 4) != instructions[i]) return false;
    }
    bus.touchRdram(data, 8);
    bus.sp.setRange(0, 8, bus.ram, data);
    bus.sp.fillRange(8, 16, 0);
    return true;
  }

  N64Rom? _rom;
  int _nextLine = 0, _frame = 0;
  final _result = ExecResult(0, false, false);


  @override
  int get systemClockHz => 93750000;
  @override
  int get scanlinesInFrame => 262;
  @override
  int get clocksInScanline => systemClockHz ~/ 60 ~/ scanlinesInFrame;
  @override
  List<CpuInfo> get cpuInfos => [const CpuInfo(0, 'VR4300', 32)];

  @override
  void setRom(Uint8List body) {
    final rom = N64Rom(body);
    _rom = rom;
    _mediaHash = null;
    bus.rom = rom.bytes;
    bus.sram?.init(
        'n64_${rom.bytes.sublist(0x10, 0x18).map((v) => v.x2).join()}',
        Uint8List(N64Bus.flashOffset + 0x20000)
          ..fillRange(0, 512, 255)
          ..fillRange(N64Bus.flashOffset, N64Bus.flashOffset + 0x20000,
              255)); // EEPROM, SRAM and FlashRAM
    // Older backups contain only EEPROM and SRAM. Preserve their prefix.
    final backup = bus.sram?.data;
    if (backup != null && backup.length == N64Bus.flashOffset) {
      backup.addAll(List.filled(0x20000, 255));
    }
  }

  @override
  void reset() {
    final rom = _rom;
    if (rom == null) throw StateError('N64 ROM not loaded');
    graphics.syncCompute();
    jit?.reset();
    // The RAM is cleared and loaded below without reporting the writes.
    blockRunner?.invalidateAll();
    bus.reset();
    graphics.reset();
    audio.reset();
    // Deliberately bypass IPL/CIC. Only the first MiB of the payload is copied.
    final destination = rom.entryPoint & 0x1fffffff;
    final length = math.min(
      0x100000,
      math.min(rom.bytes.length - 0x1000, bus.ram.length - destination),
    );
    // setRange is slow for wasm_allocated arrays.
    bus.ram.setBytes(destination, rom.bytes, 0x1000, length);
    cpu.reset(rom.entryPoint);
    bus.ramWrite(0x318, 0x800000, 4);
    bus.ramWrite(0x300, 1, 4); // osTvType: NTSC
    bus.ramWrite(0x304, 0, 4); // osRomType: cartridge
    bus.ramWrite(0x308, 0xb0000000, 4); // osRomBase
    bus.ramWrite(0x30c, 0, 4); // osResetType
    bus.ramWrite(0x310, rom.cicSeed, 4); // CIC seed
    cpu.r[20] = 1;
    cpu.r[22] = rom.cicSeed;

    _nextLine = clocksInScanline;
    _frame = 0;
    debugStatus.clock = debugStatus.frame = debugStatus.scanline = 0;
    debugStatus.pc = cpu.pc;
  }

  @override
  ExecResult exec(bool step) {
    final line = _advance(step);
    _updateResult(line);
    return _result;
  }

  @override
  ExecResult runFrame(int scanlines) {
    var line = false;
    graphics.settleIfReady();
    if (graphics.hasPendingStream) {
      if (graphics.waitsForCompute) {
        _updateResult(false);
        return _result..linesLeft = scanlines;
      }
      graphics.resumeStream();
      if (graphics.waitsForCompute && graphics.hasPendingStream) {
        _updateResult(false);
        return _result..linesLeft = scanlines;
      }
    }
    while (scanlines > 0) {
      if (graphics.waitsForCompute &&
          (graphics.hasPendingStream ||
              graphics.waitRequested ||
              (bus.scanline == scanlinesInFrame - 1 &&
                  graphics.overlapsVideoOutput))) {
        _updateResult(line);
        return _result..linesLeft = scanlines;
      }
      line = _advance(false, compiled: true);
      if (cpu.stopReason != null) break;
      if (line) scanlines--;
      if (graphics.waitsForCompute &&
          (graphics.hasPendingStream || graphics.waitRequested)) {
        _updateResult(line);
        return _result..linesLeft = scanlines > 0 ? scanlines : 1;
      }
    }
    _updateResult(line);
    return _result..linesLeft = 0;
  }

  /// the clocks a compiled or decoded batch may run before the next
  /// scanline, COMPARE match or audio event
  int get _batchBudget {
    var budget = math.min(_nextLine - cpu.clocks, cpu.clocksUntilCompare);
    if (bus.audioCycles > 0) budget = math.min(budget, bus.audioCycles);
    return budget;
  }

  @pragma('vm:prefer-inline')
  bool _advance(bool step, {bool compiled = false}) {
    final before = cpu.clocks;
    if (!step && cpu.idleLoop) {
      cpu.idle(_nextLine - cpu.clocks);
      jit?.recordIdle(cpu.clocks - before);
    } else if (!step && compiled && jit != null && !jit!.suspended) {
      if (!jit!.run(_batchBudget)) {
        jit!.recordCpuFallback();
        cpu.step();
      }
    } else if (!step && compiled && blockRunner != null) {
      if (!blockRunner!.run(_batchBudget)) cpu.step();
    } else {
      cpu.step();
    }
    bus.tick(cpu.clocks - before);
    var line = false;
    if (bus.scanline == scanlinesInFrame - 1 &&
        graphics.waitsForCompute &&
        graphics.overlapsVideoOutput) {
      return false;
    }
    if (cpu.clocks >= _nextLine) {
      _nextLine += clocksInScanline;
      bus.scanline++;
      if (bus.scanline == scanlinesInFrame) {
        bus.finishVideoField();
        bus.scanline = 0;
        _frame++;
      }
      if (bus.scanline * 2 == bus.vi[3].mask10) bus.interrupt(8);
      line = true;
    }
    return line;
  }

  void _updateResult(bool line) {
    debugStatus.clock = cpu.clocks;
    debugStatus.frame = _frame;
    debugStatus.scanline = bus.scanline;
    debugStatus.pc = cpu.pc;
    _result.elapsedClocks = cpu.clocks;
    _result.stopped = cpu.stopReason != null;
    _result.scanlineRendered = line;
  }

  @override
  void dispose() {
    graphics.computeSink = null;
    jit?.dispose();
  }

  @override
  set computeSink(ComputeSink? sink) => graphics.computeSink = sink;

  @override
  Future<void>? computeWait() => graphics.computeWait;

  static const _stateVersion = 4;
  int? _mediaHash;
  int get _media {
    final rom = _rom;
    if (rom == null) throw StateError('N64 ROM not loaded');
    return _mediaHash ??= stateMediaHash(rom.bytes);
  }

  @override
  int get stateMedia => _media;

  @override
  Uint8List saveState() {
    graphics.syncCompute(depth: true);
    final w = StateWriter('n64', _stateVersion, _media);
    w.section('n64');
    w.int64(_nextLine);
    w.int64(_frame);
    cpu.saveState(w);
    bus.saveState(w);
    graphics.saveState(w);
    audio.saveState(w);
    return w.take();
  }

  /// A state that fails after its header leaves the core partly loaded;
  /// reset it before running.
  @override
  void loadState(Uint8List state) {
    final s = StateReader(state, 'n64', _stateVersion, _media);
    graphics.syncCompute();
    // Compiled blocks and code protection belong to the replaced memory.
    jit?.reset();
    blockRunner?.invalidateAll();
    s.section('n64');
    _nextLine = s.int64();
    _frame = s.int64();
    cpu.loadState(s);
    bus.loadState(s);
    graphics.loadState(s);
    audio.loadState(s);
    s.end();
  }

  @override
  ImageBuffer imageBuffer() => bus.image();
  @override
  void onAudio(void Function(AudioBuffer) onAudio) {
    bus.onAudio = onAudio;
  }

  @override
  void setSram(Sram sram) {
    bus.sram = sram;
  }

  // The unified key order: the arrows are the D-pad, S Z X C are the C
  // buttons (up, left, down, right), the A key is A, the D key is B, W is
  // Z, Q is L, E is R and Enter is Start. The stick is an axis (IJKL).
  @override
  List<PadButton> get buttons => [
        PadButton.up,
        PadButton.down,
        PadButton.left,
        PadButton.right,
        const PadButton('C-up'), // S
        const PadButton('C-left'), // Z
        const PadButton('C-down'), // X
        const PadButton('C-right'), // C
        const PadButton('A'), // A
        const PadButton('B'), // D
        const PadButton('Z'), // W
        const PadButton('L'), // Q
        const PadButton('R'), // E
        PadButton.none, // 1
        PadButton.none, // 2
        PadButton.none, // 3
        PadButton.none, // 4
        PadButton.none, // R
        const PadButton('Start'), // Enter
        PadButton.none, // Shift
      ];
  @override
  // either stick drives the analog stick of the controller
  List<PadAxis> get axes => const [
        PadAxis.leftX,
        PadAxis.leftY,
        PadAxis.rightX,
        PadAxis.rightY,
      ];
  @override
  int programCounter(int cpuNo) => cpu.pc;
  @override
  int stackPointer(int cpuNo) => cpu.address(cpu.r[29]);
  @override
  (String, int) disasm(int cpuNo, int addr) {
    final opcode = bus.read(addr, 4);
    return (
      formatDisasm(addr.x8, opcode.x8, Vr4300Disasm.disasm(opcode, addr),
          codeWidth: 8),
      4
    );
  }

  @override
  TraceLog trace(int cpuNo) => TraceLog(
        cpu.pc,
        cpu.clocks,
        disasm(cpuNo, cpu.pc).$1,
        _traceRegisters(),
        [cpu.pc, ...cpu.r.map(cpu.address)],
        frame: _frame,
        scanline: bus.scanline,
        flow: traceMipsFlow(bus.read(cpu.pc, 4), cpu.pc, cpu.r, wide: true),
      );

  String _traceRegisters() => [
        registerRows([
          for (var i = 0; i < 32; i++) ('r$i', cpu.r[i]),
          ('HI', cpu.hi),
          ('LO', cpu.lo),
        ], bits: 64, perLine: 34),
        registerRows([
          for (var i = 0; i < 32; i++) ('CP0[$i]', cpu.cop0[i]),
        ], perLine: 32),
        registerRows([
          for (var i = 0; i < 32; i++)
            ('f$i', cpu.fpu.wide ? cpu.fpu.long(i) : cpu.fpu.word(i)),
        ], bits: cpu.fpu.wide ? 64 : 32, perLine: 32),
        'FCR31:${cpu.fpu.control.x8}',
      ].join(' ');
  @override
  String dump({
    bool showZeroPage = false,
    bool showSpriteVram = false,
    bool showStack = false,
    bool showApu = false,
  }) =>
      'N64 ${_rom?.title ?? ''} (Dart / task HLE)\n'
      'PC:${cpu.pc.hex} cycles:${cpu.clocks}\n'
      '${registerRows([
            for (var i = 0; i < 32; i++) ("r$i", cpu.r[i])
          ], bits: 64)}\n'
      '${registerRows([("HI", cpu.hi), ("LO", cpu.lo)], bits: 64)}\n'
      '${registerRows([
            for (var i = 0; i < 32; i++) ("CP0[$i]", cpu.cop0[i])
          ])}\n'
      '${registerRows([
            for (var i = 0; i < 32; i++)
              ("f$i", cpu.fpu.wide ? cpu.fpu.long(i) : cpu.fpu.word(i))
          ], bits: cpu.fpu.wide ? 64 : 32)}\n'
      'FCR31:${cpu.fpu.control.x8}\n'
      'RSP graphics:${graphics.tasks} triangles:${graphics.triangles} audio:${audio.tasks}\n'
      '${cpu.stopReason ?? ''}';
  @override
  int read(int cpuNo, int addr) => bus.read8(addr);
  @override
  List<int> get vram {
    graphics.syncCompute();
    return bus.ram;
  }
  @override
  ImageBuffer renderBg() => imageBuffer();
  @override
  List<String> spriteInfo() => [];
  @override
  ImageBuffer renderVram(bool useSecondBgColor, int paletteNo) => imageBuffer();
  @override
  ImageBuffer renderColorTable(int paletteNo) => ImageBuffer.empty();
}
