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
  for dir in common jit gpu "$core"; do
    for file in silica/$dir/*.slc; do
      sed "s/^package .*/package $core/" "$file" > "$unit/$core/${dir}_$(basename "$file")"
    done
  done
  # the shader, which the Dart core has too, as a string constant
  shader=../fnesemu_core/lib/src/core/ps2/gs/gs_compute_shader.dart
  {
    printf 'package %s\n\nconst GS_SHADER Str = "' "$core"
    sed -n "/r'''\$/,/^'''/p" "$shader" | sed '1d;$d;s/\\/\\\\/g;s/"/\\"/g;s,^ *//.*,,' | awk '{ printf "%s\\n", $0 }'
    printf '"\n'
  } > "$unit/$core/shader.slc"
  "${SLC:-slc}" build --shared --emit-c --portable-c "$unit/$core" -o "src/$core.c"
done
