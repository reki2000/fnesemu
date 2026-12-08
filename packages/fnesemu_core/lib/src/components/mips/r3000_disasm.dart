import 'disasm.dart';

/// The R3000 of the PS and of the PS2 IOP, with the GTE as coprocessor 2.
class R3000Disasm {
  static const cop0 = [
    "index", "random", "entrylo0", "entrylo1", "context", "pagemask", //
    "wired", "reserved", "badvaddr", "count", "entryhi", "compare", "sr", //
    "cause", "epc", "prid", "config", "lladdr", "watchlo", "watchhi", //
    "xcontext", "", "", "", "", "", "", "", "", "", "", "", //
  ];

  static const cop2 = [
    "vx0vy0", "vz0", "vx1vy1", "vz1", "vx2vy2", "vz2", //
    "rgbc", "otz", "ir0", "ir1", "ir2", "ir3", //
    "sx0xy0", "sx1xy1", "sx2xy2", "sxpsyp", "sz0", "sz1", "sz2", "sz3", //
    "rgb0", "rgb1", "rgb2", "-", "mac0", "mac1", "mac2", "mac3", "irgb", "orgb",
    "data32", "lzc", //
    "r11r12", "r13r21", "r22r23", "r31r32", "r33", "trx", "try", "trz", //
    "l11l12", "l13l21", "l22l23", "l31l32", "l33", "rbk", "gbk", "bbk", //
    "lc11lc12", "lc13lc21", "lc22lc23", "lc31lc32", "lc33", "rfc", "gfc",
    "bfc", //
    "ofx", "ofy", "h", "dqa", "dqb", "zsf3", "zsf4", "flag" //
  ];

  static const _gte = {
    0x01: "rtps", 0x06: "nclip", 0x0c: "op", 0x10: "dpcs", 0x11: "intpl", //
    0x12: "mvmva", 0x13: "ncds", 0x14: "cdp", 0x16: "ncdt", 0x1b: "nccs", //
    0x1c: "cc", 0x1e: "ncs", 0x20: "nct", 0x28: "sqr", 0x29: "dcpl", //
    0x2a: "dpct", 0x2d: "avsz3", 0x2e: "avsz4", 0x30: "rtpt", 0x3d: "gpf", //
    0x3e: "gpl", 0x3f: "ncct", //
  };

  /// Formats [word] fetched at [pc]; [note] names the address of a load
  /// or a store.
  static String disasm(int word, int pc,
      {String Function(int base, int offset)? note}) {
    final m = MipsDisasm(word, pc, note: note);
    final own = switch (m.op) {
      0x10 when m.rs >= 0x10 => m.fn == 0x10 ? "rfe" : null,
      0x10 => m.cop0(cop0),
      0x12 => switch (m.rs) {
          0 || 2 || 4 || 6 => "${const [
              "mfc2",
              "",
              "cfc2",
              "",
              "mtc2",
              "",
              "ctc2"
            ][m.rs]} ${m.t}, ${cop2[m.rd]}",
          >= 0x10 => _gte[m.fn],
          _ => null,
        },
      0x32 || 0x3a => m.memory(m.op == 0x32 ? "lwc2" : "swc2", cop2[m.rt]),
      _ => null,
    };
    return own ?? m.common() ?? m.unknown;
  }
}
