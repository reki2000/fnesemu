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
  test(
    'Web run batches dispatches and fuses run with prefetch in one submit',
    () async {
      final previous = _descriptor(_navigator, 'gpu'.toJS);
      addTearDown(() {
        if (previous == null) {
          _delete(_navigator, 'gpu'.toJS);
        } else {
          _define(_navigator, 'gpu'.toJS, previous);
        }
      });
      final log = <String>[];
      var encoders = 0, submits = 0, nextPipe = 0;
      final queue = JSObject()
        ..['writeBuffer'] = ((JSObject _, JSNumber offset, JSObject __) {
          log.add('write:${offset.toDartInt}');
        }).toJS
        ..['submit'] = ((JSArray<JSObject> _) {
          submits++;
          log.add('submit');
        }).toJS
        ..['onSubmittedWorkDone'] = (() => Future<JSAny?>.value(
          null,
        ).toJS).toJS;
      final raw = JSObject()
        ..['queue'] = queue
        ..['addEventListener'] = ((JSString _, JSFunction __) {}).toJS
        ..['lost'] = Completer<JSObject>().future.toJS
        ..['pushErrorScope'] = ((JSString _) {}).toJS
        ..['popErrorScope'] = (() => Future<JSObject?>.value(null).toJS).toJS
        ..['createBuffer'] = ((JSObject _) {
          return JSObject()
            ..['destroy'] = (() {}).toJS
            ..['unmap'] = (() {}).toJS
            ..['mapAsync'] =
                ((JSNumber _, JSNumber __, JSNumber ___) =>
                        Future<JSAny?>.value(null).toJS)
                    .toJS
            ..['getMappedRange'] = ((JSNumber _, JSNumber size) => Uint32List(
              size.toDartInt ~/ 4,
            ).buffer.toJS).toJS;
        }).toJS
        ..['createBindGroupLayout'] = ((JSObject _) => JSObject()).toJS
        ..['createPipelineLayout'] = ((JSObject _) => JSObject()).toJS
        ..['createBindGroup'] = ((JSObject _) => JSObject()).toJS
        ..['createShaderModule'] = ((JSObject _) => JSObject()).toJS
        ..['createComputePipeline'] = ((JSObject _) {
          final id = nextPipe++;
          return JSObject()..['id'] = id.toJS;
        }).toJS
        ..['createCommandEncoder'] = (() {
          encoders++;
          log.add('encoder');
          return JSObject()
            ..['beginComputePass'] = (() {
              return JSObject()
                ..['setPipeline'] = ((JSObject pipe) {
                  log.add('pipe:${(pipe['id'] as JSNumber).toDartInt}');
                }).toJS
                ..['setBindGroup'] =
                    ((
                          JSNumber _,
                          JSObject __,
                          JSObject? dyn,
                          JSNumber? ___,
                          JSNumber? ____,
                        ) {
                          if (dyn != null) {
                            final off = (dyn['0'] as JSNumber).toDartInt;
                            log.add('group:$off');
                          } else {
                            log.add('group');
                          }
                        })
                        .toJS
                ..['dispatchWorkgroups'] =
                    ((JSNumber x, JSNumber y, JSNumber z) {
                      log.add(
                        'dispatch:${x.toDartInt},${y.toDartInt},${z.toDartInt}',
                      );
                    }).toJS
                ..['end'] = (() => log.add('end')).toJS;
            }).toJS
            ..['copyBufferToBuffer'] =
                ((
                      JSObject _,
                      JSNumber __,
                      JSObject ___,
                      JSNumber ____,
                      JSNumber _____,
                    ) {
                      log.add('copy');
                    })
                    .toJS
            ..['finish'] = (() => JSObject()).toJS;
        }).toJS;
      final adapter = JSObject()
        ..['limits'] = JSObject()
        ..['requestDevice'] = ((JSObject _) => Future.value(raw).toJS).toJS;
      final gpu = JSObject()
        ..['requestAdapter'] = ((JSObject _) => Future.value(
          adapter,
        ).toJS).toJS;
      _define(
        _navigator,
        'gpu'.toJS,
        JSObject()
          ..['value'] = gpu
          ..['configurable'] = true.toJS,
      );
      await ComputeDevice.prepare();
      final device = ComputeDevice.open()!;
      device.metricsEnabled = true;
      final program = device.program(
        'shader',
        ['a', 'b'],
        [
          const ComputeBinding(ComputeBindingKind.storage, 64),
          const ComputeBinding(ComputeBindingKind.params, 64),
        ],
      );
      final stride = program.paramStride;
      final params = Uint32List(stride ~/ 4 * 4);
      // 4 dispatches: entry 0, entry 0 (same pipe), zero-sized (skipped), entry 1
      final dispatches = Uint32List.fromList([
        0,
        2,
        1,
        1,
        0,
        3,
        1,
        1,
        1,
        0,
        1,
        1,
        1,
        4,
        2,
        1,
      ]);
      program.run(dispatches, 4, params);
      program.prefetch(0, 0, 16);
      expect(encoders, 1);
      expect(submits, 1);
      expect(log, [
        'write:0',
        'encoder',
        'pipe:0',
        'group:0',
        'dispatch:2,1,1',
        'group:$stride',
        'dispatch:3,1,1',
        'pipe:1',
        'group:${stride * 3}',
        'dispatch:4,2,1',
        'end',
        'copy',
        'submit',
      ]);
      expect(device.takeMetrics()['submits'], 1);
      await program.fetching;
      program.read(0, 0, Uint32List(4));

      // A write after run flushes the pending encoder before writeBuffer.
      log.clear();
      program.run(Uint32List.fromList([0, 1, 1, 1]), 1, params);
      program.write(0, 4, Uint32List(1));
      expect(log, [
        'write:0',
        'encoder',
        'pipe:0',
        'group:0',
        'dispatch:1,1,1',
        'end',
        'submit',
        'write:4',
      ]);

      // A standalone run flushes on the next microtask.
      log.clear();
      program.run(Uint32List.fromList([1, 1, 1, 1]), 1, params);
      expect(log.contains('submit'), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(log.last, 'submit');
      program.dispose();
    },
  );
}
