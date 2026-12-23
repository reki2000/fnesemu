@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:mp_compute/mp_compute.dart';
import 'package:test/test.dart';

@JS('navigator')
external JSObject get _navigator;
@JS('Object.defineProperty')
external JSObject _define(JSObject object, JSString key, JSObject descriptor);
@JS('Object.getOwnPropertyDescriptor')
external JSObject? _descriptor(JSObject object, JSString key);
@JS('Reflect.deleteProperty')
external bool _delete(JSObject object, JSString key);

void main() {
  test('Web pipelines are reused without sharing buffers or caching failures', () async {
    final previous = _descriptor(_navigator, 'gpu'.toJS);
    addTearDown(() {
      if (previous == null) {
        _delete(_navigator, 'gpu'.toJS);
      } else {
        _define(_navigator, 'gpu'.toJS, previous);
      }
    });
    var builds = 0, buffers = 0, destroyed = 0;
    final written = <List<int>>[];
    final results = Uint32List.fromList([7, 0xffffffff, 0x80000000, 1, 5]);
    JSObject? nextError;
    final raw = JSObject()
      ..['addEventListener'] = ((JSString _, JSFunction __) {}).toJS
      ..['lost'] = Completer<JSObject>().future.toJS
      ..['pushErrorScope'] = ((JSString _) {}).toJS
      ..['popErrorScope'] = (() {
        final error = nextError;
        nextError = null;
        return Future<JSObject?>.value(error).toJS;
      }).toJS
      ..['createBuffer'] = ((JSObject _) {
        buffers++;
        return JSObject()
          ..['destroy'] = (() { destroyed++; }).toJS
          ..['mapAsync'] = ((JSNumber _, JSNumber __, JSNumber ___) =>
              Future<JSAny?>.value().toJS).toJS
          ..['getMappedRange'] = ((JSNumber _, JSNumber __) =>
              results.buffer.toJS).toJS
          ..['unmap'] = (() {}).toJS;
      }).toJS
      ..['queue'] = (JSObject()
        ..['submit'] = ((JSAny _) {}).toJS
        ..['writeBuffer'] = ((JSObject _, JSNumber at, JSObject data,
            [JSNumber? from, JSNumber? bytes]) {
          written.add([
            at.toDartInt,
            ...bytes == null
                ? (data as JSUint32Array).toDart
                : (data as JSArrayBuffer)
                    .toDart
                    .asUint32List(from!.toDartInt, bytes.toDartInt ~/ 4),
          ]);
        }).toJS)
      ..['createCommandEncoder'] = (() => JSObject()
        ..['copyBufferToBuffer'] = ((JSObject _, JSNumber __, JSObject ___,
            JSNumber ____, JSNumber _____) {}).toJS
        ..['finish'] = (() => JSObject()).toJS).toJS
      ..['createBindGroupLayout'] = ((JSObject _) => JSObject()).toJS
      ..['createPipelineLayout'] = ((JSObject _) => JSObject()).toJS
      ..['createBindGroup'] = ((JSObject _) => JSObject()).toJS
      ..['createShaderModule'] = ((JSObject _) => JSObject()).toJS
      ..['createComputePipeline'] = ((JSObject _) {
        builds++;
        return JSObject();
      }).toJS;
    final adapter = JSObject()
      ..['limits'] = JSObject()
      ..['requestDevice'] = ((JSObject _) => Future.value(raw).toJS).toJS;
    final gpu = JSObject()
      ..['requestAdapter'] = ((JSObject _) => Future.value(adapter).toJS).toJS;
    _define(_navigator, 'gpu'.toJS, JSObject()
      ..['value'] = gpu
      ..['configurable'] = true.toJS);
    await ComputeDevice.prepare();
    final device = ComputeDevice.open()!;
    ComputeProgram make({int bytes = 64, String source = 'shader'}) =>
        device.program(source, ['tile'], [
          ComputeBinding(ComputeBindingKind.storage, bytes),
        ]);
    final first = make();
    first.dispose();
    final second = make();
    expect(builds, 1);
    expect(device.pipelineCompilations, 1);
    expect(buffers, 2);
    expect(destroyed, 1);
    final words = Uint32List.fromList([1, 0xffffffff, 0x80000000, 4, 5, 6]);
    second
      ..write(0, 8, words, 1, 4)
      ..write(0, 0, words, 0, 2);
    expect(written, [
      [8, 0xffffffff, 0x80000000, 4],
      [0, 1, 0xffffffff],
    ]);
    second.prefetch(0, 0, 20);
    await second.fetching;
    final read = Uint32List(3);
    second.read(0, 4, read);
    expect(read, [0xffffffff, 0x80000000, 1]);
    final before = destroyed;
    second.dispose();
    expect(destroyed, before + 2);
    make(bytes: 8).dispose();
    expect(builds, 2);
    nextError = JSObject()..['message'] = 'invalid shader'.toJS;
    make(source: 'invalid').dispose();
    await Future<void>.delayed(Duration.zero);
    make(source: 'invalid').dispose();
    expect(builds, 4);
    expect(destroyed, buffers);
  });
}
