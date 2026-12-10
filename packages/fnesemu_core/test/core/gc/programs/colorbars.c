// Draws eight vertical color bars into a 640x480 external framebuffer and
// shows it with the video interface, then loops forever.

typedef unsigned int u32;

#define FB_WIDTH 640
#define FB_HEIGHT 480
// The framebuffer in cached memory and its physical address.
#define FB ((volatile u32 *)0x80300000)
#define FB_PHYSICAL 0x00300000u
// VI registers of the top and bottom field framebuffer addresses.
#define VI_TFBL (*(volatile u32 *)0xcc00201c)
#define VI_BFBL (*(volatile u32 *)0xcc002024)
// The bit of TFBL/BFBL that tells the address is shifted right by 5.
#define VI_FB_SHIFTED (1u << 28)

// 100% color bars in BT.601 YCbCr: white, yellow, cyan, green, magenta,
// red, blue, black. Each word holds two pixels: Y0 U Y1 V.
#define YUV(y, u, v) (((u32)(y) << 24) | ((u32)(u) << 16) | ((u32)(y) << 8) | (u32)(v))
static const u32 bars[8] = {
    YUV(235, 128, 128), YUV(210, 16, 146), YUV(170, 166, 16), YUV(145, 54, 34),
    YUV(106, 202, 222), YUV(81, 90, 240),  YUV(41, 240, 110), YUV(16, 128, 128),
};

int main(void) {
  const int words = FB_WIDTH / 2;
  for (int y = 0; y < FB_HEIGHT; y++) {
    for (int x = 0; x < words; x++) {
      FB[y * words + x] = bars[x / (words / 8)];
    }
  }
  // write the framebuffer back from the data cache
  for (u32 a = 0; a < FB_WIDTH * FB_HEIGHT * 2; a += 32) {
    __asm__ volatile("dcbst 0, %0" : : "r"((u32)FB + a) : "memory");
  }
  __asm__ volatile("sync" : : : "memory");

  // the bottom field starts one line below the top field
  VI_TFBL = VI_FB_SHIFTED | (FB_PHYSICAL >> 5);
  VI_BFBL = VI_FB_SHIFTED | ((FB_PHYSICAL + FB_WIDTH * 2) >> 5);
  for (;;) {
  }
}
