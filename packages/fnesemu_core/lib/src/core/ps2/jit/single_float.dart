import 'package:mp_jit_recompiler/mp_jit_recompiler.dart';

/// Division and square root in binary32 on the magnitudes of register images,
/// for a runtime with single precision ([JitRuntime.singleVectors]), which
/// rounds toward zero and flushes denormals. A register image has no infinity
/// or NaN, so an operand with the exponent 255 needs care: as a dividend it
/// gives an image of that exponent, a divisor gives zero, and the square root
/// is just below 2^64.
extension SingleFloat on IrBuilder {
  IrValue _huge(IrValue magnitude) => ltU(c32(0x7f7fffff), magnitude);

  /// [a] / [divisor], where a zero divisor gives an unspecified value
  IrValue singleDivide(IrValue a, IrValue divisor) => select(_huge(divisor),
      c32(0), floatBinary(IrOp.floatDiv, a, divisor));

  /// [a] / sqrt([divisor]), rounded once
  IrValue singleDivideRoot(IrValue a, IrValue divisor) => select(
      _huge(divisor),
      c32(0),
      floatConvert(floatBinary(IrOp.floatDiv, floatConvert(a),
          floatSqrt(floatConvert(divisor)))));

  IrValue singleSqrt(IrValue a) =>
      select(_huge(a), c32(0x5f7fffff), floatSqrt(a));
}
