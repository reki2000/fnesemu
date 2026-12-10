import 'gekko.dart';

/// Executes a floating point or paired-single instruction (primary opcodes
/// 4 and 48..63) of [c].
void executeFloat(Gekko c, int op) {
  c.stopReason = 'unimplemented floating point op ${op.toRadixString(16)}';
}
