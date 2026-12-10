import 'package:fnesemu_core/src/core/gc/cpu/disasm.dart';
import 'package:test/test.dart';

/// The address the cases are disassembled at; branch targets are relative
/// to it.
const _pc = 0x80003100;

/// Words assembled by llvm-mc 14 (`-triple=powerpc -mcpu=750`) and the text
/// llvm-mc prints for them with `--ppc-asm-full-reg-names`.
const _llvm = <(int, String)>[
  (0x7e89ca14, 'add r20, r9, r25'),
  (0x7c643215, 'add. r3, r4, r6'),
  (0x7ee36e14, 'addo r23, r3, r13'),
  (0x7c45de15, 'addo. r2, r5, r27'),
  (0x7f447814, 'addc r26, r4, r15'),
  (0x7cbb1815, 'addc. r5, r27, r3'),
  (0x7cee1c14, 'addco r7, r14, r3'),
  (0x7f237415, 'addco. r25, r3, r14'),
  (0x7c489114, 'adde r2, r8, r18'),
  (0x7f493915, 'adde. r26, r9, r7'),
  (0x7e6b3514, 'addeo r19, r11, r6'),
  (0x7d973515, 'addeo. r12, r23, r6'),
  (0x7fbdbc50, 'subfo r29, r29, r23'),
  (0x7e6f5c51, 'subfo. r19, r15, r11'),
  (0x7e443c10, 'subfco r18, r4, r7'),
  (0x7f4aac11, 'subfco. r26, r10, r21'),
  (0x7d3fd110, 'subfe r9, r31, r26'),
  (0x7c44a111, 'subfe. r2, r4, r20'),
  (0x7eb6fd10, 'subfeo r21, r22, r31'),
  (0x7fa42d11, 'subfeo. r29, r4, r5'),
  (0x7e3e21d6, 'mullw r17, r30, r4'),
  (0x7c73e1d7, 'mullw. r3, r19, r28'),
  (0x7e58b5d6, 'mullwo r18, r24, r22'),
  (0x7c3db5d7, 'mullwo. r1, r29, r22'),
  (0x7d47fbd6, 'divw r10, r7, r31'),
  (0x7c6d93d7, 'divw. r3, r13, r18'),
  (0x7d0fcfd6, 'divwo r8, r15, r25'),
  (0x7f3f2fd7, 'divwo. r25, r31, r5'),
  (0x7d5ccb96, 'divwu r10, r28, r25'),
  (0x7e28db97, 'divwu. r17, r8, r27'),
  (0x7e3ab796, 'divwuo r17, r26, r22'),
  (0x7f0e4f97, 'divwuo. r24, r14, r9'),
  (0x7cab01d4, 'addme r5, r11'),
  (0x7d2e01d5, 'addme. r9, r14'),
  (0x7dc005d4, 'addmeo r14, r0'),
  (0x7feb05d5, 'addmeo. r31, r11'),
  (0x7e120194, 'addze r16, r18'),
  (0x7c090195, 'addze. r0, r9'),
  (0x7f570594, 'addzeo r26, r23'),
  (0x7e880595, 'addzeo. r20, r8'),
  (0x7c7d01d0, 'subfme r3, r29'),
  (0x7f3901d1, 'subfme. r25, r25'),
  (0x7f3905d0, 'subfmeo r25, r25'),
  (0x7cde05d1, 'subfmeo. r6, r30'),
  (0x7f230190, 'subfze r25, r3'),
  (0x7d840191, 'subfze. r12, r4'),
  (0x7dbc0590, 'subfzeo r13, r28'),
  (0x7d470591, 'subfzeo. r10, r7'),
  (0x7ea300d0, 'neg r21, r3'),
  (0x7cc000d1, 'neg. r6, r0'),
  (0x7d2604d0, 'nego r9, r6'),
  (0x7ee104d1, 'nego. r23, r1'),
  (0x7c8dc096, 'mulhw r4, r13, r24'),
  (0x7d30b097, 'mulhw. r9, r16, r22'),
  (0x7efe3816, 'mulhwu r23, r30, r7'),
  (0x7cffe817, 'mulhwu. r7, r31, r29'),
  (0x7fde9838, 'and r30, r30, r19'),
  (0x7d253038, 'and r5, r9, r6'),
  (0x7e15f039, 'and. r21, r16, r30'),
  (0x7c2a6839, 'and. r10, r1, r13'),
  (0x7d370878, 'andc r23, r9, r1'),
  (0x7cb38078, 'andc r19, r5, r16'),
  (0x7d57b079, 'andc. r23, r10, r22'),
  (0x7eae7079, 'andc. r14, r21, r14'),
  (0x7deccb78, 'or r12, r15, r25'),
  (0x7d8efb78, 'or r14, r12, r31'),
  (0x7c360b79, 'mr. r22, r1'),
  (0x7fd18379, 'or. r17, r30, r16'),
  (0x7ecce338, 'orc r12, r22, r28'),
  (0x7ef62b38, 'orc r22, r23, r5'),
  (0x7cce7339, 'orc. r14, r6, r14'),
  (0x7d9eab39, 'orc. r30, r12, r21'),
  (0x7fcd0278, 'xor r13, r30, r0'),
  (0x7ede2a78, 'xor r30, r22, r5'),
  (0x7f076279, 'xor. r7, r24, r12'),
  (0x7d7eda79, 'xor. r30, r11, r27'),
  (0x7cb5c8f8, 'nor r21, r5, r25'),
  (0x7f3d28f8, 'nor r29, r25, r5'),
  (0x7d4a40f9, 'nor. r10, r10, r8'),
  (0x7d21e8f9, 'nor. r1, r9, r29'),
  (0x7fc9b3b8, 'nand r9, r30, r22'),
  (0x7d090bb8, 'nand r9, r8, r1'),
  (0x7cc043b9, 'nand. r0, r6, r8'),
  (0x7d9b6bb9, 'nand. r27, r12, r13'),
  (0x7e016a38, 'eqv r1, r16, r13'),
  (0x7df2a238, 'eqv r18, r15, r20'),
  (0x7f504239, 'eqv. r16, r26, r8'),
  (0x7ec3ea39, 'eqv. r3, r22, r29'),
  (0x7d1a4830, 'slw r26, r8, r9'),
  (0x7f815830, 'slw r1, r28, r11'),
  (0x7d205831, 'slw. r0, r9, r11'),
  (0x7fc93831, 'slw. r9, r30, r7'),
  (0x7e83f430, 'srw r3, r20, r30'),
  (0x7c667c30, 'srw r6, r3, r15'),
  (0x7e2c1431, 'srw. r12, r17, r2'),
  (0x7f860c31, 'srw. r6, r28, r1'),
  (0x7f84a630, 'sraw r4, r28, r20'),
  (0x7e2ce630, 'sraw r12, r17, r28'),
  (0x7dfe8631, 'sraw. r30, r15, r16'),
  (0x7f8c4631, 'sraw. r12, r28, r8'),
  (0x7cfa0034, 'cntlzw r26, r7'),
  (0x7f990035, 'cntlzw. r25, r28'),
  (0x7c940774, 'extsb r20, r4'),
  (0x7f6f0775, 'extsb. r15, r27'),
  (0x7da40734, 'extsh r4, r13'),
  (0x7cf30735, 'extsh. r19, r7'),
  (0x7ee94e70, 'srawi r9, r23, 9'),
  (0x7d10ee70, 'srawi r16, r8, 29'),
  (0x7d5f7671, 'srawi. r31, r10, 14'),
  (0x7f6ace71, 'srawi. r10, r27, 25'),
  (0x3ae12d0b, 'addi r23, r1, 11531'),
  (0x3b0b1745, 'addi r24, r11, 5957'),
  (0x3e22dcf4, 'addis r17, r2, -8972'),
  (0x3e39c255, 'addis r17, r25, -15787'),
  (0x3b20cc79, 'li r25, -13191'),
  (0x3be02772, 'li r31, 10098'),
  (0x3ca00ee1, 'lis r5, 3809'),
  (0x3c60dddf, 'lis r3, -8737'),
  (0x336409b0, 'addic r27, r4, 2480'),
  (0x30250567, 'addic r1, r5, 1383'),
  (0x34aea21c, 'addic. r5, r14, -24036'),
  (0x36076855, 'addic. r16, r7, 26709'),
  (0x1c1555e4, 'mulli r0, r21, 21988'),
  (0x1e28961f, 'mulli r17, r8, -27105'),
  (0x21e7d2a9, 'subfic r15, r7, -11607'),
  (0x2203dcbf, 'subfic r16, r3, -9025'),
  (0x626c9c29, 'ori r12, r19, 39977'),
  (0x624de431, 'ori r13, r18, 58417'),
  (0x662bb1aa, 'oris r11, r17, 45482'),
  (0x660112eb, 'oris r1, r16, 4843'),
  (0x68206100, 'xori r0, r1, 24832'),
  (0x69fee4e4, 'xori r30, r15, 58596'),
  (0x6f66fd70, 'xoris r6, r27, 64880'),
  (0x6e796e2c, 'xoris r25, r19, 28204'),
  (0x72ae65b2, 'andi. r14, r21, 26034'),
  (0x7328b1f2, 'andi. r8, r25, 45554'),
  (0x7503074c, 'andis. r3, r8, 1868'),
  (0x7604dc8a, 'andis. r4, r16, 56458'),
  (0x7d032800, 'cmpw cr2, r3, r5'),
  (0x7f127800, 'cmpw cr6, r18, r15'),
  (0x7d0a8840, 'cmplw cr2, r10, r17'),
  (0x7f808040, 'cmplw cr7, r0, r16'),
  (0x2d821e7d, 'cmpwi cr3, r2, 7805'),
  (0x2d96ddac, 'cmpwi cr3, r22, -8788'),
  (0x289e8ecf, 'cmplwi cr1, r30, 36559'),
  (0x298f0288, 'cmplwi cr3, r15, 648'),
  (0x7d391008, 'tw 9, r25, r2'),
  (0x7f219808, 'tw 25, r1, r19'),
  (0x7fe99008, 'twu r9, r18'),
  (0x0d01f5ba, 'twgti r1, -2630'),
  (0x0d17b5b7, 'twgti r23, -19017'),
  (0x0f1c99ff, 'twnei r28, -26113'),
  (0x0c2f7a84, 'twlgti r15, 31364'),
  (0x0e0069f5, 'twlti r0, 27125'),
  (0x54a427a0, 'rlwinm r4, r5, 4, 30, 16'),
  (0x56047b5c, 'rlwinm r4, r16, 15, 13, 14'),
  (0x52159a00, 'rlwimi r21, r16, 19, 8, 0'),
  (0x507efc4c, 'rlwimi r30, r3, 31, 17, 6'),
  (0x5fed94ba, 'rlwnm r13, r31, r18, 18, 29'),
  (0x5fbd3b26, 'rlwnm r29, r29, r7, 12, 19'),
  (0x57c50cbb, 'rlwinm. r5, r30, 1, 18, 29'),
  (0x57848e1b, 'rlwinm. r4, r28, 17, 24, 13'),
  (0x53eefe43, 'rlwimi. r14, r31, 31, 25, 1'),
  (0x500aff33, 'rlwimi. r10, r0, 31, 28, 25'),
  (0x5d33d5b1, 'rlwnm. r19, r9, r26, 22, 24'),
  (0x5cf4a829, 'rlwnm. r20, r7, r21, 0, 20'),
  (0x5483083c, 'slwi r3, r4, 1'),
  (0x5483f87e, 'srwi r3, r4, 1'),
  (0x5483007e, 'clrlwi r3, r4, 1'),
  (0x5483083e, 'rotlwi r3, r4, 1'),
  (0x5c83283e, 'rotlw r3, r4, r5'),
  (0x5483103a, 'slwi r3, r4, 2'),
  (0x5483f0be, 'srwi r3, r4, 2'),
  (0x548300be, 'clrlwi r3, r4, 2'),
  (0x5483103e, 'rotlwi r3, r4, 2'),
  (0x5c83283e, 'rotlw r3, r4, r5'),
  (0x82a74be8, 'lwz r21, 19432(r7)'),
  (0x81928600, 'lwz r12, -31232(r18)'),
  (0x86033e93, 'lwzu r16, 16019(r3)'),
  (0x873c47c3, 'lwzu r25, 18371(r28)'),
  (0x889b38ae, 'lbz r4, 14510(r27)'),
  (0x8a3198b6, 'lbz r17, -26442(r17)'),
  (0x8cdb9a6d, 'lbzu r6, -26003(r27)'),
  (0x8e48cc3e, 'lbzu r18, -13250(r8)'),
  (0x92345f5a, 'stw r17, 24410(r20)'),
  (0x919b3f27, 'stw r12, 16167(r27)'),
  (0x943e4cd2, 'stwu r1, 19666(r30)'),
  (0x95a2a941, 'stwu r13, -22207(r2)'),
  (0x9b4866d7, 'stb r26, 26327(r8)'),
  (0x9a43789d, 'stb r18, 30877(r3)'),
  (0x9d10d76e, 'stbu r8, -10386(r16)'),
  (0x9f4a2ff4, 'stbu r26, 12276(r10)'),
  (0xa27002f0, 'lhz r19, 752(r16)'),
  (0xa333fa32, 'lhz r25, -1486(r19)'),
  (0xa7c449ea, 'lhzu r30, 18922(r4)'),
  (0xa543d2c4, 'lhzu r10, -11580(r3)'),
  (0xa9ae7e80, 'lha r13, 32384(r14)'),
  (0xab9c2a69, 'lha r28, 10857(r28)'),
  (0xaf72c779, 'lhau r27, -14471(r18)'),
  (0xad83fcf8, 'lhau r12, -776(r3)'),
  (0xb1652f14, 'sth r11, 12052(r5)'),
  (0xb297fa6e, 'sth r20, -1426(r23)'),
  (0xb61de77f, 'sthu r16, -6273(r29)'),
  (0xb42d5358, 'sthu r1, 21336(r13)'),
  (0xbb58eb85, 'lmw r26, -5243(r24)'),
  (0xba232d28, 'lmw r17, 11560(r3)'),
  (0xbff70e16, 'stmw r31, 3606(r23)'),
  (0xbd05ee92, 'stmw r8, -4462(r5)'),
  (0xc238ff35, 'lfs f17, -203(r24)'),
  (0xc33b6447, 'lfs f25, 25671(r27)'),
  (0xc6658b2a, 'lfsu f19, -29910(r5)'),
  (0xc45759b3, 'lfsu f2, 22963(r23)'),
  (0xcbc07aca, 'lfd f30, 31434(0)'),
  (0xc89d4875, 'lfd f4, 18549(r29)'),
  (0xcf9aff36, 'lfdu f28, -202(r26)'),
  (0xccc5f295, 'lfdu f6, -3435(r5)'),
  (0xd13db7c0, 'stfs f9, -18496(r29)'),
  (0xd0a0943f, 'stfs f5, -27585(0)'),
  (0xd513f714, 'stfsu f8, -2284(r19)'),
  (0xd45f1b89, 'stfsu f2, 7049(r31)'),
  (0xd91b00eb, 'stfd f8, 235(r27)'),
  (0xd8e4b2ea, 'stfd f7, -19734(r4)'),
  (0xde6de226, 'stfdu f19, -7642(r13)'),
  (0xde1af279, 'stfdu f16, -3463(r26)'),
  (0x7c009828, 'lwarx r0, 0, r19'),
  (0x7fb1a028, 'lwarx r29, r17, r20'),
  (0x7dfe782e, 'lwzx r15, r30, r15'),
  (0x7de1d02e, 'lwzx r15, r1, r26'),
  (0x7e62086e, 'lwzux r19, r2, r1'),
  (0x7d90d06e, 'lwzux r12, r16, r26'),
  (0x7cb070ae, 'lbzx r5, r16, r14'),
  (0x7f7770ae, 'lbzx r27, r23, r14'),
  (0x7fe2a8ee, 'lbzux r31, r2, r21'),
  (0x7f4cc8ee, 'lbzux r26, r12, r25'),
  (0x7d80912e, 'stwx r12, 0, r18'),
  (0x7c8df92e, 'stwx r4, r13, r31'),
  (0x7d8a616e, 'stwux r12, r10, r12'),
  (0x7dcf716e, 'stwux r14, r15, r14'),
  (0x7e1231ae, 'stbx r16, r18, r6'),
  (0x7feb71ae, 'stbx r31, r11, r14'),
  (0x7fee19ee, 'stbux r31, r14, r3'),
  (0x7d3ec9ee, 'stbux r9, r30, r25'),
  (0x7c6d0a2e, 'lhzx r3, r13, r1'),
  (0x7d3a1a2e, 'lhzx r9, r26, r3'),
  (0x7c66ca6e, 'lhzux r3, r6, r25'),
  (0x7f9da26e, 'lhzux r28, r29, r20'),
  (0x7ce552ae, 'lhax r7, r5, r10'),
  (0x7eac5aae, 'lhax r21, r12, r11'),
  (0x7fa29aee, 'lhaux r29, r2, r19'),
  (0x7f1bbaee, 'lhaux r24, r27, r23'),
  (0x7ebc532e, 'sthx r21, r28, r10'),
  (0x7cc02b2e, 'sthx r6, 0, r5'),
  (0x7e23b36e, 'sthux r17, r3, r22'),
  (0x7f5f3b6e, 'sthux r26, r31, r7'),
  (0x7e97f42c, 'lwbrx r20, r23, r30'),
  (0x7c3a7c2c, 'lwbrx r1, r26, r15'),
  (0x7f22c52c, 'stwbrx r25, r2, r24'),
  (0x7c5d252c, 'stwbrx r2, r29, r4'),
  (0x7c70662c, 'lhbrx r3, r16, r12'),
  (0x7c95be2c, 'lhbrx r4, r21, r23'),
  (0x7e35172c, 'sthbrx r17, r21, r2'),
  (0x7e148f2c, 'sthbrx r16, r20, r17'),
  (0x7d1f592d, 'stwcx. r8, r31, r11'),
  (0x7c13492d, 'stwcx. r0, r19, r9'),
  (0x7df4a42e, 'lfsx f15, r20, r20'),
  (0x7fb72c2e, 'lfsx f29, r23, r5'),
  (0x7d8d546e, 'lfsux f12, r13, r10'),
  (0x7dee246e, 'lfsux f15, r14, r4'),
  (0x7c5ea4ae, 'lfdx f2, r30, r20'),
  (0x7d5b34ae, 'lfdx f10, r27, r6'),
  (0x7c892cee, 'lfdux f4, r9, r5'),
  (0x7da4d4ee, 'lfdux f13, r4, r26'),
  (0x7ffc5d2e, 'stfsx f31, r28, r11'),
  (0x7dc8d52e, 'stfsx f14, r8, r26'),
  (0x7fb47d6e, 'stfsux f29, r20, r15'),
  (0x7cf9956e, 'stfsux f7, r25, r18'),
  (0x7e518dae, 'stfdx f18, r17, r17'),
  (0x7ef085ae, 'stfdx f23, r16, r16'),
  (0x7d8f7dee, 'stfdux f12, r15, r15'),
  (0x7d687dee, 'stfdux f11, r8, r15'),
  (0x7d3267ae, 'stfiwx f9, r18, r12'),
  (0x7e84cfae, 'stfiwx f20, r4, r25'),
  (0x7e0f74aa, 'lswi r16, r15, 14'),
  (0x7cdd14aa, 'lswi r6, r29, 2'),
  (0x7ddcbdaa, 'stswi r14, r28, 23'),
  (0x7c02906c, 'dcbst r2, r18'),
  (0x7c0e386c, 'dcbst r14, r7'),
  (0x7c0360ac, 'dcbf r3, r12'),
  (0x7c0c20ac, 'dcbf r12, r4'),
  (0x7c1759ec, 'dcbtst r23, r11'),
  (0x7c1c81ec, 'dcbtst r28, r16'),
  (0x7c00322c, 'dcbt 0, r6'),
  (0x7c166a2c, 'dcbt r22, r13'),
  (0x7c02bbac, 'dcbi r2, r23'),
  (0x7c154bac, 'dcbi r21, r9'),
  (0x7c026fac, 'icbi r2, r13'),
  (0x7c1017ac, 'icbi r16, r2'),
  (0x7c0d07ec, 'dcbz r13, r0'),
  (0x7c14d7ec, 'dcbz r20, r26'),
  (0x7c0004ac, 'sync'),
  (0x4c00012c, 'isync'),
  (0x7c0006ac, 'eieio'),
  (0x4c000064, 'rfi'),
  (0x44000002, 'sc'),
  (0x7c00046c, 'tlbsync'),
  (0x60000000, 'nop'),
  (0x7fe00008, 'trap'),
  (0x7c00ba64, 'tlbie r23'),
  (0x7d600026, 'mfcr r11'),
  (0x7e6000a6, 'mfmsr r19'),
  (0x7c800124, 'mtmsr r4'),
  (0x7c468120, 'mtcrf 104, r2'),
  (0x7fcfd120, 'mtcrf 253, r30'),
  (0x7c6ff120, 'mtcr r3'),
  (0x7f2301a4, 'mtsr 3, r25'),
  (0x7ca401a4, 'mtsr 4, r5'),
  (0x7d4c04a6, 'mfsr r10, 12'),
  (0x7e2d04a6, 'mfsr r17, 13'),
  (0x7e4099e4, 'mtsrin r18, r19'),
  (0x7f401d26, 'mfsrin r26, r3'),
  (0x7e6102a6, 'mfxer r19'),
  (0x7ec103a6, 'mtxer r22'),
  (0x7f4802a6, 'mflr r26'),
  (0x7f4803a6, 'mtlr r26'),
  (0x7c2902a6, 'mfctr r1'),
  (0x7ee903a6, 'mtctr r23'),
  (0x7c6c42a6, 'mfspr r3, 268'),
  (0x7c8d42a6, 'mfspr r4, 269'),
  (0x4c880000, 'mcrf cr1, cr2'),
  (0x4c1c0000, 'mcrf cr0, cr7'),
  (0x4d4e2202, 'crand 4*cr2+eq, 4*cr3+eq, 4*cr1+lt'),
  (0x4ed05202, 'crand 4*cr5+eq, 4*cr4+lt, 4*cr2+eq'),
  (0x4e91e902, 'crandc 4*cr5+lt, 4*cr4+gt, 4*cr7+gt'),
  (0x4d30f102, 'crandc 4*cr2+gt, 4*cr4+lt, 4*cr7+eq'),
  (0x4db07a42, 'creqv 4*cr3+gt, 4*cr4+lt, 4*cr3+un'),
  (0x4e971242, 'creqv 4*cr5+lt, 4*cr5+un, eq'),
  (0x4d8bc9c2, 'crnand 4*cr3+lt, 4*cr2+un, 4*cr6+gt'),
  (0x4d51a1c2, 'crnand 4*cr2+eq, 4*cr4+gt, 4*cr5+lt'),
  (0x4f0a8042, 'crnor 4*cr6+lt, 4*cr2+eq, 4*cr4+lt'),
  (0x4ce3b842, 'crnor 4*cr1+un, un, 4*cr5+un'),
  (0x4f868382, 'cror 4*cr7+lt, 4*cr1+eq, 4*cr4+lt'),
  (0x4f378382, 'cror 4*cr6+gt, 4*cr5+un, 4*cr4+lt'),
  (0x4f174b42, 'crorc 4*cr6+lt, 4*cr5+un, 4*cr2+gt'),
  (0x4ef52b42, 'crorc 4*cr5+un, 4*cr5+gt, 4*cr1+gt'),
  (0x4f8e5982, 'crxor 4*cr7+lt, 4*cr3+eq, 4*cr2+un'),
  (0x4c728182, 'crxor un, 4*cr4+eq, 4*cr4+lt'),
  (0x4cc63182, 'crclr 4*cr1+eq'),
  (0x4c421242, 'crset eq'),
  (0x4ca94b82, 'crmove 4*cr1+gt, 4*cr2+gt'),
  (0x4fe00042, 'crnot 4*cr7+un, lt'),
  (0xfe74002a, 'fadd f19, f20, f0'),
  (0xfc4e4828, 'fsub f2, f14, f9'),
  (0xfe5bd024, 'fdiv f18, f27, f26'),
  (0xeee3402a, 'fadds f23, f3, f8'),
  (0xefee1028, 'fsubs f31, f14, f2'),
  (0xec230024, 'fdivs f1, f3, f0'),
  (0xfed301b2, 'fmul f22, f19, f6'),
  (0xeece06b2, 'fmuls f22, f14, f26'),
  (0xfe68bb7a, 'fmadd f19, f8, f13, f23'),
  (0xffca0238, 'fmsub f30, f10, f8, f0'),
  (0xfde9373e, 'fnmadd f15, f9, f28, f6'),
  (0xfc89cc7c, 'fnmsub f4, f9, f17, f25'),
  (0xee00b0fa, 'fmadds f16, f0, f3, f22'),
  (0xef9f53f8, 'fmsubs f28, f31, f15, f10'),
  (0xec0208fe, 'fnmadds f0, f2, f3, f1'),
  (0xef2b53fc, 'fnmsubs f25, f11, f15, f10'),
  (0xfc66602e, 'fsel f3, f6, f0, f12'),
  (0xed20d030, 'fres f9, f26'),
  (0xfd80d034, 'frsqrte f12, f26'),
  (0xfd609818, 'frsp f11, f19'),
  (0xfc80981c, 'fctiw f4, f19'),
  (0xfc60f01e, 'fctiwz f3, f30'),
  (0xfc00c050, 'fneg f0, f24'),
  (0xff60e890, 'fmr f27, f29'),
  (0xfca0e110, 'fnabs f5, f28'),
  (0xfd607210, 'fabs f11, f14'),
  (0xfcc0048e, 'mffs f6'),
  (0xfe00008c, 'mtfsb0 16'),
  (0xfdc0004c, 'mtfsb1 14'),
  (0xfc263d8e, 'mtfsf 19, f7'),
  (0xfe80810c, 'mtfsfi 5, 8'),
  (0xfc71d82b, 'fadd. f3, f17, f27'),
  (0xfe126829, 'fsub. f16, f18, f13'),
  (0xfca05025, 'fdiv. f5, f0, f10'),
  (0xee0f602b, 'fadds. f16, f15, f12'),
  (0xed546029, 'fsubs. f10, f20, f12'),
  (0xef157825, 'fdivs. f24, f21, f15'),
  (0xff1e07b3, 'fmul. f24, f30, f30'),
  (0xec0106f3, 'fmuls. f0, f1, f27'),
  (0xfdd3cb7b, 'fmadd. f14, f19, f13, f25'),
  (0xfc8a1279, 'fmsub. f4, f10, f9, f2'),
  (0xfc2751bf, 'fnmadd. f1, f7, f6, f10'),
  (0xfec9087d, 'fnmsub. f22, f9, f1, f1'),
  (0xec4820bb, 'fmadds. f2, f8, f2, f4'),
  (0xec4465f9, 'fmsubs. f2, f4, f23, f12'),
  (0xec9879bf, 'fnmadds. f4, f24, f6, f15'),
  (0xedad11fd, 'fnmsubs. f13, f13, f7, f2'),
  (0xfc45f4af, 'fsel. f2, f5, f18, f30'),
  (0xecc04031, 'fres. f6, f8'),
  (0xfcc06835, 'frsqrte. f6, f13'),
  (0xfe40a019, 'frsp. f18, f20'),
  (0xfea0d81d, 'fctiw. f21, f27'),
  (0xfe00081f, 'fctiwz. f16, f1'),
  (0xfec08051, 'fneg. f22, f16'),
  (0xfe401891, 'fmr. f18, f3'),
  (0xfee0a111, 'fnabs. f23, f20'),
  (0xffc09211, 'fabs. f30, f18'),
  (0xfc20048f, 'mffs. f1'),
  (0xfdbe358f, 'mtfsf. 223, f6'),
  (0xfe80f10d, 'mtfsfi. 5, 15'),
  (0xfc0d2800, 'fcmpu cr0, f13, f5'),
  (0xfe0ad800, 'fcmpu cr4, f10, f27'),
  (0xfc0c9040, 'fcmpo cr0, f12, f18'),
  (0xfc00b040, 'fcmpo cr0, f0, f22'),
  (0xff840080, 'mcrfs cr7, cr1'),
  (0xff880080, 'mcrfs cr7, cr2'),
];

/// Words assembled by llvm-mc 14 whose text differs from the one llvm-mc
/// prints on purpose: subf and subfc keep their operand order instead of
/// sub and subc, a negative addi is subi, clrrwi and twlge are used, SPRs
/// are named in mfspr/mtspr, rA|0 operands print 0, conditional branches
/// use the PEM simplified mnemonics (beq cr1 instead of bt 4*cr1+eq) with
/// the 750 meaning of the y hint bit, and targets are absolute. The
/// comment gives the llvm-mc text.
const _llvmRewritten = <(int, String)>[
  (0x7c836850, 'subf r4, r3, r13'), // sub r4, r13, r3
  (0x7ffba051, 'subf. r31, r27, r20'), // sub. r31, r20, r27
  (0x7de59810, 'subfc r15, r5, r19'), // subc r15, r19, r5
  (0x7ff5e011, 'subfc. r31, r21, r28'), // subc. r31, r28, r21
  (0x3acbaf34, 'subi r22, r11, 20684'), // addi r22, r11, -20684
  (0x3baf8942, 'subi r29, r15, 30398'), // addi r29, r15, -30398
  (0x3884f505, 'subi r4, r4, 2811'), // addi r4, r4, -2811
  (0x0ca1956e, 'twlgei r1, -27282'), // twi 5, r1, -27282
  (0x5483003c, 'clrrwi r3, r4, 1'), // rlwinm r3, r4, 0, 0, 30
  (0x5483003a, 'clrrwi r3, r4, 2'), // rlwinm r3, r4, 0, 0, 29
  (0x54830034, 'clrrwi r3, r4, 5'), // rlwinm r3, r4, 0, 0, 26
  (0x5483001e, 'clrrwi r3, r4, 16'), // rlwinm r3, r4, 0, 0, 15
  (0x54830000, 'clrrwi r3, r4, 31'), // rlwinm r3, r4, 0, 0, 0
  (0x7cc0f5aa, 'stswi r6, 0, 30'), // stswi r6, r0, 30
  (0x7d9202a6, 'mfspr r12, dsisr'), // mfdsisr r12
  (0x7f3203a6, 'mtspr dsisr, r25'), // mtdsisr r25
  (0x7f3302a6, 'mfspr r25, dar'), // mfdar r25
  (0x7db303a6, 'mtspr dar, r13'), // mtdar r13
  (0x7c1602a6, 'mfspr r0, dec'), // mfdec r0
  (0x7f7603a6, 'mtspr dec, r27'), // mtdec r27
  (0x7d5902a6, 'mfspr r10, sdr1'), // mfsdr1 r10
  (0x7f7903a6, 'mtspr sdr1, r27'), // mtsdr1 r27
  (0x7cfa02a6, 'mfspr r7, srr0'), // mfsrr0 r7
  (0x7cba03a6, 'mtspr srr0, r5'), // mtsrr0 r5
  (0x7f3b02a6, 'mfspr r25, srr1'), // mfsrr1 r25
  (0x7efb03a6, 'mtspr srr1, r23'), // mtsrr1 r23
  (0x7fb042a6, 'mfspr r29, sprg0'), // mfspr r29, 272
  (0x7d5043a6, 'mtspr sprg0, r10'), // mtspr 272, r10
  (0x7d1142a6, 'mfspr r8, sprg1'), // mfspr r8, 273
  (0x7c1143a6, 'mtspr sprg1, r0'), // mtspr 273, r0
  (0x7c7242a6, 'mfspr r3, sprg2'), // mfspr r3, 274
  (0x7d3243a6, 'mtspr sprg2, r9'), // mtspr 274, r9
  (0x7f3342a6, 'mfspr r25, sprg3'), // mfspr r25, 275
  (0x7cb343a6, 'mtspr sprg3, r5'), // mtspr 275, r5
  (0x7efa42a6, 'mfspr r23, ear'), // mfspr r23, 282
  (0x7d5a43a6, 'mtspr ear, r10'), // mtspr 282, r10
  (0x7d3c42a6, 'mfspr r9, tbl'), // mfspr r9, 284
  (0x7edc43a6, 'mtspr tbl, r22'), // mttbl r22
  (0x7e5d42a6, 'mfspr r18, tbu'), // mfspr r18, 285
  (0x7d5d43a6, 'mtspr tbu, r10'), // mttbu r10
  (0x7d5f42a6, 'mfspr r10, pvr'), // mfpvr r10
  (0x7c9f43a6, 'mtspr pvr, r4'), // mtspr 287, r4
  (0x7cd082a6, 'mfspr r6, ibat0u'), // mfibatu r6, 0
  (0x7f1083a6, 'mtspr ibat0u, r24'), // mtibatu 0, r24
  (0x7ff182a6, 'mfspr r31, ibat0l'), // mfibatl r31, 0
  (0x7d9183a6, 'mtspr ibat0l, r12'), // mtibatl 0, r12
  (0x7e7282a6, 'mfspr r19, ibat1u'), // mfibatu r19, 1
  (0x7d1283a6, 'mtspr ibat1u, r8'), // mtibatu 1, r8
  (0x7c5382a6, 'mfspr r2, ibat1l'), // mfibatl r2, 1
  (0x7fd383a6, 'mtspr ibat1l, r30'), // mtibatl 1, r30
  (0x7e9482a6, 'mfspr r20, ibat2u'), // mfibatu r20, 2
  (0x7c7483a6, 'mtspr ibat2u, r3'), // mtibatu 2, r3
  (0x7f1582a6, 'mfspr r24, ibat2l'), // mfibatl r24, 2
  (0x7cb583a6, 'mtspr ibat2l, r5'), // mtibatl 2, r5
  (0x7d5682a6, 'mfspr r10, ibat3u'), // mfibatu r10, 3
  (0x7dd683a6, 'mtspr ibat3u, r14'), // mtibatu 3, r14
  (0x7f3782a6, 'mfspr r25, ibat3l'), // mfibatl r25, 3
  (0x7d9783a6, 'mtspr ibat3l, r12'), // mtibatl 3, r12
  (0x7fd882a6, 'mfspr r30, dbat0u'), // mfdbatu r30, 0
  (0x7d7883a6, 'mtspr dbat0u, r11'), // mtdbatu 0, r11
  (0x7db982a6, 'mfspr r13, dbat0l'), // mfdbatl r13, 0
  (0x7c5983a6, 'mtspr dbat0l, r2'), // mtdbatl 0, r2
  (0x7f3a82a6, 'mfspr r25, dbat1u'), // mfdbatu r25, 1
  (0x7d5a83a6, 'mtspr dbat1u, r10'), // mtdbatu 1, r10
  (0x7f1b82a6, 'mfspr r24, dbat1l'), // mfdbatl r24, 1
  (0x7edb83a6, 'mtspr dbat1l, r22'), // mtdbatl 1, r22
  (0x7cfc82a6, 'mfspr r7, dbat2u'), // mfdbatu r7, 2
  (0x7d3c83a6, 'mtspr dbat2u, r9'), // mtdbatu 2, r9
  (0x7dfd82a6, 'mfspr r15, dbat2l'), // mfdbatl r15, 2
  (0x7d9d83a6, 'mtspr dbat2l, r12'), // mtdbatl 2, r12
  (0x7c5e82a6, 'mfspr r2, dbat3u'), // mfdbatu r2, 3
  (0x7c5e83a6, 'mtspr dbat3u, r2'), // mtdbatu 3, r2
  (0x7e9f82a6, 'mfspr r20, dbat3l'), // mfdbatl r20, 3
  (0x7cff83a6, 'mtspr dbat3l, r7'), // mtdbatl 3, r7
  (0x7f10e2a6, 'mfspr r24, gqr0'), // mfspr r24, 912
  (0x7fb0e3a6, 'mtspr gqr0, r29'), // mtspr 912, r29
  (0x7e71e2a6, 'mfspr r19, gqr1'), // mfspr r19, 913
  (0x7f51e3a6, 'mtspr gqr1, r26'), // mtspr 913, r26
  (0x7e72e2a6, 'mfspr r19, gqr2'), // mfspr r19, 914
  (0x7df2e3a6, 'mtspr gqr2, r15'), // mtspr 914, r15
  (0x7f73e2a6, 'mfspr r27, gqr3'), // mfspr r27, 915
  (0x7f13e3a6, 'mtspr gqr3, r24'), // mtspr 915, r24
  (0x7ef4e2a6, 'mfspr r23, gqr4'), // mfspr r23, 916
  (0x7f94e3a6, 'mtspr gqr4, r28'), // mtspr 916, r28
  (0x7f95e2a6, 'mfspr r28, gqr5'), // mfspr r28, 917
  (0x7d75e3a6, 'mtspr gqr5, r11'), // mtspr 917, r11
  (0x7c36e2a6, 'mfspr r1, gqr6'), // mfspr r1, 918
  (0x7c16e3a6, 'mtspr gqr6, r0'), // mtspr 918, r0
  (0x7ff7e2a6, 'mfspr r31, gqr7'), // mfspr r31, 919
  (0x7fb7e3a6, 'mtspr gqr7, r29'), // mtspr 919, r29
  (0x7df8e2a6, 'mfspr r15, hid2'), // mfspr r15, 920
  (0x7f98e3a6, 'mtspr hid2, r28'), // mtspr 920, r28
  (0x7fb9e2a6, 'mfspr r29, wpar'), // mfspr r29, 921
  (0x7d79e3a6, 'mtspr wpar, r11'), // mtspr 921, r11
  (0x7fdae2a6, 'mfspr r30, dmau'), // mfspr r30, 922
  (0x7f3ae3a6, 'mtspr dmau, r25'), // mtspr 922, r25
  (0x7cdbe2a6, 'mfspr r6, dmal'), // mfspr r6, 923
  (0x7c9be3a6, 'mtspr dmal, r4'), // mtspr 923, r4
  (0x7d08eaa6, 'mfspr r8, ummcr0'), // mfspr r8, 936
  (0x7ec8eba6, 'mtspr ummcr0, r22'), // mtspr 936, r22
  (0x7f78eaa6, 'mfspr r27, mmcr0'), // mfspr r27, 952
  (0x7ef8eba6, 'mtspr mmcr0, r23'), // mtspr 952, r23
  (0x7cb0faa6, 'mfspr r5, hid0'), // mfspr r5, 1008
  (0x7f90fba6, 'mtspr hid0, r28'), // mtspr 1008, r28
  (0x7c51faa6, 'mfspr r2, hid1'), // mfspr r2, 1009
  (0x7c51fba6, 'mtspr hid1, r2'), // mtspr 1009, r2
  (0x7d12faa6, 'mfspr r8, iabr'), // mfspr r8, 1010
  (0x7cb2fba6, 'mtspr iabr, r5'), // mtspr 1010, r5
  (0x7e95faa6, 'mfspr r20, dabr'), // mfspr r20, 1013
  (0x7cb5fba6, 'mtspr dabr, r5'), // mtspr 1013, r5
  (0x7c79faa6, 'mfspr r3, l2cr'), // mfspr r3, 1017
  (0x7f19fba6, 'mtspr l2cr, r24'), // mtspr 1017, r24
  (0x7d1bfaa6, 'mfspr r8, ictc'), // mficcr r8
  (0x7c3bfba6, 'mtspr ictc, r1'), // mticcr r1
  (0x7c9cfaa6, 'mfspr r4, thrm1'), // mfspr r4, 1020
  (0x7cfcfba6, 'mtspr thrm1, r7'), // mtspr 1020, r7
  (0x7d9dfaa6, 'mfspr r12, thrm2'), // mfspr r12, 1021
  (0x7d1dfba6, 'mtspr thrm2, r8'), // mtspr 1021, r8
  (0x7ffefaa6, 'mfspr r31, thrm3'), // mfspr r31, 1022
  (0x7e5efba6, 'mtspr thrm3, r18'), // mtspr 1022, r18
  (0x40000010, 'bdnzf lt, 0x80003110'), // bdnzf lt, .+16
  (0x4000fff0, 'bdnzf lt, 0x800030f0'), // bdnzf lt, .-16
  (0x40400010, 'bdzf lt, 0x80003110'), // bdzf lt, .+16
  (0x4040fff0, 'bdzf lt, 0x800030f0'), // bdzf lt, .-16
  (0x40800010, 'bge 0x80003110'), // bf lt, .+16
  (0x4080fff0, 'bge 0x800030f0'), // bf lt, .-16
  (0x40820010, 'bne 0x80003110'), // bf eq, .+16
  (0x4082fff0, 'bne 0x800030f0'), // bf eq, .-16
  (0x40830010, 'bns 0x80003110'), // bf un, .+16
  (0x4083fff0, 'bns 0x800030f0'), // bf un, .-16
  (0x409d0010, 'ble cr7, 0x80003110'), // bf 4*cr7+gt, .+16
  (0x409dfff0, 'ble cr7, 0x800030f0'), // bf 4*cr7+gt, .-16
  (0x40a00010, 'bge+ 0x80003110'), // bc 5, lt, .+16
  (0x40a0fff0, 'bge- 0x800030f0'), // bc 5, lt, .-16
  (0x40a20010, 'bne+ 0x80003110'), // bc 5, eq, .+16
  (0x40a2fff0, 'bne- 0x800030f0'), // bc 5, eq, .-16
  (0x40a30010, 'bns+ 0x80003110'), // bc 5, un, .+16
  (0x40a3fff0, 'bns- 0x800030f0'), // bc 5, un, .-16
  (0x40bd0010, 'ble+ cr7, 0x80003110'), // bc 5, 4*cr7+gt, .+16
  (0x40bdfff0, 'ble- cr7, 0x800030f0'), // bc 5, 4*cr7+gt, .-16
  (0x41000010, 'bdnzt lt, 0x80003110'), // bdnzt lt, .+16
  (0x4100fff0, 'bdnzt lt, 0x800030f0'), // bdnzt lt, .-16
  (0x41400010, 'bdzt lt, 0x80003110'), // bdzt lt, .+16
  (0x4140fff0, 'bdzt lt, 0x800030f0'), // bdzt lt, .-16
  (0x41800010, 'blt 0x80003110'), // bt lt, .+16
  (0x4180fff0, 'blt 0x800030f0'), // bt lt, .-16
  (0x41820010, 'beq 0x80003110'), // bt eq, .+16
  (0x4182fff0, 'beq 0x800030f0'), // bt eq, .-16
  (0x41830010, 'bso 0x80003110'), // bt un, .+16
  (0x4183fff0, 'bso 0x800030f0'), // bt un, .-16
  (0x419d0010, 'bgt cr7, 0x80003110'), // bt 4*cr7+gt, .+16
  (0x419dfff0, 'bgt cr7, 0x800030f0'), // bt 4*cr7+gt, .-16
  (0x41a00010, 'blt+ 0x80003110'), // bc 13, lt, .+16
  (0x41a0fff0, 'blt- 0x800030f0'), // bc 13, lt, .-16
  (0x41a20010, 'beq+ 0x80003110'), // bc 13, eq, .+16
  (0x41a2fff0, 'beq- 0x800030f0'), // bc 13, eq, .-16
  (0x41a30010, 'bso+ 0x80003110'), // bc 13, un, .+16
  (0x41a3fff0, 'bso- 0x800030f0'), // bc 13, un, .-16
  (0x41bd0010, 'bgt+ cr7, 0x80003110'), // bc 13, 4*cr7+gt, .+16
  (0x41bdfff0, 'bgt- cr7, 0x800030f0'), // bc 13, 4*cr7+gt, .-16
  (0x42000010, 'bdnz 0x80003110'), // bdnz .+16
  (0x4200fff0, 'bdnz 0x800030f0'), // bdnz .-16
  (0x42200010, 'bdnz+ 0x80003110'), // bc 17, lt, .+16
  (0x4220fff0, 'bdnz- 0x800030f0'), // bc 17, lt, .-16
  (0x42400010, 'bdz 0x80003110'), // bdz .+16
  (0x4240fff0, 'bdz 0x800030f0'), // bdz .-16
  (0x42600010, 'bdz+ 0x80003110'), // bc 19, lt, .+16
  (0x4260fff0, 'bdz- 0x800030f0'), // bc 19, lt, .-16
  (0x42800010, 'bc 20, lt, 0x80003110'), // bc 20, lt, .+16
  (0x4280fff0, 'bc 20, lt, 0x800030f0'), // bc 20, lt, .-16
  (0x40850021, 'blel cr1, 0x80003120'), // bfl 4*cr1+gt, .+32
  (0x40850022, 'blea cr1, 0x20'), // bfa 4*cr1+gt, 32
  (0x40850023, 'blela cr1, 0x20'), // bfla 4*cr1+gt, 32
  (0x41850021, 'bgtl cr1, 0x80003120'), // btl 4*cr1+gt, .+32
  (0x41850022, 'bgta cr1, 0x20'), // bta 4*cr1+gt, 32
  (0x41850023, 'bgtla cr1, 0x20'), // btla 4*cr1+gt, 32
  (0x41a50021, 'bgtl+ cr1, 0x80003120'), // bcl 13, 4*cr1+gt, .+32
  (0x41a50022, 'bgta+ cr1, 0x20'), // bca 13, 4*cr1+gt, 32
  (0x41a50023, 'bgtla+ cr1, 0x20'), // bcla 13, 4*cr1+gt, 32
  (0x42050021, 'bdnzl 0x80003120'), // bcl 16, 4*cr1+gt, .+32
  (0x42050022, 'bdnza 0x20'), // bca 16, 4*cr1+gt, 32
  (0x42050023, 'bdnzla 0x20'), // bcla 16, 4*cr1+gt, 32
  (0x42850021, 'bcl 20, 4*cr1+gt, 0x80003120'), // bcl 20, 4*cr1+gt, .+32
  (0x42850022, 'bca 20, 4*cr1+gt, 0x20'), // bca 20, 4*cr1+gt, 32
  (0x42850023, 'bcla 20, 4*cr1+gt, 0x20'), // bcla 20, 4*cr1+gt, 32
  (0x4c820020, 'bnelr'), // bclr 4, eq
  (0x4c820420, 'bnectr'), // bcctr 4, eq
  (0x4c820021, 'bnelrl'), // bclrl 4, eq
  (0x4c820421, 'bnectrl'), // bcctrl 4, eq
  (0x4c870020, 'bnslr cr1'), // bclr 4, 4*cr1+un
  (0x4c870420, 'bnsctr cr1'), // bcctr 4, 4*cr1+un
  (0x4c870021, 'bnslrl cr1'), // bclrl 4, 4*cr1+un
  (0x4c870421, 'bnsctrl cr1'), // bcctrl 4, 4*cr1+un
  (0x4ca20020, 'bnelr+'), // bclr 5, eq
  (0x4ca20420, 'bnectr+'), // bcctr 5, eq
  (0x4ca20021, 'bnelrl+'), // bclrl 5, eq
  (0x4ca20421, 'bnectrl+'), // bcctrl 5, eq
  (0x4ca70020, 'bnslr+ cr1'), // bclr 5, 4*cr1+un
  (0x4ca70420, 'bnsctr+ cr1'), // bcctr 5, 4*cr1+un
  (0x4ca70021, 'bnslrl+ cr1'), // bclrl 5, 4*cr1+un
  (0x4ca70421, 'bnsctrl+ cr1'), // bcctrl 5, 4*cr1+un
  (0x4d820020, 'beqlr'), // bclr 12, eq
  (0x4d820420, 'beqctr'), // bcctr 12, eq
  (0x4d820021, 'beqlrl'), // bclrl 12, eq
  (0x4d820421, 'beqctrl'), // bcctrl 12, eq
  (0x4d870020, 'bsolr cr1'), // bclr 12, 4*cr1+un
  (0x4d870420, 'bsoctr cr1'), // bcctr 12, 4*cr1+un
  (0x4d870021, 'bsolrl cr1'), // bclrl 12, 4*cr1+un
  (0x4d870421, 'bsoctrl cr1'), // bcctrl 12, 4*cr1+un
  (0x4da20020, 'beqlr+'), // bclr 13, eq
  (0x4da20420, 'beqctr+'), // bcctr 13, eq
  (0x4da20021, 'beqlrl+'), // bclrl 13, eq
  (0x4da20421, 'beqctrl+'), // bcctrl 13, eq
  (0x4da70020, 'bsolr+ cr1'), // bclr 13, 4*cr1+un
  (0x4da70420, 'bsoctr+ cr1'), // bcctr 13, 4*cr1+un
  (0x4da70021, 'bsolrl+ cr1'), // bclrl 13, 4*cr1+un
  (0x4da70421, 'bsoctrl+ cr1'), // bcctrl 13, 4*cr1+un
  (0x4e020020, 'bdnzlr'), // bclr 16, eq
  (0x4e020420, '.word 0x4e020420'), // bcctr 16, eq
  (0x4e020021, 'bdnzlrl'), // bclrl 16, eq
  (0x4e420020, 'bdzlr'), // bclr 18, eq
  (0x4e420021, 'bdzlrl'), // bclrl 18, eq
  (0x4e820020, 'blr'), // bclr 20, eq
  (0x4e820420, 'bctr'), // bcctr 20, eq
  (0x4e820021, 'blrl'), // bclrl 20, eq
  (0x4e820421, 'bctrl'), // bcctrl 20, eq
  (0x4d020020, 'bdnztlr eq'), // bclr 8, eq
  (0x4d020021, 'bdnztlrl eq'), // bclrl 8, eq
  (0x4c020020, 'bdnzflr eq'), // bclr 0, eq
  (0x4c020021, 'bdnzflrl eq'), // bclrl 0, eq
  (0x48000010, 'b 0x80003110'), // b .+16
  (0x48000011, 'bl 0x80003110'), // bl .+16
  (0x48000012, 'ba 0x10'), // ba 16
  (0x48000013, 'bla 0x10'), // bla 16
  (0x4bfffff0, 'b 0x800030f0'), // b .-16
  (0x4bfffff1, 'bl 0x800030f0'), // bl .-16
  (0x4bfffff2, 'ba 0xfffffff0'), // ba 67108848
  (0x4bfffff3, 'bla 0xfffffff0'), // bla 67108848
];

/// Words that llvm-mc 14 does not know, encoded by hand from the IBM
/// PowerPC 750CL User's Manual (paired singles, quantized loads and
/// stores, dcbz_l) and the PowerPC Programming Environments Manual.
const _manual = <(int, String)>[
  (0x7c642c2a, 'lswx r3, r4, r5'),
  (0x7c642d2a, 'stswx r3, r4, r5'),
  (0x7c642a6c, 'eciwx r3, r4, r5'),
  (0x7c642b6c, 'ecowx r3, r4, r5'),
  (0x7c800400, 'mcrxr cr1'),
  (0xffe0008d, 'mtfsb0. 31'),
  (0xfc20004d, 'mtfsb1. 1'),
  (0xe0230008, 'psq_l f1, 8(r3), 0, 0'),
  (0xe0200008, 'psq_l f1, 8(0), 0, 0'),
  (0xe041fff0, 'psq_l f2, -16(r1), 1, 7'),
  (0xe7e53004, 'psq_lu f31, 4(r5), 0, 3'),
  (0xf0862020, 'psq_st f4, 32(r6), 0, 2'),
  (0xf4a19ff8, 'psq_stu f5, -8(r1), 1, 1'),
  (0x1023200c, 'psq_lx f1, r3, r4, 0, 0'),
  (0x1043268e, 'psq_stx f2, r3, r4, 1, 5'),
  (0x10642bcc, 'psq_lux f3, r4, r5, 0, 7'),
  (0x1085344e, 'psq_stux f4, r5, r6, 1, 0'),
  (0x1022182a, 'ps_add f1, f2, f3'),
  (0x1022182b, 'ps_add. f1, f2, f3'),
  (0x10221828, 'ps_sub f1, f2, f3'),
  (0x10221824, 'ps_div f1, f2, f3'),
  (0x10220132, 'ps_mul f1, f2, f4'),
  (0x1022193a, 'ps_madd f1, f2, f4, f3'),
  (0x10221938, 'ps_msub f1, f2, f4, f3'),
  (0x1022193e, 'ps_nmadd f1, f2, f4, f3'),
  (0x1022193c, 'ps_nmsub f1, f2, f4, f3'),
  (0x1022192e, 'ps_sel f1, f2, f4, f3'),
  (0x10201830, 'ps_res f1, f3'),
  (0x10201834, 'ps_rsqrte f1, f3'),
  (0x10221914, 'ps_sum0 f1, f2, f4, f3'),
  (0x10221916, 'ps_sum1 f1, f2, f4, f3'),
  (0x10220118, 'ps_muls0 f1, f2, f4'),
  (0x1022011a, 'ps_muls1 f1, f2, f4'),
  (0x1022191c, 'ps_madds0 f1, f2, f4, f3'),
  (0x1022191e, 'ps_madds1 f1, f2, f4, f3'),
  (0x10821800, 'ps_cmpu0 cr1, f2, f3'),
  (0x10821840, 'ps_cmpo0 cr1, f2, f3'),
  (0x10821880, 'ps_cmpu1 cr1, f2, f3'),
  (0x108218c0, 'ps_cmpo1 cr1, f2, f3'),
  (0x10201850, 'ps_neg f1, f3'),
  (0x10201890, 'ps_mr f1, f3'),
  (0x10201910, 'ps_nabs f1, f3'),
  (0x10201a10, 'ps_abs f1, f3'),
  (0x10221c20, 'ps_merge00 f1, f2, f3'),
  (0x10221c60, 'ps_merge01 f1, f2, f3'),
  (0x10221ca0, 'ps_merge10 f1, f2, f3'),
  (0x10221ca1, 'ps_merge10. f1, f2, f3'),
  (0x10221ce0, 'ps_merge11 f1, f2, f3'),
  (0x100327ec, 'dcbz_l r3, r4'),
  (0x100027ec, 'dcbz_l 0, r4'),
  (0x00000000, '.word 0x00000000'),
  (0x04000000, '.word 0x04000000'),
  (0x7c0007fe, '.word 0x7c0007fe'),
  (0xec00002c, '.word 0xec00002c'),
  (0x4e020420, '.word 0x4e020420'),
];

void main() {
  for (final (name, cases) in [
    ('llvm-mc', _llvm),
    ('llvm-mc rewritten', _llvmRewritten),
    ('manual', _manual),
  ]) {
    test('$name (${cases.length} words)', () {
      for (final (word, text) in cases) {
        expect(gekkoDisasm(word, _pc), text,
            reason: word.toRadixString(16).padLeft(8, '0'));
      }
    });
  }
}
