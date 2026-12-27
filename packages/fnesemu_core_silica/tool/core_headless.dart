// the headless runner of fnesemu_core with the cores of this package in place
// of those of fnesemu_core for the same systems
import 'package:fnesemu_core_silica/fnesemu_core_silica.dart';

import '../../fnesemu_core/tool/core_headless.dart' as runner;

Future<void> main(List<String> args) {
  if (!registerSilicaCores()) throw UnsupportedError('no native cores');
  return runner.main(args);
}
