// Tests external interrupts (VI display interrupt DI0, DI transfer complete),
// decrementer interrupts, and a DI disc DMA read spanning 2048-byte sector
// boundaries. Writes results to 0x80001000 and shows green (pass) or red
// (fail) on the XFB.

typedef unsigned int u32;
typedef unsigned char u8;

extern const u32 vec_ext_start[];
extern const u32 vec_ext_end[];
extern const u32 vec_dec_start[];
extern const u32 vec_dec_end[];

#define FB_WIDTH 640
#define FB_HEIGHT 480
#define FB ((volatile u32 *)0x80300000)
#define FB_PHYSICAL 0x00300000u

#define RESULT ((volatile u32 *)0x80001000)
#define DI_BUF ((volatile u8 *)0x80200000)
#define DI_BUF_PHYS 0x00200000u

#define VI_TFBL (*(volatile u32 *)0xcc00201c)
#define VI_BFBL (*(volatile u32 *)0xcc002024)
#define VI_DI0  (*(volatile u32 *)0xcc002030)
#define VI_FB_SHIFTED (1u << 28)

#define PI_INTSR (*(volatile u32 *)0xcc003000)
#define PI_INTMR (*(volatile u32 *)0xcc003004)
#define PI_IRQ_DI (1u << 2)
#define PI_IRQ_VI (1u << 8)

#define DI_SR     (*(volatile u32 *)0xcc006000)
#define DI_CMDBUF0 (*(volatile u32 *)0xcc006008)
#define DI_CMDBUF1 (*(volatile u32 *)0xcc00600c)
#define DI_CMDBUF2 (*(volatile u32 *)0xcc006010)
#define DI_MAR    (*(volatile u32 *)0xcc006014)
#define DI_LENGTH (*(volatile u32 *)0xcc006018)
#define DI_CR     (*(volatile u32 *)0xcc00601c)

#define YUV(y, u, v) \
  (((u32)(y) << 24) | ((u32)(u) << 16) | ((u32)(y) << 8) | (u32)(v))

static volatile u32 vi_count = 0;
static volatile u32 dec_count = 0;
static volatile u32 di_irq_count = 0;
static volatile u32 di_done = 0;
static volatile u32 pi_cause_seen = 0;

static void install_vector(u32 dst_addr, const u32 *src, const u32 *end) {
  volatile u32 *dst = (volatile u32 *)dst_addr;
  u32 n = (u32)(end - src);
  for (u32 i = 0; i < n; i++) {
    dst[i] = src[i];
  }
  for (u32 off = 0; off < n * 4 + 32; off += 32) {
    __asm__ volatile("dcbst 0, %0" : : "r"(dst_addr + off) : "memory");
  }
  __asm__ volatile("sync" : : : "memory");
  for (u32 off = 0; off < n * 4 + 32; off += 32) {
    __asm__ volatile("icbi 0, %0" : : "r"(dst_addr + off) : "memory");
  }
  __asm__ volatile("isync" : : : "memory");
}

void handle_ext_irq(void) {
  u32 cause = PI_INTSR;
  pi_cause_seen |= cause;
  if (cause & PI_IRQ_VI) {
    // Clear VI DI0 status bit 31 while keeping enable bit 28 and line/hct.
    VI_DI0 = VI_DI0 & ~(1u << 31);
    vi_count++;
  }
  if (cause & PI_IRQ_DI) {
    u32 sr = DI_SR;
    if (sr & 0x10u) {
      // Ack TCINT (bit 4 w1c) while preserving mask bits.
      DI_SR = (sr & 0x2au) | 0x10u;
      di_irq_count++;
      di_done = 1;
    }
  }
}

void handle_dec_irq(void) {
  dec_count++;
  u32 next = (dec_count < 8u) ? 20000u : 0x7fffffffu;
  __asm__ volatile("mtdec %0" : : "r"(next));
}

static u32 read_be32(const volatile u8 *p) {
  return ((u32)p[0] << 24) | ((u32)p[1] << 16) | ((u32)p[2] << 8) | (u32)p[3];
}

static void show_color(u32 yuv) {
  const int words = FB_WIDTH / 2;
  for (int y = 0; y < FB_HEIGHT; y++) {
    for (int x = 0; x < words; x++) {
      FB[y * words + x] = yuv;
    }
  }
  for (u32 a = 0; a < FB_WIDTH * FB_HEIGHT * 2; a += 32) {
    __asm__ volatile("dcbst 0, %0" : : "r"((u32)FB + a) : "memory");
  }
  __asm__ volatile("sync" : : : "memory");
  VI_TFBL = VI_FB_SHIFTED | (FB_PHYSICAL >> 5);
  VI_BFBL = VI_FB_SHIFTED | ((FB_PHYSICAL + FB_WIDTH * 2) >> 5);
}

int main(void) {
  // Install external (0x500) and decrementer (0x900) exception vectors.
  install_vector(0x80000500u, vec_ext_start, vec_ext_end);
  install_vector(0x80000900u, vec_dec_start, vec_dec_end);

  // Enable VI DI0 at scanline 100, HCT 1 (bit 28 = enable).
  VI_DI0 = (1u << 28) | (100u << 16) | 1u;

  // Enable PI masks for VI and DI.
  PI_INTMR = PI_IRQ_VI | PI_IRQ_DI;

  // Arm decrementer and enable MSR[EE].
  u32 dec_init = 20000u;
  __asm__ volatile("mtdec %0" : : "r"(dec_init));
  u32 msr;
  __asm__ volatile("mfmsr %0" : "=r"(msr));
  msr |= 0x8000u;
  __asm__ volatile("mtmsr %0; isync" : : "r"(msr) : "memory");

  // Start DI DMA read of 0x800 bytes from disc offset 0x2460 (DOL start),
  // spanning the 2048-byte sector boundary at 0x2800.
  DI_SR = 0x54u | 0x08u; // clear status flags, enable TCINT mask (bit 3)
  DI_CMDBUF0 = 0xa8000000u;
  DI_CMDBUF1 = 0x2460u >> 2;
  DI_CMDBUF2 = 0x800u;
  DI_MAR = DI_BUF_PHYS;
  DI_LENGTH = 0x800u;
  DI_CR = 3u; // DMA | TSTART

  // Wait for VI, decrementer, and DI transfer completion interrupts.
  while (vi_count < 4u || dec_count < 4u || !di_done) {
  }

  // Verify the DOL's text0 section read from disc matches RAM.
  u32 text0_off = read_be32(DI_BUF + 0x00);
  u32 text0_addr = read_be32(DI_BUF + 0x48);
  u32 text0_size = read_be32(DI_BUF + 0x90);
  u32 cmp_len = 0x800u - text0_off;
  if (text0_size < cmp_len) cmp_len = text0_size;

  u32 match = (text0_off == 0x100u && text0_addr == 0x80003100u &&
               cmp_len >= 0x200u && di_irq_count >= 1u)
                  ? 1u
                  : 0u;
  u32 checksum = 0;
  if (match) {
    const volatile u8 *ram_code = (const volatile u8 *)text0_addr;
    for (u32 i = 0; i < cmp_len; i++) {
      u8 b = DI_BUF[text0_off + i];
      checksum = (checksum * 33u) ^ b;
      if (b != ram_code[i]) {
        match = 0u;
        break;
      }
    }
  }

  RESULT[0] = 0x49525131u; // 'IRQ1'
  RESULT[1] = vi_count;
  RESULT[2] = dec_count;
  RESULT[3] = match;
  RESULT[4] = pi_cause_seen;
  RESULT[5] = checksum;
  __asm__ volatile("dcbst 0, %0; sync" : : "r"(0x80001000u) : "memory");

  int ok = (vi_count >= 4u) && (dec_count >= 4u) && (match == 1u) &&
           ((pi_cause_seen & (PI_IRQ_VI | PI_IRQ_DI)) ==
            (PI_IRQ_VI | PI_IRQ_DI));
  show_color(ok ? YUV(145, 54, 34) : YUV(81, 90, 240));

  for (;;) {
    RESULT[1] = vi_count;
    RESULT[2] = dec_count;
  }
}
