// the headless runner of fnesemu_core with the PS2 core of this package
import 'package:fnesemu_core_zig/fnesemu_core_zig.dart';

import '../../fnesemu_core/tool/core_headless.dart' as runner;

Future<void> main(List<String> args) {
  if (!registerZigCores()) throw UnsupportedError('no native core');
  return runner.main(args);
}
