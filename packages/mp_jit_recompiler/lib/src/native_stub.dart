import 'runtime.dart';

bool get supported => false;

JitRuntime? create(int ctxWords, int addrMask, JitRead read, JitWrite write,
        int pageShift, {bool singleVectors = false}) =>
    null;

void resetPool() {}
