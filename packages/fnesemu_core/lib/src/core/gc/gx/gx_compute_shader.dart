// The WGSL program of gx_compute.dart: the pixel pipeline of GcRaster, the
// TEV of GxTevUnit, the texel decode of GxSampler and the pixel engine and
// copies of GcEfb, on an EFB and a guest RAM image in storage buffers. Edit
// it here; there is no other copy. The record layouts match gx_compute.dart.

const gxComputeShader = r'''
// The EFB buffer holds 640x528 colors (RGBA, R in the low byte) followed by
// the 24-bit depths. The memory buffer holds the guest RAM image (bytes in
// memory order, four to a word, the first in the low byte) followed by the
// 512 KiB TLUT bank.
//
// The raster entry point processes host-binned triangles in submission
// order within 16x16 tiles, one thread per pixel. The copy entry points
// write one destination word per thread; the clear entry point one pixel
// per thread.

const EFB_W = 640u;
const EFB_H = 528u;
const EFB_N = 337920u;
const RAM_BYTES = 0x1800000u;
const TLUT_AT = 0x1800000u;

// state record words
const S_STAGES = 0u;
const S_ALPHAFUNC = 1u;
const S_ZMODE = 2u;
const S_CMODE0 = 3u;
const S_CMODE1 = 4u;
const S_CONTROL = 5u;
const S_COLORS = 6u;
const S_TEXCOORDS = 7u;
const S_ZENV0 = 8u;
const S_ZENV1 = 9u;
const S_SWAP = 10u;
const S_REGS = 26u;
const S_KONST = 42u;
const S_TEX = 58u;
const TEX_WORDS = 13u;
const S_FOG = 162u;
const S_IND = 182u;
const S_STAGE = 211u;
const STAGE_WORDS = 26u;

// primitive record words
const P_STATE = 0u;
const P_FLAGS = 1u;
const P_LT = 2u;
const P_RB = 3u;
const P_EDGE = 4u;
const P_Z = 16u;
const P_IW = 22u;
const P_LOD = 25u;
const P_ATTR = 33u;

struct Params {
  a: vec4u,
  b: vec4u,
  c: vec4u,
  d: vec4u,
}

@group(0) @binding(0) var<storage, read_write> efb: array<u32>;
@group(0) @binding(1) var<storage, read_write> mem: array<u32>;
@group(0) @binding(2) var<storage, read> prims: array<u32>;
@group(0) @binding(3) var<storage, read> data: array<u32>;
@group(0) @binding(4) var<uniform> P: Params;

// ---- memory ----

fn mem8(a: u32) -> u32 {
  if (a >= RAM_BYTES) { return 0u; }
  return (mem[a >> 2u] >> ((a & 3u) * 8u)) & 0xffu;
}

fn mem16(a: u32) -> u32 {
  if (a + 1u >= RAM_BYTES) { return 0u; }
  return (mem8(a) << 8u) | mem8(a + 1u);
}

// the big-endian entry at the even offset [o] of the TLUT bank
fn tlut16(o: u32) -> u32 {
  let a = TLUT_AT + o;
  let w = mem[a >> 2u];
  let s = (a & 3u) * 8u;
  return (((w >> s) & 0xffu) << 8u) | ((w >> (s + 8u)) & 0xffu);
}

fn si(v: u32) -> i32 {
  return bitcast<i32>(v);
}

// ---- texels (GxSampler) ----

fn rgb565(c: u32) -> vec4u {
  let r5 = (c >> 11u) & 0x1fu;
  let g6 = (c >> 5u) & 0x3fu;
  let b5 = c & 0x1fu;
  return vec4u((r5 << 3u) | (r5 >> 2u), (g6 << 2u) | (g6 >> 4u),
      (b5 << 3u) | (b5 >> 2u), 255u);
}

fn rgb5a3(c: u32) -> vec4u {
  if ((c & 0x8000u) != 0u) {
    let r5 = (c >> 10u) & 0x1fu;
    let g5 = (c >> 5u) & 0x1fu;
    let b5 = c & 0x1fu;
    return vec4u((r5 << 3u) | (r5 >> 2u), (g5 << 3u) | (g5 >> 2u),
        (b5 << 3u) | (b5 >> 2u), 255u);
  }
  let a3 = (c >> 12u) & 7u;
  return vec4u(((c >> 8u) & 15u) * 17u, ((c >> 4u) & 15u) * 17u,
      (c & 15u) * 17u, (a3 << 5u) | (a3 << 2u) | (a3 >> 1u));
}

fn palette(index: u32, base: u32, format: u32) -> vec4u {
  let o = (base + index * 2u) & 0x7fffeu;
  let e = tlut16(o);
  switch (format) {
    case 0u: {
      let i = e & 0xffu;
      return vec4u(i, i, i, e >> 8u);
    }
    case 1u: { return rgb565(e); }
    default: { return rgb5a3(e); }
  }
}

fn cmpr(base: u32, width: u32, u: u32, v: u32) -> vec4u {
  let tile = base + ((v >> 3u) * ((width + 7u) >> 3u) + (u >> 3u)) * 32u;
  let block = tile + (((v & 4u) >> 1u) | ((u & 4u) >> 2u)) * 8u;
  let c0 = mem16(block);
  let c1 = mem16(block + 2u);
  let sel = (mem8(block + 4u + (v & 3u)) >> (6u - 2u * (u & 3u))) & 3u;
  if (sel == 0u) { return rgb565(c0); }
  if (sel == 1u) { return rgb565(c1); }
  let p = rgb565(c0);
  let q = rgb565(c1);
  if (c0 > c1) {
    if (sel == 2u) {
      return vec4u((2u * p.xyz + q.xyz) / 3u, 255u);
    }
    return vec4u((p.xyz + 2u * q.xyz) / 3u, 255u);
  }
  if (sel == 2u) {
    return vec4u((p.xyz + q.xyz) >> vec3u(1u), 255u);
  }
  return vec4u((p.xyz + 2u * q.xyz) / 3u, 0u);
}

fn texel(format: u32, base: u32, width: u32, u: u32, v: u32, tlut_base: u32,
    tlut_format: u32) -> vec4u {
  switch (format) {
    case 0u: {
      let tile = base + ((v >> 3u) * ((width + 7u) >> 3u) + (u >> 3u)) * 32u;
      let byte = mem8(tile + ((((v & 7u) << 3u) | (u & 7u)) >> 1u));
      let i = select(byte & 15u, byte >> 4u, (u & 1u) == 0u) * 17u;
      return vec4u(i, i, i, i);
    }
    case 1u: {
      let tile = base + ((v >> 2u) * ((width + 7u) >> 3u) + (u >> 3u)) * 32u;
      let i = mem8(tile + (((v & 3u) << 3u) | (u & 7u)));
      return vec4u(i, i, i, i);
    }
    case 2u: {
      let tile = base + ((v >> 2u) * ((width + 7u) >> 3u) + (u >> 3u)) * 32u;
      let byte = mem8(tile + (((v & 3u) << 3u) | (u & 7u)));
      let i = (byte & 15u) * 17u;
      return vec4u(i, i, i, (byte >> 4u) * 17u);
    }
    case 3u: {
      let tile = base + ((v >> 2u) * ((width + 3u) >> 2u) + (u >> 2u)) * 32u;
      let o = tile + (((v & 3u) << 2u) | (u & 3u)) * 2u;
      let i = mem8(o + 1u);
      return vec4u(i, i, i, mem8(o));
    }
    case 4u: {
      let tile = base + ((v >> 2u) * ((width + 3u) >> 2u) + (u >> 2u)) * 32u;
      return rgb565(mem16(tile + (((v & 3u) << 2u) | (u & 3u)) * 2u));
    }
    case 5u: {
      let tile = base + ((v >> 2u) * ((width + 3u) >> 2u) + (u >> 2u)) * 32u;
      return rgb5a3(mem16(tile + (((v & 3u) << 2u) | (u & 3u)) * 2u));
    }
    case 6u: {
      let tile = base + ((v >> 2u) * ((width + 3u) >> 2u) + (u >> 2u)) * 64u;
      let o = tile + (((v & 3u) << 2u) | (u & 3u)) * 2u;
      return vec4u(mem8(o + 1u), mem8(o + 32u), mem8(o + 33u), mem8(o));
    }
    case 8u: {
      let tile = base + ((v >> 3u) * ((width + 7u) >> 3u) + (u >> 3u)) * 32u;
      let byte = mem8(tile + ((((v & 7u) << 3u) | (u & 7u)) >> 1u));
      return palette(select(byte & 15u, byte >> 4u, (u & 1u) == 0u),
          tlut_base, tlut_format);
    }
    case 9u: {
      let tile = base + ((v >> 2u) * ((width + 7u) >> 3u) + (u >> 3u)) * 32u;
      return palette(mem8(tile + (((v & 3u) << 3u) | (u & 7u))), tlut_base,
          tlut_format);
    }
    case 10u: {
      let tile = base + ((v >> 2u) * ((width + 3u) >> 2u) + (u >> 2u)) * 32u;
      return palette(
          mem16(tile + (((v & 3u) << 2u) | (u & 3u)) * 2u) & 0x3fffu,
          tlut_base, tlut_format);
    }
    case 14u: { return cmpr(base, width, u, v); }
    default: { return vec4u(0u); }
  }
}

fn emod(u: i32, n: i32) -> i32 {
  let r = u % n;
  return select(r, r + n, r < 0);
}

fn wrap(u: i32, size: i32, mode: u32) -> i32 {
  switch (mode) {
    case 1u: { return emod(u, size); }
    case 2u: {
      let m = emod(u, 2 * size);
      return select(m, 2 * size - 1 - m, m >= size);
    }
    default: { return clamp(u, 0, size - 1); }
  }
}

fn level_bytes(format: u32, w: u32, h: u32) -> u32 {
  var tw = 4u;
  var th = 4u;
  var bytes = 32u;
  switch (format) {
    case 0u, 8u, 14u: { tw = 8u; th = 8u; }
    case 1u, 2u, 9u: { tw = 8u; }
    case 3u, 4u, 5u, 10u: {}
    case 6u: { bytes = 64u; }
    default: { return 0u; }
  }
  return ((w + tw - 1u) / tw) * ((h + th - 1u) / th) * bytes;
}

// the coordinate [v] in texels in 1/128 with the texel centers at 0
// the normalized coordinate [s] in 1/128 texels of [size] texels
// (GxSampler.coordinate)
fn coordinate(s: f32, size: u32) -> i32 {
  let f = s * f32(size) * 128.0;
  if (f > -1073741824.0 && f < 1073741824.0) { return i32(floor(f)); }
  return 0;
}

// samples mip level [level] of the texture of descriptor [d] at (s, t) in
// 1/128 texels of level 0
fn sample_level(d: u32, level: u32, s: i32, t: i32, linear: bool) -> vec4u {
  let w0 = data[d + 1u];
  let h0 = data[d + 2u];
  let format = data[d];
  let lv = min(level, firstLeadingBit(max(w0, h0)));
  var base = data[d + 3u];
  var w = w0;
  var h = h0;
  for (var k = 0u; k < lv; k++) {
    base += level_bytes(format, w, h);
    w = max(w >> 1u, 1u);
    h = max(h >> 1u, 1u);
  }
  let ws = data[d + 4u];
  let wt = data[d + 5u];
  let tb = data[d + 6u];
  let tf = data[d + 7u];
  let fs = s >> lv;
  let ft = t >> lv;
  let wi = i32(w);
  let hi = i32(h);
  if (!linear) {
    let u = wrap(fs >> 7u, wi, ws);
    let v = wrap(ft >> 7u, hi, wt);
    return texel(format, base, w, u32(u), u32(v), tb, tf);
  }
  let x = fs - 64;
  let y = ft - 64;
  let fx = u32(x & 127);
  let fy = u32(y & 127);
  let u0 = u32(wrap(x >> 7u, wi, ws));
  let u1 = u32(wrap((x >> 7u) + 1, wi, ws));
  let v0 = u32(wrap(y >> 7u, hi, wt));
  let v1 = u32(wrap((y >> 7u) + 1, hi, wt));
  let c = texel(format, base, w, u0, v0, tb, tf) * ((128u - fx) * (128u - fy)) +
      texel(format, base, w, u1, v0, tb, tf) * (fx * (128u - fy)) +
      texel(format, base, w, u0, v1, tb, tf) * ((128u - fx) * fy) +
      texel(format, base, w, u1, v1, tb, tf) * (fx * fy);
  return (c + vec4u(8192u)) >> vec4u(14u);
}

// samples texture map [map] with the LOD value [lod] (GxLodValue)
fn sample(st: u32, map: u32, s: i32, t: i32, lod: u32) -> vec4u {
  let d = st + S_TEX + map * TEX_WORDS;
  let filt = data[d + 8u];
  var linear = false;
  var mip = 0u;
  if ((lod & 0x8000u) != 0u) {
    linear = (filt & 1u) != 0u;
  } else {
    linear = (filt & 8u) != 0u;
    mip = (filt >> 1u) & 3u;
  }
  let l = lod & 0x7fffu;
  switch (mip) {
    case 1u: { return sample_level(d, (l + 16u) >> 5u, s, t, linear); }
    case 2u: {
      let c0 = sample_level(d, l >> 5u, s, t, linear);
      let f = l & 31u;
      if (f == 0u) { return c0; }
      let c1 = sample_level(d, (l >> 5u) + 1u, s, t, linear);
      return (c0 * (32u - f) + c1 * f + vec4u(16u)) >> vec4u(5u);
    }
    default: { return sample_level(d, 0u, s, t, linear); }
  }
}

// ---- the TEV (GxTevUnit) ----

// the registers PREV, REG0, REG1 and REG2, (r, g, b, a) each
var<private> reg0: vec4i;
var<private> reg1: vec4i;
var<private> reg2: vec4i;
var<private> reg3: vec4i;
var<private> tx: vec4i;
var<private> rs: vec4i;
var<private> kc: vec4i;
var<private> ka: i32;
var<private> ras0: vec4i;
var<private> ras1: vec4i;
// the texture coordinates 0-3 and 4-7, s and t
var<private> tex_s0: vec4f;
var<private> tex_s1: vec4f;
var<private> tex_t0: vec4f;
var<private> tex_t1: vec4f;
var<private> cur_prim: u32;
var<private> z_texel: u32;
// the indirect lookups (S, T, U), the coordinate of the stage before and
// the bump alpha (GxTevUnit)
var<private> ind_s: vec4i;
var<private> ind_t: vec4i;
var<private> ind_u: vec4i;
var<private> prev_x: i32;
var<private> prev_y: i32;
var<private> bump: i32;

// Writes to the private vectors above take a constant component in a
// switch: FXC (D3D12) cannot write private data at a variable index and
// unrolls the loop around such a write, which fails for the large loops
// here. Reads at a variable index are allowed.

fn set_reg(i: u32, v: i32) {
  switch (i) {
    case 0u: { reg0.x = v; }
    case 1u: { reg0.y = v; }
    case 2u: { reg0.z = v; }
    case 3u: { reg0.w = v; }
    case 4u: { reg1.x = v; }
    case 5u: { reg1.y = v; }
    case 6u: { reg1.z = v; }
    case 7u: { reg1.w = v; }
    case 8u: { reg2.x = v; }
    case 9u: { reg2.y = v; }
    case 10u: { reg2.z = v; }
    case 11u: { reg2.w = v; }
    case 12u: { reg3.x = v; }
    case 13u: { reg3.y = v; }
    case 14u: { reg3.z = v; }
    default: { reg3.w = v; }
  }
}

fn set_tex(k: u32, s: f32, t: f32) {
  switch (k) {
    case 0u: { tex_s0.x = s; tex_t0.x = t; }
    case 1u: { tex_s0.y = s; tex_t0.y = t; }
    case 2u: { tex_s0.z = s; tex_t0.z = t; }
    case 3u: { tex_s0.w = s; tex_t0.w = t; }
    case 4u: { tex_s1.x = s; tex_t1.x = t; }
    case 5u: { tex_s1.y = s; tex_t1.y = t; }
    case 6u: { tex_s1.z = s; tex_t1.z = t; }
    default: { tex_s1.w = s; tex_t1.w = t; }
  }
}

fn tex_s(k: u32) -> f32 {
  return select(tex_s1[k & 3u], tex_s0[k & 3u], k < 4u);
}

fn tex_t(k: u32) -> f32 {
  return select(tex_t1[k & 3u], tex_t0[k & 3u], k < 4u);
}

fn set_ras(k: u32, v: i32) {
  switch (k) {
    case 0u: { ras0.x = v; }
    case 1u: { ras0.y = v; }
    case 2u: { ras0.z = v; }
    case 3u: { ras0.w = v; }
    case 4u: { ras1.x = v; }
    case 5u: { ras1.y = v; }
    case 6u: { ras1.z = v; }
    default: { ras1.w = v; }
  }
}

fn set_ind(j: u32, c: vec4i) {
  switch (j) {
    case 0u: { ind_s.x = c.w; ind_t.x = c.z; ind_u.x = c.y; }
    case 1u: { ind_s.y = c.w; ind_t.y = c.z; ind_u.y = c.y; }
    case 2u: { ind_s.z = c.w; ind_t.z = c.z; ind_u.z = c.y; }
    default: { ind_s.w = c.w; ind_t.w = c.z; ind_u.w = c.y; }
  }
}

fn lookups(st: u32) {
  let n = data[st + S_IND + 28u];
  let coords = data[st + S_TEXCOORDS];
  for (var j = 0u; j < 4u && j < n; j++) {
    let iref = data[st + S_IND + 27u] >> (j * 6u);
    let map = iref & 7u;
    let coord = (iref >> 3u) & 7u;
    let ss = data[st + S_IND + 25u + (j >> 1u)] >> ((j & 1u) * 8u);
    let d = st + S_TEX + map * TEX_WORDS;
    var x = 0;
    var y = 0;
    if (coord < coords) {
      x = coordinate(tex_s(coord), data[d + 1u]) >> (ss & 15u);
      y = coordinate(tex_t(coord), data[d + 2u]) >> ((ss >> 4u) & 15u);
    }
    set_ind(j, vec4i(sample(st, map, x, y, 0x8000u)));
  }
}

fn s11(v: u32) -> i32 {
  return i32(v & 0x7ffu) - i32((v & 0x400u) << 1u);
}

fn wrap_indirect(v: i32, mode: u32) -> i32 {
  if (mode == 0u || mode == 7u) { return v; }
  if (mode == 6u) { return 0; }
  return v & (((256 << 7u) >> (mode - 1u)) - 1);
}

// the coordinate of stage [s] after IND_CMD (GxTevUnit._coordinates)
fn coordinates(st: u32, s: u32, coord: u32, map: u32) -> vec2i {
  let d = st + S_TEX + map * TEX_WORDS;
  var x = 0;
  var y = 0;
  if (coord < data[st + S_TEXCOORDS]) {
    x = coordinate(tex_s(coord), data[d + 1u]);
    y = coordinate(tex_t(coord), data[d + 2u]);
  }
  let cmd = data[st + S_IND + s];
  bump = 0;
  if (cmd != 0u) {
    let bt = cmd & 3u;
    let format = (cmd >> 2u) & 3u;
    let bias = (cmd >> 4u) & 7u;
    var cs = 0;
    var ct = 0;
    var cu = 0;
    if (bt < data[st + S_IND + 28u]) {
      cs = ind_s[bt];
      ct = ind_t[bt];
      cu = ind_u[bt];
    }
    var bits = 8u;
    switch (format) {
      case 1u: { bits = 5u; }
      case 2u: { bits = 4u; }
      case 3u: { bits = 3u; }
      default: {}
    }
    let low = (1 << bits) - 1;
    let high = select(0xff & ~low, 0xf8, format == 0u);
    switch ((cmd >> 7u) & 3u) {
      case 1u: { bump = cs & high; }
      case 2u: { bump = ct & high; }
      case 3u: { bump = cu & high; }
      default: {}
    }
    let add = select(1, -128, format == 0u);
    var vs = cs & low;
    var vt = ct & low;
    var vu = cu & low;
    if ((bias & 1u) != 0u) { vs += add; }
    if ((bias & 2u) != 0u) { vt += add; }
    if ((bias & 4u) != 0u) { vu += add; }
    let m = (cmd >> 9u) & 15u;
    var ox = 0;
    var oy = 0;
    if (m >= 1u && m <= 3u) {
      let at = st + S_IND + 16u + (m - 1u) * 3u;
      let ma = data[at];
      let mb = data[at + 1u];
      let mc = data[at + 2u];
      let scale = i32(((ma >> 22u) & 3u) | (((mb >> 22u) & 3u) << 2u) |
          (((mc >> 22u) & 1u) << 4u));
      ox = s11(ma) * vs + s11(mb) * vt + s11(mc) * vu;
      oy = s11(ma >> 11u) * vs + s11(mb >> 11u) * vt + s11(mc >> 11u) * vu;
      let sh = scale - 20;
      if (sh >= 0) {
        ox = ox << u32(sh);
        oy = oy << u32(sh);
      } else {
        ox = ox >> u32(0 - sh);
        oy = oy >> u32(0 - sh);
      }
    }
    x = wrap_indirect(x, (cmd >> 13u) & 7u) + ox;
    y = wrap_indirect(y, (cmd >> 16u) & 7u) + oy;
    if ((cmd & 0x100000u) != 0u) {
      x += prev_x;
      y += prev_y;
    }
  }
  prev_x = x;
  prev_y = y;
  return vec2i(x, y);
}

fn stage_lod(s: u32) -> u32 {
  return (prims[cur_prim + P_LOD + (s >> 1u)] >> ((s & 1u) * 16u)) & 0xffffu;
}

// the Z texture value of the texel [t] of the last stage (GxTevUnit.zTexel)
fn z_value(st: u32, t: vec4i) -> u32 {
  let c = vec4u(t);
  switch (data[st + S_ZENV1] & 3u) {
    case 0u: { return c.x; }
    case 1u: { return (c.w << 8u) | c.x; }
    case 2u: { return (c.x << 16u) | (c.y << 8u) | c.z; }
    default: { return 0u; }
  }
}

fn fraction(sel: u32) -> i32 {
  switch (sel) {
    case 0u: { return 255; }
    case 1u: { return 223; }
    case 2u: { return 191; }
    case 3u: { return 159; }
    case 4u: { return 128; }
    case 5u: { return 96; }
    case 6u: { return 64; }
    default: { return 32; }
  }
}

fn konst(st: u32, sel: u32) -> vec4i {
  if (sel < 8u) {
    let f = fraction(sel);
    return vec4i(f, f, f, 0);
  }
  if (sel < 12u) { return vec4i(0); }
  if (sel < 16u) {
    let n = st + S_KONST + (sel - 12u) * 4u;
    return vec4i(si(data[n]), si(data[n + 1u]), si(data[n + 2u]), 0);
  }
  let k = si(data[st + S_KONST + (sel & 3u) * 4u + ((sel - 16u) >> 2u)]);
  return vec4i(k, k, k, 0);
}

fn konst_alpha(st: u32, sel: u32) -> i32 {
  if (sel < 8u) { return fraction(sel); }
  if (sel < 16u) { return 0; }
  return si(data[st + S_KONST + (sel & 3u) * 4u + ((sel - 16u) >> 2u)]);
}

fn color_in(sel: u32, ch: u32) -> i32 {
  switch (sel) {
    case 0u: { return reg0[ch]; }
    case 1u: { return reg0.w; }
    case 2u: { return reg1[ch]; }
    case 3u: { return reg1.w; }
    case 4u: { return reg2[ch]; }
    case 5u: { return reg2.w; }
    case 6u: { return reg3[ch]; }
    case 7u: { return reg3.w; }
    case 8u: { return tx[ch]; }
    case 9u: { return tx[3]; }
    case 10u: { return rs[ch]; }
    case 11u: { return rs[3]; }
    case 12u: { return 255; }
    case 13u: { return 128; }
    case 14u: { return kc[ch]; }
    default: { return 0; }
  }
}

fn alpha_in(sel: u32) -> i32 {
  switch (sel) {
    case 0u: { return reg0.w; }
    case 1u: { return reg1.w; }
    case 2u: { return reg2.w; }
    case 3u: { return reg3.w; }
    case 4u: { return tx[3]; }
    case 5u: { return rs[3]; }
    case 6u: { return ka; }
    default: { return 0; }
  }
}

fn tev_clamp(v: i32, cl: u32) -> i32 {
  if (cl != 0u) { return clamp(v, 0, 255); }
  return clamp(v, -1024, 1023);
}

fn tev_lerp(a0: i32, b0: i32, c0: i32, d: i32, bias: u32, sub: u32,
    shift: u32, cl: u32) -> i32 {
  let a = a0 & 255;
  let b = b0 & 255;
  var c = c0 & 255;
  c += c >> 7u;
  let l = (a * (256 - c) + b * c) >> 8u;
  var v = select(d + l, d - l, sub != 0u);
  if (bias == 1u) {
    v += 128;
  } else if (bias == 2u) {
    v -= 128;
  }
  switch (shift) {
    case 1u: { v = v << 1u; }
    case 2u: { v = v << 2u; }
    case 3u: { v = v >> 1u; }
    default: {}
  }
  return tev_clamp(v, cl);
}

fn packed(v: vec3i, mode: u32) -> i32 {
  switch (mode >> 1u) {
    case 0u: { return v.x & 255; }
    case 1u: { return ((v.y & 255) << 8u) | (v.x & 255); }
    default: {
      return ((v.z & 255) << 16u) | ((v.y & 255) << 8u) | (v.x & 255);
    }
  }
}

fn tev_compare(mode: u32, a0: i32, b0: i32, c: i32, d: i32, cl: u32) -> i32 {
  let a = a0 & 255;
  let b = b0 & 255;
  let ok = select(a == b, a > b, mode == 6u);
  return tev_clamp(d + select(0, c & 255, ok), cl);
}

fn pick(sel: u32, c: vec4i) -> i32 {
  switch (sel) {
    case 0u: { return c.x; }
    case 1u: { return c.y; }
    case 2u: { return c.z; }
    default: { return c.w; }
  }
}

fn swapped(st: u32, table: u32, c: vec4i) -> vec4i {
  let sw = st + S_SWAP + table * 4u;
  return vec4i(pick(data[sw], c), pick(data[sw + 1u], c),
      pick(data[sw + 2u], c), pick(data[sw + 3u], c));
}

fn tev_run(st: u32) -> vec4i {
  for (var i = 0u; i < 16u; i++) {
    set_reg(i, si(data[st + S_REGS + i]));
  }
  var r = 0;
  var g = 0;
  var b = 0;
  var a = 0;
  let stages = data[st + S_STAGES];
  if (data[st + S_IND + 28u] != 0u) { lookups(st); }
  prev_x = 0;
  prev_y = 0;
  for (var s = 0u; s < stages; s++) {
    let o = st + S_STAGE + s * STAGE_WORDS;
    let xy = coordinates(st, s, data[o + 21u], data[o + 20u]);
    if (data[o + 22u] != 0u) {
      let t = vec4i(sample(st, data[o + 20u], xy.x, xy.y, stage_lod(s)));
      tx = swapped(st, data[o + 19u], t);
      if (s + 1u == stages) { z_texel = z_value(st, t); }
    } else {
      tx = vec4i(0);
      if (s + 1u == stages) { z_texel = 0u; }
    }
    let chan = data[o + 23u];
    if (chan == 2u) {
      rs = vec4i(0);
    } else if (chan >= 3u) {
      rs = vec4i(select(bump | (bump >> 5u), bump, chan == 3u));
    } else {
      rs = swapped(st, data[o + 18u], select(ras0, ras1, chan == 1u));
    }
    kc = konst(st, data[o + 24u]);
    ka = konst_alpha(st, data[o + 25u]);

    // color
    let sa = data[o];
    let sb = data[o + 1u];
    let sc = data[o + 2u];
    let sd = data[o + 3u];
    let bias = data[o + 4u];
    let sub = data[o + 5u];
    let cl = data[o + 6u];
    let shift = data[o + 7u];
    let ca = vec3i(color_in(sa, 0u), color_in(sa, 1u), color_in(sa, 2u));
    let cb = vec3i(color_in(sb, 0u), color_in(sb, 1u), color_in(sb, 2u));
    let cc = vec3i(color_in(sc, 0u), color_in(sc, 1u), color_in(sc, 2u));
    let cd = vec3i(color_in(sd, 0u), color_in(sd, 1u), color_in(sd, 2u));
    if (bias != 3u) {
      r = tev_lerp(ca.x, cb.x, cc.x, cd.x, bias, sub, shift, cl);
      g = tev_lerp(ca.y, cb.y, cc.y, cd.y, bias, sub, shift, cl);
      b = tev_lerp(ca.z, cb.z, cc.z, cd.z, bias, sub, shift, cl);
    } else {
      let mode = (shift << 1u) | sub;
      if (mode < 6u) {
        let pa = packed(ca, mode);
        let pb = packed(cb, mode);
        let ok = select(pa == pb, pa > pb, (mode & 1u) == 0u);
        r = tev_clamp(cd.x + select(0, cc.x & 255, ok), cl);
        g = tev_clamp(cd.y + select(0, cc.y & 255, ok), cl);
        b = tev_clamp(cd.z + select(0, cc.z & 255, ok), cl);
      } else {
        r = tev_compare(mode, ca.x, cb.x, cc.x, cd.x, cl);
        g = tev_compare(mode, ca.y, cb.y, cc.y, cd.y, cl);
        b = tev_compare(mode, ca.z, cb.z, cc.z, cd.z, cl);
      }
    }

    // alpha
    let aa = alpha_in(data[o + 9u]);
    let ab = alpha_in(data[o + 10u]);
    let ac = alpha_in(data[o + 11u]);
    let ad = alpha_in(data[o + 12u]);
    let abias = data[o + 13u];
    let asub = data[o + 14u];
    let acl = data[o + 15u];
    let ashift = data[o + 16u];
    if (abias != 3u) {
      a = tev_lerp(aa, ab, ac, ad, abias, asub, ashift, acl);
    } else {
      let mode = (ashift << 1u) | asub;
      if (mode < 6u) {
        let pa = packed(ca, mode);
        let pb = packed(cb, mode);
        let ok = select(pa == pb, pa > pb, (mode & 1u) == 0u);
        a = tev_clamp(ad + select(0, ac & 255, ok), acl);
      } else {
        a = tev_compare(mode, aa, ab, ac, ad, acl);
      }
    }

    let cdest = data[o + 8u] * 4u;
    let adest = data[o + 17u] * 4u + 3u;
    set_reg(cdest, r);
    set_reg(cdest + 1u, g);
    set_reg(cdest + 2u, b);
    set_reg(adest, a);
  }
  return clamp(vec4i(r, g, b, a), vec4i(0), vec4i(255));
}

fn alpha_op(op: u32, a: i32, reference: i32) -> bool {
  switch (op) {
    case 0u: { return false; }
    case 1u: { return a < reference; }
    case 2u: { return a == reference; }
    case 3u: { return a <= reference; }
    case 4u: { return a > reference; }
    case 5u: { return a != reference; }
    case 6u: { return a >= reference; }
    default: { return true; }
  }
}

fn alpha_test(st: u32, a: i32) -> bool {
  let f = data[st + S_ALPHAFUNC];
  let p0 = alpha_op((f >> 16u) & 7u, a, i32(f & 0xffu));
  let p1 = alpha_op((f >> 19u) & 7u, a, i32((f >> 8u) & 0xffu));
  switch ((f >> 22u) & 3u) {
    case 0u: { return p0 && p1; }
    case 1u: { return p0 || p1; }
    case 2u: { return p0 != p1; }
    default: { return p0 == p1; }
  }
}

// ---- the pixel engine (GcEfb) ----

var<private> px_color: u32;
var<private> px_depth: u32;
var<private> color_dirty: bool;
var<private> depth_dirty: bool;

fn depth_test(st: u32, z: u32) -> bool {
  let mode = data[st + S_ZMODE];
  if ((mode & 1u) == 0u) { return true; }
  let d = px_depth;
  var ok = true;
  switch ((mode >> 1u) & 7u) {
    case 0u: { ok = false; }
    case 1u: { ok = z < d; }
    case 2u: { ok = z == d; }
    case 3u: { ok = z <= d; }
    case 4u: { ok = z > d; }
    case 5u: { ok = z != d; }
    case 6u: { ok = z >= d; }
    default: { ok = true; }
  }
  if (ok && (mode & 0x10u) != 0u) {
    px_depth = z;
    depth_dirty = true;
  }
  return ok;
}

fn sat(v: i32) -> i32 {
  return clamp(v, 0, 255);
}

fn blend_factor(f: u32, other: i32, sa: i32, da: i32) -> i32 {
  switch (f) {
    case 0u: { return 0; }
    case 1u: { return 255; }
    case 2u: { return other; }
    case 3u: { return 255 - other; }
    case 4u: { return sa; }
    case 5u: { return 255 - sa; }
    case 6u: { return da; }
    default: { return 255 - da; }
  }
}

fn blend(s: i32, d: i32, sf: u32, df: u32, sa: i32, da: i32) -> i32 {
  return sat((s * blend_factor(sf, d, sa, da) +
      d * blend_factor(df, s, sa, da) + 127) / 255);
}

fn logic(op: u32, s: u32, d: u32) -> u32 {
  switch (op) {
    case 0u: { return 0u; }
    case 1u: { return s & d; }
    case 2u: { return s & ~d & 0xffu; }
    case 3u: { return s; }
    case 4u: { return ~s & d & 0xffu; }
    case 5u: { return d; }
    case 6u: { return s ^ d; }
    case 7u: { return s | d; }
    case 8u: { return ~(s | d) & 0xffu; }
    case 9u: { return ~(s ^ d) & 0xffu; }
    case 10u: { return ~d & 0xffu; }
    case 11u: { return (s | ~d) & 0xffu; }
    case 12u: { return ~s & 0xffu; }
    case 13u: { return (~s | d) & 0xffu; }
    case 14u: { return ~(s & d) & 0xffu; }
    default: { return 0xffu; }
  }
}

fn put(st: u32, c: vec4i) {
  let cm = data[st + S_CMODE0];
  let color_mask = (cm & 8u) != 0u;
  let alpha_mask = (cm & 0x10u) != 0u;
  if (!color_mask && !alpha_mask) { return; }
  let dst = px_color;
  let dr = i32(dst & 0xffu);
  let dg = i32((dst >> 8u) & 0xffu);
  let db = i32((dst >> 16u) & 0xffu);
  let da = i32(dst >> 24u);
  var n = c;
  if ((cm & 0x800u) != 0u) {
    n = clamp(vec4i(dr, dg, db, da) - c, vec4i(0), vec4i(255));
  } else if ((cm & 1u) != 0u) {
    let sf = (cm >> 8u) & 7u;
    let df = (cm >> 5u) & 7u;
    n = vec4i(blend(c.x, dr, sf, df, c.w, da), blend(c.y, dg, sf, df, c.w, da),
        blend(c.z, db, sf, df, c.w, da), blend(c.w, da, sf, df, c.w, da));
  } else if ((cm & 2u) != 0u) {
    let op = (cm >> 12u) & 15u;
    n = vec4i(i32(logic(op, u32(c.x), u32(dr))),
        i32(logic(op, u32(c.y), u32(dg))), i32(logic(op, u32(c.z), u32(db))),
        i32(logic(op, u32(c.w), u32(da))));
  }
  let cm1 = data[st + S_CMODE1];
  if ((cm1 & 0x100u) != 0u) { n.w = i32(cm1 & 0xffu); }
  switch (data[st + S_CONTROL] & 7u) {
    case 1u: {
      n.x = (n.x & 0xfc) | (n.x >> 6u);
      n.y = (n.y & 0xfc) | (n.y >> 6u);
      n.z = (n.z & 0xfc) | (n.z >> 6u);
      n.w = select(da, (n.w & 0xfc) | (n.w >> 6u), alpha_mask);
    }
    case 2u: {
      n.x = (n.x & 0xf8) | (n.x >> 5u);
      n.y = (n.y & 0xfc) | (n.y >> 6u);
      n.z = (n.z & 0xf8) | (n.z >> 5u);
      n.w = 0xff;
    }
    default: { n.w = 0xff; }
  }
  if (!color_mask) {
    n = vec4i(dr, dg, db, n.w);
  }
  px_color = u32(n.x) | (u32(n.y) << 8u) | (u32(n.z) << 16u) |
      (u32(n.w) << 24u);
  color_dirty = true;
}

// ---- the rasterizer (GcRaster) ----

fn pf(i: u32) -> f32 {
  return bitcast<f32>(prims[i]);
}

// the value of the plane at [o] at the offset (fx, fy) from its origin
fn plane(o: u32, fx: f32, fy: f32) -> f32 {
  return pf(o) + pf(o + 1u) * fx + pf(o + 2u) * fy;
}

// The sign of the edge function at [o] at the pixel offset (dx, dy) from
// the origin of the record: exact from the wrapping 32-bit value when the
// estimate is small, else the sign of the estimate.
fn edge(o: u32, dx: u32, dy: u32) -> i32 {
  let a = prims[o];
  let b = prims[o + 1u];
  let sx = dx * 16u;
  let sy = dy * 16u;
  let est = pf(o + 3u) + f32(si(a)) * f32(sx) + f32(si(b)) * f32(sy);
  if (abs(est) < 536870912.0) {
    return sign(si(prims[o + 2u] + a * sx + b * sy));
  }
  return select(-1, 1, est > 0.0);
}

// [acc] plus [m] times [d] (below 2^16), as 64-bit two's complement
// numbers of a low and a high word
fn madd(acc: vec2u, m: vec2u, d: u32) -> vec2u {
  let p = (m.x & 0xffffu) * d;
  let q = (m.x >> 16u) * d;
  let lo = p + (q << 16u);
  let hi = (q >> 16u) + select(0u, 1u, lo < p) + m.y * d;
  let sum = acc.x + lo;
  return vec2u(sum, acc.y + hi + select(0u, 1u, sum < lo));
}

// ---- fog (GxFog) ----

const ZE_MAX = 0x100000u;

fn fog_scale(q: u32, shift: i32) -> u32 {
  if (shift >= 0) {
    var v = 0u;
    if (shift < 31) { v = q >> u32(shift); }
    return min(v, ZE_MAX);
  }
  let up = u32(0 - shift);
  if (up >= 20u || q > (ZE_MAX >> up)) { return ZE_MAX; }
  return q << up;
}

// the fog amount (0..256) at the depth [z] in EFB column [x]
fn fog_amount(st: u32, z: u32, x: u32) -> u32 {
  let f0 = st + S_FOG;
  let sel = data[f0];
  let n = data[f0 + 2u];
  let s = si(data[f0 + 3u]);
  var ze = 0u;
  if (data[f0 + 1u] == 0u) {
    let den = si(data[f0 + 5u]) - si(z >> data[f0 + 6u]);
    if (den <= 0) {
      ze = ZE_MAX;
    } else {
      ze = fog_scale(n / u32(den), s - 12);
    }
  } else {
    ze = fog_scale((z >> 8u) * n, s + 4);
  }
  if (data[f0 + 8u] != 0u) {
    let dx = u32(abs(i32(x) - si(data[f0 + 9u])));
    ze = (ze * data[f0 + 10u + min(dx >> 5u, 9u)]) >> 8u;
  }
  let f = u32(clamp(i32(ze) - si(data[f0 + 4u]), 0, 4096));
  if (sel == 2u) { return f >> 4u; }
  return FOG_TABLE[(sel - 4u) * 257u + (f >> 4u)];
}

fn fixed(o: u32) -> vec2u {
  return vec2u(prims[o + 1u], prims[o]);
}

fn draw(p: u32, x: u32, y: u32) {
  let lt = prims[p + P_LT];
  let rb = prims[p + P_RB];
  let left = lt & 0xffffu;
  let top = lt >> 16u;
  if (x < left || y < top || x > (rb & 0xffffu) || y > (rb >> 16u)) {
    return;
  }
  let dx = x - left;
  let dy = y - top;
  let flags = prims[p + P_FLAGS];
  for (var k = 0u; k < 3u; k++) {
    let e = edge(p + P_EDGE + k * 4u, dx, dy);
    if (e < 0 || (e == 0 && ((flags >> k) & 1u) == 0u)) { return; }
  }
  let st = prims[p + P_STATE];
  let fx = f32(dx);
  let fy = f32(dy);
  // the depth in 32.32 fixed point, rounded half up
  let zf = madd(madd(fixed(p + P_Z), fixed(p + P_Z + 2u), dx),
      fixed(p + P_Z + 4u), dy);
  let zi = si(zf.y) + select(0, 1, zf.x >= 0x80000000u);
  let z = u32(clamp(zi, 0, 0xffffff));
  cur_prim = p;
  let zop0 = (data[st + S_ZENV1] >> 2u) & 3u;
  let zop = select(0u, zop0, zop0 == 1u || zop0 == 2u);
  // with a Z texture the depth test follows the TEV
  let early = (data[st + S_CONTROL] & 0x40u) != 0u && zop == 0u;
  if (early && !depth_test(st, z)) { return; }

  let iw = plane(p + P_IW, fx, fy);
  var w = 0.0;
  if (iw != 0.0) { w = 1.0 / iw; }
  let colors = data[st + S_COLORS];
  for (var k = 0u; k < 8u; k++) {
    if (k < colors * 4u) {
      let o = p + P_ATTR + k * 6u;
      let cf = madd(madd(fixed(o), fixed(o + 2u), dx), fixed(o + 4u), dy);
      var v = 0;
      if (w == 1.0) {
        // without perspective, rounded half up in fixed point
        v = clamp(si(cf.y) + select(0, 1, cf.x >= 0x80000000u), 0, 255);
      } else {
        let f = (f32(si(cf.y)) + f32(cf.x) * 2.3283064e-10) * w;
        if (f > 0.0) { v = select(255, i32(floor(f + 0.5)), f < 255.0); }
      }
      set_ras(k, v);
    } else {
      set_ras(k, 0);
    }
  }
  let coords = data[st + S_TEXCOORDS];
  let base = p + P_ATTR + colors * 24u;
  for (var k = 0u; k < 8u; k++) {
    if (k < coords) {
      let o = base + k * 9u;
      let s = plane(o, fx, fy);
      let tt = plane(o + 3u, fx, fy);
      let q = plane(o + 6u, fx, fy);
      var iq = 0.0;
      if (q != 0.0) { iq = 1.0 / q; }
      set_tex(k, s * iq, tt * iq);
    } else {
      set_tex(k, 0.0, 0.0);
    }
  }

  let out = tev_run(st);
  if (!alpha_test(st, out.w)) { return; }
  if (!early) {
    var zt = z;
    if (zop != 0u) {
      zt = (select(0u, z, zop == 1u) + z_texel +
          (data[st + S_ZENV0] & 0xffffffu)) & 0xffffffu;
    }
    if (!depth_test(st, zt)) { return; }
  }
  if (data[st + S_FOG] != 0u) {
    let f = i32(fog_amount(st, z, x));
    let fc = data[st + S_FOG + 7u];
    let fog = vec3i(i32(fc & 0xffu), i32((fc >> 8u) & 0xffu), i32(fc >> 16u));
    let c = (out.xyz * (256 - f) + fog * f + vec3i(128)) >> vec3u(8u);
    put(st, vec4i(c, out.w));
  } else {
    put(st, out);
  }
}

// P.a: tile count, tile table word offset
// The tile table holds tile x, tile y, list offset and count per tile.
// Four workgroups of 8x8 threads cover a tile: workgroups of 64 threads
// keep the state that a software adapter holds per group small.
@compute @workgroup_size(8, 8)
fn raster(@builtin(workgroup_id) wg: vec3u,
    @builtin(local_invocation_id) lid: vec3u) {
  let index = wg.x + wg.y * 65535u;
  let quarter = index & 3u;
  if ((index >> 2u) >= P.a.x) { return; }
  let tile = P.a.y + (index >> 2u) * 4u;
  let x = data[tile] * 16u + (quarter & 1u) * 8u + lid.x;
  let y = data[tile + 1u] * 16u + (quarter >> 1u) * 8u + lid.y;
  if (x >= EFB_W || y >= EFB_H) { return; }
  let list = data[tile + 2u];
  let count = data[tile + 3u];
  let i = y * EFB_W + x;
  px_color = efb[i];
  px_depth = efb[EFB_N + i];
  color_dirty = false;
  depth_dirty = false;
  for (var k = 0u; k < count; k++) {
    draw(data[list + k], x, y);
  }
  if (color_dirty) { efb[i] = px_color; }
  if (depth_dirty) { efb[EFB_N + i] = px_depth; }
}

// ---- copies (GcEfb) ----

fn efb_pixel(x: i32, y: i32) -> u32 {
  let cx = u32(clamp(x, 0, i32(EFB_W) - 1));
  let cy = u32(clamp(y, 0, i32(EFB_H) - 1));
  return efb[cy * EFB_W + cx];
}

fn thread_index(gid: vec3u, groups: vec3u) -> u32 {
  return gid.x + gid.y * groups.x * 64u;
}

// P.a: x, y, width, lines
// P.b: address, stride, vertical scale, threads
@compute @workgroup_size(64)
fn copy_xfb(@builtin(global_invocation_id) gid: vec3u,
    @builtin(num_workgroups) groups: vec3u) {
  let k = thread_index(gid, groups);
  if (k >= P.b.w) { return; }
  let pairs = (P.a.z + 1u) >> 1u;
  let j = k / pairs;
  let pair = k % pairs;
  let out = P.b.x + j * P.b.y + pair * 4u;
  if (out + 4u > RAM_BYTES) { return; }
  let sy = i32(P.a.y + ((j * P.b.z) >> 8u));
  let sx = i32(P.a.x + pair * 2u);
  let p1 = efb_pixel(sx, sy);
  let p2 = efb_pixel(sx + 1, sy);
  let r1 = i32(p1 & 0xffu);
  let g1 = i32((p1 >> 8u) & 0xffu);
  let b1 = i32((p1 >> 16u) & 0xffu);
  let r2 = i32(p2 & 0xffu);
  let g2 = i32((p2 >> 8u) & 0xffu);
  let b2 = i32((p2 >> 16u) & 0xffu);
  let r = (r1 + r2) >> 1u;
  let g = (g1 + g2) >> 1u;
  let b = (b1 + b2) >> 1u;
  let y1 = u32((77 * r1 + 150 * g1 + 29 * b1) >> 8u);
  let cb = u32(sat(((-44 * r - 87 * g + 131 * b) >> 8u) + 128));
  let y2 = u32((77 * r2 + 150 * g2 + 29 * b2) >> 8u);
  let cr = u32(sat(((131 * r - 110 * g - 21 * b) >> 8u) + 128));
  mem[out >> 2u] = y1 | (cb << 8u) | (y2 << 16u) | (cr << 24u);
}

// the source color (RGBA bytes) of texel (u, v) of a texture copy
fn copy_source(u: u32, v: u32) -> vec4u {
  let sx = i32(P.a.x);
  let sy = i32(P.a.y);
  if (P.c.z != 0u) {
    let x = sx + i32(u) * 2;
    let y = sy + i32(v) * 2;
    let p0 = efb_pixel(x, y);
    let p1 = efb_pixel(x + 1, y);
    let p2 = efb_pixel(x, y + 1);
    let p3 = efb_pixel(x + 1, y + 1);
    let q0 = vec4u(p0 & 0xffu, (p0 >> 8u) & 0xffu, (p0 >> 16u) & 0xffu, p0 >> 24u);
    let q1 = vec4u(p1 & 0xffu, (p1 >> 8u) & 0xffu, (p1 >> 16u) & 0xffu, p1 >> 24u);
    let q2 = vec4u(p2 & 0xffu, (p2 >> 8u) & 0xffu, (p2 >> 16u) & 0xffu, p2 >> 24u);
    let q3 = vec4u(p3 & 0xffu, (p3 >> 8u) & 0xffu, (p3 >> 16u) & 0xffu, p3 >> 24u);
    return (q0 + q1 + q2 + q3) >> vec4u(2u);
  }
  let p = efb_pixel(sx + i32(u), sy + i32(v));
  return vec4u(p & 0xffu, (p >> 8u) & 0xffu, (p >> 16u) & 0xffu, p >> 24u);
}

fn copy_intensity(c: vec4u) -> u32 {
  if (P.c.y != 0u) { return (77u * c.x + 150u * c.y + 29u * c.z) >> 8u; }
  return c.x;
}

// the 16-bit value of a texel in the 16-bit layout
fn copy16(format: u32, c: vec4u, i: u32) -> u32 {
  switch (format) {
    case 4u: {
      return ((c.x >> 3u) << 11u) | ((c.y >> 2u) << 5u) | (c.z >> 3u);
    }
    case 5u: {
      if (c.w >= 0xe0u) {
        return 0x8000u | ((c.x >> 3u) << 10u) | ((c.y >> 3u) << 5u) |
            (c.z >> 3u);
      }
      return ((c.w >> 5u) << 12u) | ((c.x >> 4u) << 8u) | ((c.y >> 4u) << 4u) |
          (c.z >> 4u);
    }
    case 11u: { return (c.x << 8u) | c.y; }
    case 12u: { return (c.y << 8u) | c.z; }
    default: { return (c.w << 8u) | i; }
  }
}

// P.a: source x, source y, width, height (after the downscale)
// P.b: address, stride, threads
// P.c: format, intensity, half, layout
// P.d: tile width, tile height, tile bytes, tiles per row
@compute @workgroup_size(64)
fn copy_tex(@builtin(global_invocation_id) gid: vec3u,
    @builtin(num_workgroups) groups: vec3u) {
  let k = thread_index(gid, groups);
  if (k >= P.b.z) { return; }
  let tile_bytes = P.d.z;
  let per_tile = tile_bytes >> 2u;
  let t = k / per_tile;
  let word = k % per_tile;
  let row = t / P.d.w;
  let col = t % P.d.w;
  let tile = P.b.x + row * P.b.y + col * tile_bytes;
  let lay = P.c.w;
  let at = tile + word * 4u;
  if (lay == 3u) {
    if (tile + 64u > RAM_BYTES) { return; }
  } else if (at + 4u > RAM_BYTES) {
    return;
  }
  let format = P.c.x;
  let u0 = col * P.d.x;
  let v0 = row * P.d.y;
  var value = mem[at >> 2u];
  for (var j = 0u; j < 4u; j++) {
    let b = word * 4u + j;
    let shift = j * 8u;
    var byte = (value >> shift) & 0xffu;
    switch (lay) {
      case 0u: {
        let lv = b >> 2u;
        let lu = (b & 3u) * 2u;
        let v = v0 + lv;
        for (var n = 0u; n < 2u; n++) {
          let u = u0 + lu + n;
          if (u < P.a.z && v < P.a.w) {
            let nib = copy_intensity(copy_source(u, v)) >> 4u;
            if (n == 0u) {
              byte = (byte & 0x0fu) | (nib << 4u);
            } else {
              byte = (byte & 0xf0u) | nib;
            }
          }
        }
      }
      case 1u: {
        let u = u0 + (b & 7u);
        let v = v0 + (b >> 3u);
        if (u < P.a.z && v < P.a.w) {
          let c = copy_source(u, v);
          let i = copy_intensity(c);
          switch (format) {
            case 2u: { byte = ((c.w >> 4u) << 4u) | (i >> 4u); }
            case 7u: { byte = c.w; }
            case 9u: { byte = c.y; }
            case 10u: { byte = c.z; }
            default: { byte = i; }
          }
        }
      }
      case 2u: {
        let texel = b >> 1u;
        let u = u0 + (texel & 3u);
        let v = v0 + (texel >> 2u);
        if (u < P.a.z && v < P.a.w) {
          let c = copy_source(u, v);
          let h = copy16(format, c, copy_intensity(c));
          byte = select(h & 0xffu, h >> 8u, (b & 1u) == 0u);
        }
      }
      default: {
        let texel = (b & 31u) >> 1u;
        let u = u0 + (texel & 3u);
        let v = v0 + (texel >> 2u);
        if (u < P.a.z && v < P.a.w) {
          let c = copy_source(u, v);
          let odd = (b & 1u) != 0u;
          if (b < 32u) {
            byte = select(c.w, c.x, odd);
          } else {
            byte = select(c.y, c.z, odd);
          }
        }
      }
    }
    value = (value & ~(0xffu << shift)) | (byte << shift);
  }
  mem[at >> 2u] = value;
}

// P.a: x, y, width, height (clamped to the EFB)
// P.b: color, depth
@compute @workgroup_size(8, 8)
fn clear(@builtin(global_invocation_id) gid: vec3u) {
  if (gid.x >= P.a.z || gid.y >= P.a.w) { return; }
  let i = (P.a.y + gid.y) * EFB_W + P.a.x + gid.x;
  efb[i] = P.b.x;
  efb[EFB_N + i] = P.b.y;
}
''';
