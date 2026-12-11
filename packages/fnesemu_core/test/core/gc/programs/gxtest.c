// Independent GX test program written from YAGCD (chap5, chap8, chap17).
//
// Renders three scenes into three horizontal bands of a 640x480 EFB, copies
// the EFB to the XFB, waits for PE finish/token, and displays the XFB via VI:
//
//   Band 0 (y =   0..159): Scene 1 - Single solid red vertex-colored triangle.
//     v0 = (320,  20, -0.5), v1 = (480, 140, -0.5), v2 = (160, 140, -0.5)
//     Color = RGBA(255, 0, 0, 255).
//
//   Band 1 (y = 160..319): Scene 2 - Z-buffer test (LEQUAL, near drawn first).
//     Near green triangle (z = -0.25, drawn first):
//       v0 = (260, 180, -0.25), v1 = (380, 300, -0.25), v2 = (140, 300, -0.25)
//       Color = RGBA(0, 255, 0, 255).
//     Far blue triangle (z = -0.75, drawn second):
//       v0 = (380, 180, -0.75), v1 = (500, 300, -0.75), v2 = (260, 300, -0.75)
//       Color = RGBA(0, 0, 255, 255).
//     In the overlap region (e.g. (320, 280)), near green must remain visible.
//
//   Band 2 (y = 320..479): Scene 3 - 16x16 RGB565 4x4-tiled checker texture.
//     Quad (240, 336) .. (400, 464) at z = -0.5, UV = (0,0)..(1,1).
//     4x4-texel checker cells: even = Yellow RGB565(31,63,0) = 0xFFE0,
//     odd = Cyan RGB565(0,63,31) = 0x07FF.
//
// Background clear color is black RGBA(0, 0, 0, 255), clear Z = 0x00FFFFFF.

typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;
typedef float f32;

#define FB_WIDTH 640
#define FB_HEIGHT 480
#define FB_PHYSICAL 0x00300000u
#define TEX_ADDR ((volatile u16 *)0x80280000)
#define TEX_PHYSICAL 0x00280000u

#define WG_U8  (*(volatile u8 *)0xcc008000)
#define WG_U16 (*(volatile u16 *)0xcc008000)
#define WG_U32 (*(volatile u32 *)0xcc008000)
#define WG_F32 (*(volatile f32 *)0xcc008000)

#define PE_SR    (*(volatile u16 *)0xcc00100a)
#define PE_TOKEN (*(volatile u16 *)0xcc00100e)

#define VI_TFBL (*(volatile u32 *)0xcc00201c)
#define VI_BFBL (*(volatile u32 *)0xcc002024)
#define VI_FB_SHIFTED (1u << 28)

// GX FIFO command opcodes (YAGCD chap8)
#define GX_NOP          0x00u
#define GX_LOAD_CP_REG  0x08u
#define GX_LOAD_XF_REG  0x10u
#define GX_LOAD_BP_REG  0x61u
#define GX_DRAW_QUADS   0x80u
#define GX_DRAW_TRIS    0x90u

static void gx_cp(u8 reg, u32 val) {
  WG_U8 = GX_LOAD_CP_REG;
  WG_U8 = reg;
  WG_U32 = val;
}

static void gx_bp(u8 reg, u32 val24) {
  WG_U8 = GX_LOAD_BP_REG;
  WG_U32 = ((u32)reg << 24) | (val24 & 0x00ffffffu);
}

static void gx_xf1(u16 reg, u32 val) {
  WG_U8 = GX_LOAD_XF_REG;
  WG_U16 = 0; // count - 1
  WG_U16 = reg;
  WG_U32 = val;
}

static void gx_xf_f32(u16 reg, const f32 *vals, u16 count) {
  WG_U8 = GX_LOAD_XF_REG;
  WG_U16 = (u16)(count - 1);
  WG_U16 = reg;
  for (u16 i = 0; i < count; i++) {
    WG_F32 = vals[i];
  }
}

static void gx_flush_wg(void) {
  // Pad with 32 NOP bytes to flush the 32-byte write-gather pipe burst.
  for (int i = 0; i < 8; i++) {
    WG_U32 = 0;
  }
  __asm__ volatile("sync" : : : "memory");
}

static void gx_vtx_pos_col(f32 x, f32 y, f32 z, u32 rgba) {
  WG_F32 = x;
  WG_F32 = y;
  WG_F32 = z;
  WG_U32 = rgba;
}

static void gx_vtx_pos_col_uv(f32 x, f32 y, f32 z, u32 rgba, f32 s, f32 t) {
  WG_F32 = x;
  WG_F32 = y;
  WG_F32 = z;
  WG_U32 = rgba;
  WG_F32 = s;
  WG_F32 = t;
}

// Builds a 16x16 RGB565 checker texture in GX 4x4 tile order (YAGCD chap17).
// Even 4x4 tiles are Yellow (0xFFE0), odd 4x4 tiles are Cyan (0x07FF).
static void build_checker_texture(void) {
  for (int ty = 0; ty < 16; ty++) {
    for (int tx = 0; tx < 16; tx++) {
      int tile_x = tx >> 2;
      int tile_y = ty >> 2;
      int in_x = tx & 3;
      int in_y = ty & 3;
      int idx = (tile_y * 4 + tile_x) * 16 + (in_y * 4 + in_x);
      u16 color = ((tile_x ^ tile_y) & 1) ? 0x07ffu : 0xffe0u;
      TEX_ADDR[idx] = color;
    }
  }
  for (u32 off = 0; off < 16u * 16u * 2u; off += 32) {
    __asm__ volatile("dcbst 0, %0" : : "r"((u32)TEX_ADDR + off) : "memory");
  }
  __asm__ volatile("sync" : : : "memory");
}

static void init_gx_common(void) {
  // Position matrix 0 = 3x4 identity (XF 0x0000..0x000b).
  static const f32 ident[12] = {
      1.0f, 0.0f, 0.0f, 0.0f,
      0.0f, 1.0f, 0.0f, 0.0f,
      0.0f, 0.0f, 1.0f, 0.0f,
  };
  gx_xf_f32(0x0000, ident, 12);

  // Matrix index registers.
  gx_cp(0x30, 0);
  gx_cp(0x40, 0);
  gx_xf1(0x1018, 0);
  gx_xf1(0x1019, 0);

  // Viewport: 640x480, z in [0, 1] (YAGCD chap5 XF 0x101a..0x101f).
  static const f32 viewport[6] = {
      320.0f, -240.0f, 16777215.0f,
      662.0f,  582.0f, 16777215.0f,
  };
  gx_xf_f32(0x101a, viewport, 6);

  // Orthographic projection mapping (0..640, 0..480) to screen pixels,
  // z in [-1.0, 0.0] mapped to depth [1.0, 0.0] (near = 0, far = 1).
  static const f32 ortho[6] = {
      2.0f / 640.0f, -1.0f,
      -2.0f / 480.0f, 1.0f,
      -1.0f, -1.0f,
  };
  gx_xf_f32(0x1020, ortho, 6);
  gx_xf1(0x1026, 1); // orthographic

  // Lighting / color channel 0: pass vertex color directly (YAGCD 5.11.4).
  gx_xf1(0x1009, 1); // NUMCOLORS = 1
  gx_xf1(0x100e, 1); // COLOR0CNTRL: matSrc = vertex, lighting off
  gx_xf1(0x1010, 1); // ALPHA0CNTRL: matSrc = vertex, lighting off
  gx_xf1(0x1012, 0); // DualTexTrans: disable dual texture transform

  // VAT 0: POS=XYZ f32, CLR0=RGBA8, TEX0=ST f32.
  u32 vat_a = 1u | (4u << 1) | (1u << 13) | (5u << 14) |
              (1u << 21) | (4u << 22) | (1u << 30);
  gx_cp(0x70, vat_a);
  gx_cp(0x80, 0x80000000u);
  gx_cp(0x90, 0);

  // Scissor: 640x480 with hardware 342 offset (YAGCD chap5 BP 0x20, 0x21, 0x59).
  gx_bp(0x20, 342u | (342u << 12));
  gx_bp(0x21, (479u + 342u) | ((639u + 342u) << 12));
  gx_bp(0x59, (342u >> 1) | ((342u >> 1) << 10));

  // Pixel engine: RGB8_Z24, color+alpha update enabled, blend off.
  gx_bp(0x43, 0);           // PE_CONTROL: RGB8_Z24
  gx_bp(0x41, 0x000018u);   // PE_CMODE0: colorUpdate | alphaUpdate
  gx_bp(0x42, 0);           // PE_CMODE1

  // Clear EFB once before drawing by executing a clear copy to FB_PHYSICAL.
  gx_bp(0x49, 0);                           // EFB src TL = (0, 0)
  gx_bp(0x4a, 639u | (479u << 10));         // EFB src WH-1 = (639, 479)
  gx_bp(0x4b, FB_PHYSICAL >> 5);            // XFB target
  gx_bp(0x4d, 640u >> 4);                   // XFB stride (40 * 32 bytes)
  gx_bp(0x4e, 0x000100u);                   // Y scale = 1.0
  gx_bp(0x4f, 0x00ff00u);                   // clear AR: A=255, R=0
  gx_bp(0x50, 0x000000u);                   // clear GB: G=0, B=0
  gx_bp(0x51, 0x00ffffffu);                 // clear Z = max
  gx_bp(0x52, 0x004800u);                   // copyToXfb | clear
}

int main(void) {
  // Set WPAR (SPR 921) to the GX write-gather pipe address 0xCC008000.
  u32 wpar = 0xcc008000u;
  __asm__ volatile("mtspr 921, %0; isync" : : "r"(wpar));

  build_checker_texture();
  init_gx_common();

  // --- Scene 1 & Scene 2: vertex-colored triangles (no textures) ---
  gx_cp(0x50, (1u << 9) | (1u << 13)); // VCD_LO: POS direct, CLR0 direct
  gx_cp(0x60, 0);                      // VCD_HI: none
  gx_xf1(0x103f, 0);                   // NUMTEX = 0
  gx_bp(0x00, (1u << 4));              // GENMODE: 0 tex, 1 col, 1 TEV, cull none
  gx_bp(0x28, 0x00003fu);              // RAS1_TREF0: texMap=7, texCoord=7, chan0
  gx_bp(0xc0, 0x08fffau);              // TEV0 color: D=RASC, clamp=1
  gx_bp(0xc1, 0x08ffd0u);              // TEV0 alpha: D=RASA, clamp=1

  // Scene 1 (Band 0, y=0..159): single red triangle, Z test disabled.
  gx_bp(0x40, 0x000000u); // PE_ZMODE: disabled
  WG_U8 = GX_DRAW_TRIS;
  WG_U16 = 3;
  gx_vtx_pos_col(320.0f,  20.0f, -0.5f, 0xff0000ffu);
  gx_vtx_pos_col(480.0f, 140.0f, -0.5f, 0xff0000ffu);
  gx_vtx_pos_col(160.0f, 140.0f, -0.5f, 0xff0000ffu);

  // Scene 2 (Band 1, y=160..319): Z test enabled (LEQUAL, update=1).
  // Near green (z=-0.25) drawn first; far blue (z=-0.75) drawn second.
  gx_bp(0x40, 0x000017u); // PE_ZMODE: enable=1, func=LEQUAL(3), update=1
  WG_U8 = GX_DRAW_TRIS;
  WG_U16 = 6;
  // Near green triangle
  gx_vtx_pos_col(260.0f, 180.0f, -0.25f, 0x00ff00ffu);
  gx_vtx_pos_col(380.0f, 300.0f, -0.25f, 0x00ff00ffu);
  gx_vtx_pos_col(140.0f, 300.0f, -0.25f, 0x00ff00ffu);
  // Far blue triangle
  gx_vtx_pos_col(380.0f, 180.0f, -0.75f, 0x0000ffffu);
  gx_vtx_pos_col(500.0f, 300.0f, -0.75f, 0x0000ffffu);
  gx_vtx_pos_col(260.0f, 300.0f, -0.75f, 0x0000ffffu);

  // --- Scene 3 (Band 2, y=320..479): 16x16 RGB565 checker quad ---
  gx_cp(0x50, (1u << 9) | (1u << 13)); // VCD_LO: POS direct, CLR0 direct
  gx_cp(0x60, 1u);                     // VCD_HI: TEX0 direct
  gx_xf1(0x103f, 1);                   // NUMTEX = 1
  gx_xf1(0x1040, 0x00000280u);         // TEX0: regular 2D from TEX0_INROW (5)
  gx_xf1(0x1050, 0);                   // DUALTEX0 = disabled
  gx_bp(0x00, 1u | (1u << 4));         // GENMODE: 1 tex, 1 col, 1 TEV, cull none
  gx_bp(0x28, 0x000040u);              // RAS1_TREF0: texMap=0, texCoord=0, en=1
  gx_bp(0xc0, 0x08fff8u);              // TEV0 color: D=TEXC, clamp=1
  gx_bp(0xc1, 0x08ffd0u);              // TEV0 alpha: D=RASA, clamp=1
  gx_bp(0x30, 15u);                    // SU_SSIZE0: width - 1 = 15
  gx_bp(0x31, 15u);                    // SU_TSIZE0: height - 1 = 15
  gx_bp(0x80, 0x000000u);              // TX_SETMODE0_I0: clamp, nearest
  gx_bp(0x84, 0x000000u);              // TX_SETMODE1_I0
  gx_bp(0x88, 15u | (15u << 10) | (4u << 20)); // TX_SETIMAGE0_I0: 16x16 RGB565
  gx_bp(0x94, TEX_PHYSICAL >> 5);              // TX_SETIMAGE3_I0: texture addr
  gx_bp(0x40, 0x000000u);              // PE_ZMODE: disabled

  WG_U8 = GX_DRAW_QUADS;
  WG_U16 = 4;
  gx_vtx_pos_col_uv(240.0f, 336.0f, -0.5f, 0xffffffffu, 0.0f, 0.0f);
  gx_vtx_pos_col_uv(400.0f, 336.0f, -0.5f, 0xffffffffu, 1.0f, 0.0f);
  gx_vtx_pos_col_uv(400.0f, 464.0f, -0.5f, 0xffffffffu, 1.0f, 1.0f);
  gx_vtx_pos_col_uv(240.0f, 464.0f, -0.5f, 0xffffffffu, 0.0f, 1.0f);

  // Copy EFB to XFB (without clearing EFB, or with clear for next frame).
  gx_bp(0x52, 0x004800u); // copyToXfb | clear

  // Emit Draw Done (BP 0x45) and Token (BP 0x48 = 0x1234), then flush WG pipe.
  gx_bp(0x45, 0x000002u);
  gx_bp(0x48, 0x001234u);
  gx_flush_wg();

  // Poll PE status (0xCC00100A: bit 3 = finish, bit 2 = token) until done.
  while ((PE_SR & 0x0cu) == 0 && PE_TOKEN != 0x1234u) {
  }
  PE_SR = 0x0cu; // ack finish and token

  // Point VI at the XFB (interlaced top/bottom fields).
  VI_TFBL = VI_FB_SHIFTED | (FB_PHYSICAL >> 5);
  VI_BFBL = VI_FB_SHIFTED | ((FB_PHYSICAL + FB_WIDTH * 2) >> 5);

  for (;;) {
  }
}
