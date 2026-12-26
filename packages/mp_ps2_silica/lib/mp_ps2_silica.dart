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

// ---- the whole machine, src/ps2/host.slc and src/host.c ----

final class NativeMachine extends Opaque {}

@Native<
    Pointer<Void> Function(
        Pointer<NativeFunction<Void Function()>>,
        Pointer<NativeFunction<Void Function()>>,
        Pointer<NativeFunction<Int32 Function(Uint32, Pointer<Uint8>)>>,
        Pointer<
            NativeFunction<
                Uint32 Function(Uint32, Uint32, Uint32, Uint32)>>)>(
    symbol: 'ps2h_create', isLeaf: true)
external Pointer<Void> hostCreate(
    Pointer<NativeFunction<Void Function()>> gsPending,
    Pointer<NativeFunction<Void Function()>> vblank,
    Pointer<NativeFunction<Int32 Function(Uint32, Pointer<Uint8>)>> sector,
    Pointer<NativeFunction<Uint32 Function(Uint32, Uint32, Uint32, Uint32)>>
        block);

/// The address of a function for compiled code to call, see src/host.c.
@Native<IntPtr Function(Uint32)>(symbol: 'ps2h_helper', isLeaf: true)
external int hostHelper(int which);

@Native<Void Function(Pointer<Void>)>(symbol: 'ps2h_destroy', isLeaf: true)
external void hostDestroy(Pointer<Void> host);

@Native<Pointer<NativeMachine> Function(Pointer<Void>)>(symbol: 'ps2m_create')
external Pointer<NativeMachine> machineCreate(Pointer<Void> host);

@Native<Void Function(Pointer<NativeMachine>)>(symbol: 'ps2m_destroy')
external void machineDestroy(Pointer<NativeMachine> m);

@Native<Void Function(Pointer<NativeMachine>, Pointer<NativeGs>)>(
    symbol: 'ps2m_reset')
external void machineReset(Pointer<NativeMachine> m, Pointer<NativeGs> gs);

@Native<Pointer<Uint8> Function(Pointer<NativeMachine>, Uint32)>(
    symbol: 'ps2m_memory', isLeaf: true)
external Pointer<Uint8> machineMemory(Pointer<NativeMachine> m, int which);

@Native<Void Function(Pointer<NativeMachine>, Uint32, Pointer<Uint8>)>(
    symbol: 'ps2m_set_memory', isLeaf: true)
external void machineSetMemory(
    Pointer<NativeMachine> m, int which, Pointer<Uint8> memory);

@Native<Int32 Function(Pointer<NativeMachine>, Uint32)>(symbol: 'ps2m_run')
external int machineRun(Pointer<NativeMachine> m, int lines);

@Native<
    Int64 Function(Pointer<NativeMachine>, Uint32, Pointer<Uint8>, Uint64,
        Bool, Bool)>(symbol: 'ps2m_state', isLeaf: true)
external int machineState(Pointer<NativeMachine> m, int part,
    Pointer<Uint8> buffer, int room, bool load, bool old);

@Native<Void Function(Pointer<NativeMachine>)>(
    symbol: 'ps2m_state_loaded', isLeaf: true)
external void machineStateLoaded(Pointer<NativeMachine> m);

@Native<Void Function(Pointer<NativeMachine>, Uint32)>(
    symbol: 'ps2m_jump', isLeaf: true)
external void machineJump(Pointer<NativeMachine> m, int pc);

@Native<Uint32 Function(Pointer<NativeMachine>, Pointer<Float>)>(
    symbol: 'ps2m_audio', isLeaf: true)
external int machineAudio(Pointer<NativeMachine> m, Pointer<Float> to);

@Native<Void Function(Pointer<NativeMachine>, Uint32, Pointer<Uint64>, Uint32)>(
    symbol: 'ps2m_hold', isLeaf: true)
external void machineHold(
    Pointer<NativeMachine> m, int q, Pointer<Uint64> triples, int count);

@Native<Int64 Function(Pointer<NativeMachine>, Uint32)>(
    symbol: 'ps2m_get', isLeaf: true)
external int machineGet(Pointer<NativeMachine> m, int what);

@Native<Void Function(Pointer<NativeMachine>, Uint32, Int64)>(
    symbol: 'ps2m_set', isLeaf: true)
external void machineSet(Pointer<NativeMachine> m, int what, int value);

// ---- its compiled code, src/ps2/jit.slc ----

@Native<
    Void Function(Pointer<NativeMachine>, Uint32, IntPtr, IntPtr, IntPtr,
        IntPtr)>(symbol: 'ps2m_jit', isLeaf: true)
external void machineJit(
    Pointer<NativeMachine> m, int which, int enter, int context, int table,
    int epoch);

@Native<Void Function(Pointer<NativeMachine>, Uint32)>(
    symbol: 'ps2m_jit_forget', isLeaf: true)
external void machineJitForget(Pointer<NativeMachine> m, int which);

@Native<Void Function(Pointer<NativeMachine>, Uint32, Bool)>(
    symbol: 'ps2m_jit_suspend', isLeaf: true)
external void machineJitSuspend(Pointer<NativeMachine> m, int which, bool off);

@Native<Int64 Function(Pointer<NativeMachine>, Uint32, Bool)>(
    symbol: 'ps2m_jit_count', isLeaf: true)
external int machineJitCount(Pointer<NativeMachine> m, int which, bool clocks);
