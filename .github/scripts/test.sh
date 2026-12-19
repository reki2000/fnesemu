#!/usr/bin/env bash
set -euo pipefail
runtime=${1:-vm}

flutter pub get
if [[ "$runtime" == vm ]]; then
  bash "$MP_BUILD_SCRIPTS/test.sh" flutter "$runtime"
else
  # Headless Chrome can lack WebGL on GPU-less Linux runners. Skwasm
  # then rejects the only build before the first suite can report.
  if [[ "$runtime" == wasm && "${RUNNER_OS:-}" == Linux ]]; then
    wrapper=$(mktemp "$RUNNER_TEMP/chrome-wasm.XXXXXX")
    trap 'rm -f "$wrapper"' EXIT
    printf '#!/bin/bash\nexec %q --use-angle=swiftshader --enable-unsafe-swiftshader "$@"\n' "$CHROME_EXECUTABLE" > "$wrapper"
    chmod +x "$wrapper"
    export CHROME_EXECUTABLE="$wrapper"
  fi
  # The browser run of the app suites takes seconds after the compile, but it
  # sometimes hangs before any test reports; stop it and run it again.
  bash .github/scripts/watchdog.sh 'Generated wasm module' 30 3 \
    bash "$MP_BUILD_SCRIPTS/test.sh" flutter "$runtime"
fi
(
  cd packages/cdrom_image
  dart pub get
  if [[ "$runtime" == vm ]]; then
    bash "$MP_BUILD_SCRIPTS/test.sh" dart "$runtime"
  else
    # Other upstream suites load fixtures with dart:io; keep them on every VM host.
    bash "$MP_BUILD_SCRIPTS/test.sh" dart "$runtime" test/cue_references_test.dart test/disc_image_test.dart
  fi
)
(
  cd packages/mp_jit_recompiler
  dart pub get
  if [[ "$runtime" == vm ]]; then
    bash "$MP_BUILD_SCRIPTS/test.sh" dart "$runtime"
  else
    mapfile -t shards < <(bash ../../.github/scripts/browser_shards.sh 1)
    bash "$MP_BUILD_SCRIPTS/test.sh" dart "$runtime" "${shards[@]}"
  fi
)
(
  cd packages/fnesemu_core
  dart pub get
  if [[ "$runtime" == vm ]]; then
    bash "$MP_BUILD_SCRIPTS/test.sh" dart "$runtime"
  else
    # The browser compiles each suite on its own, and the suites of a run
    # share the thread of one page, so one suite that imports the others
    # takes the least time.
    mapfile -t shards < <(bash ../../.github/scripts/browser_shards.sh 1)
    bash "$MP_BUILD_SCRIPTS/test.sh" dart "$runtime" "${shards[@]}"
  fi
)
(cd packages/mp_pixel_image && flutter pub get && bash "$MP_BUILD_SCRIPTS/test.sh" flutter "$runtime")
# dart:ffi programs on the GPU; the test skips on hosts without an adapter
if [[ "$runtime" == vm ]]; then
  (cd packages/mp_compute && dart pub get && bash "$MP_BUILD_SCRIPTS/test.sh" dart "$runtime")
fi
