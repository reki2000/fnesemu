/// The functions that src/ps2 exports. The bindings of `slc bindgen` open a
/// library by its path and make no leaf calls, so these are written by hand.
library;

import 'dart:ffi';

final class NativeGs extends Opaque {}

@Native<Pointer<NativeGs> Function()>(symbol: 'ps2_gs_create')
external Pointer<NativeGs> gsCreate();

@Native<Void Function(Pointer<NativeGs>)>(symbol: 'ps2_gs_destroy')
external void gsDestroy(Pointer<NativeGs> gs);

@Native<Pointer<Uint32> Function(Pointer<NativeGs>)>(symbol: 'ps2_gs_memory')
external Pointer<Uint32> gsMemory(Pointer<NativeGs> gs);

@Native<Void Function(Pointer<NativeGs>, Uint32, Uint64)>(
    symbol: 'ps2_gs_write_register', isLeaf: true)
external void gsWriteRegister(Pointer<NativeGs> gs, int reg, int data);

@Native<
    Void Function(Pointer<NativeGs>, Pointer<Uint32>, Uint32, Uint32, Uint64,
        Uint32, Uint32)>(symbol: 'ps2_gs_packed_run', isLeaf: true)
external void gsPackedRun(Pointer<NativeGs> gs, Pointer<Uint32> src, int start,
    int quads, int regs, int nreg, int index);

@Native<Void Function(Pointer<NativeGs>, Pointer<Uint32>, Uint32, Uint32)>(
    symbol: 'ps2_gs_host_words', isLeaf: true)
external void gsHostWords(
    Pointer<NativeGs> gs, Pointer<Uint32> src, int start, int count);

@Native<Void Function(Pointer<NativeGs>, Uint32)>(
    symbol: 'ps2_gs_host_word', isLeaf: true)
external void gsHostWord(Pointer<NativeGs> gs, int word);

@Native<Uint32 Function(Pointer<NativeGs>)>(
    symbol: 'ps2_gs_read_word', isLeaf: true)
external int gsReadWord(Pointer<NativeGs> gs);

@Native<Uint32 Function(Pointer<NativeGs>)>(
    symbol: 'ps2_gs_get_q', isLeaf: true)
external int gsGetQ(Pointer<NativeGs> gs);

@Native<Void Function(Pointer<NativeGs>, Uint32)>(
    symbol: 'ps2_gs_set_q', isLeaf: true)
external void gsSetQ(Pointer<NativeGs> gs, int q);

/// To call after the head of the state was written.
@Native<Void Function(Pointer<NativeGs>)>(
    symbol: 'ps2_gs_state_loaded', isLeaf: true)
external void gsStateLoaded(Pointer<NativeGs> gs);

final class NativeRecorder extends Opaque {}

@Native<Pointer<NativeRecorder> Function(Pointer<NativeGs>)>(
    symbol: 'ps2_rec_create')
external Pointer<NativeRecorder> recCreate(Pointer<NativeGs> gs);

@Native<Void Function(Pointer<NativeRecorder>)>(symbol: 'ps2_rec_destroy')
external void recDestroy(Pointer<NativeRecorder> recorder);

@Native<Void Function(Pointer<NativeGs>, Pointer<NativeRecorder>)>(
    symbol: 'ps2_gs_set_recorder')
external void gsSetRecorder(
    Pointer<NativeGs> gs, Pointer<NativeRecorder> recorder);

@Native<Pointer<Uint32> Function(Pointer<NativeRecorder>, Uint32)>(
    symbol: 'ps2_rec_buffer')
external Pointer<Uint32> recBuffer(Pointer<NativeRecorder> recorder, int which);

@Native<Void Function(Pointer<NativeRecorder>)>(
    symbol: 'ps2_rec_close', isLeaf: true)
external void recClose(Pointer<NativeRecorder> recorder);

@Native<
    Void Function(Pointer<NativeRecorder>, Uint32, Uint32, Pointer<Uint32>,
        Uint32)>(symbol: 'ps2_rec_step', isLeaf: true)
external void recStep(Pointer<NativeRecorder> recorder, int kind, int threads,
    Pointer<Uint32> params, int count);

@Native<Void Function(Pointer<NativeRecorder>)>(
    symbol: 'ps2_rec_submit', isLeaf: true)
external void recSubmit(Pointer<NativeRecorder> recorder);
