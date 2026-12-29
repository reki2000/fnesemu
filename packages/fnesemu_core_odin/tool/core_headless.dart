// the headless runner of fnesemu_core with the PS2 core of this package
import 'package:fnesemu_core_odin/fnesemu_core_odin.dart';

import '../../fnesemu_core/tool/core_headless.dart' as runner;

Future<void> main(List<String> args) {
  if (!registerOdinCores()) throw UnsupportedError('no native core');
  return runner.main(args);
}
