import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:cdrom_image/cdrom_image.dart';
import 'package:fnesemu_core/core_factory.dart';
import 'package:fnesemu_core/src/core.dart';
import 'package:fnesemu_core/src/core/dc/dc.dart';
import 'package:fnesemu_core/src/core/gba/gba.dart';
import 'package:fnesemu_core/src/core/gc/gc.dart';
import 'package:fnesemu_core/src/core/md/md.dart';
import 'package:fnesemu_core/src/core/n64/n64.dart';
import 'package:fnesemu_core/src/core/ng/ng.dart';
import 'package:fnesemu_core/src/core/ng/rom.dart';
import 'package:fnesemu_core/src/core/ps/ps.dart';
import 'package:fnesemu_core/src/core/ps2/ps2.dart';
import 'package:fnesemu_core/src/core/ps2/ps2.dart';
import 'package:fnesemu_core/src/core/psp/psp.dart';
import 'package:fnesemu_core/src/core/ss/ss.dart';
import 'package:fnesemu_core/src/field_output.dart';
import 'package:fnesemu_core/src/input_sequence.dart';
import 'package:fnesemu_core/src/pad_button.dart';
import 'package:fnesemu_core/src/pad_source.dart';
import 'package:fnesemu_core/src/sram.dart';
import 'package:fnesemu_core/src/types.dart';
import 'package:fnesemu_core/src/util/state.dart';
import 'package:image/image.dart' as img;

import '../cdrom_drive.dart';
import '../local_disc.dart';
import '../ps_io.dart';
import 'gpu_sink.dart';
import 'media_decoder.dart';
import 'options.dart';

/// the options that set up the core, shared by the subcommands that run it
const mediaValued = {
  "--bios",
  "--boot",
  "--exe",
  "--input",
  "--jit",
  "--jit-cop1",
  "--ss-slice-clocks",
  "--dc-profile",
  "--dc-drive-format",
  "--dc-boot-disc",
  "--32x-slice-clocks",
  "--deinterlace"
};
const mediaFlags = {
  "--fast-boot",
  "--fixed-clock",
  "--log-cd",
  "--jit-stats",
  "--frame-runner",
  "--media-decoder",
  "--gpu"
};
const mediaAliases = {
  "-b": "--bios",
  "-3": "--boot",
  "-x": "--exe",
  "-i": "--input",
  "-r": "--frame-runner",
};

const mediaUsage = """
  <core> <rom|bios> [disc]   the core (nes fds pce md mdcd 32x ps ps2 ss snes gb gba n64
                             sms mk3 smstms gg ws wsc dc psp) and its media;
                             psp and gc take an executable, or a disc image alone
  -i, --input SEQ    the button presses, in the syntax of lib/src/input_sequence.dart
  -b, --bios FILE    gba / fds: BIOS; dc: flash image (positional media is boot ROM)
  -3, --boot A,B,C   32x: the boot roms (main 256B, master 2048B, slave 1024B)
  -x, --exe FILE     ps: run this PS-EXE after the BIOS boot
  --fast-boot        ps: skip the logo animation of the BIOS
  --fixed-clock      ss: the real time clock always reads 2000-01-01
  --log-cd           ss: log the commands of the CD block
  --32x-slice-clocks N  32x: CPU quantum (default 64; 1 selects legacy; requires --jit)
  --ss-slice-clocks N  ss: experimental CPU quantum (default 64; requires --jit)
  --dc-profile diagnostic  dc: legacy probe timing/pins with provisional audio
  --dc-drive-format HEX  dc: explicit diagnostic drive-format override
  --dc-boot-disc N   dc: after frame N, inserts the disc, loads its unscrambled
                     program and enters it through the original IP.BIN bootstrap
                     (a diagnostic boot from a bios state saved without a disc;
                     the drive format defaults to 80; resume later states
                     without this option)
  --jit on|off      select native compilation for ps, ps2, n64, ss, 32x, dc, psp or gc
  -r, --frame-runner run whole frames inside the core instead of exec()
  --media-decoder    decodes the movies and music of the media with
                     mp_media_decoder (psp)
  --gpu              runs the video chips on the compute GPU as the app does
                     (ps2, dc, psp, n64, gc); FNESEMU_GPU_ADAPTER picks the adapter
  --deinterlace M    weave (default), bob or adaptive: how ps, snes, md, ss, ps2,
                     n64 and dc fill the missing rows of an interlaced picture""";

/// the value of --deinterlace
Deinterlace parseDeinterlace(String? value) => value == null
    ? Deinterlace.weave
    : Deinterlace.values.asNameMap()[value] ??
        (throw UsageError("--deinterlace is weave, bob or adaptive: $value"));

/// the core name and the media files of the positional arguments
(String, List<String>) coreAndFiles(Options o) {
  if (o.positional.length < 2) throw UsageError("the core and its media");
  return (o.positional.first, o.positional.sublist(1));
}

/// creates the core of [name] as the gui does
Core createCore(String name) =>
    name == "ps" ? createPsForTools() : CoreFactory.of(name);

/// the button names of [core], in the order of the pad
/// the name of the button that resets the core (the sram stays), which every
/// core has after its own buttons
const resetButton = "Reset";

/// An analog axis is driven by two names after the buttons: `<axis>-` holds
/// it at -1.0 (left / up) and `<axis>+` at 1.0 (right / down).
List<String> buttonNames(Core core) => [
      ...core.buttons.map((b) => b.name),
      for (final a in core.axes) ...["${a.name}-", "${a.name}+"],
      resetButton,
    ];

/// the presses of [input]; an error in it ends the runner
List<(int, int, int)> readPresses(String? input, List<String> buttons) {
  try {
    return resolveInput(input ?? "", buttons);
  } on InputError catch (e) {
    stderr.writeln(e);
    exit(64);
  }
}

/// a core with its media and input, run frame by frame
class Session {
  WgpuComputeSink? computeSink;
  final String name;
  final Core core;
  final SimpleCdromDrive? drive;
  final PadPlayer pad;
  final List<String> buttons;
  final List<PadButton> _pads;

  /// the controller state that the core reads
  final input = PadState();
  final bool frameRunner;

  /// dc: the frame after which the disc program is booted
  int? dcBootFrame;

  /// the frames run so far, kept by the core so that a state restores it
  int get frame => core.elapsedFrames;
  set frame(int value) => core.elapsedFrames = value;
  int _lines = 0;

  /// the audio output as 16bit pcm, when it is recorded
  final pcm = BytesBuilder();
  int sampleRate = 0, channels = 0;
  double peak = 0;

  Session._(this.name, this.core, this.drive, this.pad, this.buttons,
      this.frameRunner)
      : _pads = core.buttons {
    core.input = input;
  }

  /// loads the media of [o] into the core of [name]; with [recordAudio],
  /// keeps the audio output in [pcm]
  static Future<Session> open(String name, List<String> files, Options o,
      {bool recordAudio = true, bool computeMetrics = false}) async {
    final mode = o["--jit"];
    if (mode != null && mode != "on" && mode != "off") {
      throw UsageError("--jit takes on or off");
    }
    // bench --warmup-jit on builds the compiled backend even when the timed
    // part uses the interpreter.
    final profileCpu = o.flag('--profile-cpu');
    if (profileCpu && mode == null) {
      throw UsageError('--profile-cpu requires --jit on|off');
    }
    final enabled = mode == "on" || o["--warmup-jit"] == "on" || profileCpu;
    final cop1 = o["--jit-cop1"] ?? "native";
    if (!const ['off', 'transfers', 'native', 'helpers'].contains(cop1)) {
      throw UsageError('--jit-cop1 takes off, transfers, native or helpers');
    }
    if (o["--jit-cop1"] != null && (name != 'n64' || !enabled)) {
      throw UsageError('--jit-cop1 requires n64 --jit on');
    }
    if (o.flag('--jit-stats') && (name != 'n64' || !enabled)) {
      throw UsageError('--jit-stats requires n64 --jit on');
    }
    final slice = o.integer('--ss-slice-clocks', 64);
    if (o['--ss-slice-clocks'] != null &&
        (name != 'ss' || mode == null || slice <= 0)) {
      throw UsageError(
          '--ss-slice-clocks requires ss --jit on|off and a positive value');
    }
    final expansionSlice = o.integer('--32x-slice-clocks', 64);
    if (o['--32x-slice-clocks'] != null &&
        (name != '32x' || mode == null || expansionSlice <= 0)) {
      throw UsageError(
          '--32x-slice-clocks requires 32x --jit on|off and a positive value');
    }
    final dcProfile = o['--dc-profile'];
    final dcFormat = o['--dc-drive-format'];
    if (dcProfile != null && (name != 'dc' || dcProfile != 'diagnostic')) {
      throw UsageError('--dc-profile takes diagnostic and requires dc');
    }
    final driveFormat =
        dcFormat == null ? null : int.tryParse(dcFormat, radix: 16);
    if (dcFormat != null &&
        (name != 'dc' ||
            driveFormat == null ||
            driveFormat < 0 ||
            driveFormat > 255)) {
      throw UsageError('--dc-drive-format requires dc and a hexadecimal byte');
    }
    final dcBoot = o['--dc-boot-disc'];
    final dcBootFrame = dcBoot == null ? null : int.tryParse(dcBoot);
    if (dcBoot != null &&
        (name != 'dc' || dcBootFrame == null || dcBootFrame < 0)) {
      throw UsageError('--dc-boot-disc requires dc and a frame number');
    }
    final core = mode == null
        ? dcProfile == 'diagnostic'
            ? (Dc(bootBringUp: false)
              ..bus.g1.bypassBiosVerification = true
              ..bus.aica.dsp.diagnosticBypassUnsupportedProgram = true
              ..bus.aica.sound.diagnosticByteAddressAdpcm = true
              ..bus.aica.sound.diagnosticFilterApproximation = true)
            : createCore(name)
        : switch (name) {
            "ps" => Ps(jit: enabled),
            "n64" => N64(
                jit: enabled,
                jitStatistics: o.flag("--jit-stats"),
                jitCop1: cop1 != "off",
                jitNativeFpu: cop1 == "native",
                jitFpu: o["--jit-cop1"] == "helpers"),
            "ss" => Ss(jit: enabled, sliceClocks: slice),
            "psp" => Psp(jit: enabled),
            "gc" => Gc(jit: enabled),
            "ps2" => Ps2(jit: enabled),
            "32x" => Md(
                expansionBoot: true,
                sh2Jit: enabled,
                sh2SliceClocks: expansionSlice),
            "dc" when dcProfile == null => Dc(
                bootBringUp: const bool.fromEnvironment('DC_BOOT_BRINGUP',
                    defaultValue: true),
                jit: enabled),
            _ => throw UsageError(
                "--jit supports ps, ps2, n64, ss, 32x, dc, psp and gc"),
          };
    if (profileCpu && mode == 'off') core.jitSuspended = true;
    if (core is Dc) {
      core.bus.opticalDrive.diagnosticFormatOverride =
          driveFormat ?? (dcBootFrame != null ? 0x80 : null);
    }
    final buttons = buttonNames(core);
    final pad = PadPlayer(readPresses(o["--input"], buttons), buttons.length);
    core.setSram(Sram());
    WgpuComputeSink? sink;
    if (o.flag("--gpu")) {
      sink = WgpuComputeSink.open(
              adapter: Platform.environment["FNESEMU_GPU_ADAPTER"] ?? "") ??
          (throw UsageError("--gpu: no compute GPU"));
      sink.metricsEnabled = computeMetrics;
      core.computeSink = sink;
    }

    final bios = o["--bios"];
    if (bios != null && core is! Dc) {
      if (core is Ng) {
        final paths = bios.split(",");
        final data = paths.map((f) => File(f).readAsBytesSync()).toList();
        final names = paths.map((f) => File(f).uri.pathSegments.last).toList();
        core.setBios(NgBios.fromFiles(data, names: names));
      } else {
        if (core is! Gba && name != "fds") {
          throw UsageError("--bios is for gba, fds and ng");
        }
        core.setBiosFiles([File(bios).readAsBytesSync()]);
      }
    }
    final boot = o["--boot"];
    if (name == "32x") {
      if (boot == null) throw UsageError("32x needs --boot");
      final roms =
          boot.split(",").map((f) => File(f).readAsBytesSync()).toList();
      (core as Md)
          .setExpansionBootRoms(main: roms[0], master: roms[1], slave: roms[2]);
    }
    // psp and gc boot the boot file of a disc given alone, without an
    // executable
    final discOnly = (core is Psp || core is Gc) &&
        files.length == 1 &&
        DiscFileKind.of(files[0]) == DiscFileKind.image;
    final discFile = discOnly ? files[0] : files.length > 1 ? files[1] : null;
    SimpleCdromDrive? drive;
    if (discFile != null) {
      drive = SimpleCdromDrive();
      await drive.insert(localDisc(discFile));
      if (!drive.status.isReady) throw "cannot read disc: $discFile";
    }
    // the md cdrom core needs the disc before the bios
    if (name == "mdcd" && drive != null) await core.setCdromDrive(drive);
    if (core is Dc) {
      final path = files[0].toLowerCase();
      if (path.endsWith('.dc') || path.endsWith('.dc.zip')) {
        if (bios != null) {
          throw UsageError('dc --bios supplies flash alongside a boot ROM');
        }
        core.setRom(loadRom(files[0]));
      } else {
        core.setBiosFiles([
          loadRom(files[0]),
          if (bios != null) File(bios).readAsBytesSync(),
        ]);
      }
    } else if (core is Ps) {
      core.fastBoot = o.flag("--fast-boot"); // patches the bios when it is set
      core.setBiosFiles([loadRom(files[0])]);
    } else if (core is Ps2) {
      if (o.flag("--fast-boot")) throw UsageError("--fast-boot is for ps");
      core.setBiosFiles([loadRom(files[0])]);
    } else if (!discOnly) {
      if (o.flag("--fast-boot")) throw UsageError("--fast-boot is for ps");
      core.setRom(loadRom(files[0]));
    }
    // a boot after a disc-less bios state attaches the disc at the boot
    if (name != "mdcd" && drive != null && dcBootFrame == null) {
      await core.setCdromDrive(drive);
    }
    // ps2 looks up the media type and the disc ID in the background. Wait for
    // the lookups, so that the result does not depend on how soon the first
    // frame starts (a server waits for its first request).
    if (core is Ps2 && drive != null) {
      await core.discLookup;
    }
    // gba boots from setRom; a reset afterwards drops the boot state
    if (name != "gba" && name != "mdcd" && name != "32x") core.reset();
    if (core is Ss) {
      core.cdblock.log = o.flag("--log-cd");
      if (o.flag("--fixed-clock")) core.smpc.clock = () => DateTime(2000, 1, 1);
    } else if (o.flag("--fixed-clock") || o.flag("--log-cd")) {
      throw UsageError("--fixed-clock and --log-cd are for ss");
    }
    final exe = o["--exe"];
    if (exe != null) core.setRom(File(exe).readAsBytesSync());
    if (o.flag("--media-decoder")) core.mediaDecoder = openMediaDecoder();
    final deinterlace = parseDeinterlace(o["--deinterlace"]);
    for (final output in core.fieldOutputs) {
      output.mode = deinterlace;
    }

    final session =
        Session._(name, core, drive, pad, buttons, o.flag("--frame-runner"))
          ..computeSink = sink
          ..dcBootFrame = dcBootFrame;
    if (dcBootFrame != null && drive == null) {
      throw UsageError('--dc-boot-disc requires a disc');
    }
    if (recordAudio) core.onAudio(session.record);
    if (enabled && !core.jitEnabled) {
      core.dispose();
      throw StateError("Native JIT unavailable");
    }
    return session;
  }

  /// keeps [buf] in [pcm]
  void record(AudioBuffer buf) {
    sampleRate = buf.sampleRate;
    channels = buf.channels;
    for (final s in buf.buffer) {
      if (s.abs() > peak) peak = s.abs();
      final v = (s.clamp(-1.0, 1.0) * 32767).round();
      pcm.addByte(v & 0xff);
      pcm.addByte((v >> 8) & 0xff);
    }
  }

  /// counts the scanline that [r] rendered; true when it ends a frame
  bool endsFrame(ExecResult r) {
    if (!r.scanlineRendered) return false;
    if (++_lines < core.scanlinesInFrame) return false;
    _lines = 0;
    return true;
  }

  /// the scanlines of the frame that the core has not run: it stopped to
  /// wait for [Core.computeWait]
  int _linesLeft = 0;

  /// true when [execFrame] stopped before the end of the frame
  bool get frameLeft => _linesLeft > 0;

  /// runs the core to the end of the next frame, or of the frame it stopped
  /// in ([frameLeft]); false when the core stopped
  bool execFrame() {
    if (frameRunner) {
      final r = core.runFrame(
          _linesLeft > 0 ? _linesLeft : core.scanlinesInFrame);
      _linesLeft = r.linesLeft;
      return !r.stopped;
    }
    while (true) {
      final r = core.exec(false);
      if (r.stopped) return false;
      if (endsFrame(r)) return true;
    }
  }

  /// counts the frame, waits for the disc and applies the presses
  Future<void> endFrame() async {
    frame++;
    // sectors are read in the background: wait for them at each frame so
    // that the result does not depend on the speed of the disc
    await drive?.settle();
    final core = this.core;
    if (core is Dc && frame == dcBootFrame) {
      core.setCdromDrive(drive!);
      final boot = await core.bootUnscrambledDisc(waitForSector: drive!.settle);
      stderr.writeln("booted ${boot.name} (${boot.program.length} bytes) "
          "after frame $frame");
    }
    pad.step(frame, (b, down) {
      final axes = core.axes;
      if (b == _pads.length + axes.length * 2) {
        if (down) core.reset();
      } else if (b >= _pads.length) {
        final axis = axes[(b - _pads.length) ~/ 2];
        final dir = (b - _pads.length).isEven ? -1.0 : 1.0;
        // releasing one direction leaves the other if both are held
        input.setAxis(0, axis, down ? dir : 0);
      } else {
        down ? input.press(0, _pads[b]) : input.release(0, _pads[b]);
      }
    });
  }

  /// awaits what the core stopped for and runs the rest of the frame, as
  /// the app does; false when the core stopped
  Future<bool> finishFrame() async {
    while (_linesLeft > 0) {
      await core.computeWait();
      if (!execFrame()) return false;
    }
    return true;
  }

  /// runs the next frame; false when the core stopped
  Future<bool> stepFrame() async {
    if (!execFrame() || !await finishFrame()) return false;
    await endFrame();
    return true;
  }

  /// Writes the core state after [frame] to [path]; its header keeps the
  /// frame, as the states of the app do.
  void saveState(String path) =>
      File(path).writeAsBytesSync(core.saveState(), flush: true);

  /// Restores a state from [saveState] or the app; the input continues from
  /// the frame in its header.
  void loadState(String path) {
    final bytes = File(path).readAsBytesSync();
    core.loadState(bytes);
    frame = StateHeader.of(bytes).frame;
    pad.seek(frame);
  }

  /// the recorded audio as a wav file
  Uint8List wav() => wavBytes(pcm.toBytes(), sampleRate, channels);
}

/// the path of the png of [frame] in [dir]
String framePath(String dir, int frame) =>
    "$dir/frame_${frame.toString().padLeft(5, "0")}.png";

Uint8List loadRom(String path) {
  final bytes = File(path).readAsBytesSync();
  if (!path.toLowerCase().endsWith(".zip")) return bytes;
  final archive = ZipDecoder().decodeBytes(bytes);
  final f = archive.files.firstWhere((f) => f.isFile);
  return Uint8List.fromList(f.content as List<int>);
}

void savePng(ImageBuffer buf, String path) {
  if (buf.width == 0) return;
  final image = img.Image.fromBytes(
      width: buf.width,
      height: buf.height,
      bytes: buf.buffer.buffer,
      numChannels: 4,
      order: img.ChannelOrder.rgba);
  File(path).writeAsBytesSync(img.encodePng(image));
}

/// 16bit pcm as a wav file
Uint8List wavBytes(Uint8List pcm, int rate, int channels) {
  final h = ByteData(44);
  void tag(int o, String s) {
    for (int i = 0; i < 4; i++) {
      h.setUint8(o + i, s.codeUnitAt(i));
    }
  }

  tag(0, "RIFF");
  h.setUint32(4, 36 + pcm.length, Endian.little);
  tag(8, "WAVE");
  tag(12, "fmt ");
  h.setUint32(16, 16, Endian.little);
  h.setUint16(20, 1, Endian.little);
  h.setUint16(22, channels, Endian.little);
  h.setUint32(24, rate, Endian.little);
  h.setUint32(28, rate * channels * 2, Endian.little);
  h.setUint16(32, channels * 2, Endian.little);
  h.setUint16(34, 16, Endian.little);
  tag(36, "data");
  h.setUint32(40, pcm.length, Endian.little);
  return Uint8List.fromList([...h.buffer.asUint8List(), ...pcm]);
}
