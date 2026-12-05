@TestOn('vm')
library;

import 'package:mp_jit_recompiler/src/native_memory.dart';
import 'package:mp_jit_recompiler/src/x64/assembler.dart';
import 'package:test/test.dart';

void main() {
  test('VEX-only mode rejects legacy SIMD and scalar encodings', () {
    final a = Assembler(vexOnly: true);
    final mem = Mem(R.rsp);
    expect(() => a.movdqaRR(0, 1), throwsStateError);
    expect(() => a.movdquRM(0, mem), throwsStateError);
    expect(() => a.movdqaRL(0, Label()), throwsStateError);
    expect(() => a.floatBinary(0x58, wide: false), throwsStateError);
    expect(() => a.floatSqrt(wide: true), throwsStateError);
    expect(() => a.floatConvert(fromWide: false), throwsStateError);
    expect(() => a.floatToInt(wide: true, truncate: true), throwsStateError);
    expect(a.bytes, isEmpty);
    a.vmovdqaRR(0, 1, y: false);
    expect(a.bytes, [0xc5, 0xf9, 0x6f, 0xc1]);
    final legacy = Assembler()..movdqaRR(0, 1);
    expect(legacy.bytes, [0x66, 0x0f, 0x6f, 0xc1]);
  });

  test('VEX 2-byte and 3-byte AVX2/FMA encodings match Intel SDM', () {
    List<int> emit(void Function(Assembler a) f) {
      final a = Assembler();
      f(a);
      return a.bytes.toList();
    }

    // vzeroupper
    expect(emit((a) => a.vzeroupper()), [0xc5, 0xf8, 0x77]);

    // vaddpd ymm0, ymm1, ymm2 -> C5 F5 58 C2
    expect(emit((a) => a.vaddpdRR(0, 1, 2)), [0xc5, 0xf5, 0x58, 0xc2]);
    // vsubpd ymm8, ymm9, ymm10 -> C4 41 35 5C C2
    expect(emit((a) => a.vsubpdRR(8, 9, 10)), [0xc4, 0x41, 0x35, 0x5c, 0xc2]);
    // vmulpd ymm3, ymm4, ymm5 -> C5 DD 59 DD
    expect(emit((a) => a.vmulpdRR(3, 4, 5)), [0xc5, 0xdd, 0x59, 0xdd]);

    // vfmadd231pd ymm0, ymm1, ymm2 -> C4 E2 F5 B8 C2
    expect(emit((a) => a.vfmadd231pdRR(0, 1, 2)), [0xc4, 0xe2, 0xf5, 0xb8, 0xc2]);
    // vfnmadd231pd ymm8, ymm9, ymm10 -> C4 42 B5 BC C2
    expect(emit((a) => a.vfnmadd231pdRR(8, 9, 10)), [0xc4, 0x42, 0xb5, 0xbc, 0xc2]);

    // vpmovzxdq ymm0, xmm1 -> C4 E2 7D 35 C1
    expect(emit((a) => a.vpmovzxdqRR(0, 1)), [0xc4, 0xe2, 0x7d, 0x35, 0xc1]);
    // vpermq ymm2, ymm3, 0xC9 -> C4 E3 FD 00 D3 C9
    expect(emit((a) => a.vpermqRR(2, 3, 0xc9)), [0xc4, 0xe3, 0xfd, 0x00, 0xd3, 0xc9]);
    // vpblendd xmm0, xmm1, xmm2, 0x05 -> C4 E3 71 02 C2 05
    expect(emit((a) => a.vpblenddRR(0, 1, 2, 0x05)), [0xc4, 0xe3, 0x71, 0x02, 0xc2, 0x05]);

    // vpsllq ymm0, ymm1, 29 -> C5 FD 73 F1 1D
    expect(emit((a) => a.vshiftQI(6, 0, 1, 29)), [0xc5, 0xfd, 0x73, 0xf1, 0x1d]);
    // vpsrlq ymm8, ymm9, 29 -> C4 C1 3D 73 D1 1D
    expect(emit((a) => a.vshiftQI(2, 8, 9, 29)), [0xc4, 0xc1, 0x3d, 0x73, 0xd1, 0x1d]);
    // vextracti128 xmm1, ymm2, 1 -> C4 E3 7D 39 D1 01
    expect(emit((a) => a.vextracti128RR(1, 2, 1)), [0xc4, 0xe3, 0x7d, 0x39, 0xd1, 0x01]);
    // vinserti128 ymm0, ymm1, xmm2, 1 -> C4 E3 75 38 C2 01
    expect(emit((a) => a.vinserti128RR(0, 1, 2, 1)), [0xc4, 0xe3, 0x75, 0x38, 0xc2, 0x01]);
    // vpcmpeqq ymm0, ymm1, ymm2 -> C4 E2 75 29 C2
    expect(emit((a) => a.vpcmpeqqRR(0, 1, 2)), [0xc4, 0xe2, 0x75, 0x29, 0xc2]);
    expect(emit((a) => a.vptestRR(1, 2)), [0xc4, 0xe2, 0x7d, 0x17, 0xca]);
    expect(emit((a) => a.vptestRR(8, 9, y: false)),
        [0xc4, 0x42, 0x79, 0x17, 0xc1]);
    // vbroadcastsd ymm4, xmm5 -> C4 E2 7D 19 E5
    expect(emit((a) => a.vbroadcastsdRR(4, 5)), [0xc4, 0xe2, 0x7d, 0x19, 0xe5]);
  });

  test('nativeCpuFeatures reports valid bitmask on host', () {
    final features = nativeCpuFeatures();
    expect(features & ~3, 0);
  });
}
