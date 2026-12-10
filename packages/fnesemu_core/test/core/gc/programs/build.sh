#!/bin/sh
# Builds the GameCube test programs into DOL files and disc images next to
# the sources. Needs clang and ld.lld with the PowerPC target and the Dart
# SDK; the produced files are kept in Git so the tests do not need clang.
set -eu
cd "$(dirname "$0")"
here=$(pwd)
package=$here/../../../..
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cflags="--target=powerpc-unknown-eabi -mcpu=750 -O2 -ffreestanding -nostdlib -fno-builtin"

clang $cflags -c crt0.S -o "$out/crt0.o"
for program in colorbars; do
  clang $cflags -c $program.c -o "$out/$program.o"
  ld.lld -T gc.ld "$out/crt0.o" "$out/$program.o" -o "$out/$program.elf"
  (cd "$package" && dart run tool/gc_make_dol.dart \
    "$out/$program.elf" "$here/$program.dol" --disc "$here/$program.iso")
done

clang $cflags -c irq_vectors.S -o "$out/irq_vectors.o"
clang $cflags -c irqtest.c -o "$out/irqtest.o"
ld.lld -T gc.ld "$out/crt0.o" "$out/irq_vectors.o" "$out/irqtest.o" -o "$out/irqtest.elf"
(cd "$package" && dart run tool/gc_make_dol.dart \
  "$out/irqtest.elf" "$here/irqtest.dol" --disc "$here/irqtest.iso")

clang $cflags -c gxtest.c -o "$out/gxtest.o"
ld.lld -T gc.ld "$out/crt0.o" "$out/gxtest.o" -o "$out/gxtest.elf"
(cd "$package" && dart run tool/gc_make_dol.dart \
  "$out/gxtest.elf" "$here/gxtest.dol" --disc "$here/gxtest.iso")

clang $cflags -c fputest.c -o "$out/fputest.o"
ld.lld -T gc.ld "$out/crt0.o" "$out/fputest.o" -o "$out/fputest.elf"
(cd "$package" && dart run tool/gc_make_dol.dart \
  "$out/fputest.elf" "$here/fputest.dol" --disc "$here/fputest.iso")
