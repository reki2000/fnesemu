# Tests

Follow `docs/TEST.md` if it exists.

# Python environment

`scripts/e2e.py` and `scripts/regress.py` need Python 3.11 or later with Pillow and numpy (`scripts/requirements.txt`).
The default `python3` on `PATH` (mise 3.15, or `/usr/bin/python3`) may lack them.
Create a virtual environment once and run the scripts with it:

```
python3 -m venv .venv
.venv/bin/pip install -r scripts/requirements.txt
.venv/bin/python scripts/e2e.py run --root docs/local-e2e <target>
```

`.venv/` must stay out of Git.
`docs/local-e2e` is a local case tree that is not in Git (`docs/` is ignored); when it does not exist, omit `--root` to use the cases of the repository under `packages/fnesemu_core/test/e2e`.

When you try inputs by trial and error, do not rerun the case from frame 1 each time.
Use the session mode of `scripts/e2e.py`, which keeps the emulator running between steps:

```
.venv/bin/python scripts/e2e.py session start --root docs/local-e2e <core>/<case>
.venv/bin/python scripts/e2e.py session press --root docs/local-e2e "<sequence>"
.venv/bin/python scripts/e2e.py session step --root docs/local-e2e FRAMES --every E
.venv/bin/python scripts/e2e.py session input --root docs/local-e2e
.venv/bin/python scripts/e2e.py session stop --root docs/local-e2e
```

`FRAMES` is the number of frames to advance from the current frame, not a target frame.
Run `session input` to print the input to pass to `set --input`.
Always run `session stop` when you finish.

# Document Writing

Use a simple technical style. Do not insert line breaks within a sentence. Follow `docs/DOCUMENT.md` if it exists.
Write all document / code comments in English.
PR descriptions do not need a Validation section.

# Architecture

Follow `ARCHITECTURE.md` for component responsibilities, dependency directions, and interfaces.

- After adding or removing a core module, run `dart run tool/generate_core_registry.dart` in `packages/fnesemu_core`. Do not modify the app or GUI to accommodate the module change.

# Integer and Buffer Access

- Use `IntBit` and `IntFormat` extensions (`packages/fnesemu_core/lib/src/util/int.dart`: `mask*`, `bit*`, `rel*`, `x*`, `hex`, `d*`) instead of raw bit masks, single-bit tests, sign-extension idioms, and `toRadixString` formatting.
- Use endian-explicit accessors (`getUint16LE`, `getUint32LE`, `getUint16BE`, `getUint32BE`, `setUint16LE`, `setUint32LE`, `setUint16BE`, `setUint32BE`, and the signed/float equivalents on `ByteDataEx`) from `Uint8ListEx` (`util/uint8list.dart`), `Uint32ListEx` (`util/uint32list.dart`, taking aligned byte offsets), and `ByteDataEx` (`util/bytedata.dart`) instead of manual byte shifts or `Endian.little` / `Endian.big` arguments.
- To avoid AOT speed regressions when using these extensions:
  - Always annotate low-level extension helpers with `@pragma('vm:prefer-inline')` and implement their bodies with raw operators or direct `ByteData` calls, never nested extension calls.
  - Do not replace `ByteData` loads/stores with `Uint8List` byte assembly; use `ByteDataEx` so the compiler keeps single-instruction native loads/stores (and for hot big-endian reads, prefer `ByteDataEx.getUint32BE` over `Uint32ListEx.getUint32BE`, which swaps bytes in software).
  - Do not rewrite wrap-around/masked byte reads (such as `vram[a.mask14] | vram[(a + 1).mask14].shl8`) into `getUint16LE`/`getUint16BE`.
  - Keep raw operators or direct `ByteData` calls inside huge functions near the SDK default `--max_inlined_per_depth=500` limit (for example `Gekko._execPairedSingle`, `Sh2Translator.emit`, `Sh4Translator.emit`), where even `@pragma('vm:prefer-inline')` calls stop inlining. Do not raise `--max_inlined_per_depth` globally.
  - After migrating a core or hot path, diff `nm -nS` on the AOT snapshot against the baseline; if any medium-sized helper loses automatic inlining because extension calls increased its inliner cost, add `@pragma('vm:prefer-inline')` to that helper (see `packages/fnesemu_core/tool/dart_aot_tips.md`).

# Performance

Before changing Dart code for speed, read `packages/fnesemu_core/tool/dart_aot_tips.md`. It covers profiling, the compiler behavior seen in the x64 output, the measurement rules and the guidelines.

Measure with the one harness, `packages/fnesemu_core/tool/core_headless.dart` (see `packages/fnesemu_core/tool/README.md`), built AOT with `dart build cli`:

- `scene DIR [NAME...]` times the scenes of an unpacked benchmark archive with the code of the Benchmark of the app, on the compute GPU. This is the default measurement.
- `ab A B -- scene|bench ...` compares two builds in ABBA order under the benchmark lock.
- `bench` times an e2e case with `--gpu`, `--motion`, `--checksum` and the profiling options; `run` and `serve` (the session mode of `scripts/e2e.py`) run a case or a state.

Do not write another benchmark harness, runner or comparison script, not even a temporary one. When a measurement needs something these commands lack, add an option to `core_headless` (or to `scripts/e2e.py`) instead.

# Reference policy

- Do not consult, copy, translate, or adapt source code or implementation details from other emulators when implementing or debugging fnesemu.
- Base new implementations on publicly available hardware specifications, original technical documentation, independent test cases, and fnesemu's own code and architecture.
- Do not use another emulator's code as a reference even if its license permits reuse. When a hardware behavior is unclear, document the uncertainty and validate it with hardware documentation or independent tests.

# Imports

- Within a package's `lib/`, use relative imports for files in the same package (`prefer_relative_imports`). In tests and tools, use `package:` URIs to import files from `lib/`.
- Keep import directives sorted (`directives_ordering`). Run `make format` to apply both import rules.

# Formatting

- Do not run `dart format` on existing files. The sources are not formatted as a whole, so it rewrites many lines unrelated to the change. `make format` does not run it either.
- Write changed code by hand in the style of the surrounding code.
- `dart format` may be used on a new file only. Run it on the file inside its package: the package's language version selects the style, and a copy formatted elsewhere, such as in a temporary directory, gets a different style.
- Before committing, check with `git diff --stat` that only the intended lines changed.

# Worktrees

- Create working Git worktrees under the repository's `.worktrees/` directory. This directory is ignored by Git.

# Release

- Releases go from `develop` to `main`. Before opening the PR, set `version:` in the root `pubspec.yaml` on `develop` to the release version (`X.Y.Z+0`). The tag must match this version.
- Pushing a new version to `develop` opens the `develop` → `main` PR automatically (`.github/workflows/release-pr.yaml`). It skips the PR when the tag already exists or a release PR is already open. It opens the PR with the `RELEASE_PR_TOKEN` secret, a fine-grained token with Pull requests write access. Merge that PR.
- Tag the merge commit on `main` with `vX.Y.Z`. The tag starts the `Release verified binaries` workflow (`.github/workflows/release.yaml`). It waits for the `Build binaries` run of the tagged commit to succeed, checks that the tag matches `pubspec.yaml`, attaches the verified binaries to a draft GitHub Release, and then publishes it.
- The workflow leaves an already published GitHub Release unchanged.
