import 'package:flutter/material.dart';
import 'package:fnesemu_core/app_api.dart';
import 'package:fnesemu_core_silica/fnesemu_core_silica.dart';

import 'gui/app.dart';
import 'gui/media_decoder/licenses.dart';
import 'gui/storage.dart';

// the version given by --dart-define=APP_VERSION=... at build time
const _version = String.fromEnvironment('APP_VERSION');

// --dart-define=SILICA=true runs the cores written in Silica where there are any
const _silica = bool.fromEnvironment('SILICA');

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  logs.sink = (event) => debugPrint(event.toString());
  registerMediaDecoderLicenses();
  if (_silica && !registerSilicaCores()) {
    debugPrint('no Silica cores for this platform');
  }

  const debugEnv = bool.fromEnvironment("DEBUG", defaultValue: false);
  const config = Config(debug: debugEnv);

  final storage = await Storage.open();

  runApp(MyApp(
      title: _version.isEmpty ? "fnesemu" : "fnesemu $_version",
      storage: storage,
      config: config));
}
