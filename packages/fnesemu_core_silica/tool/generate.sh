#!/bin/sh
# Generates src/<core>.c for each core from the Silica sources. A core is one
# compilation unit of its own directory and of the shared ones, as the language
# has no imports between directories. SLC names the compiler.
set -e
cd "$(dirname "$0")/.."
unit=$(mktemp -d)
trap 'rm -r "$unit"' EXIT
for core in ps2; do
  mkdir "$unit/$core"
  for dir in common jit "$core"; do
    for file in silica/$dir/*.slc; do
      sed "s/^package .*/package $core/" "$file" > "$unit/$core/${dir}_$(basename "$file")"
    done
  done
  "${SLC:-slc}" build --shared --emit-c --portable-c "$unit/$core" -o "src/$core.c"
done
