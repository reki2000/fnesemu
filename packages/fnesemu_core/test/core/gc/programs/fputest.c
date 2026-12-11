// Independent FPU, paired-single, and GQR quantization test program written
// from the PowerPC 32-bit Programming Environments Manual and IBM PowerPC
// 750CL User's Manual.
//
// Writes a magic word (0x46505531 = 'FPU1') followed by raw IEEE-754 bit
// patterns and integer/CR results starting at 0x80001000 (physical 0x00001000).

typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;

#define RESULT ((volatile u32 *)0x80001000)
#define SCRATCH ((volatile u32 *)0x80002000)

// Hand-encoded PowerPC 750CL paired-single & quantized load/store macros
// (LLVM 14 does not assemble Gekko paired-single mnemonics).
#define STR(x) #x
#define XSTR(x) STR(x)

#define PS_A(d, a, b, c, xo5) \
  ((4 << 26) | ((d) << 21) | ((a) << 16) | ((b) << 11) | ((c) << 6) | ((xo5) << 1))

#define PS_X(d, a, b, xo10) \
  ((4 << 26) | ((d) << 21) | ((a) << 16) | ((b) << 11) | ((xo10) << 1))

#define PSQ_L(d, a, w, i, disp) \
  ((56 << 26) | ((d) << 21) | ((a) << 16) | ((w) << 15) | ((i) << 12) | ((disp) & 0xfff))

#define PSQ_ST(s, a, w, i, disp) \
  ((60 << 26) | ((s) << 21) | ((a) << 16) | ((w) << 15) | ((i) << 12) | ((disp) & 0xfff))

#define GQR_VAL(ld_scale, ld_type, st_scale, st_type)                  \
  ((((u32)(ld_scale) & 0x3fu) << 24) | (((u32)(ld_type) & 7u) << 16) | \
   (((u32)(st_scale) & 0x3fu) << 8) | ((u32)(st_type) & 7u))

static u32 out_idx = 1;

static void emit32(u32 v) {
  RESULT[out_idx++] = v;
}

static void emit64_from_scratch(u32 byte_off) {
  emit32(SCRATCH[byte_off >> 2]);
  emit32(SCRATCH[(byte_off >> 2) + 1]);
}

static void put_f64(u32 byte_off, u32 hi, u32 lo) {
  SCRATCH[byte_off >> 2] = hi;
  SCRATCH[(byte_off >> 2) + 1] = lo;
}

static void put_f32(u32 byte_off, u32 bits) {
  SCRATCH[byte_off >> 2] = bits;
}

#define RUN_D2(insn, ahi, alo, bhi, blo)                                  \
  do {                                                                    \
    put_f64(0, ahi, alo);                                                 \
    put_f64(8, bhi, blo);                                                 \
    __asm__ volatile(                                                     \
        "lfd 1, 0(%0)\n\t"                                                \
        "lfd 2, 8(%0)\n\t" insn " 4, 1, 2\n\t"                            \
        "stfd 4, 24(%0)\n\t"                                              \
        :                                                                 \
        : "b"(SCRATCH)                                                    \
        : "fr1", "fr2", "fr4", "memory");                                 \
    emit64_from_scratch(24);                                              \
  } while (0)

#define RUN_D3(insn, ahi, alo, chi, clo, bhi, blo)                        \
  do {                                                                    \
    put_f64(0, ahi, alo);                                                 \
    put_f64(8, bhi, blo);                                                 \
    put_f64(16, chi, clo);                                                \
    __asm__ volatile(                                                     \
        "lfd 1, 0(%0)\n\t"                                                \
        "lfd 2, 8(%0)\n\t"                                                \
        "lfd 3, 16(%0)\n\t" insn " 4, 1, 3, 2\n\t"                        \
        "stfd 4, 24(%0)\n\t"                                              \
        :                                                                 \
        : "b"(SCRATCH)                                                    \
        : "fr1", "fr2", "fr3", "fr4", "memory");                          \
    emit64_from_scratch(24);                                              \
  } while (0)

#define RUN_S2(insn, ahi, alo, bhi, blo)                                  \
  do {                                                                    \
    put_f64(0, ahi, alo);                                                 \
    put_f64(8, bhi, blo);                                                 \
    __asm__ volatile(                                                     \
        "lfd 1, 0(%0)\n\t"                                                \
        "lfd 2, 8(%0)\n\t" insn " 4, 1, 2\n\t"                            \
        "stfs 4, 24(%0)\n\t"                                              \
        :                                                                 \
        : "b"(SCRATCH)                                                    \
        : "fr1", "fr2", "fr4", "memory");                                 \
    emit32(SCRATCH[24 >> 2]);                                             \
  } while (0)

#define RUN_S3(insn, ahi, alo, chi, clo, bhi, blo)                        \
  do {                                                                    \
    put_f64(0, ahi, alo);                                                 \
    put_f64(8, bhi, blo);                                                 \
    put_f64(16, chi, clo);                                                \
    __asm__ volatile(                                                     \
        "lfd 1, 0(%0)\n\t"                                                \
        "lfd 2, 8(%0)\n\t"                                                \
        "lfd 3, 16(%0)\n\t" insn " 4, 1, 3, 2\n\t"                        \
        "stfs 4, 24(%0)\n\t"                                              \
        :                                                                 \
        : "b"(SCRATCH)                                                    \
        : "fr1", "fr2", "fr3", "fr4", "memory");                          \
    emit32(SCRATCH[24 >> 2]);                                             \
  } while (0)

// Stores f4 (ps0, ps1) as two f32 words at SCRATCH+32 using psq_st (GQR0=float).
static void emit_ps_f4(void) {
  register u32 base __asm__("r5") = (u32)SCRATCH;
  __asm__ volatile(".long " XSTR(PSQ_ST(4, 5, 0, 0, 32))
                   :
                   : "r"(base)
                   : "memory");
  emit32(SCRATCH[32 >> 2]);
  emit32(SCRATCH[36 >> 2]);
}

static void load_ps_pair_f(int reg_id, u32 b0, u32 b1) {
  put_f32(0, b0);
  put_f32(4, b1);
  register u32 base __asm__("r5") = (u32)SCRATCH;
  if (reg_id == 1) {
    __asm__ volatile(".long " XSTR(PSQ_L(1, 5, 0, 0, 0))
                     :
                     : "r"(base)
                     : "fr1", "memory");
  } else if (reg_id == 2) {
    __asm__ volatile(".long " XSTR(PSQ_L(2, 5, 0, 0, 0))
                     :
                     : "r"(base)
                     : "fr2", "memory");
  } else {
    __asm__ volatile(".long " XSTR(PSQ_L(3, 5, 0, 0, 0))
                     :
                     : "r"(base)
                     : "fr3", "memory");
  }
}

int main(void) {
  // Enable HID2[LSQE | WPE | PSE] (SPR 920 = 0xE0000000) and default FPSCR=0.
  u32 hid2 = 0xe0000000u;
  __asm__ volatile("mtspr 920, %0; isync" : : "r"(hid2));
  put_f64(0, 0, 0);
  __asm__ volatile("lfd 0, 0(%0); mtfsf 0xff, 0" : : "b"(SCRATCH) : "fr0");

  // Configure GQRs 0..4 (SPR 912..916).
  u32 gqr0 = GQR_VAL(0, 0, 0, 0);     // float32
  u32 gqr1 = GQR_VAL(4, 4, 4, 4);     // u8, scale +4
  u32 gqr2 = GQR_VAL(-2, 5, -2, 5);   // u16, scale -2
  u32 gqr3 = GQR_VAL(1, 6, 1, 6);     // s8, scale +1
  u32 gqr4 = GQR_VAL(3, 7, 3, 7);     // s16, scale +3
  __asm__ volatile(
      "mtspr 912, %0\n\t"
      "mtspr 913, %1\n\t"
      "mtspr 914, %2\n\t"
      "mtspr 915, %3\n\t"
      "mtspr 916, %4\n\t"
      "isync\n\t"
      :
      : "r"(gqr0), "r"(gqr1), "r"(gqr2), "r"(gqr3), "r"(gqr4));

  // --- [1..14] Double-precision arithmetic (7 x 2 words) ---
  // 1.5 = 0x3ff80000_00000000, 2.25 = 0x40020000_00000000
  // 0.625 = 0x3fe40000_00000000, 0.375 = 0x3fd80000_00000000
  RUN_D2("fadd", 0x3ff80000u, 0, 0x40020000u, 0);              // 3.75
  RUN_D2("fsub", 0x3ff80000u, 0, 0x40020000u, 0);              // -0.75
  RUN_D2("fmul", 0x3ff80000u, 0, 0x40020000u, 0);              // 3.375
  RUN_D2("fdiv", 0x3ff00000u, 0, 0x40080000u, 0);              // 1.0 / 3.0
  RUN_D3("fmadd", 0x3ff80000u, 0, 0x40020000u, 0, 0x3fe40000u, 0);  // 4.0
  RUN_D3("fmsub", 0x3ff80000u, 0, 0x40020000u, 0, 0x3fd80000u, 0);  // 3.0
  RUN_D3("fnmadd", 0x3ff80000u, 0, 0x40020000u, 0, 0x3fe40000u, 0); // -4.0

  // --- [15..22] Single-precision arithmetic (8 x 1 word, incl. tie-to-even) ---
  // 1.0 + 2^-24 (even LSB + 0.5 ulp -> 1.0 = 0x3f800000)
  RUN_S2("fadds", 0x3ff00000u, 0, 0x3e700000u, 0);
  // (1.0 + 2^-23) + 2^-24 (odd LSB + 0.5 ulp -> 1.0 + 2^-22 = 0x3f800002)
  RUN_S2("fadds", 0x3ff00000u, 0x20000000u, 0x3e700000u, 0);
  RUN_S2("fsubs", 0x400c0000u, 0, 0x3ff40000u, 0); // 3.5 - 1.25 = 2.25
  RUN_S2("fmuls", 0x3ff80000u, 0, 0x3ff80000u, 0); // 1.5 * 1.5 = 2.25
  RUN_S2("fdivs", 0x3ff00000u, 0, 0x40080000u, 0); // 1.0 / 3.0 -> 0x3eaaaaab
  RUN_S3("fmadds", 0x3ff80000u, 0, 0x40000000u, 0, 0x3fe00000u, 0);  // 3.5
  RUN_S3("fmsubs", 0x3ff80000u, 0, 0x40000000u, 0, 0x3fe00000u, 0);  // 2.5
  RUN_S3("fnmadds", 0x3ff80000u, 0, 0x40000000u, 0, 0x3fe00000u, 0); // -3.5

  // --- [23..24] frsp(1.0 / 3.0) -> 0x3fd55555_60000000 ---
  put_f64(0, 0x3fd55555u, 0x55555555u);
  __asm__ volatile(
      "lfd 1, 0(%0)\n\t"
      "frsp 4, 1\n\t"
      "stfd 4, 24(%0)\n\t"
      :
      : "b"(SCRATCH)
      : "fr1", "fr4", "memory");
  emit64_from_scratch(24);

  // --- [25..32] fctiw (RN=00) & fctiwz + stfiwx (8 words) ---
  static const u32 cvt_inputs[8][2] = {
      {0x40040000u, 0}, // +2.5  (fctiw -> 2)
      {0x400c0000u, 0}, // +3.5  (fctiw -> 4)
      {0xc0040000u, 0}, // -2.5  (fctiw -> -2)
      {0x400e0000u, 0}, // +3.75 (fctiwz -> 3)
      {0xc00e0000u, 0}, // -3.75 (fctiwz -> -3)
      {0x4415af1du, 0x78b58c40u}, // +1e20 (fctiwz -> 0x7fffffff)
      {0xc415af1du, 0x78b58c40u}, // -1e20 (fctiwz -> 0x80000000)
      {0x7ff80000u, 0},           // QNaN  (fctiwz -> 0x80000000)
  };
  for (int i = 0; i < 8; i++) {
    put_f64(0, cvt_inputs[i][0], cvt_inputs[i][1]);
    u32 off = 24;
    if (i < 3) {
      __asm__ volatile(
          "lfd 1, 0(%0)\n\t"
          "fctiw 4, 1\n\t"
          "stfiwx 4, %0, %1\n\t"
          :
          : "b"(SCRATCH), "r"(off)
          : "fr1", "fr4", "memory");
    } else {
      __asm__ volatile(
          "lfd 1, 0(%0)\n\t"
          "fctiwz 4, 1\n\t"
          "stfiwx 4, %0, %1\n\t"
          :
          : "b"(SCRATCH), "r"(off)
          : "fr1", "fr4", "memory");
    }
    emit32(SCRATCH[24 >> 2]);
  }

  // --- [33] fcmpu CR2(LT=8), CR3(GT=4), CR4(EQ=2), CR5(UN=1) ---
  put_f64(0, 0x3ff00000u, 0);  // 1.0
  put_f64(8, 0x40000000u, 0);  // 2.0
  put_f64(16, 0x80000000u, 0); // -0.0
  put_f64(24, 0x00000000u, 0); // +0.0
  put_f64(32, 0x7ff80000u, 0); // QNaN
  u32 cr_val;
  __asm__ volatile(
      "lfd 1, 0(%1)\n\t"
      "lfd 2, 8(%1)\n\t"
      "lfd 3, 16(%1)\n\t"
      "lfd 4, 24(%1)\n\t"
      "lfd 5, 32(%1)\n\t"
      "fcmpu 2, 1, 2\n\t"
      "fcmpu 3, 2, 1\n\t"
      "fcmpu 4, 3, 4\n\t"
      "fcmpu 5, 5, 1\n\t"
      "mfcr %0\n\t"
      : "=r"(cr_val)
      : "b"(SCRATCH)
      : "fr1", "fr2", "fr3", "fr4", "fr5", "cr2", "cr3", "cr4", "cr5");
  emit32((cr_val >> 8) & 0xffffu); // CR2..CR5 packed as 0x8421

  // --- [34..39] fsel (-0.0 -> frC, -0.5 -> frB, NaN -> frB) (3 x 2 words) ---
  // frC = 10.0 (0x40240000_00000000), frB = 20.0 (0x40340000_00000000)
  RUN_D3("fsel", 0x80000000u, 0, 0x40240000u, 0, 0x40340000u, 0);
  RUN_D3("fsel", 0xbfe00000u, 0, 0x40240000u, 0, 0x40340000u, 0);
  RUN_D3("fsel", 0x7ff80000u, 0, 0x40240000u, 0, 0x40340000u, 0);

  // --- [40..42] fres(4.0) (f32) and frsqrte(4.0) (f64) ---
  put_f64(0, 0x40100000u, 0); // 4.0
  __asm__ volatile(
      "lfd 1, 0(%0)\n\t"
      "fres 4, 1\n\t"
      "stfs 4, 24(%0)\n\t"
      "frsqrte 5, 1\n\t"
      "stfd 5, 32(%0)\n\t"
      :
      : "b"(SCRATCH)
      : "fr1", "fr4", "fr5", "memory");
  emit32(SCRATCH[24 >> 2]);
  emit64_from_scratch(32);

  // --- [43..46] lfs->stfd expansion + lfs ps1 duplication + lfd->stfs ---
  put_f32(0, 0x3eaaaaabu);
  register u32 sbase __asm__("r5") = (u32)SCRATCH;
  __asm__ volatile(
      "lfs 1, 0(%0)\n\t"
      "stfd 1, 8(%0)\n\t"
      ".long " XSTR(PS_X(4, 1, 1, 624)) "\n\t" // ps_merge11 f4, f1, f1
      "stfs 4, 16(%0)\n\t"
      :
      : "r"(sbase)
      : "fr1", "fr4", "memory");
  emit64_from_scratch(8);  // 0x3fd55555_60000000
  emit32(SCRATCH[16 >> 2]); // 0x3eaaaaab (ps1 duplicated by lfs)

  put_f64(0, 0x3fd55555u, 0x55555555u);
  __asm__ volatile(
      "lfd 1, 0(%0)\n\t"
      "stfs 1, 8(%0)\n\t"
      :
      : "b"(SCRATCH)
      : "fr1", "memory");
  emit32(SCRATCH[8 >> 2]); // 0x3eaaaaab

  // --- [47..68] Paired-single ops (11 ops x 2 f32 words) ---
  // f1 = (2.0, 3.0), f2 = (4.0, 5.0), f3 = (10.0, 20.0)
  load_ps_pair_f(1, 0x40000000u, 0x40400000u);
  load_ps_pair_f(2, 0x40800000u, 0x40a00000u);
  load_ps_pair_f(3, 0x41200000u, 0x41a00000u);

  __asm__ volatile(".long " XSTR(PS_A(4, 1, 2, 0, 21)) ::: "fr4"); // ps_add
  emit_ps_f4();
  __asm__ volatile(".long " XSTR(PS_A(4, 1, 0, 3, 25)) ::: "fr4"); // ps_mul
  emit_ps_f4();
  __asm__ volatile(".long " XSTR(PS_A(4, 1, 2, 3, 29)) ::: "fr4"); // ps_madd
  emit_ps_f4();
  __asm__ volatile(".long " XSTR(PS_A(4, 1, 2, 3, 10)) ::: "fr4"); // ps_sum0
  emit_ps_f4();
  __asm__ volatile(".long " XSTR(PS_A(4, 1, 2, 3, 11)) ::: "fr4"); // ps_sum1
  emit_ps_f4();
  __asm__ volatile(".long " XSTR(PS_A(4, 1, 0, 3, 12)) ::: "fr4"); // ps_muls0
  emit_ps_f4();
  __asm__ volatile(".long " XSTR(PS_A(4, 1, 2, 3, 15)) ::: "fr4"); // ps_madds1
  emit_ps_f4();
  __asm__ volatile(".long " XSTR(PS_X(4, 1, 2, 528)) ::: "fr4"); // ps_merge00
  emit_ps_f4();
  __asm__ volatile(".long " XSTR(PS_X(4, 1, 2, 560)) ::: "fr4"); // ps_merge01
  emit_ps_f4();
  __asm__ volatile(".long " XSTR(PS_X(4, 1, 2, 592)) ::: "fr4"); // ps_merge10
  emit_ps_f4();
  __asm__ volatile(".long " XSTR(PS_X(4, 1, 2, 624)) ::: "fr4"); // ps_merge11
  emit_ps_f4();

  // --- [69..80] psq_l / psq_st across float, W=1, u8, u16, s8, s16 ---
  // GQR0 float32 + W=1 (ps1 becomes 1.0)
  load_ps_pair_f(1, 0x3fc00000u, 0xc0100000u); // (1.5, -2.25)
  __asm__ volatile(
      ".long " XSTR(PSQ_ST(1, 5, 0, 0, 64)) "\n\t"
      ".long " XSTR(PSQ_L(4, 5, 1, 0, 64)) "\n\t" // W=1 -> (1.5, 1.0)
      :
      : "r"(sbase)
      : "fr4", "memory");
  emit_ps_f4();

  // GQR1 u8 scale +4: store (1.5, 20.0) -> (24, 255) -> load (1.5, 15.9375)
  load_ps_pair_f(1, 0x3fc00000u, 0x41a00000u);
  __asm__ volatile(
      ".long " XSTR(PSQ_ST(1, 5, 0, 1, 64)) "\n\t"
      ".long " XSTR(PSQ_L(4, 5, 0, 1, 64)) "\n\t"
      :
      : "r"(sbase)
      : "fr4", "memory");
  emit_ps_f4();

  // GQR2 u16 scale -2: store (400.0, -5.0) -> (100, 0) -> load (400.0, 0.0)
  load_ps_pair_f(1, 0x43c80000u, 0xc0a00000u);
  __asm__ volatile(
      ".long " XSTR(PSQ_ST(1, 5, 0, 2, 64)) "\n\t"
      ".long " XSTR(PSQ_L(4, 5, 0, 2, 64)) "\n\t"
      :
      : "r"(sbase)
      : "fr4", "memory");
  emit_ps_f4();

  // GQR3 s8 scale +1: store (-10.5, 100.0) -> (-21, 127) -> load (-10.5, 63.5)
  load_ps_pair_f(1, 0xc1280000u, 0x42c80000u);
  __asm__ volatile(
      ".long " XSTR(PSQ_ST(1, 5, 0, 3, 64)) "\n\t"
      ".long " XSTR(PSQ_L(4, 5, 0, 3, 64)) "\n\t"
      :
      : "r"(sbase)
      : "fr4", "memory");
  emit_ps_f4();

  // GQR4 s16 scale +3: store (-12.25, -5000.0) -> (-98, -32768) -> load (-12.25, -4096.0)
  load_ps_pair_f(1, 0xc1440000u, 0xc59c4000u);
  __asm__ volatile(
      ".long " XSTR(PSQ_ST(1, 5, 0, 4, 64)) "\n\t"
      ".long " XSTR(PSQ_L(4, 5, 0, 4, 64)) "\n\t"
      :
      : "r"(sbase)
      : "fr4", "memory");
  emit_ps_f4();

  // Write completion magic and count.
  RESULT[0] = 0x46505531u; // 'FPU1'
  for (u32 off = 0; off < out_idx * 4 + 32; off += 32) {
    __asm__ volatile("dcbst 0, %0" : : "r"(0x80001000u + off) : "memory");
  }
  __asm__ volatile("sync" : : : "memory");

  for (;;) {
  }
}
