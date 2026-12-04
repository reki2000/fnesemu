#!/usr/bin/env bash
set -euo pipefail
runtime=${1:-vm}

flutter pub get
bash "$MP_BUILD_SCRIPTS/test.sh" flutter "$runtime"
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
(cd packages/mp_jit_recompiler && dart pub get && bash "$MP_BUILD_SCRIPTS/test.sh" dart "$runtime")
(
  cd packages/fnesemu_core
  dart pub get
  if [[ "$runtime" == vm ]]; then
    bash "$MP_BUILD_SCRIPTS/test.sh" dart "$runtime"
  else
    # The browser compiles each suite on its own; a few suites that import the
    # others take a fraction of the time.
    mapfile -t shards < <(bash ../../.github/scripts/browser_shards.sh 4)
    bash "$MP_BUILD_SCRIPTS/test.sh" dart "$runtime" "${shards[@]}"
  fi
)
(cd packages/mp_pixel_image && flutter pub get && bash "$MP_BUILD_SCRIPTS/test.sh" flutter "$runtime")
# dart:ffi programs on the GPU; the test skips on hosts without an adapter
if [[ "$runtime" == vm ]]; then
  (cd packages/mp_compute && dart pub get && bash "$MP_BUILD_SCRIPTS/test.sh" dart "$runtime")
fi
