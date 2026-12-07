// Compiles a dart2wasm-generated main module from `source` which can then
// be instantiated via the `instantiate` method.
//
// `source` needs to be a `Response` object (or promise thereof) e.g. created
// via the `fetch()` JS API.
export async function compileStreaming(source) {
  const builtins = {builtins: ['js-string']};
  return new CompiledApp(
      await WebAssembly.compileStreaming(source, builtins), builtins);
}

// Compiles a dart2wasm-generated wasm module from `bytes` which is then
// instantiable via the `instantiate` method.
export async function compile(bytes) {
  const builtins = {builtins: ['js-string']};
  return new CompiledApp(await WebAssembly.compile(bytes, builtins), builtins);
}

class CompiledApp {
  constructor(module, builtins) {
    this.module = module;
    this.builtins = builtins;
  }

  // The second argument is an options object containing:
  // `loadDeferredModules` is a JS function that takes an array of module names
  //   matching wasm files produced by the dart2wasm compiler. It also takes a
  //   callback that should be invoked for each loaded module with 2 arguments:
  //   (1) the module name, (2) the loaded module in a format supported by
  //   `WebAssembly.compile` or `WebAssembly.compileStreaming`. The callback
  //   returns a Promise that resolves when the module is instantiated.
  //   loadDeferredModules should return a Promise that resolves when all the
  //   modules have been loaded and the callback promises have resolved.
  // `loadDeferredId` is a JS function that takes load ID produced by the
  //   compiler when the `use-load-ids` option is passed. Each load ID maps to
  //   one or more wasm files as specified in the emitted JSON file. It also
  //   takes a callback that should be invoked for each loaded module with 2
  //   arguments: (1) the module name, (2) the loaded module in a format
  //   supported by `WebAssembly.compile` or `WebAssembly.compileStreaming`.
  //   The callback returns a Promise that resolves when the module is
  //   instantiated.
  //   loadDeferredId should return a Promise that resolves when all the
  //   modules have been loaded and the callback promises have resolved.
  async instantiate(additionalImports, {loadDeferredModules, loadDeferredId} = {}) {
    let dartInstance;

    // Prints to the console
    function printToConsole(value) {
      if (typeof dartPrint == "function") {
        dartPrint(value);
        return;
      }
      if (typeof console == "object" && typeof console.log != "undefined") {
        console.log(value);
        return;
      }
      if (typeof print == "function") {
        print(value);
        return;
      }

      throw "Unable to print message: " + value;
    }

    // A special symbol attached to functions that wrap Dart functions.
    const jsWrappedDartFunctionSymbol = Symbol("JSWrappedDartFunction");

    function finalizeWrapper(dartFunction, wrapped) {
      wrapped.dartFunction = dartFunction;
      wrapped[jsWrappedDartFunctionSymbol] = true;
      return wrapped;
    }

    // Imports
    const dart2wasm = {
            AB: x0 => new Int16Array(x0),
      AC: (o, start, length) => new Uint8ClampedArray(o.buffer, o.byteOffset + start, length),
      AD: x0 => x0.width,
      AE: (wasmFunction,f) => finalizeWrapper(f, function(x0,x1) { return wasmFunction(f,arguments.length,x0,x1) }),
      AF: x0 => x0.wheelDeltaX,
      AG: x0 => x0.state,
      AH: (x0,x1) => x0.createEvent(x1),
      AI: x0 => x0.offsetHeight,
      AJ: (x0,x1) => { x0.onsuccess = x1 },
      AK: (o, start, length) => new BigUint64Array(o.buffer, o.byteOffset + start, length),
      AL: (x0,x1) => { x0.decoding = x1 },
      AM: (x0,x1) => x0.getModifierState(x1),
      B: s => printToConsole(s),
      BB: (jsArray, jsArrayOffset, wasmArray, wasmArrayOffset, length) => {
        const getValue = dartInstance.exports.$wasmI16ArrayGet;
        for (let i = 0; i < length; i++) {
          jsArray[jsArrayOffset + i] = getValue(wasmArray, wasmArrayOffset + i);
        }
      },
      BC: (o, start, length) => new Uint8Array(o.buffer, o.byteOffset + start, length),
      BD: x0 => x0.screen,
      BE: x0 => new ResizeObserver(x0),
      BF: x0 => x0.key,
      BG: (x0,x1) => x0.go(x1),
      BH: (x0,x1,x2,x3) => x0.initEvent(x1,x2,x3),
      BI: x0 => x0.offsetWidth,
      BJ: x0 => x0.result,
      BK: (a, l) => a.length = l,
      BL: (x0,x1) => { x0.crossOrigin = x1 },
      BM: x0 => x0.metaKey,
      C: Function.prototype.call.bind(Number.prototype.toString),
      CB: x0 => new Uint16Array(x0),
      CC: (o, start, length) => new Int8Array(o.buffer, o.byteOffset + start, length),
      CD: o => {
        if (o === null || o === undefined) return 0;
        if (typeof(o) === 'string') return 1;
        return 2;
      },
      CE: (x0,x1) => x0.getPropertyValue(x1),
      CF: x0 => x0.identifier,
      CG: x0 => x0.parentElement,
      CH: x0 => x0.readText(),
      CI: x0 => x0.stopPropagation(),
      CJ: (x0,x1,x2) => x0.put(x1,x2),
      CK: (wasmFunction,f) => finalizeWrapper(f, function(x0,x1,x2) { return wasmFunction(f,arguments.length,x0,x1,x2) }),
      CL: (x0,x1) => x0.createObjectURL(x1),
      CM: x0 => x0.altKey,
      D: Function.prototype.call.bind(BigInt.prototype.toString),
      DB: x0 => new Int32Array(x0),
      DC: (x0,x1) => x0.querySelector(x1),
      DD: x0 => x0.tabIndex,
      DE: x0 => globalThis.parseFloat(x0),
      DF: x0 => x0.touches,
      DG: (x0,x1) => x0.querySelectorAll(x1),
      DH: x0 => x0.clipboard,
      DI: x0 => x0.disabled,
      DJ: (x0,x1,x2,x3) => x0.putImageData(x1,x2,x3),
      DK: (wasmFunction,f) => finalizeWrapper(f, function(x0,x1,x2) { return wasmFunction(f,arguments.length,x0,x1,x2) }),
      DL: x0 => x0.URL,
      DM: x0 => x0.ctrlKey,
      E: (exn) => {
        let stackString = exn.toString();
        let frames = stackString.split('\n');
        let drop = 4;
        if (frames[0].startsWith('Error')) {
            drop += 1;
        }
        return frames.slice(drop).join('\n');
      },
      EB: (jsArray, jsArrayOffset, wasmArray, wasmArrayOffset, length) => {
        const getValue = dartInstance.exports.$wasmI32ArrayGet;
        for (let i = 0; i < length; i++) {
          jsArray[jsArrayOffset + i] = getValue(wasmArray, wasmArrayOffset + i);
        }
      },
      EC: (x0,x1) => x0.item(x1),
      ED: (x0,x1) => x0.contains(x1),
      EE: (x0,x1) => x0.getComputedStyle(x1),
      EF: x0 => x0.pressure,
      EG: (x0,x1) => x0.requestAnimationFrame(x1),
      EH: (x0,x1) => x0.writeText(x1),
      EI: (x0,x1) => { x0.min = x1 },
      EJ: x0 => x0.arrayBuffer(),
      EK: x0 => new WebAssembly.Module(x0),
      EL: x0 => new Blob(x0),
      EM: x0 => x0.isComposing,
      F: () => new Error().stack,
      FB: x0 => new Uint32Array(x0),
      FC: x0 => x0.length,
      FD: x0 => x0.activeElement,
      FE: x0 => x0.documentElement,
      FF: x0 => x0.tiltY,
      FG: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      FH: x0 => x0.unlock(),
      FI: (x0,x1) => { x0.max = x1 },
      FJ: (x0,x1) => x0.transferFromImageBitmap(x1),
      FK: (x0,x1) => new WebAssembly.Instance(x0,x1),
      FL: (x0,x1,x2,x3,x4) => ({type: x0,data: x1,premultiplyAlpha: x2,colorSpaceConversion: x3,preferAnimation: x4}),
      FM: x0 => x0.code,
      G: s => JSON.stringify(s),
      GB: x0 => new Float32Array(x0),
      GC: (x0,x1) => x0.querySelectorAll(x1),
      GD: x0 => x0.parentNode,
      GE: x0 => x0.computedStyleMap(),
      GF: x0 => x0.tiltX,
      GG: x0 => x0.now(),
      GH: (x0,x1) => x0.lock(x1),
      GI: (x0,x1) => { x0.disabled = x1 },
      GJ: x0 => x0.height,
      GK: x0 => x0.exports,
      GL: x0 => new window.ImageDecoder(x0),
      GM: x0 => x0.repeat,
      H: Function.prototype.call.bind(Number.prototype.toString),
      HB: (jsArray, jsArrayOffset, wasmArray, wasmArrayOffset, length) => {
        const getValue = dartInstance.exports.$wasmF32ArrayGet;
        for (let i = 0; i < length; i++) {
          jsArray[jsArrayOffset + i] = getValue(wasmArray, wasmArrayOffset + i);
        }
      },
      HC: (x0,x1) => x0.getAttribute(x1),
      HD: x0 => x0.tagName,
      HE: (x0,x1) => x0.get(x1),
      HF: x0 => x0.pointerType,
      HG: x0 => x0.performance,
      HH: x0 => x0.orientation,
      HI: (x0,x1) => { x0.scrollLeft = x1 },
      HJ: x0 => x0.width,
      HK: x0 => globalThis.WebAssembly.validate(x0),
      HL: x0 => x0.name,
      HM: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      I: Function.prototype.call.bind(String.prototype.indexOf),
      IB: x0 => new Float64Array(x0),
      IC: x0 => x0.remove(),
      ID: x0 => x0.target,
      IE: (o, p) => p in o,
      IF: x0 => x0.pointerId,
      IG: (d, digits) => d.toFixed(digits),
      IH: (x0,x1) => x0.querySelector(x1),
      II: (x0,x1) => { x0.spellcheck = x1 },
      IJ: x0 => x0.rasterEndMilliseconds,
      IK: x0 => x0.buffer,
      IL: x0 => x0.repetitionCount,
      IM: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      J: (s, p, i) => s.lastIndexOf(p, i),
      JB: (jsArray, jsArrayOffset, wasmArray, wasmArrayOffset, length) => {
        const getValue = dartInstance.exports.$wasmF64ArrayGet;
        for (let i = 0; i < length; i++) {
          jsArray[jsArrayOffset + i] = getValue(wasmArray, wasmArrayOffset + i);
        }
      },
      JC: (x0,x1) => x0.appendChild(x1),
      JD: x0 => x0.clientY,
      JE: (x0,x1) => { x0.textContent = x1 },
      JF: x0 => x0.getCoalescedEvents(),
      JG: x0 => x0.maxHeight,
      JH: (x0,x1) => { x0.title = x1 },
      JI: (x0,x1) => { x0.disabled = x1 },
      JJ: x0 => x0.rasterStartMilliseconds,
      JK: x0 => new WebAssembly.Memory(x0),
      JL: x0 => x0.frameCount,
      JM: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      K: (exn) => {
        if (exn instanceof Error) {
          return exn.stack;
        } else {
          return null;
        }
      },
      KB: x0 => new ArrayBuffer(x0),
      KC: (x0,x1) => x0.append(x1),
      KD: x0 => x0.clientX,
      KE: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      KF: (x0,x1) => x0.getModifierState(x1),
      KG: x0 => x0.maxWidth,
      KH: (x0,x1) => x0.vibrate(x1),
      KI: (a, i) => a.splice(i, 1),
      KJ: x0 => x0.imageBitmaps,
      KK: (x0,x1,x2,x3) => x0.register(x1,x2,x3),
      KL: x0 => x0.selectedTrack,
      KM: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      L: o => o === undefined,
      LB: (x0,x1,x2) => new Uint8Array(x0,x1,x2),
      LC: (x0,x1,x2,x3) => x0.setProperty(x1,x2,x3),
      LD: (x0,x1,x2) => x0.setAttribute(x1,x2),
      LE: x0 => x0.matches,
      LF: s => s.trimLeft(),
      LG: x0 => x0.minHeight,
      LH: x0 => x0.arrayBuffer(),
      LI: a => a.pop(),
      LJ: (x0,x1) => { x0.height = x1 },
      LK: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      LL: x0 => x0.completed,
      LM: x0 => x0.id,
      M: o => String(o),
      MB: (x0,x1,x2) => new DataView(x0,x1,x2),
      MC: x0 => x0.style,
      MD: x0 => x0.getBoundingClientRect(),
      ME: (x0,x1) => x0.matchMedia(x1),
      MF: s => s.toUpperCase(),
      MG: x0 => x0.minWidth,
      MH: o => {
        if (o === null || o === undefined) return 0;
        if (o instanceof ArrayBuffer) return 1;
        if (globalThis.SharedArrayBuffer !== undefined &&
            o instanceof SharedArrayBuffer) {
          return 2;
        }
        return 3;
      },
      MI: (map, o, v) => map.set(o, v),
      MJ: (x0,x1) => { x0.width = x1 },
      MK: x0 => new FinalizationRegistry(x0),
      ML: x0 => x0.ready,
      MM: x0 => x0.index,
      N: (c) =>
      queueMicrotask(() => dartInstance.exports.$invokeCallback(c)),
      NB: (o, p) => o[p],
      NC: x0 => x0.debugShowSemanticsNodes,
      ND: (ms, c) =>
      setTimeout(() => dartInstance.exports.$invokeCallback(c),ms),
      NE: x0 => x0.matches,
      NF: (x0,x1) => x0[x1],
      NG: (x0,x1) => x0.removeProperty(x1),
      NH: x0 => x0.status,
      NI: (map, o) => map.get(o),
      NJ: x0 => x0.convertToBlob(),
      NK: () => globalThis.FinalizationRegistry,
      NL: x0 => x0.tracks,
      NM: x0 => x0.gamepad,
      O: (x0,x1) => x0.didCreateEngineInitializer(x1),
      OB: (o) => new DataView(o.buffer, o.byteOffset, o.byteLength),
      OC: o => o,
      OD: s => new Date(s * 1000).getTimezoneOffset() * 60,
      OE: o => typeof o === 'function' && o[jsWrappedDartFunctionSymbol] === true,
      OF: x0 => x0.index,
      OG: (x0,x1) => x0.add(x1),
      OH: (x0,x1) => x0.fetch(x1),
      OI: () => new WeakMap(),
      OJ: (x0,x1,x2) => new ImageData(x0,x1,x2),
      OK: (x0,x1,x2) => x0.set(x1,x2),
      OL: x0 => x0.close(),
      OM: x0 => x0.value,
      P: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      PB: Function.prototype.call.bind(Object.getOwnPropertyDescriptor(DataView.prototype, 'byteLength').get),
      PC: o => {
        if (o === undefined || o === null) return 0;
        if (typeof o === 'boolean') return 1;
        return 2;
      },
      PD: Date.now,
      PE: f => f.dartFunction,
      PF: x0 => x0.pop(),
      PG: x0 => x0.data,
      PH: x0 => x0.content,
      PI: x0 => new WeakRef(x0),
      PJ: (x0,x1) => x0.getContext(x1),
      PK: x0 => new WebAssembly.Table(x0),
      PL: (x0,x1) => ({frameIndex: x0,completeFramesOnly: x1}),
      PM: x0 => x0.axes,
      Q: (wasmFunction,f) => finalizeWrapper(f, function() { return wasmFunction(f,arguments.length) }),
      QB: o => o.byteOffset,
      QC: (x0,x1) => x0.warn(x1),
      QD: (handle) => clearTimeout(handle),
      QE: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      QF: x0 => x0.flags,
      QG: (x0,x1) => { x0.scrollTop = x1 },
      QH: x0 => x0.document,
      QI: x0 => x0.deref(),
      QJ: (x0,x1) => new OffscreenCanvas(x0,x1),
      QK: (x0,x1) => x0.unregister(x1),
      QL: (x0,x1) => x0.decode(x1),
      QM: x0 => x0.buttons,
      R: (x0,x1) => ({initializeEngine: x0,autoStart: x1}),
      RB: o => o.buffer,
      RC: x0 => x0.console,
      RD: (a, l) => a.length = l,
      RE: (wasmFunction,f) => finalizeWrapper(f, function(x0,x1) { return wasmFunction(f,arguments.length,x0,x1) }),
      RF: (a, s) => a.join(s),
      RG: (x0,x1,x2) => x0.setSelectionRange(x1,x2),
      RH: () => typeof dartUseDateNowForTicks !== "undefined",
      RI: () => globalThis.WeakRef,
      RJ: x0 => x0.allocationSize(),
      RK: (a, i) => a.splice(i, 1)[0],
      RL: x0 => x0.duration,
      RM: x0 => x0.getGamepads(),
      S: (wasmFunction,f) => finalizeWrapper(f, function(x0,x1) { return wasmFunction(f,arguments.length,x0,x1) }),
      SB: Function.prototype.call.bind(DataView.prototype.getUint8),
      SC: () => globalThis.window,
      SD: (x0,x1) => x0.closest(x1),
      SE: (p, s, f) => p.then(s, (e) => f(e, e === undefined)),
      SF: (x0,x1) => x0.error(x1),
      SG: (x0,x1) => { x0.value = x1 },
      SH: () => Date.now(),
      SI: (o, offsetInBytes, lengthInBytes) => {
        var dst = new ArrayBuffer(lengthInBytes);
        new Uint8Array(dst).set(new Uint8Array(o, offsetInBytes, lengthInBytes));
        return new DataView(dst);
      },
      SJ: (x0,x1) => x0.copyTo(x1),
      SK: (x0,x1) => x0.grow(x1),
      SL: x0 => x0.image,
      SM: x0 => x0.reset(),
      T: x0 => new Promise(x0),
      TB: (b, o) => new DataView(b, o),
      TC: (o, c) => o instanceof c,
      TD: x0 => x0.bottom,
      TE: (o, i) => o[i],
      TF: () => globalThis.console,
      TG: (x0,x1,x2) => x0.setSelectionRange(x1,x2),
      TH: () => 1000 * performance.now(),
      TI: (a, s, e) => a.slice(s, e),
      TJ: (x0,x1) => { x0.height = x1 },
      TK: x0 => x0.length,
      TL: () => globalThis.window.ImageDecoder,
      TM: x0 => x0.vibrationActuator,
      U: (x0,x1,x2) => x0.call(x1,x2),
      UB: (b, o, l) => new DataView(b, o, l),
      UC: (x0,x1) => x0.exec(x1),
      UD: x0 => x0.top,
      UE: o => o.length,
      UF: s => s.trimRight(),
      UG: (x0,x1) => { x0.value = x1 },
      UH: x0 => new Uint8Array(x0),
      UI: () => globalThis.AudioStream,
      UJ: (x0,x1) => { x0.width = x1 },
      UK: (x0,x1) => x0.run(x1),
      UL: x0 => globalThis.showDirectoryPicker(x0),
      UM: x0 => x0.connected,
      V: (constructor, args) => {
        const factoryFunction = constructor.bind.apply(
            constructor, [null, ...args]);
        return new factoryFunction();
      },
      VB: Function.prototype.call.bind(DataView.prototype.getFloat64),
      VC: x0 => x0.length,
      VD: x0 => x0.right,
      VE: o => {
        if (o === undefined) return 1;
        var type = typeof o;
        if (type === 'boolean') return 2;
        if (type === 'number') return 3;
        if (type === 'string') return 4;
        if (o instanceof Array) return 5;
        if (ArrayBuffer.isView(o)) {
          if (o instanceof Int8Array) return 6;
          if (o instanceof Uint8Array) return 7;
          if (o instanceof Uint8ClampedArray) return 8;
          if (o instanceof Int16Array) return 9;
          if (o instanceof Uint16Array) return 10;
          if (o instanceof Int32Array) return 11;
          if (o instanceof Uint32Array) return 12;
          if (o instanceof Float32Array) return 13;
          if (o instanceof Float64Array) return 14;
          if (o instanceof DataView) return 15;
        }
        if (o instanceof ArrayBuffer) return 16;
        // Feature check for `SharedArrayBuffer` before doing a type-check.
        if (globalThis.SharedArrayBuffer !== undefined &&
            o instanceof SharedArrayBuffer) {
            return 17;
        }
        if (o instanceof Promise) return 18;
        return 19;
      },
      VF: x0 => x0.blur(),
      VG: s => {
        if (/[[\]{}()*+?.\\^$|]/.test(s)) {
            s = s.replace(/[[\]{}()*+?.\\^$|]/g, '\\$&');
        }
        return s;
      },
      VH: (x0,x1,x2) => x0.slice(x1,x2),
      VI: x0 => x0.uninit(),
      VJ: (x0,x1) => x0.toDataURL(x1),
      VK: (d, precision) => d.toPrecision(precision),
      VL: x0 => x0.getAllKeys(),
      VM: x0 => x0.hidden,
      W: x0 => new Array(x0),
      WB: o => {
        if (o === null || o === undefined) return 0;
        if (o instanceof Float64Array) return 1;
        return 2;
      },
      WC: (x0,x1) => { x0.lastIndex = x1 },
      WD: x0 => x0.left,
      WE: x0 => x0.language,
      WF: x0 => x0.button,
      WG: x0 => x0.value,
      WH: (x0,x1) => x0.decode(x1),
      WI: x0 => x0.resume(),
      WJ: (x0,x1,x2,x3) => x0.drawImage(x1,x2,x3),
      WK: (d, f) => d.toExponential(f),
      WL: x0 => x0.getAll(),
      WM: (x0,x1) => x0.querySelector(x1),
      X: o => [o],
      XB: Function.prototype.call.bind(DataView.prototype.setFloat64),
      XC: (s, m) => {
        try {
          return new RegExp(s, m);
        } catch (e) {
          return String(e);
        }
      },
      XD: x0 => x0.clientY,
      XE: (x0,x1,x2,x3) => x0.register(x1,x2,x3),
      XF: x0 => x0.innerHeight,
      XG: x0 => x0.selectionDirection,
      XH: (x0,x1) => x0.adoptText(x1),
      XI: (x0,x1,x2,x3,x4,x5) => x0.init(x1,x2,x3,x4,x5),
      XJ: (x0,x1) => x0.getContext(x1),
      XK: (wasmFunction,f) => finalizeWrapper(f, function(x0,x1,x2) { return wasmFunction(f,arguments.length,x0,x1,x2) }),
      XL: (x0,x1) => x0.isSameEntry(x1),
      XM: (x0,x1) => x0.appendChild(x1),
      Y: (o0, o1) => [o0, o1],
      YB: Function.prototype.call.bind(DataView.prototype.setUint8),
      YC: o => o instanceof RegExp,
      YD: x0 => x0.clientX,
      YE: () => globalThis.window.FinalizationRegistry,
      YF: x0 => x0.innerWidth,
      YG: x0 => x0.selectionStart,
      YH: x0 => x0.first(),
      YI: Function.prototype.call.bind(DataView.prototype.getBigUint64),
      YJ: x0 => x0.displayHeight,
      YK: (x0,x1,x2) => x0.slice(x1,x2),
      YL: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      YM: x0 => x0.body,
      Z: (o0, o1, o2) => [o0, o1, o2],
      ZB: (t, s) => t.set(s),
      ZC: (string, times) => string.repeat(times),
      ZD: x0 => x0.changedTouches,
      ZE: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      ZF: x0 => x0.height,
      ZG: x0 => x0.selectionEnd,
      ZH: x0 => x0.next(),
      ZI: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      ZJ: x0 => x0.format,
      ZK: x0 => x0.arrayBuffer(),
      ZL: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      ZM: (x0,x1) => { x0.id = x1 },
      a: (o0, o1, o2, o3) => [o0, o1, o2, o3],
      aB: Function.prototype.call.bind(DataView.prototype.setFloat32),
      aC: x0 => x0.dotAll,
      aD: x0 => x0.offsetY,
      aE: x0 => new window.FinalizationRegistry(x0),
      aF: x0 => x0.width,
      aG: x0 => x0.value,
      aH: x0 => x0.current(),
      aI: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      aJ: x0 => x0.displayWidth,
      aK: x0 => x0.size,
      aL: (x0,x1,x2) => x0.setAttribute(x1,x2),
      aM: x0 => x0.length,
      b: (x0,x1,x2) => { x0[x1] = x2 },
      bB: Function.prototype.call.bind(DataView.prototype.getFloat32),
      bC: x0 => x0.unicode,
      bD: x0 => x0.offsetX,
      bE: (x0,x1) => x0.unregister(x1),
      bF: x0 => x0.clientHeight,
      bG: x0 => x0.selectionDirection,
      bH: (x0,x1) => new Intl.v8BreakIterator(x0,x1),
      bI: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      bJ: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      bK: (x0,x1) => x0.getDirectoryHandle(x1),
      bL: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      bM: x0 => x0.getReader(),
      c: o => o,
      cB: o => {
        if (o === null || o === undefined) return 0;
        if (o instanceof Float32Array) return 1;
        return 2;
      },
      cC: x0 => x0.ignoreCase,
      cD: x0 => x0.type,
      cE: (x0,x1) => x0.contains(x1),
      cF: x0 => x0.clientWidth,
      cG: x0 => x0.selectionStart,
      cH: x0 => x0.v8BreakIterator,
      cI: (x0,x1) => { x0.oncomplete = x1 },
      cJ: (o) => {
        const typeofValue = typeof o;
        return (typeofValue === 'object') ||
            typeofValue === 'function';
      },
      cK: (x0,x1) => x0.getFileHandle(x1),
      cL: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      cM: x0 => x0.value,
      d: (o, p) => o[p],
      dB: Function.prototype.call.bind(DataView.prototype.setUint32),
      dC: x0 => x0.multiline,
      dD: x0 => x0.maxTouchPoints,
      dE: (s) => +s,
      dF: (x0,x1) => { x0.content = x1 },
      dG: x0 => x0.selectionEnd,
      dH: () => globalThis.Intl,
      dI: (x0,x1) => { x0.onabort = x1 },
      dJ: () => globalThis.navigator.gpu,
      dK: x0 => x0.getFile(),
      dL: x0 => x0.webkitRelativePath,
      dM: x0 => x0.done,
      e: () => globalThis,
      eB: Function.prototype.call.bind(DataView.prototype.getUint32),
      eC: (string, token) => string.split(token),
      eD: x0 => x0.platform,
      eE: s => {
        if (!/^\s*[+-]?(?:Infinity|NaN|(?:\.\d+|\d+(?:\.\d*)?)(?:[eE][+-]?\d+)?)\s*$/.test(s)) {
          return NaN;
        }
        return parseFloat(s);
      },
      eF: (x0,x1) => { x0.name = x1 },
      eG: x0 => x0.keyCode,
      eH: (x0,x1) => x0.segment(x1),
      eI: (x0,x1) => { x0.onerror = x1 },
      eJ: (x0,x1) => x0.transaction(x1),
      eK: (x0,x1) => x0.delete(x1),
      eL: (x0,x1) => x0.fetch(x1),
      eM: x0 => x0.read(),
      f: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      fB: o => {
        if (o === null || o === undefined) return 0;
        if (o instanceof Uint32Array) return 1;
        return 2;
      },
      fC: o => o instanceof Array,
      fD: x0 => x0.body,
      fE: s => s.trim(),
      fF: x0 => x0.head,
      fG: (x0,x1) => x0.scrollIntoView(x1),
      fH: x0 => x0.index,
      fI: x0 => x0.message,
      fJ: x0 => ({mode: x0}),
      fK: x0 => x0.hardwareConcurrency,
      fL: x0 => x0.arrayBuffer(),
      fM: x0 => x0.body,
      g: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      gB: Function.prototype.call.bind(DataView.prototype.setInt32),
      gC: (a, i, v) => a[i] = v,
      gD: () => globalThis.document,
      gE: x0 => x0.classList,
      gF: (x0,x1) => x0.removeChild(x1),
      gG: x0 => x0.multiViewEnabled,
      gH: x0 => x0.next(),
      gI: x0 => x0.name,
      gJ: (x0,x1) => x0.queryPermission(x1),
      gK: x0 => x0.userAgent,
      gL: x0 => x0.status,
      gM: x0 => x0.assetBase,
      h: (x0,x1) => ({addView: x0,removeView: x1}),
      hB: Function.prototype.call.bind(DataView.prototype.getInt32),
      hC: (a, i) => a[i],
      hD: (x0,x1,x2) => x0.addEventListener(x1,x2),
      hE: x0 => x0.preventDefault(),
      hF: x0 => x0.firstChild,
      hG: (x0,x1) => x0.replaceWith(x1),
      hH: x0 => x0.value,
      hI: x0 => x0.error,
      hJ: (x0,x1) => x0.requestPermission(x1),
      hK: x0 => x0.navigator,
      hL: x0 => x0.ok,
      hM: x0 => x0.loader,
      i: (l, r) => l === r,
      iB: o => {
        if (o === null || o === undefined) return 0;
        if (o instanceof Int32Array) return 1;
        return 2;
      },
      iC: a => a.length,
      iD: x0 => x0.hasFocus(),
      iE: x0 => x0.parent,
      iF: x0 => x0.viewConstraints,
      iG: (x0,x1) => { x0.type = x1 },
      iH: x0 => x0.done,
      iI: x0 => x0.message,
      iJ: x0 => x0.close(),
      iK: x0 => x0.name,
      iL: () => {
        // On browsers return `globalThis.location.href`
        if (globalThis.location != null) {
          return globalThis.location.href;
        }
        return null;
      },
      iM: () => globalThis._flutter,
      j: x0 => x0.random(),
      jB: o => o instanceof Uint16Array,
      jC: (x0,x1) => x0.test(x1),
      jD: x0 => x0.relatedTarget,
      jE: x0 => x0.timeStamp,
      jF: x0 => x0.hostElement,
      jG: (x0,x1) => { x0.className = x1 },
      jH: (o, m, a) => o[m].apply(o, a),
      jI: x0 => x0.name,
      jJ: x0 => x0.values(),
      jK: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      jL: (x0,x1) => x0.append(x1),
      k: o => o,
      kB: Function.prototype.call.bind(DataView.prototype.setUint16),
      kC: x0 => x0.userAgent,
      kD: x0 => x0.shiftKey,
      kE: (x0,x1) => x0.hasAttribute(x1),
      kF: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      kG: (x0,x1) => { x0.tabIndex = x1 },
      kH: x0 => x0.iterator,
      kI: (x0,x1) => x0.objectStore(x1),
      kJ: x0 => x0.next(),
      kK: (x0,x1,x2) => x0.addEventListener(x1,x2),
      kL: x0 => x0.head,
      l: o => {
        if (o === undefined || o === null) return 0;
        if (typeof o === 'number') return 1;
        return 2;
      },
      lB: Function.prototype.call.bind(DataView.prototype.getUint16),
      lC: x0 => x0.navigator,
      lD: (decoder, codeUnits) => decoder.decode(codeUnits),
      lE: x0 => x0.buttons,
      lF: x0 => ({runApp: x0}),
      lG: (x0,x1) => { x0.name = x1 },
      lH: () => globalThis.Symbol,
      lI: x0 => x0.autoIncrement,
      lJ: x0 => x0.kind,
      lK: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      lL: (x0,x1) => { x0.src = x1 },
      m: () => globalThis.Math,
      mB: o => o instanceof Int16Array,
      mC: Function.prototype.call.bind(String.prototype.toLowerCase),
      mD: () => new TextDecoder("utf-8", {fatal: true}),
      mE: x0 => x0.ctrlKey,
      mF: Function.prototype.call.bind(DataView.prototype.setBigInt64),
      mG: (x0,x1) => { x0.placeholder = x1 },
      mH: (x0,x1) => new Intl.Segmenter(x0,x1),
      mI: (o, t) => typeof o === t,
      mJ: x0 => x0.name,
      mK: x0 => x0.click(),
      mL: (x0,x1) => x0.getAllKeys(x1),
      n: (x0,x1) => x0.prepend(x1),
      nB: Function.prototype.call.bind(DataView.prototype.setInt16),
      nC: Object.is,
      nD: () => new TextDecoder("utf-8", {fatal: false}),
      nE: x0 => x0.y,
      nF: Function.prototype.call.bind(DataView.prototype.getBigInt64),
      nG: (x0,x1) => { x0.autocomplete = x1 },
      nH: x0 => x0.Segmenter,
      nI: x0 => x0.keyPath,
      nJ: x0 => x0.value,
      nK: (x0,x1) => x0.item(x1),
      nL: x0 => x0.name,
      o: (x0,x1,x2,x3) => x0.addEventListener(x1,x2,x3),
      oB: Function.prototype.call.bind(DataView.prototype.getInt16),
      oC: x0 => x0.vendor,
      oD: (jsArray, jsArrayOffset, wasmArray, wasmArrayOffset, length) => {
        const setValue = dartInstance.exports.$wasmI8ArraySet;
        for (let i = 0; i < length; i++) {
          setValue(wasmArray, wasmArrayOffset + i, jsArray[jsArrayOffset + i]);
        }
      },
      oE: x0 => x0.x,
      oF: (o, start, length) => new BigInt64Array(o.buffer, o.byteOffset + start, length),
      oG: (x0,x1) => { x0.name = x1 },
      oH: x0 => x0.buffer,
      oI: x0 => x0.name,
      oJ: x0 => x0.done,
      oK: x0 => x0.length,
      oL: (x0,x1,x2,x3) => x0.addEventListener(x1,x2,x3),
      p: b => !!b,
      pB: o => o instanceof Uint8ClampedArray,
      pC: (x0,x1) => x0.createTextNode(x1),
      pD: (jsArray, jsArrayOffset, wasmArray, wasmArrayOffset, length) => {
        const setValue = dartInstance.exports.$wasmI16ArraySet;
        for (let i = 0; i < length; i++) {
          setValue(wasmArray, wasmArrayOffset + i, jsArray[jsArrayOffset + i]);
        }
      },
      pE: x0 => x0.scrollTop,
      pF: o => o.byteLength,
      pG: (x0,x1) => { x0.placeholder = x1 },
      pH: x0 => x0.wasmMemory,
      pI: (x0,x1,x2) => x0.transaction(x1,x2),
      pJ: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      pK: x0 => x0.files,
      pL: (x0,x1,x2,x3) => x0.removeEventListener(x1,x2,x3),
      q: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      qB: o => {
        if (o === null || o === undefined) return 0;
        if (o instanceof Uint8Array) return 1;
        return 2;
      },
      qC: (x0,x1) => { x0.id = x1 },
      qD: (jsArray, jsArrayOffset, wasmArray, wasmArrayOffset, length) => {
        const setValue = dartInstance.exports.$wasmI32ArraySet;
        for (let i = 0; i < length; i++) {
          setValue(wasmArray, wasmArrayOffset + i, jsArray[jsArrayOffset + i]);
        }
      },
      qE: x0 => x0.offsetTop,
      qF: (x0,x1,x2,x3) => x0.pushState(x1,x2,x3),
      qG: (x0,x1) => { x0.action = x1 },
      qH: () => globalThis.window._flutter_skwasmInstance,
      qI: x0 => new Date(x0),
      qJ: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      qK: (x0,x1) => { x0.multiple = x1 },
      qL: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      r: (x0,x1) => x0.focus(x1),
      rB: Function.prototype.call.bind(DataView.prototype.setInt8),
      rC: (x0,x1) => { x0.nonce = x1 },
      rD: x0 => x0.visibilityState,
      rE: x0 => x0.scrollLeft,
      rF: x0 => x0.history,
      rG: (x0,x1) => { x0.method = x1 },
      rH: () => new TextDecoder(),
      rI: (o, p, v) => o[p] = v,
      rJ: (x0,x1,x2) => x0.open(x1,x2),
      rK: (x0,x1) => { x0.type = x1 },
      rL: (x0,x1) => ({keyPath: x0,autoIncrement: x1}),
      s: () => ({}),
      sB: Function.prototype.call.bind(DataView.prototype.getInt8),
      sC: x0 => x0.nonce,
      sD: (x0,x1,x2) => x0.removeEventListener(x1,x2),
      sE: x0 => x0.offsetLeft,
      sF: x0 => x0.search,
      sG: (x0,x1) => { x0.noValidate = x1 },
      sH: x0 => x0.debugSkipFontRetryDelay,
      sI: (x0,x1) => x0.get(x1),
      sJ: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      sK: (x0,x1) => x0.createElement(x1),
      sL: (x0,x1,x2) => x0.createObjectStore(x1,x2),
      t: (o, p, v) => o[p] = v,
      tB: o => {
        if (o === null || o === undefined) return 0;
        if (o instanceof Int8Array) return 1;
        return 2;
      },
      tC: () => globalThis.window.flutterConfiguration,
      tD: x0 => x0.disconnect(),
      tE: x0 => x0.offsetParent,
      tF: x0 => x0.location,
      tG: (x0,x1) => x0.removeAttribute(x1),
      tH: (x0,x1,x2) => x0.set(x1,x2),
      tI: x0 => x0.getTime(),
      tJ: (x0,x1) => { x0.onupgradeneeded = x1 },
      tK: () => globalThis.document,
      tL: x0 => x0.target,
      u: () => [],
      uB: (o, start, length) => new Float64Array(o.buffer, o.byteOffset + start, length),
      uC: (x0,x1) => x0.attachShadow(x1),
      uD: x0 => new Intl.Locale(x0),
      uE: (o, p, r) => o.replace(p, () => r),
      uF: x0 => x0.pathname,
      uG: x0 => x0.isConnected,
      uH: x0 => x0.fontFallbackBaseUrl,
      uI: x0 => globalThis.Object.keys(x0),
      uJ: (x0,x1) => x0.createObjectStore(x1),
      uK: (x0,x1) => x0.revokeObjectURL(x1),
      uL: x0 => x0.oldVersion,
      v: (a, i) => a.push(i),
      vB: (o, start, length) => new Float32Array(o.buffer, o.byteOffset + start, length),
      vC: (x0,x1) => x0.createElement(x1),
      vD: x0 => x0.region,
      vE: (o, p, r) => o.replaceAll(p, () => r),
      vF: (x0,x1,x2,x3) => x0.replaceState(x1,x2,x3),
      vG: x0 => x0.click(),
      vH: (handle) => clearInterval(handle),
      vI: x0 => x0.length,
      vJ: x0 => x0.indexedDB,
      vK: (x0,x1) => { x0.src = x1 },
      vL: x0 => x0.persist(),
      w: x0 => new Int8Array(x0),
      wB: (o, start, length) => new Uint32Array(o.buffer, o.byteOffset + start, length),
      wC: x0 => x0.scale,
      wD: x0 => x0.script,
      wE: x0 => x0.deltaMode,
      wF: o => {
        const proto = Object.getPrototypeOf(o);
        return proto === Object.prototype || proto === null;
      },
      wG: (x0,x1) => x0.getElementsByClassName(x1),
      wH: (ms, c) =>
      setInterval(() => dartInstance.exports.$invokeCallback(c), ms),
      wI: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      wJ: () => globalThis.window,
      wK: (x0,x1,x2,x3,x4) => globalThis.createImageBitmap(x0,x1,x2,x3,x4),
      wL: x0 => x0.storage,
      x: (jsArray, jsArrayOffset, wasmArray, wasmArrayOffset, length) => {
        const getValue = dartInstance.exports.$wasmI8ArrayGet;
        for (let i = 0; i < length; i++) {
          jsArray[jsArrayOffset + i] = getValue(wasmArray, wasmArrayOffset + i);
        }
      },
      xB: (o, start, length) => new Int32Array(o.buffer, o.byteOffset + start, length),
      xC: x0 => x0.visualViewport,
      xD: x0 => x0.language,
      xE: x0 => x0.deltaY,
      xF: o => Object.keys(o),
      xG: (jsArray, jsArrayOffset, wasmArray, wasmArrayOffset, length) => {
        const setValue = dartInstance.exports.$wasmF32ArraySet;
        for (let i = 0; i < length; i++) {
          setValue(wasmArray, wasmArrayOffset + i, jsArray[jsArrayOffset + i]);
        }
      },
      xH: () => Date.now(),
      xI: (x0,x1) => { x0.onerror = x1 },
      xJ: () => globalThis.showDirectoryPicker,
      xK: x0 => x0.naturalHeight,
      xL: x0 => x0.canvasKitMaximumSurfaces,
      y: x0 => new Uint8Array(x0),
      yB: (o, start, length) => new Uint16Array(o.buffer, o.byteOffset + start, length),
      yC: x0 => x0.devicePixelRatio,
      yD: x0 => x0.languages,
      yE: x0 => x0.deltaX,
      yF: x0 => x0.state,
      yG: (jsArray, jsArrayOffset, wasmArray, wasmArrayOffset, length) => {
        const setValue = dartInstance.exports.$wasmF64ArraySet;
        for (let i = 0; i < length; i++) {
          setValue(wasmArray, wasmArrayOffset + i, jsArray[jsArrayOffset + i]);
        }
      },
      yH: (x0,x1,x2) => x0.insertBefore(x1,x2),
      yI: x0 => x0.error,
      yJ: (x0,x1) => x0.push(x1),
      yK: x0 => x0.naturalWidth,
      yL: x0 => x0.hostElement,
      z: x0 => new Uint8ClampedArray(x0),
      zB: (o, start, length) => new Int16Array(o.buffer, o.byteOffset + start, length),
      zC: x0 => x0.height,
      zD: (x0,x1) => x0.observe(x1),
      zE: x0 => x0.wheelDeltaY,
      zF: x0 => x0.hash,
      zG: (x0,x1) => x0.dispatchEvent(x1),
      zH: x0 => x0.id,
      zI: (wasmFunction,f) => finalizeWrapper(f, function(x0) { return wasmFunction(f,arguments.length,x0) }),
      zJ: Function.prototype.call.bind(DataView.prototype.setBigUint64),
      zK: x0 => x0.decode(),
      zL: x0 => x0.location,

    };

    const baseImports = {
      _: dart2wasm,
      Math: Math,
      Date: Date,
      Object: Object,
      Array: Array,
      Reflect: Reflect,
      WebAssembly: {
        JSTag: WebAssembly.JSTag,
      },
      "": new Proxy({}, { get(_, prop) { return prop; } }),

    };

    const jsStringPolyfill = {
      "charCodeAt": (s, i) => s.charCodeAt(i),
      "compare": (s1, s2) => {
        if (s1 < s2) return -1;
        if (s1 > s2) return 1;
        return 0;
      },
      "concat": (s1, s2) => s1 + s2,
      "equals": (s1, s2) => s1 === s2,
      "fromCharCode": (i) => String.fromCharCode(i),
      "length": (s) => s.length,
      "substring": (s, a, b) => s.substring(a, b),
      "fromCharCodeArray": (a, start, end) => {
        if (end <= start) return '';

        const read = dartInstance.exports.$wasmI16ArrayGet;
        let result = '';
        let index = start;
        const chunkLength = Math.min(end - index, 500);
        let array = new Array(chunkLength);
        while (index < end) {
          const newChunkLength = Math.min(end - index, 500);
          for (let i = 0; i < newChunkLength; i++) {
            array[i] = read(a, index++);
          }
          if (newChunkLength < chunkLength) {
            array = array.slice(0, newChunkLength);
          }
          result += String.fromCharCode(...array);
        }
        return result;
      },
      "intoCharCodeArray": (s, a, start) => {
        if (s === '') return 0;

        const write = dartInstance.exports.$wasmI16ArraySet;
        for (var i = 0; i < s.length; ++i) {
          write(a, start++, s.charCodeAt(i));
        }
        return s.length;
      },
      "test": (s) => typeof s == "string",
    };


    

    dartInstance = await WebAssembly.instantiate(this.module, {
      ...baseImports,
      ...additionalImports,
      
      "wasm:js-string": jsStringPolyfill,
    });

    return new InstantiatedApp(this, dartInstance);
  }
}

class InstantiatedApp {
  constructor(compiledApp, instantiatedModule) {
    this.compiledApp = compiledApp;
    this.instantiatedModule = instantiatedModule;
  }

  // Call the main function with the given arguments.
  invokeMain(...args) {
    this.instantiatedModule.exports.$invokeMain(args);
  }
}
