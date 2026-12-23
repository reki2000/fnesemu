/// Whether dart2wasm compiled the code. A view of a typed list with elements
/// of another size, such as a `Uint16List` over the bytes of a `Uint8List`,
/// is one load in native code. In Wasm it calls a method that puts bytes
/// together with checks for each, so hot loops take the bytes there.
const isDart2Wasm = bool.fromEnvironment('dart.tool.dart2wasm');
