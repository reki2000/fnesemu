import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

/// VF/ACC, packed VI and 64-bit ready cycles are shared views; other pipeline
/// fields are copied around runs. While [statusDirty], [status] is completed
/// from [mac] and [macOr]. Flag slot k is k + 1 pairs old; [flagNone] marks
/// empty slots. Results at least four pairs old are applied, not queued.
abstract final class VuCtx {
  static const vf = JitCtx.user;
  static const acc = vf + 128;
  static const vi = acc + 4;
  static const ready = vi + 8;
  static const cycles = ready + 256;
  static const qReady = cycles + 2;
  static const pReady = qReady + 2;
  static const flagReady = pReady + 2;
  static const flagSlots = 3;
  static const q = flagReady + 2 * flagSlots;
  static const qValue = q + 1;
  static const qBusy = qValue + 1;
  static const p = qBusy + 1;
  static const pValue = p + 1;
  static const pBusy = pValue + 1;
  static const r = pBusy + 1;
  static const i = r + 1;
  static const mac = i + 1;
  static const status = mac + 1;
  static const macOr = status + 1;
  static const statusDirty = macOr + 1;
  static const clip = statusDirty + 1;
  static const flagMac = clip + 1;
  static const flagClip = flagMac + flagSlots;
  static const kick = flagClip + flagSlots;
  static const words = kick + 1;

  /// the ready cycle of an empty flag slot, after every real cycle
  static const flagNone = 1 << 62;
}
