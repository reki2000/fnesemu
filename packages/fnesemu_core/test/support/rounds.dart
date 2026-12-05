/// The number of randomized rounds that a test runs. The browser run takes
/// a tenth of [count]: the VM runs on every host cover the full count, and
/// the browser run checks the code paths of the web compilers.
int rounds(int count) => _browser ? (count + 9) ~/ 10 : count;

const _browser = bool.fromEnvironment('dart.library.js_interop');
