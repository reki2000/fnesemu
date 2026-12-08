import '../../../components/mips/r3000_disasm.dart';
import '../../../util/int.dart';

class DisasmR3000 {
  static const ioAddr = {
    0x1f801040: "JOY_DATA",
    0x1f801044: "JOY_STAT",
    0x1f801048: "JOY_MODE",
    0x1f80104a: "JOY_CTRL",
    0x1f80104e: "JOY_BAUD",
    0x1f801070: "I_STAT",
    0x1f801074: "I_MASK",
    0x1f801080: "D0_MADR",
    0x1f801084: "D0_BCR",
    0x1f801088: "D0_CHCR",
    0x1f801090: "D1_MADR",
    0x1f801094: "D1_BCR",
    0x1f801098: "D1_CHCR",
    0x1f8010a0: "D2_MADR",
    0x1f8010a4: "D2_BCR",
    0x1f8010a8: "D2_CHCR",
    0x1f8010b0: "D3_MADR",
    0x1f8010b4: "D3_BCR",
    0x1f8010b8: "D3_CHCR",
    0x1f8010c0: "D4_MADR",
    0x1f8010c4: "D4_BCR",
    0x1f8010c8: "D4_CHCR",
    0x1f8010d0: "D5_MADR",
    0x1f8010d4: "D5_BCR",
    0x1f8010d8: "D5_CHCR",
    0x1f8010e0: "D6_MADR",
    0x1f8010e4: "D6_BCR",
    0x1f8010e8: "D6_CHCR",
    0x1f8010f0: "DPCR",
    0x1f8010f4: "DICR",
    0x1f801810: "GPU_DATA",
    0x1f801814: "GPU_STAT",
    0x1f801820: "MDEC_DATA",
    0x1f801824: "MDEC_STAT",
    0x1f801100: "T0_CNT",
    0x1f801104: "T0_MODE",
    0x1f801108: "T0_TGT",
    0x1f801110: "T1_CNT",
    0x1f801114: "T1_MODE",
    0x1f801118: "T1_TGT",
    0x1f801120: "T2_CNT",
    0x1f801124: "T2_MODE",
    0x1f801128: "T2_TGT",
    0x1f801800: "CD_ADR",
    0x1f801801: "CD_RSLT",
    0x1f801802: "CD_DAT",
    0x1f801803: "CD_HINT",
  };

  /// Formats [inst32] fetched at [pc]. With the registers in [regs], the
  /// address of a load or a store is named after the I/O port it hits.
  static String disasm(int inst32, {int pc = 0, List<int> regs = const []}) =>
      R3000Disasm.disasm(inst32, pc,
          note: regs.isEmpty
              ? null
              : (base, offset) {
                  final address = regs[base] + offset;
                  return ";${ioAddr[address] ?? address.x8}";
                });
}
