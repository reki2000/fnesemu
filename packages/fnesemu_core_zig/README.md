# fnesemu_core_zig

The PS2 core written in Zig. It exports the same C functions as the core of `fnesemu_core_silica`, so the Dart bridge of that package drives it. It is an experiment to compare how the two languages feel for the same emulator.

It has the interpreters of the EE, the IOP and the VUs, the devices and the software GS. It has no JIT and no GPU drawing, and speed is not a goal.

The saved states have the layout of the Silica core, and each core loads the states of the other.

The build hook runs the `zig` of the path (0.14) and builds for x86-64 Linux only.

```
dart build cli -t tool/core_headless.dart -o DIR
DIR/bundle/bin/core_headless bench ps2 <bios> <disc> --frame-runner --checksum
```
