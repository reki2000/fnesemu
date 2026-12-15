import 'dart:async';
import 'dart:convert';

import 'package:archive/archive.dart' show getCrc32;
import 'package:cdrom_image/cdrom_image.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:fnesemu_core/app_api.dart';
import 'package:mp_bigfile_picker/mp_bigfile_picker.dart';

import '../styles.dart';
import 'async_cdrom_drive.dart';
import 'benchmark.dart';
import 'compute_sink/compute_sink.dart';
import 'core_view.dart';
import 'debug/debug_controller.dart';
import 'debug/debug_pane.dart';
import 'debug/game_layout.dart';
import 'floating_game_menu.dart';
import 'frame_yield/frame_yield.dart';
import 'game_list.dart';
import 'gamepad_input.dart';
import 'host_info/host_info.dart';
import 'key_handler.dart';
import 'media_decoder/media_decoder.dart';
import 'pad_input.dart';
import 'recent_game.dart';
import 'rom_archive.dart';
import 'rom_directory.dart';
import 'rom_scanner.dart';
import 'sound_player.dart';
import 'state_slot.dart';
import 'state_slot_dialog.dart';
import 'storage.dart';
import 'ticker_image.dart';
import 'url_file/url_file.dart';

part 'benchmark_run.dart';
part 'loader.dart';

final _log = DebugLog('app');

class Config {
  final bool debug;
  const Config({
    this.debug = false,
  });

  String dump() {
    return "debug: $debug";
  }
}

class AppSnackBar {
  static final messengerKey = GlobalKey<ScaffoldMessengerState>();

  static void show(String message) {
    if (message.isEmpty) {
      return;
    }
    final messenger = messengerKey.currentState;
    if (messenger == null) {
      return;
    }
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 2)));
  }
}

class MyApp extends StatelessWidget {
  final String title;
  final Config config;
  final Storage storage;
  const MyApp(
      {super.key,
      required this.title,
      required this.storage,
      this.config = const Config()});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
        title: title,
        scaffoldMessengerKey: AppSnackBar.messengerKey,
        theme: ThemeData(
          primarySwatch: Colors.blue,
        ),
        home: MainPage(storage: storage, config: config));
  }
}

class MainPage extends StatefulWidget {
  final Config config;
  final Storage storage;
  final SoundPlayer? soundPlayer;
  const MainPage(
      {super.key,
      required this.storage,
      this.config = const Config(),
      this.soundPlayer});

  @override
  MainPageState createState() => MainPageState();
}

enum _DiscAction { eject, empty, select }

enum _SetupAction { gpu, deinterlace, resetOnDiscChange, benchmark }

enum _StateAction { save, load }

class MainPageState extends State<MainPage> {
  late final SoundPlayer _mPlayer;
  final _imageContainer = ImageContainer();
  late final KeyHandler _keyHandler;
  late final GamepadInput _gamepadInput;
  late final PadInput _padInput;
  late final AppLifecycleListener _inputLifecycle;
  late final CoreController _controller;
  late final Storage _storage;

  bool _menuOpen = true;
  bool _menuBusy = false;
  bool _menuTransition = false;
  bool _resumeAfterAction = false;
  bool get _hasGame => _controller.system.isNotEmpty;
  bool _debugRequested = false;
  final _debugGameWidth = ValueNotifier<double?>(null);
  bool get _debugging => _controller.debugger.state.showDebugView;

  String _romName = "";

  // the identity of the loaded game in the recent list (see
  // Storage.gameId); the state slots are keyed by it. null while no game
  // with an identity is loaded.
  String? _gameId;

  // the last frame the core rendered; kept for the state thumbnails
  ImageBuffer? _lastFrame;

  // true while a state save or load runs: the core stops and resumes
  // inside the operation, which must not open the menu, pause the sound
  // or toggle the key handler
  bool _stateOp = false;

  // disc images found in the directory selected from the disc menu
  final _openedFolders = <String, PickedDirectory>{};
  final _folderIds = Expando<String>();
  ScanResult? _scan;
  final _progress =
      ValueNotifier<ScanProgress?>(null); // not null while scanning
  bool _cancelScan = false;

  // shared by cores, the disc is kept across ROM loading
  final _drive = AsyncCdromDrive();

  final _coreSetupKey = GlobalKey<PopupMenuButtonState>();

  static const _gpuKey = "gpu";

  /// the description of the compute GPU; empty selects one automatically
  static const _gpuAdapterKey = "gpuAdapter";

  // runs the video chip of the cores that support it on the GPU; opened when
  // the GPU setting first selects it, null if it cannot be
  ComputeSink? _compute;
  bool _computeOpened = false;
  // whether [prepareComputeSink] finished; the Web opens its GPU only after
  bool _computePrepared = false;

  // the GPUs that wgpu-native found, listed when the GPU dialog first opens
  List<String>? _adapters;

  String get _adapter => _storage.setting(_gpuAdapterKey) ?? "";

  ComputeSink? _openCompute() {
    if (!_computePrepared) return null;
    if (!_computeOpened) {
      _computeOpened = true;
      _compute = openComputeSink(
          adapter: _adapter,
          onError: (reason) {
            _log.warn("compute GPU is not available: $reason");
            AppSnackBar.show("compute GPU is not available");
          });
      if (_compute case final compute?) {
        _log.info("compute GPU: ${compute.name}");
      }
    }
    return _compute;
  }

  /// Closes the compute GPU, after the cores stopped using it, so that the
  /// next [_openCompute] opens the GPU of the setting.
  void _closeCompute() {
    _controller.computeSink = null;
    if (_compute case final compute?) closeComputeSink(compute);
    _compute = null;
    _computeOpened = false;
  }

  String get _gpuSetting => _storage.setting(_gpuKey) ?? "compute";

  static const _deinterlaceKey = "deinterlace";

  /// how the cores fill the missing rows of an interlaced picture; adaptive
  /// until the user selects another
  Deinterlace get _deinterlace =>
      Deinterlace.values.asNameMap()[_storage.setting(_deinterlaceKey)] ??
      Deinterlace.adaptive;

  static String _deinterlaceName(Deinterlace mode) => switch (mode) {
        Deinterlace.weave => 'Weave',
        Deinterlace.bob => 'Bob',
        Deinterlace.adaptive => 'Adaptive',
      };

  Future<void> _selectDeinterlace() async {
    final selected = await showDialog<Deinterlace>(
        context: context,
        builder: (context) => SimpleDialog(
                title: const Text('Deinterlace'),
                children: [
                  for (final mode in Deinterlace.values)
                    SimpleDialogOption(
                        onPressed: () => Navigator.pop(context, mode),
                        child: Text(_deinterlaceName(mode) +
                            (mode == _deinterlace ? '  (current)' : ''))),
                ]));
    if (selected == null) return;
    await _storage.setSetting(_deinterlaceKey, selected.name);
    _controller.deinterlace = selected;
  }

  static const _resetOnDiscChangeKey = "reset_on_disc_change";

  /// whether a disc inserted from the list resets the system and closes the
  /// menu; off, the disc is only inserted, as for the next disc of a game
  bool get _resetOnDiscChange =>
      _storage.setting(_resetOnDiscChangeKey) != "0";

  Future<void> _toggleResetOnDiscChange() => _storage.setSetting(
      _resetOnDiscChangeKey, _resetOnDiscChange ? "0" : "1");

  /// the renderer of the GPU setting that is available: "software" or
  /// "compute"
  String get _renderer =>
      _gpuSetting == "compute" && _openCompute() != null
          ? "compute"
          : "software";

  String get _rendererName =>
      _renderer == "compute" ? "Compute: ${_compute!.name}" : "Software";

  @override
  void initState() {
    super.initState();

    _mPlayer = widget.soundPlayer ?? SoundPlayer();

    _storage = widget.storage
      ..onEvent = AppSnackBar.show
      ..onSramSaved = _showSramSaved;

    _controller = CoreController(
        _onCoreStateChange,
        (buf) => _mPlayer.push(buf.buffer, buf.sampleRate, buf.channels),
        (buf) {
          _lastFrame = buf;
          _imageContainer.push(buf.buffer, buf.width, buf.height,
              buf.displayWidth,
              displayHeight: buf.displayHeight);
        },
        _storage,
        yieldEventLoop: frameYield);

    _debugRequested = widget.config.debug;

    _padInput = PadInput()..enabled = false;
    _controller.input = _padInput;
    final mediaDecoder = openMediaDecoder();
    _log.info("media decoders: ${mediaDecoder.name}");
    _controller.mediaDecoder = mediaDecoder;
    _controller.deinterlace = _deinterlace;
    _keyHandler = KeyHandler(controller: _controller, input: _padInput);
    _gamepadInput = GamepadInput(controller: _controller, input: _padInput)
      ..start();
    _inputLifecycle = AppLifecycleListener(
        onInactive: _padInput.clear,
        onHide: _padInput.clear,
        onPause: _padInput.clear);

    _restoreDiscFolder();

    // opening the compute GPU takes a moment, so it waits for the first frame
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (_gpuSetting == "compute") await _prepareCompute();
      if (!mounted) return;
      _applyGpu();
      setState(() {});
      await _benchmarkFromAddress();
    });

    _cdromWaitTimer = Timer.periodic(
        const Duration(milliseconds: 300), (_) => _tickCdromWait());

    _log.infoc(() => "initialized: ${widget.config.dump()}");
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncDebugVisibility();
  }

  void _syncDebugVisibility() {
    final size = MediaQuery.sizeOf(context);
    final visible = _debugRequested && size.width >= size.height;
    if (_controller.debugger.state.showDebugView != visible) {
      _controller.debugger.setDebugView(visible);
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    _debugGameWidth.dispose();
    unawaited(_controller.stop());
    ServicesBinding.instance.keyboard.removeHandler(_keyHandler.handle);
    _gamepadInput.stop();
    _inputLifecycle.dispose();
    _padInput.clear();
    _padInput.dispose();
    _sramSavedTimer?.cancel();
    _sramSaved.dispose();
    _cdromWaitTimer.cancel();
    _cdromWaitDots.dispose();
    _mPlayer.dispose();
    _imageContainer.dispose();
    _storage.dispose();
    super.dispose();
  }

  void _onCoreStateChange(CoreControllerState state) {
    if (!mounted) return;
    if (state.running) {
      if (!_stateOp && !_menuOpen && !_menuBusy) {
        unawaited(_mPlayer.resume());
        _enableKeyHandler();
      }
    } else if (!_stateOp) {
      // Pausing/stepping in the inspector keeps its controls accessible.
      // Explicit menu opening has already set _menuOpen before stopping.
      // A benchmark run keeps the menu closed until it completes.
      if (!_controller.debugger.state.showDebugView &&
          _benchmarkStatus.value == null) {
        _menuOpen = true;
      }
      _mPlayer.pause();
      _disableKeyHandler();
    }

    if (mounted) setState(() {});
  }

  void _disableKeyHandler() {
    _padInput.enabled = false;
    _padInput.clear();
    ServicesBinding.instance.keyboard.removeHandler(_keyHandler.handle);
  }

  void _enableKeyHandler() {
    _disableKeyHandler();
    _padInput.enabled = true;
    ServicesBinding.instance.keyboard.addHandler(_keyHandler.handle);
  }

  // action wrapper for state refresh
  void _do(Function() action) {
    // wrap both of async or sync function to catch error
    Future.microtask(action).catchError((e, st) {
      AppSnackBar.show(e.toString());
      _log.errorc(() => "$e\n$st");
    });

    setState(() {});
  }

  // the benchmark in progress and its status, shown over the game
  _BenchmarkRun? _benchmark;
  final _benchmarkStatus = ValueNotifier<String?>(null);

  static const _benchmarkMachineKey = 'benchmark_machine';

  /// runs the scenes of a benchmark archive with the menu closed, then
  /// shows the results
  Future<void> _selectBenchmark() async {
    final file = (await pickFiles(
            dialogTitle: 'Select a benchmark archive (.7z / .zip)'))
        ?.firstOrNull;
    if (file == null || !mounted) return;
    await _runBenchmark(file);
  }

  /// runs the benchmark archive at the URL of the `bench` parameter of the
  /// address of the page, and prints the results, so that a browser can be
  /// measured without the file dialog
  Future<void> _benchmarkFromAddress() async {
    final url = Uri.base.queryParameters['bench'];
    if (url == null) return;
    _benchmarkStatus.value = 'downloading';
    try {
      await _runBenchmark(await downloadFile(Uri.base.resolve(url)),
          printResults: true);
    } catch (e) {
      print('benchmark failed: $e');
      _benchmarkStatus.value = null;
    }
  }

  Future<void> _runBenchmark(RandomReadFile file,
      {bool printResults = false}) async {
    _benchmarkStatus.value = 'loading';
    setState(() => _menuOpen = false);
    // the scenes are timed without the filter, so that results compare
    // between builds and settings
    _controller.deinterlace = Deinterlace.weave;
    final List<BenchResult> results;
    final Map<String, Object?> host;
    BenchArchive? archive;
    try {
      archive = await BenchArchive.open(file);
      final scenes =
          BenchScene.parse(utf8.decode(await archive.read('bench.json')));
      host = {...await hostInfo(), 'gpu': _rendererName};
      final run = _benchmark = _BenchmarkRun(
          this, archive, (s) => _benchmarkStatus.value = s, host);
      await _stop();
      _disableKeyHandler();
      results = await run.run(scenes);
    } finally {
      _controller.deinterlace = _deinterlace;
      await archive?.close();
      _benchmark = null;
      _benchmarkStatus.value = null;
      // the core of the last scene is loaded, outside of any game
      _gameId = null;
      _nextDisc = null;
      _romName = '';
      if (mounted) setState(() => _menuOpen = true);
    }
    if (printResults) {
      final lines = BenchResult.lines(results,
          machine: _storage.setting(_benchmarkMachineKey) ?? benchPlatform,
          build: AppBuild.current,
          date: DateTime.now(),
          host: host);
      for (final line in [...lines.split('\n'), 'done']) {
        print('benchmark $line');
      }
    }
    if (!mounted) return;
    await showDialog<void>(
        context: context,
        builder: (_) => BenchResultsDialog(
            results: results,
            machine: _storage.setting(_benchmarkMachineKey) ?? benchPlatform,
            date: DateTime.now(),
            host: host,
            onMachine: (machine) =>
                _storage.setSetting(_benchmarkMachineKey, machine)));
  }

  Future<void> _openMenu() async {
    if (_menuBusy || _menuTransition) return;
    setState(() {
      _menuOpen = true;
      _menuTransition = true;
    });
    _disableKeyHandler();
    try {
      await _stop();
    } finally {
      if (mounted) setState(() => _menuTransition = false);
    }
  }

  Future<void> _resumeFromMenu() async {
    if (!_hasGame ||
        _menuBusy ||
        _menuTransition ||
        _progress.value != null ||
        !(ModalRoute.of(context)?.isCurrent ?? false)) {
      return;
    }
    setState(() => _menuTransition = true);
    try {
      await _mPlayer.resume();
      if (!mounted) return;
      setState(() => _menuOpen = false);
      _controller.run();
    } finally {
      if (mounted) setState(() => _menuTransition = false);
    }
  }

  void _toggleMenu() => _do(_menuOpen ? _resumeFromMenu : _openMenu);

  // File pickers and nested settings keep the background resume gesture
  // disabled until the entire action has completed, including cancellation.
  void _menuAction(Future<void> Function() action) {
    if (_menuBusy || _menuTransition || _progress.value != null) return;
    setState(() => _menuBusy = true);
    _do(() async {
      try {
        await action();
      } catch (_) {
        _resumeAfterAction = false;
        rethrow;
      } finally {
        if (mounted) setState(() => _menuBusy = false);
      }
      if (!mounted) return;
      if (_resumeAfterAction) {
        _resumeAfterAction = false;
        await _resumeFromMenu();
      }
    });
  }

  Future<void> _openRomFile(RomFile item) async {
    final scan = _scan;
    if (scan == null) return;
    final (isDisc, system) = await _discSystemOf(item, scan);
    if (isDisc) {
      await _insertItem(item, system: system);
      return;
    }
    final file = scan.folder.open(item.path);
    late Uint8List data;
    try {
      final length = await file.length();
      // a disc image in a zip is ignored, before reading the whole zip
      if (isZip(item.path) &&
          hasDiscImage(await zipEntryNames(length, file.read))) {
        AppSnackBar.show("CD-ROM images in a zip are not supported");
        return;
      }
      data = await file.read(0, length);
    } finally {
      await file.close();
    }
    final (rom, name) = unpackRom(data, item.path);
    await _boot(CoreFactory.systemOfFile(name, rom),
        rom: rom, name: name, folder: _folderHistoryKey(scan), path: item.path);
  }

  /// whether [item] is a disc image, with its system if it is already known.
  /// a file which can be either a disc or a ROM by its name is read to find a
  /// core which takes it as a disc, and the system found is reused to start
  /// the disc without identifying it again.
  Future<(bool, CoreSystem?)> _discSystemOf(
      RomFile item, ScanResult scan) async {
    switch (DiscFileKind.of(item.path)) {
      case DiscFileKind.image:
        return (true, null);
      case DiscFileKind.maybeImage:
        final drive = AsyncCdromDrive();
        try {
          await drive.insert(scan.sourceOf(item));
          final system = drive.status.isReady
              ? await CoreFactory.systemOfDisc(drive)
              : null;
          return (system != null, system);
        } finally {
          await drive.eject();
        }
      default:
        return (false, null);
    }
  }

  /// replaces the running core with [system] booted with its BIOS and [rom].
  /// without [rom], the system boots its BIOS (and the disc in the drive).
  /// the game runs after the boot if [run], by default unless the app was
  /// started for debugging.
  Future<bool> _boot(CoreSystem system,
      {Uint8List? rom,
      required String name,
      String? folder,
      String? path,
      bool? run}) async {
    final watch = Stopwatch()..start();
    final bios = await _storage.bios(system.id);
    _log.infoc(() => "loaded the BIOS of ${system.id} "
        "in ${watch.elapsedMilliseconds}ms");
    if (!mounted) return false;
    if (system.biosRequired && bios.isEmpty) {
      AppSnackBar.show("set the BIOS of ${system.name} from Setup");
      _coreSetupKey.currentState?.showButtonMenu();
      return false;
    }

    watch.reset();
    await _controller.init(system.id, rom: rom, bios: bios, drive: _drive);
    // The drive survives core changes; the previous core's pending reads and
    // seeks must not keep the loading indicator visible on the new core.
    _drive.clearPendingWait();
    _cdromWaitDots.value = 0;
    _log.infoc(() => "initialized ${system.id} "
        "in ${watch.elapsedMilliseconds}ms");

    _keyHandler.init();
    _gamepadInput.init();
    _nextDisc = null;
    _romName = name;
    // a disc boot gets its identity from _insertItem, which records the
    // recent entry of the disc
    _gameId = rom == null
        ? null
        : Storage.gameId(system.id, name, rom: rom, folder: folder);
    if (rom != null) {
      await _storage.recordRecent(system.id, name,
          rom: rom, folder: folder, path: path);
    }

    AppSnackBar.show("loaded: $name");

    if (run ?? !widget.config.debug) await _runGame();
    return true;
  }

  /// runs the game when the menu action in progress ends, or now
  Future<void> _runGame() async {
    if (_menuBusy) {
      _resumeAfterAction = true;
    } else {
      await _resumeFromMenu();
    }
  }

  Future<void> _prepareCompute() async {
    await prepareComputeSink();
    _computePrepared = true;
  }

  void _applyGpu() =>
      _controller.computeSink = _renderer == "compute" ? _compute : null;

  /// lets the user select the renderer of the 3D renders of the cores: the
  /// software renderer, or one of the GPUs that wgpu-native finds
  Future<void> _selectGpu() async {
    await _prepareCompute();
    if (!mounted) return;
    final adapters = _adapters ??= computeAdapters();
    final current = _renderer;
    final currentAdapter = current == "compute" ? _adapter : null;
    final selected = await showDialog<(String, String)>(
        context: context,
        builder: (context) => SimpleDialog(title: const Text('GPU'), children: [
              for (final (renderer, adapter, name, detail) in [
                ("software", "", 'Software', null),
                (
                  "compute",
                  "",
                  'Compute: automatic',
                  currentAdapter == "" ? _compute?.name : 'the first GPU'
                ),
                for (final a in adapters) ("compute", a, 'Compute', a),
                if (adapters.isEmpty)
                  ("compute", "", 'Compute', 'wgpu-native found no GPU'),
              ])
                SimpleDialogOption(
                    onPressed: () =>
                        Navigator.of(context).pop((renderer, adapter)),
                    child: ListTile(
                        title: Text(name),
                        subtitle: detail == null ? null : Text(detail),
                        trailing: renderer == current &&
                                (renderer == "software" ||
                                    adapter == currentAdapter)
                            ? const Icon(Icons.check)
                            : null)),
            ]));
    if (selected == null) return;
    final (renderer, adapter) = selected;
    if (renderer == "compute" && adapter != _adapter) {
      _closeCompute();
      await _storage.setSetting(_gpuAdapterKey, adapter);
    }
    if (renderer == "compute" && _openCompute() == null) {
      if (mounted) setState(() {});
      return;
    }
    await _storage.setSetting(_gpuKey, renderer);
    _applyGpu();
    if (mounted) setState(() {});
  }

  /// lets the user select the BIOS files of [system] and saves them
  _selectBios(BiosSetup setup) async {
    final files = await _pickBiosFiles(
        multiple: setup.maxFiles > 1,
        dialogTitle: 'Select the BIOS of ${setup.name}');
    if (files == null) return;
    final existing = <String, List<BiosFile>>{};
    for (final system in setup.systems) {
      final data = await _storage.bios(system.id);
      final names = _storage.biosNames(system.id);
      existing[system.id] = [
        for (var i = 0; i < data.length && i < names.length; i++)
          (names[i], data[i])
      ];
    }
    final updates = setup.prepare(
        [for (final (data, name) in files) (name, data)],
        existing: existing);
    for (final update in updates.entries) {
      await _storage.setBios(update.key, update.value);
    }
    AppSnackBar.show('BIOS of ${setup.name}: ${_biosSummary(setup)}');
  }

  String _biosSummary(BiosSetup setup) => setup.summary({
        for (final system in setup.systems)
          system.id: _storage.biosNames(system.id),
      });

  // the directories selected last time, where the pickers open next time
  static const _lastBiosDirKey = "last_bios_dir";
  static const _lastRomDirKey = "last_game_dir";

  Future<List<(Uint8List, String)>?> _pickBiosFiles(
          {required bool multiple, required String dialogTitle}) =>
      _pickFiles(
          multiple: multiple,
          dialogTitle: dialogTitle,
          initialDirectory: _storage.setting(_lastBiosDirKey),
          onDirectory: (dir) => _storage.setSetting(_lastBiosDirKey, dir));

  /// plays the disc in the drive, whose game identity is [gameId]. a disc
  /// change never resets the running system: a system with a drive keeps
  /// running with the disc inserted, as on the real console, and a disc of
  /// another system boots on the next [_reset]. otherwise the system of the
  /// disc boots. returns the system of the disc, null if it is not played.
  Future<CoreSystem?> _startDisc(String name,
      {CoreSystem? system, required String Function(CoreSystem) gameId}) async {
    final watch = Stopwatch()..start();
    system ??= await CoreFactory.systemOfDisc(_drive);
    _log.infoc(() => "identified $name as ${system?.id} "
        "in ${watch.elapsedMilliseconds}ms");
    if (system == null) {
      _nextDisc = null;
      AppSnackBar.show("unknown disc: $name");
      return null;
    }

    final accepted = _controller.acceptsDisc(system);
    final running = CoreFactory.systemOrNull(_controller.system);
    if (accepted || running?.disc != null) {
      _nextDisc = accepted
          ? null
          : (_drive.status.discId, system, name, gameId(system));
      if (accepted) _gameId = gameId(system);
      AppSnackBar.show(accepted
          ? "inserted: $name"
          : "inserted: $name (${system.name} starts on reset)");
      _romName = name;
      _resumeAfterAction = !widget.config.debug;
      if (_resetOnDiscChange) await _reset();
      return system;
    }

    if (!await _boot(system, name: name)) return null;
    _gameId = gameId(system);
    return system;
  }

  /// the disc of another system inserted into the running system, with its
  /// drive disc id: the system boots on the next [_reset] while the disc
  /// stays in the drive
  (int, CoreSystem, String, String)? _nextDisc;

  static const _lastDiscDirKey = "disc_dir";

  // set once the directories of older histories are in the directory list
  static const _directoriesImportedKey = "directories_imported";

  /// scans the directory selected last time, if it can be opened again
  _restoreDiscFolder() async {
    final directories = _storage.romDirectories;
    final known = directories.map((entry) => entry.id).toSet();
    // Preserve directories of histories written before the directory registry,
    // once: a directory removed later must not come back from the histories.
    final legacy = _storage.setting(_directoriesImportedKey) != null
        ? <String?>[]
        : [
            _storage.setting(_lastDiscDirKey),
            ..._storage.recentGames.map((game) => game.folder),
          ];
    for (final key in legacy.whereType<String>()) {
      if (!known.add(key) || key.startsWith('web:')) continue;
      directories.add(RomDirectory(key, key.split('/').last, key, path: key));
    }
    for (final directory in directories) {
      try {
        final token = directory.restoreKey;
        final folder = token == null ? null : await restoreDirectory(token);
        if (!mounted) return;
        if (folder != null) {
          _openedFolders[directory.id] = folder;
          _folderIds[folder] = directory.id;
          await _storage.updateDirectory(RomDirectory(
              directory.id, folder.name, folder.restoreKey,
              path: folder.displayPath));
        }
      } catch (e, st) {
        // Keep the saved token so the user can retry restoring access.
        AppSnackBar.show(e.toString());
        _log.errorc(() => "$e\n$st");
      }
    }
    await _storage.setSetting(_directoriesImportedKey, "1");
    if (!mounted) return;
    setState(() {});
  }

  /// removes the directory of [folder] from the menu, and gives back the
  /// access to it kept to open it again
  Future<void> _removeDirectory(PickedDirectory folder) async {
    final id = _folderIds[folder];
    if (id == null) return;
    final saved =
        _storage.romDirectories.where((entry) => entry.id == id).firstOrNull;
    final key = saved?.restoreKey ?? folder.restoreKey;
    if (key != null) await releaseDirectory(key);
    await _storage.forgetDirectory(id);
    _openedFolders.remove(id);
    _folderIds[folder] = null;
    if (!mounted) return;
    setState(() {});
    AppSnackBar.show("removed: ${folder.name}");
  }

  Future<PickedDirectory?> _restoreSavedDirectory(String id) async {
    final saved =
        _storage.romDirectories.where((entry) => entry.id == id).firstOrNull;
    final token = saved?.restoreKey;
    if (token == null) return _openedFolders[id];
    final folder = await restoreDirectory(token, requestPermission: true);
    if (folder != null) {
      _openedFolders[id] = folder;
      _folderIds[folder] = id;
    } else {
      _openedFolders.remove(id);
    }
    return folder;
  }

  /// scans [folder] and lets the user select a game from it. the dialog
  /// shows the progress until the list is ready, and closing it stops the scan
  Future<void> _scanAndShowGames(PickedDirectory folder) async {
    if (!mounted) return;
    final scan = ValueNotifier<ScanResult?>(null);
    var dialogOpen = true;
    final scanning = _scanFolder(folder).then((result) => scan.value = result,
        onError: (Object e, StackTrace st) {
      if (dialogOpen && mounted) Navigator.of(context).pop();
      Error.throwWithStackTrace(e, st);
    });
    RomFile? selected;
    try {
      selected = await showDialog<RomFile>(
          context: context,
          builder: (_) => GameListDialog(
              title: folder.name,
              scan: scan,
              progress: _progress,
              onRemove: () => _removeDirectory(folder)));
      dialogOpen = false;
      _cancelScan = true;
      await scanning;
    } finally {
      scan.dispose();
    }
    if (selected != null && mounted) await _openRomFile(selected);
  }

  Future<void> _openSavedDirectory(String id) async {
    final folder = await _restoreSavedDirectory(id);
    if (folder == null) {
      throw StateError('Directory unavailable; select it again');
    }
    await _scanAndShowGames(folder);
  }

  _selectDiscFolder() async {
    final folder = await pickDirectory(
        dialogTitle: "Select a directory of CD-ROMs / ROMs",
        initialDirectory: _storage.setting(_lastRomDirKey));
    if (folder != null && mounted) {
      final path = _localPath(folder.displayPath);
      if (path != null) await _storage.setSetting(_lastRomDirKey, path);
      await _scanAndShowGames(folder);
    }
  }

  /// Cue references are excluded; every other file is shown in the game list.
  Future<ScanResult?> _scanFolder(PickedDirectory folder) async {
    if (_progress.value != null || !mounted) return null;
    _cancelScan = false;
    _scan = null;
    _progress.value = const ScanProgress(true, 0, 0, 0, 0);
    try {
      final result = await RomScanner.scan(folder,
          onProgress: (p) => _progress.value = p,
          isCancelled: () => _cancelScan || !mounted);
      if (result.cancelled || !mounted) return null;
      _scan = result;
      final id = _folderHistoryKey(result);
      _folderIds[folder] = id;
      _openedFolders[id] = folder;
      await _storage.rememberDirectory(RomDirectory(
          id, folder.name, folder.restoreKey,
          path: folder.displayPath));
      await _storage.setSetting(_lastDiscDirKey, id);
      return result;
    } finally {
      _progress.value = null;
    }
  }

  /// inserts the image selected from the list and starts it
  _insertItem(RomFile item,
      {ScanResult? sourceScan, CoreSystem? system}) async {
    final scan = sourceScan ?? _scan;
    if (scan == null) return;

    await _drive.insert(scan.sourceOf(item));
    if (!_drive.status.isReady) {
      AppSnackBar.show("failed to read: ${item.path}");
      return;
    }

    final folder = _folderHistoryKey(scan);
    final played = await _startDisc(item.path,
        system: system,
        gameId: (system) =>
            Storage.gameId(system.id, item.path, folder: folder));
    if (played != null) {
      await _storage.recordRecent(played.id, item.path, folder: folder);
    }
  }

  String _folderHistoryKey(ScanResult scan) =>
      _folderIds[scan.folder] ??
      _openedFolders.entries
          .where((entry) =>
              scan.folder.identityKey != null &&
              entry.value.identityKey == scan.folder.identityKey)
          .firstOrNull
          ?.key ??
      scan.folder.identityKey ??
      'web:${scan.folder.name}:${getCrc32(utf8.encode(jsonEncode([
        ...scan.files
      ]..sort())))}';

  bool _historyAvailable(RecentGame game) {
    if (CoreFactory.systemOrNull(game.core) == null) return false;
    if (!game.isDisc) return true;
    final id = game.folder;
    final scan = _scan;
    if (scan != null && id == _folderHistoryKey(scan)) {
      return scan.items.any((item) => item.path == game.sourcePath) &&
          !scan.skipped.contains(game.sourcePath);
    }
    return _openedFolders.containsKey(id) ||
        _storage.romDirectories.any((directory) =>
            directory.id == id &&
            (directory.restoreKey?.startsWith('fs-access:') ?? false));
  }

  Future<void> _launchHistory(RecentGame game) async {
    final id = game.folder;
    if (id != null) {
      final folder = await _restoreSavedDirectory(id);
      if (game.isDisc) {
        if (folder == null) {
          throw StateError('Directory unavailable; select it again');
        }
        // Resolve the saved disc directly, without rebuilding the game list.
        final files = await folder.walk().toList();
        if (!files.contains(game.sourcePath)) {
          throw StateError('ROM file is no longer available in the directory');
        }
        await _insertItem(RomFile(game.sourcePath),
            sourceScan: ScanResult(folder, files, const [], const [], false));
        return;
      }
    }
    final rom = await _storage.recentRom(game);
    if (rom == null) throw StateError('Saved ROM is unavailable');
    await _boot(CoreFactory.system(game.core),
        rom: rom, name: game.name, folder: game.folder, path: game.path);
  }

  _discMenuAction(Object action) async {
    switch (action) {
      case RomFile():
        await _openRomFile(action);
      case String():
        await _openSavedDirectory(action);
      case _DiscAction.eject:
        await _drive.eject(); // the tray stays open
      case _DiscAction.empty:
        await _drive.insert(); // the tray is closed without a disc
      case _DiscAction.select:
        await _selectDiscFolder();
    }
    setState(() {});
  }

  _stop() async {
    _mPlayer.pause();
    await _controller.stop();
  }

  bool get _canUseStates => _hasGame && _gameId != null;

  /// saves the state of the loaded game in [slot], with a thumbnail of
  /// the last rendered frame if there is one
  Future<void> _saveToSlot(int slot) async {
    final state = await _controller.saveState();
    Uint8List? thumbnail;
    final frame = _lastFrame;
    if (frame != null) {
      try {
        thumbnail = await stateThumbnail(frame);
      } catch (e) {
        _log.errorc(() => "failed to make a state thumbnail: $e");
      }
    }
    await _storage.saveStateSlot(_controller.system, _gameId!, slot, state,
        thumbnail: thumbnail);
    AppSnackBar.show("Saved to slot $slot");
  }

  /// restores the state saved in [slot] of the loaded game. an error of
  /// the storage or the core is passed to the caller.
  Future<void> _loadFromSlot(int slot) async {
    final state =
        await _storage.loadStateSlot(_controller.system, _gameId!, slot);
    await _controller.loadState(state);
    AppSnackBar.show("Loaded state from slot $slot");
  }

  void _showSaveStateDialog() => _menuAction(() async {
        final id = _gameId;
        if (id == null) return;
        final slots = await _storage.stateSlots(_controller.system, id);
        if (!mounted) return;
        final slot =
            await showStateSlotDialog(context, saving: true, slots: slots);
        if (slot == null) return;
        await _saveToSlot(slot);
      });

  void _showLoadStateDialog() => _menuAction(() async {
        final id = _gameId;
        if (id == null) return;
        final slots = await _storage.stateSlots(_controller.system, id);
        if (!mounted) return;
        final slot =
            await showStateSlotDialog(context, saving: false, slots: slots);
        if (slot == null) return;
        await _loadFromSlot(slot);
        _resumeAfterAction = true;
      });

  // true while a text field has the keyboard focus: the F1/F2 shortcuts
  // must not fire then
  bool _editableHasFocus() {
    final focusContext = FocusManager.instance.primaryFocus?.context;
    if (focusContext == null) return false;
    return focusContext.widget is EditableText ||
        focusContext.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  /// F1: saves the state to slot 0 at once
  void _quickSave() {
    if (!_canUseStates || _stateOp || _editableHasFocus()) return;
    _do(() async {
      _stateOp = true;
      try {
        await _saveToSlot(0);
      } finally {
        _stateOp = false;
      }
    });
  }

  /// F2: loads the state from slot 0, after a confirmation
  void _quickLoad() {
    if (!_canUseStates || _stateOp || _editableHasFocus()) return;
    _do(() async {
      _stateOp = true;
      try {
        final info =
            await _storage.stateSlot(_controller.system, _gameId!, 0);
        if (info == null) {
          AppSnackBar.show("Slot 0 is empty");
          return;
        }
        final resume = !_menuOpen;
        await _controller.stop();
        if (!mounted) return;
        final confirmed = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('Load state'),
                content: const Text('Load the state from slot 0?'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(false),
                    child: const Text('Cancel'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(true),
                    child: const Text('Load'),
                  ),
                ],
              ),
            ) ??
            false;
        if (!confirmed) {
          if (resume) _controller.run();
          return;
        }
        var loaded = false;
        try {
          await _loadFromSlot(0);
          loaded = true;
        } catch (e) {
          AppSnackBar.show(e.toString());
          _log.errorc(() => "failed to load state from slot 0: $e");
        }
        if (loaded) {
          await _resumeFromMenu();
        } else if (resume) {
          // the core is unchanged; restart the game stopped for the dialog
          _controller.run();
        }
      } finally {
        _stateOp = false;
      }
    });
  }

  /// resets the running system, or boots the system of the disc of another
  /// system inserted while it ran, if the disc is still in the drive. the
  /// game runs after the reset unless the debug mode is on.
  _reset() async {
    final run = !_debugRequested;
    final next = _nextDisc;
    _nextDisc = null;
    if (next != null &&
        _drive.status.isReady &&
        _drive.status.discId == next.$1 &&
        !_controller.acceptsDisc(next.$2)) {
      if (await _boot(next.$2, name: next.$3, run: run)) {
        _gameId = next.$4;
      } else {
        _nextDisc = next; // kept to boot when the BIOS is set
      }
      return;
    }
    await _controller.reset();
    if (run) await _runGame();
  }

  _debug(bool onoff) {
    _debugRequested = onoff;
    _syncDebugVisibility();
    if (onoff && _hasGame && _controller.debugger.state.showDebugView) {
      // The menu already paused the game. Reveal the inspector without
      // resuming, otherwise the menu backdrop blocks every debug control.
      _menuOpen = false;
    }
  }

  PopupMenuItem<Object> _coreSetupItem(BiosSetup setup) => PopupMenuItem(
      value: setup,
      child: ListTile(
          title: Text(setup.name),
          subtitle: Text(_biosSummary(setup)),
          trailing: const Icon(Icons.file_open_outlined)));

  Widget _menuPopupChild(IconData icon, String label) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Icon(icon, size: 20),
            const SizedBox(width: 12),
            Expanded(
                child:
                    Text(label, maxLines: 1, overflow: TextOverflow.ellipsis)),
            const Icon(Icons.chevron_right, size: 18),
          ],
        ),
      );

  Widget _menuActionTile(IconData icon, String label, VoidCallback? onTap,
          {Key? key, bool selected = false}) =>
      Tooltip(
        message: label,
        child: ListTile(
          key: key,
          dense: true,
          visualDensity: VisualDensity.compact,
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          leading: Icon(icon, size: 20),
          title: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          enabled: onTap != null,
          selected: selected,
          trailing: selected ? const Icon(Icons.check) : null,
          onTap: onTap,
        ),
      );

  Widget _menuToolbar() => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_romName.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              child: Text(
                _romName,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelMedium,
              ),
            ),
            const Divider(height: 1),
          ],
          IgnorePointer(
              ignoring: _menuBusy || _menuTransition || _progress.value != null,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  _menuActionTile(
                    Icons.play_arrow,
                    'Start',
                    _hasGame ? () => _do(_resumeFromMenu) : null,
                  ),
                  PopupMenuButton<Object>(
                    tooltip: "Load",
                    onSelected: (action) =>
                        _menuAction(() async => _discMenuAction(action)),
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                          value: _DiscAction.eject,
                          child: Text("Eject")),
                      const PopupMenuItem(
                          value: _DiscAction.empty,
                          child: Text("Empty")),
                      const PopupMenuItem(
                          value: _DiscAction.select,
                          child: Text("Select directory...")),
                      if (_storage.romDirectories.isNotEmpty)
                        const PopupMenuDivider(),
                      for (final directory in _storage.romDirectories)
                        PopupMenuItem(
                            value: directory.id, child: Text(directory.path)),
                    ],
                    child: _menuPopupChild(Icons.folder_open, 'Load'),
                  ),
                  PopupMenuButton<RecentGame>(
                    tooltip: 'Recent',
                    onSelected: (game) =>
                        _menuAction(() => _launchHistory(game)),
                    itemBuilder: (_) => [
                      if (_storage.recentGames.isEmpty)
                        const PopupMenuItem(
                            enabled: false, child: Text('No history')),
                      for (final game in _storage.recentGames)
                        PopupMenuItem(
                            value: game,
                            enabled: _historyAvailable(game),
                            child: Text(
                                '${(CoreFactory.systemOrNull(game.core)?.name ?? game.core).toUpperCase()} ${game.name}')),
                    ],
                    child: _menuPopupChild(Icons.history, 'Recent'),
                  ),
                  const Divider(height: 1),
                  PopupMenuButton<_StateAction>(
                    tooltip: 'State',
                    onSelected: (action) => action == _StateAction.save
                        ? _showSaveStateDialog()
                        : _showLoadStateDialog(),
                    itemBuilder: (context) => [
                      for (final (action, icon, label, key) in [
                        (_StateAction.save, Icons.save, 'Save...', 'save-state'),
                        (_StateAction.load, Icons.restore, 'Load...', 'load-state'),
                      ])
                        PopupMenuItem(
                          value: action,
                          enabled: _canUseStates,
                          child: _menuActionTile(icon, label,
                              _canUseStates
                                  ? () => Navigator.of(context).pop(action)
                                  : null,
                              key: ValueKey(key)),
                        ),
                    ],
                    child: _menuPopupChild(Icons.save, 'State'),
                  ),
                  _menuActionTile(
                    Icons.restart_alt,
                    'Reset',
                    () => _menuAction(() async => _reset()),
                  ),
                  const Divider(height: 1),
                  PopupMenuButton<Object>(
                    key: _coreSetupKey,
                    tooltip: "Setup",
                    onSelected: (item) => _menuAction(() async => switch (item) {
                          BiosSetup() => _selectBios(item),
                          _SetupAction.benchmark => _selectBenchmark(),
                          _SetupAction.deinterlace => _selectDeinterlace(),
                          _SetupAction.resetOnDiscChange =>
                            _toggleResetOnDiscChange(),
                          _ => _selectGpu(),
                        }),
                    itemBuilder: (_) => [
                      for (final setup in CoreFactory.biosSetups)
                        _coreSetupItem(setup),
                      if (CoreFactory.biosSetups.isNotEmpty)
                        const PopupMenuDivider(),
                      PopupMenuItem(
                          value: _SetupAction.gpu,
                          child: ListTile(
                              title: const Text('GPU'),
                              subtitle: Text(_rendererName),
                              trailing: const Icon(Icons.memory))),
                      PopupMenuItem(
                          value: _SetupAction.deinterlace,
                          child: ListTile(
                              title: const Text('Deinterlace'),
                              subtitle: Text(_deinterlaceName(_deinterlace)),
                              trailing: const Icon(Icons.view_headline))),
                      PopupMenuItem(
                          value: _SetupAction.resetOnDiscChange,
                          child: ListTile(
                              title: const Text('Reset on disc change'),
                              subtitle: Text(_resetOnDiscChange
                                  ? 'On: reset and play the inserted disc'
                                  : 'Off: insert only, for multi-disc games'),
                              trailing: Icon(_resetOnDiscChange
                                  ? Icons.check_box
                                  : Icons.check_box_outline_blank))),
                      const PopupMenuItem(
                          value: _SetupAction.benchmark,
                          child: ListTile(
                              title: Text('Benchmark...'),
                              subtitle: Text('Run the states of a .7z / .zip'),
                              trailing: Icon(Icons.speed))),
                    ],
                    child: _menuPopupChild(Icons.settings, 'Setup'),
                  ),
                  _menuActionTile(
                    _debugRequested ? Icons.bug_report : Icons.bug_report_outlined,
                    'Debug',
                    () => _do(() => _debug(!_debugRequested)),
                    selected: _debugRequested,
                  ),
                  _menuActionTile(
                    Icons.info_outline,
                    'Info',
                    () => _menuAction(() async {
                      await Navigator.of(context).push(MaterialPageRoute<void>(
                          builder: (_) => const LicensePage()));
                    }),
                  ),
                ],
              )),
        ],
      );

  // true for a moment when the sram is saved
  final _sramSaved = ValueNotifier<bool>(false);
  Timer? _sramSavedTimer;

  void _showSramSaved() {
    _sramSaved.value = true;
    _sramSavedTimer?.cancel();
    _sramSavedTimer = Timer(
        const Duration(milliseconds: 1500), () => _sramSaved.value = false);
  }

  // 1 to 3 while the core waits for the cdrom drive, 0 otherwise. the number
  // of the dots changes to show that the emulation is not frozen.
  final _cdromWaitDots = ValueNotifier<int>(0);
  late final Timer _cdromWaitTimer;

  void _tickCdromWait() {
    // A shared drive can have outstanding I/O from a previous core. Only
    // disc-capable cores should display the drive's waiting state.
    final usesDisc = CoreFactory.systemOrNull(_controller.system)?.disc != null;
    _cdromWaitDots.value =
        usesDisc && _drive.isWaiting ? _cdromWaitDots.value % 3 + 1 : 0;
  }

  // the same look as the fps indicator
  static Widget _badge(Widget child, {Key? key}) => DecoratedBox(
        key: key,
        decoration: BoxDecoration(
          color: Colors.black54,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: child,
        ),
      );

  Widget _fpsIndicator() => Row(mainAxisSize: MainAxisSize.min, children: [
        // the benchmark in progress; a tap cancels it
        ValueListenableBuilder<String?>(
          valueListenable: _benchmarkStatus,
          builder: (context, status, _) => status == null
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: GestureDetector(
                    onTap: () => _benchmark?.cancel(),
                    child: _badge(
                        Text('$status  ✕',
                            style: const TextStyle(color: Colors.white)),
                        key: const ValueKey('benchmark-status')),
                  ),
                ),
        ),
        // shown for a moment when the sram is saved
        IgnorePointer(
            child: Row(mainAxisSize: MainAxisSize.min, children: [
          ValueListenableBuilder<bool>(
            valueListenable: _sramSaved,
            builder: (context, lit, _) => AnimatedOpacity(
              opacity: lit ? 1 : 0,
              duration: const Duration(milliseconds: 300),
              child: _badge(
                  const Text('saved', style: TextStyle(color: Colors.white)),
                  key: const ValueKey('sram-saved')),
            ),
          ),
          const SizedBox(width: 6),
          ValueListenableBuilder<int>(
            valueListenable: _cdromWaitDots,
            builder: (context, dots, _) => dots == 0
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: _badge(
                        Text('loading${'.' * dots}',
                            style: const TextStyle(color: Colors.white)),
                        key: const ValueKey('cdrom-loading')),
                  ),
          ),
          StreamBuilder<double>(
            stream: _controller.fpsStream,
            builder: (context, snapshot) => _badge(
                Text(
                    '${(snapshot.data ?? 0.0).toStringAsFixed(1).padLeft(4)} fps',
                    style: const TextStyle(color: Colors.white)),
                key: const ValueKey('fps-indicator')),
          ),
        ])),
      ]);

  Widget _fpsOverlay() => ValueListenableBuilder<double?>(
      valueListenable: _debugGameWidth,
      builder: (context, width, _) {
        final size = MediaQuery.sizeOf(context);
        final debug = _debugRequested && size.width >= size.height;
        final paneWidth = width ?? (size.width - 280).clamp(128.0, 640.0);
        return Padding(
            padding: EdgeInsets.only(
                right: debug
                    ? (size.width - paneWidth).clamp(0.0, double.infinity)
                    : 0),
            child: _fpsIndicator());
      });

  Widget _gameContent() {
    if (!_debugRequested) {
      return CoreView(
          controller: _controller,
          container: _imageContainer,
          input: _padInput);
    }
    return ListenableBuilder(
        listenable: Listenable.merge([
          _imageContainer.displayWidthNotifier,
          _imageContainer.displayHeightNotifier
        ]),
        builder: (context, _) => DebugGameLayout(
              gameAspect: _imageContainer.displayWidthNotifier.value /
                  _imageContainer.displayHeightNotifier.value,
              paneWidth: _debugGameWidth,
              game: (portrait, showPad, maxWidth) => CoreView(
                  controller: _controller,
                  container: _imageContainer,
                  input: _padInput,
                  portrait: portrait,
                  showPad: showPad,
                  maxImageWidth: maxWidth),
              dump: StreamBuilder<DebugState>(
                  stream: _controller.debugger.debugStream,
                  initialData: _controller.debugger.state,
                  builder: (context, snapshot) => SingleChildScrollView(
                      child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: SelectableText(snapshot.data?.text ?? '',
                              style: debugStyle)))),
              panel: DebugPane(
                  debugger: _controller.debugger,
                  controller: _controller,
                  onClose: () => _do(() => _debug(false))),
            ));
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !(_menuOpen && _hasGame),
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop && _menuOpen) _do(_resumeFromMenu);
        },
        child: Scaffold(
            body: DebugShortcuts(
                debugger: _controller.debugger,
                enabled: !_menuOpen &&
                    !_menuBusy &&
                    !_menuTransition &&
                    _progress.value == null &&
                    _controller.debugger.state.showDebugView,
                child: FloatingGameMenu(
                  expanded: _menuOpen,
                  canResume: _hasGame,
                  busy: _menuBusy || _menuTransition || _progress.value != null,
                  onToggle: _toggleMenu,
                  onResume: () => _do(_resumeFromMenu),
                  onQuickSave: _quickSave,
                  onQuickLoad: _quickLoad,
                  toolbar: _menuToolbar(),
                  topRight: _fpsOverlay(),
                  child: SafeArea(child: _gameContent()),
                ))),
      );
}
