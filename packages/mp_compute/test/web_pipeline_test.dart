@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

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
        return JSObject()..['destroy'] = (() { destroyed++; }).toJS;
      }).toJS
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
    ComputeProgram make({int bytes = 4, String source = 'shader'}) =>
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
    second.dispose();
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
