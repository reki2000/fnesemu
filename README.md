# fnesemu

A Cross-Platform NES/PCE/MD/PS1/SS/GB/GBA/SNES/N64/SMS/WS/PS2/DC/PSP Emulator Built with Flutter

This project is experimental.

- Runs on all Flutter-supported platforms: Android, iOS, macOS, Linux, Windows, and Web
- Targets 60 fps for NES and PCE on i5-8250 (web), MD on i5-8250 (Windows), PS1 on i7-13700HX (Windows)

# How to use 

1. Visit the [stable version](https://reki2000.github.io/fnesemu/) or the [develop version](https://reki2000.github.io/fnesemu/develop/)
1. Open the menu, choose 'CD / ROM', and select a ROM directory
1. Choose a ROM in the list to start emulation. The menu button or Escape pauses/resumes it

## BIOS 

- Set the BIOS of each system from the 'Core setup' menu (the gear icon).
- The files are saved on your browser's IndexDB and used each time the system starts

## JIT and GPU

The emulator supports JIT CPU recompilation (`packages/mp_jit_recompiler`) and GPU compute rendering (`packages/mp_compute`) for heavier cores.

### Supported cores

| Feature | Cores | Default |
|---|---|---|
| JIT | PS1 (R3000), N64 (VR4300), 32X (SH-2), SS (SH-2), GBA (ARM7TDMI), PS2 (R5900, IOP, VU0/VU1), DC (SH-4, ARM7DI), PSP (Allegrex) | Enabled on supported native hosts and on the Web; build with `--dart-define=USE_JIT=false` to use the interpreters |
| GPU compute | N64 (RDP), PS2 (GS), DC (GPU), PSP (GE) | Software (switchable in UI) |

### How to try on each platform

| Platform | JIT backend | GPU compute backend | How to try |
|---|---|---|---|
| Linux (x64, arm64) | x86-64, ARM64 | Vulkan | JIT runs by default; open 'Core setup' -> 'GPU' -> 'Compute' (or pick an adapter) for GPU compute. |
| Windows (x64, arm64) | x86-64, ARM64 | Direct3D 12, Vulkan | JIT runs by default; open 'Core setup' -> 'GPU' -> 'Compute' (or pick an adapter) for GPU compute. |
| macOS (arm64, x64) | ARM64 (x64 uses interpreter) | Metal | JIT runs by default on arm64; open 'Core setup' -> 'GPU' -> 'Compute' for GPU compute. |
| Android (arm64, x64) | ARM64, x86-64 | Vulkan | JIT runs by default; open 'Core setup' -> 'GPU' -> 'Compute' for GPU compute. |
| iOS | Interpreter only | Metal | Open 'Core setup' -> 'GPU' -> 'Compute' for GPU compute. |
| Web | WebAssembly | WebGPU | Uses the Wasm JIT by default (pass `--dart-define=USE_JIT=false` when building to use the interpreters); open 'Core setup' -> 'GPU' -> 'Compute' in a WebGPU-capable browser for GPU compute. |

To compare against the interpreter when building or running from source, pass `--dart-define=JIT=false` for PS1, N64, SS, PS2 and PSP, or the per-core flags `SH2_JIT_32X=false` (32X), `GBA_JIT=false` (GBA) and `DC_JIT=false` (DC). `VU_JIT=false` keeps the PS2 VU0/VU1 micro programs on the interpreter while the EE and IOP stay compiled.

## Benchmark

- 'Benchmark...' in the 'Core setup' menu runs the saved states of a benchmark archive, a `.7z` or `.zip` file, one after another at full speed, and shows the frame rate of each.
- The archive holds `bench.json`, the states, and the ROMs and BIOS files they need. `lib/gui/benchmark.dart` describes `bench.json`. A scene may play button presses after its state, so that the measured frames move.
- Discs are not in the archive. The app looks for the disc of a state in the ROM directories it has opened, by the media identity in the state, and remembers where it found it.
- 'Copy' puts the results on the clipboard as lines of JSON, with the device name, the OS, the CPU and its clocks, and the renderer.
- On a desktop, `core_headless scene DIR` (`packages/fnesemu_core/tool/README.md`) times the scenes of an unpacked archive with the same code, on the compute GPU.


## Controls

Each core places its buttons on the positions of a generic controller, and the keyboard, the touch pad and gamepads are bound to those positions. A button is placed by where it sits on the original controller, not by its letter.

| Position | Keyboard | Gamepad |
|---|---|---|
| up / down / left / right | arrows | d-pad (also the left stick on a core without a stick) |
| north / west / south / east | A / Z / X / C | Y / X / A / B (Triangle / Square / Cross / Circle) |
| nne / nen (the 5th and 6th face buttons, right of north) | S / D | the free one of RB, RT, LB, LT, in that order |
| L1 / R1 | Q / E | LB / RB |
| L2 / R2 | 1 / 3 | LT / RT |
| L3 / R3 (stick clicks) | 2 / 4 | stick clicks |
| select / start | Shift / Enter | Back / Start |
| func 1 / 2 / 3 (functions of the core) | R / W / 5 | |
| left stick | IJKL | left stick |
| right stick, or its four switches | TFGH | right stick |

| System | north | west | south | east | nne | nen | L1 / R1 | L2 / R2 | L3 / R3 | right stick switches | select | start | func |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| NES | | | B | A | | | | | | | Select | Start | 1: Flip Disk |
| PCE | | | II | I | | | | | | | Select | Run | |
| SNES | X | Y | B | A | | | L / R | | | | Select | Start | |
| MD | X | A | B | C | Y | Z | | | | | Mode | Start | |
| SS | X | A | B | C | Y | Z | L / R | | | | | Start | |
| SMS | | | 1 | 2 | | | | | | | | | 1: Pause |
| GG | | | 1 | 2 | | | | | | | | Start | |
| GB | | | B | A | | | | | | | Select | Start | |
| GBA | | | B | A | | | L / R | | | | Select | Start | |
| WS | | | B | A | | | | | | Y1-Y4 | | Start | 1: Rotate, 2: Sound |
| N64 | | B | A | | | | L / R | Z / | | C buttons | | Start | |
| PS1, PS2 | ^ | # | x | o | | | L1 / R1 | L2 / R2 | L3 / R3 | | Select | Start | |
| PSP | ^ | # | x | o | | | L / R | | | | Select | Start | 1: Home |
| DC | Y | X | A | B | | | | L / R | | | | Start | |

The arrows of WS are the X group; a vertical display turns both groups with the screen. The sticks of N64, PS1, PS2, PSP and DC are analog.

# How to develop

Clone with the package submodules:

```sh
git clone --recurse-submodules https://github.com/reki2000/fnesemu.git
```

For an existing checkout, initialize them with `git submodule update --init --recursive`.

### Packages

`packages/cdrom_image` and `packages/mp_bigfile_picker` are submodules from
separate repositories, used as local dependencies. Switch a package to `main`
before editing it:

```sh
git -C packages/cdrom_image switch main
git -C packages/mp_bigfile_picker switch main
```

Commit and push package changes in that repository, then commit its updated
submodule reference here. Restore the recorded revisions with
`git submodule update --init --recursive`.

See [ARCHITECTURE.md](ARCHITECTURE.md) for package responsibilities and
dependency rules.

### Recompiler

On native hosts, some CPUs use `packages/mp_jit_recompiler` by default, translating guest code to x86-64 on Linux, Android and Windows x64 hosts, or to ARM64 on macOS, Linux, Windows and Android ARM64 hosts. On the Web, the same cores translate guest code to WebAssembly by default, both with `flutter build web --wasm` and when the app is compiled to JavaScript (`defaultCoreJit` in `packages/fnesemu_core/lib/src/util/jit_adapter.dart`). Build or run with `--dart-define=USE_JIT=false` to use the interpreters of every core. Build or run with `--dart-define=JIT=false` (or `SH2_JIT_32X=false`, `GBA_JIT=false`, `DC_JIT=false`, `VU_JIT=false`) to use the interpreter explicitly. Unsupported hosts, browser policies that prohibit compiling Wasm, and `PS_TRACE=true` builds keep the interpreter automatically. See `packages/mp_jit_recompiler/README.md` and `packages/mp_compute/README.md` for backend and build details.

Device accesses and writes to translated RAM pages return to the interpreter before the instruction executes, preserving device clocks, interrupts and self-modifying code. Ordinary RAM accesses remain native. A debugger step that stops at a branch delay slot completes that slot before entering compiled code.

### Adding or removing a core

After changing core modules, regenerate the registration list:

```sh
cd packages/fnesemu_core && dart run tool/generate_core_registry.dart
```

## Binary builds and releases

The **Build binaries** GitHub Actions workflow (`.github/workflows/build-binaries.yaml`) builds pull requests, pushes to `develop` and `main`, and manual runs through the shared workflow of [mp-build-tools](https://github.com/reki2000/mp-build-tools). Download its artifacts for internal verification. A release tag on `main` starts `.github/workflows/release.yaml`, which publishes the binaries of the successful build of the tagged commit to GitHub Releases without rebuilding. The release steps are in [AGENTS.md](AGENTS.md#release). [BINARY-DISTRIBUTION.md](BINARY-DISTRIBUTION.md) links to mp-build-tools, which describes CI, verification, releases, signing secrets and installation.

# Tests

| Kind | Setup | Command | Needs |
|---|---|---|---|
| Unit tests | | `make test` | Dart and Flutter |
| CPU tests | `make test-cpu-setup` | `make test-cpu` | Python 3.11+, Git |
| End-to-end tests | `make test-e2e-setup` | `make test-e2e` | Python 3.11+, Git, Pillow, numpy (Docker for media built from source) |
| Quick regression | | `make regress` | Dart and Flutter |

Install the Python packages of the end-to-end tests with `pip install -r scripts/requirements.txt`, preferably in a virtual environment, and pass its interpreter to the make targets, as in `make test-e2e PYTHON=.venv/bin/python`.

The setup targets fetch (or build) public test data into `.build/` directories, which Git ignores. Run them once, and again after the pinned data changes. The tests do not run the setup, and skip a test whose data is missing.

## Unit tests

Unit tests use synthesized ROMs and in-memory discs, so they need no ROM files. Core tests are in `packages/fnesemu_core/test/core/<core>/`, one file per component.

```sh
make test                                                # all packages and the app
cd packages/fnesemu_core && dart test                    # the cores only
cd packages/fnesemu_core && dart test test/core/nes/     # one core
```

## CPU tests

The CPU cores are checked instruction by instruction against public test data. Each test has a `setup.py` in `packages/fnesemu_core/test/cpu/<name>/` that fetches the data, pinned by commit or sha256; `make test-cpu-setup` runs them all.

| Target | CPU | Data |
|---|---|---|
| `make test-6502` | 6502 (NES) | `nestest.nes` and its log from [nes-test-roms](https://github.com/christopherpow/nes-test-roms) |
| `make test-z80` | Z80 | `tests.in` and `tests.expected` from the [Fuse](https://fuse-emulator.sourceforge.net/) 1.6.0 release |
| `make test-m68` | 68000 | [SingleStepTests/680x0](https://github.com/SingleStepTests/680x0) (`68000/v1`, about 200MB; skips the ASR cases that disagree with hardware) |
| `make test-r3000` | R3000 (PS1) | [SingleStepTests/r3000](https://github.com/SingleStepTests/r3000) (`v1`; registers, delay slots and memory writes, not cycles; skips misaligned loads and stores, whose address errors are not emulated) |
| `make test-huc6280` | HuC6280 (PCE) | [SingleStepTests/huc6280](https://github.com/SingleStepTests/huc6280) (`v1`; registers, MPRs and memory, not cycles; skips ST0/ST1/ST2, which write the VDC) |

`make test-cpu` runs all of them.

## End-to-end tests

An end-to-end case runs a core headless (`packages/fnesemu_core/tool/core_headless.dart run`) with public test media and an input, and compares its screens, audio and other outputs with expected data. The tools of the cores are listed in `packages/fnesemu_core/tool/README.md`.

```
packages/fnesemu_core/test/e2e/<core>/
  e2e.toml             the cases of the core
  <dir>/setup.py       fetches (or builds) the media and their upstream data into <dir>/.build/
  <dir>/expected/      the SHA-256 of each expected output (kept in the repository) and the outputs (local only)
```

- A check compares a frame with the expected output under `expected/` (the current behavior) or with a reference image that the project of the media publishes (under `.build/`).
- The repository keeps only the SHA-256 of each expected screenshot and TTY output (`<file>.sha256`), not the output itself, so it does not redistribute the pictures and texts of the test media. A check compares the SHA-256 of the output exactly. `run --update` also writes the output next to its hash; Git ignores it, and a local copy only adds the size of a difference to a failure.
- A PS1 test EXE that prints its results is checked by its TTY output (`tty`, compared with `expected/`); `tty_fail` is the pattern of the lines with which the test reports a failure, which count like a failing upstream reference.
- A case whose media reports a failure records the reason in `known_failure`. Its output must still match `expected/`, so a change of behavior is detected.
- Media that have no prebuilt release are built in a Docker image (`packages/fnesemu_core/test/docker/Dockerfile`) when the tools are not installed.

```sh
make test-e2e-setup                              # fetch or build the media (python3 scripts/e2e.py setup [target...])
make test-e2e                                    # all cases
python3 scripts/e2e.py run nes -j 4              # one core, 4 cases in parallel
python3 scripts/e2e.py run gb/dmg-acid2          # one case
python3 scripts/e2e.py run nes --update          # record the outputs and their SHA-256 as expected/ after checking them
python3 scripts/e2e.py list                      # the cases
python3 scripts/e2e.py lint                      # paths stay in the tree, expected/ stays small
```

Covered cores: NES, PCE, SNES, MD, SMS, GB, GBA (with a replacement BIOS), N64, WS and PS1 (test EXEs on OpenBIOS). Cases marked `slow = true` (minutes long) run only with `--slow`.

`scripts/e2e.py` also helps to write a case: it tries inputs, tiles the screenshots and records the chosen frames in `e2e.toml`. An input is one line such as `@60 Start _40 ( right:300 | [A _20]*10 )`; the syntax is in `packages/fnesemu_core/lib/src/input_sequence.dart` and `e2e.py --help`. Every core has the button `Reset` after its own buttons, which resets the core and keeps the SRAM, for media that ask to turn the power off and on.

```sh
python3 scripts/e2e.py buttons md/vcounter       # the button names of the case
python3 scripts/e2e.py shoot md/vcounter 360 --every 60 --input "@60 Start"   # run with an input, tile a shot every 60 frames
python3 scripts/e2e.py session start md/vcounter # run the case frame by frame in the background, then:
python3 scripts/e2e.py session step 300 --every 30   # advance 300 frames and tile the shots
python3 scripts/e2e.py session press "Start _40 C"   # add presses from the next frame (logged in press.log)
python3 scripts/e2e.py session input             # the input of the logged presses
python3 scripts/e2e.py session stop
python3 scripts/e2e.py set md/vcounter --frames 360 --shots 40,120,240,360 --input "@60 Start @150 C"
```

## Quick regression

`make regress` runs the unit test suites of the disc image package, the cores and the app within a total time budget of 55 seconds, and fails when the budget runs out.
