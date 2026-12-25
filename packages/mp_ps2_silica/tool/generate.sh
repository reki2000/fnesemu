#!/bin/sh
# Generates src/ps2.c from the Silica sources. SLC names the compiler.
set -e
cd "$(dirname "$0")/.."
"${SLC:-slc}" build --shared --emit-c --portable-c src/ps2 -o src/ps2.c
