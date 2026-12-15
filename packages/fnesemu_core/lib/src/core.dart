import 'dart:async';
import 'dart:typed_data';

import 'cdrom_drive.dart';
import 'compute_sink.dart';
import 'core_debug.dart';
import 'field_output.dart' show FieldOutputConfig;
import 'media_decoder.dart';
import 'pad_button.dart';
import 'pad_source.dart';
import 'sram.dart';
import 'state.dart';
import 'types.dart';
import 'video_debug.dart';

/// Base contract for emulator cores. Optional features default to no output.
/// Timing, execution and ROM/reset operations must be implemented by a core.
/// A plain [Core] represents the unloaded state for the controller and GUI.
class Core extends CoreDebug {
  @override
  List<DebugVideoLayer> get videoLayers => [
        DebugVideoLayer('Framebuffer', (_) => DebugRaster.copy(imageBuffer()),
            kind: DebugLayerKind.framebuffer),
      ];

  /// Frequency of the clock domain used by execution results and frame timing.
  /// May change when software selects a different clock mode.
  int get systemClockHz => throw UnimplementedError('Core.systemClockHz');

  int get scanlinesInFrame => throw UnimplementedError('Core.scanlinesInFrame');
  int get clocksInScanline => throw UnimplementedError('Core.clocksInScanline');

  /// System clocks per frame in the current execution model and video mode.
  int get clocksPerFrame => clocksInScanline * scanlinesInFrame;

  /// exec 1 cpu instruction and render image/audio if it passed enough cycles
  /// returns current elapsed system clocks and bool - false when unimplemented instruction is found
  ExecResult exec(bool step) => throw UnimplementedError('Core.exec');

  /// Executes until [scanlines] scanlines have been rendered, or execution
  /// stops. The returned clocks and flags belong to the last instruction.
  /// Used during normal execution; cores may override with a faster loop.
  /// A nonpositive count executes nothing and returns zero elapsed clocks.
  ExecResult runFrame(int scanlines) {
    var result = ExecResult(0, false, false);
    while (scanlines > 0) {
      result = exec(false);
      if (result.stopped) return result;
      if (result.scanlineRendered) scanlines--;
    }
    return result;
  }

  /// returns screen image buffer
  ImageBuffer imageBuffer() => ImageBuffer.empty();

  // receives callback to push rendered audio buffer
  void onAudio(void Function(AudioBuffer) onAudio) {}

  /// Connects the drive and completes any media loading needed before boot.
  FutureOr<void> setCdromDrive(CdromDrive drive) {}

  /// sets the BIOS (system ROM) images supplied by the user. called before
  /// [setRom], or instead of it to boot the BIOS without a cartridge.
  /// cores without a BIOS ignore it
  void setBiosFiles(List<Uint8List> files) {}

  /// set sram storage interface
  void setSram(Sram sram) {}

  /// runs the video chip on the host GPU in the cores that support it;
  /// null draws in the core. other cores ignore it
  set computeSink(ComputeSink? sink) {}

  /// The outputs of the interlaced pictures of the core, to configure how
  /// their missing rows are shown. The core makes the fields and does not read
  /// the setting; a core without interlaced output has none.
  List<FieldOutputConfig> get fieldOutputs => const [];

  /// Prepares reusable compute resources before BIOS and media loading.
  /// Cores that need loaded media defer attachment to [computeSink].
  void prepareComputeSink(ComputeSink? sink) {}

  /// decodes the movies and the music of the media in the cores that play
  /// them; null plays them without a picture or sound. other cores ignore
  /// it
  set mediaDecoder(MediaDecoder? decoder) {}

  /// Asks for the results on the GPU that the core needs before it runs on
  /// or saves a state, when the sink cannot wait by itself
  /// ([ComputeSink.waits] is false), and returns the future that completes
  /// when they are on the host; null when there are none. A [runFrame] may
  /// return with [ExecResult.linesLeft] scanlines not run; the caller then
  /// awaits this before it runs the rest. The caller also awaits it before
  /// [saveState].
  Future<void>? computeWait() => null;

  String get computeWaitReason => 'compute';
  Map<String, int> get computeStartupMetrics => const {};

  /// releases what the core holds outside the Dart heap; the core is not
  /// used afterwards
  void dispose() {}

  /// The frames the core has run since it started, counted by its runner
  /// ([CoreController] or a headless session). A state keeps it in its
  /// header ([StateHeader.frame]) and the runner restores it with the state,
  /// so that frame numbers, such as those of an input sequence, go on.
  int elapsedFrames = 0;

  /// Saves the logical emulation state at a frame boundary, for restoring
  /// into a new instance of the same core with the same media. Cores
  /// without state support throw [UnsupportedError].
  Uint8List saveState() => throw UnsupportedError('Core.saveState');

  /// Restores a state from [saveState]; throws a StateMismatch for another
  /// core, media or format version. Callbacks, media and configuration of
  /// this instance are kept.
  void loadState(Uint8List state) => throw UnsupportedError('Core.loadState');

  /// The media identity that [saveState] writes in the [StateHeader], for
  /// finding the media of a saved state. Cores may override it with a way
  /// that does not save the whole state.
  int get stateMedia => StateHeader.of(saveState()).media;

  /// handles reset button events
  void reset() => throw UnimplementedError('Core.reset');

  /// the controllers of the core are read through this port
  final padPort = PadPort();

  /// sets where the core reads the controllers from
  set input(PadSource source) => padPort.source = source;

  /// returns the buttons of the controller, each with the position on a
  /// generic controller that the core suggests for it ([PadSlot]). The GUI
  /// binds the keyboard, the touch pad and the gamepads to the positions.
  /// The analog sticks are not buttons: they are [axes]. A core may return
  /// another list when its controller changes, such as on a screen rotation.
  List<PadControl> get controls => const [];

  /// the buttons of [controls]
  List<PadButton> get buttons => [for (final c in controls) c.button];

  /// returns list of analog axes, empty for a core without analog input
  List<PadAxis> get axes => const [];

  // loads an rom file.
  // throws exception if the mapper type of the rom file is not supported.
  void setRom(Uint8List body) => throw UnimplementedError('Core.setRom');
}

/// Keys of the persistent storage are `<core>/<kind>/<name>`, except for the
/// settings which do not belong to a core: `settings/<name>`.
///
/// kinds:
///   sram   - battery backup RAM, memory cards
///   bios   - system ROM images supplied by the user
///   keymap - key assignments
///   settings - application settings stored as UTF-8 text (no core)
class StorageKey {
  static const sram = "sram";
  static const bios = "bios";
  static const keymap = "keymap";
  static const settings = "settings";

  static String of(String core, String kind, String name) =>
      "$core/$kind/$name";

  static String setting(String name) => "$settings/$name";

  static String kindOf(String key) {
    if (key.startsWith("$settings/")) return settings;
    final parts = key.split("/");
    return parts.length >= 3 ? parts[1] : "";
  }
}
