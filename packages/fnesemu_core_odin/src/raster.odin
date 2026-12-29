// The rasterizer: takes one primitive at a time and runs the pixel pipeline.
package ps2

import "core:math"
import "core:math/linalg"

// The groups of texture formats. The pixel pipeline is compiled for each, as `tex` is a constant of the procedures.
@(private = "file")
Texture :: enum {
	None,
	T32,
	T8,
	T4,
	Any,
}

// A wrap mode as (c & keep) | set, limited to lo..=hi.
@(private = "file")
Wrap :: struct {
	keep, set, lo, hi: i32,
}

@(private = "file")
make_wrap :: proc(mode: u32, size, lo, hi: i32) -> Wrap {
	switch mode {
	case 0: return {keep = size - 1, hi = size - 1}
	case 1: return {keep = -1, hi = size - 1}
	case 2: return {keep = -1, lo = lo, hi = hi}
	}
	return {keep = lo, set = hi, hi = max(i32)}
}

@(private = "file")
wrap :: #force_inline proc "contextless" (w: Wrap, c: i32) -> u32 {
	v := c & w.keep | w.set
	// not `clamp`: a region clamp can have its limits the wrong way round
	return u32(v < w.lo ? w.lo : v > w.hi ? w.hi : v)
}

// A mipmap level: base, pages in a row, and log2 of the size.
@(private = "file")
Level :: struct {
	tbp, pages:     u32,
	tw, th:         u32,
	width, height:  i32,
	// the units before the texture, and those of a row of pages
	base, stride:   u32,
	wrap_u, wrap_v: Wrap,
}

// Derives the values of level `n` that the sampling reads.
@(private = "file")
finish_level :: proc(l: ^Level, c: ^Context, n: u32) {
	l.width, l.height = 1 << l.tw, 1 << l.th
	l.base = (l.tbp * 64) << c.tlayout.unit_shift
	l.stride = (l.pages * 2048) << c.tlayout.unit_shift
	// the limits of the region clamp are those of level 0
	su := c.wms == 2 ? n : 0
	sv := c.wmt == 2 ? n : 0
	l.wrap_u = make_wrap(c.wms, l.width, c.minu >> su, c.maxu >> su)
	l.wrap_v = make_wrap(c.wmt, l.height, c.minv >> sv, c.maxv >> sv)
}

// The registers of a primitive, decoded.
@(private = "file")
Context :: struct {
	fbp:                      u32,
	fpsm, fcolor:             Psm,
	fbmsk:                    u32,
	fba:                      bool,
	fpages:                   u32,
	flayout:                  Layout,
	// the frame is of 32-bit words, whose bits outside of `fbits` stay
	fword:                    bool,
	fbits:                    u32,
	is16:                     bool,
	zbp:                      u32,
	zpsm:                     Psm,
	zmsk:                     bool,
	zmax:                     i64,
	zpages:                   u32,
	zlayout:                  Layout,
	zword:                    bool,
	zbits:                    u32,
	// the comparison GEQUAL or GREATER is made
	ztest, zgreater:          bool,
	ofx, ofy:                 i32,
	sx0, sx1, sy0, sy1:       i32,
	ate:                      bool,
	atst:                     u32,
	aref:                     i32,
	afail:                    u32,
	date, datm:               bool,
	zte:                      bool,
	ztst:                     u32,
	tme, fge, abe, fst, iip:  bool,
	pabe, colclamp, dthe:     bool,
	dimx:                     u64,
	fog:                      [3]i32,
	blend_a, blend_b:         u32,
	blend_c, blend_d:         u32,
	fix:                      i32,
	// (Cs - Cd) * C + Cd
	lerp_blend:               bool,
	read_frame:               bool,
	// texture
	tpsm, tcolor:             Psm,
	tcc:                      bool,
	tfx:                      u32,
	tlayout:                  Layout,
	wms, wmt:                 u32,
	minu, maxu, minv, maxv:   i32,
	ta0, ta1:                 u8,
	aem:                      bool,
	linear, mipmap, lcm:      bool,
	mxl, mmin:                u32,
	lod_l:                    u32,
	lod_k:                    f64,
	level:                    [7]Level,
}

// The values that are interpolated at a pixel.
@(private = "file")
Frag :: struct {
	z:       i64,
	rgba:    [4]i32,
	f:       i32,
	s, t, q: f64,
	uv:      [2]f64,
}

// Where the pixels of a row are in the frame and the depth buffer.
@(private = "file")
Pixel_Row :: struct {
	frame, depth: Row_Units,
	y:            u32,
}

@(private = "file")
float_bits :: #force_inline proc "contextless" (v: u32) -> f64 {
	return f64(transmute(f32)v)
}

@(private = "file")
clamp8 :: #force_inline proc "contextless" (v: i32) -> i32 {
	return clamp(v, 0, 255)
}

@(private = "file")
floor_int :: #force_inline proc "contextless" (v: f64) -> i32 {
	return i32(math.floor(v))
}

// `v` limited to the range of the texel coordinates; NaN gives 0.
@(private = "file")
finite :: #force_inline proc "contextless" (v: f64) -> f64 {
	return math.is_nan(v) ? 0 : clamp(v, -32768, 32768)
}

@(private = "file")
lerp_int :: proc "contextless" (a, b: i32, t: f64) -> i32 {
	return i32(math.round(f64(a) + f64(b - a) * t))
}

@(private = "file")
top_left :: #force_inline proc "contextless" (dx, dy: i32) -> bool {
	return (dy == 0 && dx > 0) || dy < 0
}

// Decodes a texel or CLUT entry of format `psm` into RGBA8888.
@(private = "file")
texel_color :: proc(c: ^Context, psm: Psm, raw: u32) -> u32 {
	#partial switch psm {
	case .CT32: return raw
	case .CT24:
		rgb := raw & 0xffffff
		alpha := c.aem && rgb == 0 ? 0 : c.ta0
		return rgb | u32(alpha) << 24
	}
	return rgba5551(raw, c.aem && raw & 0x7fff == 0 ? 0 : on(raw, 15) ? c.ta1 : c.ta0)
}

@(private = "file")
setup :: proc(g: ^Gs, n: int, attrs: u32) -> (c: Context) {
	frame := g.reg[R_FRAME + n]
	fbw := field(frame, 16, 63)
	c.fpsm = Psm(field(frame, 24, 63))
	c.fcolor = color_format(c.fpsm)
	c.fbmsk = u32(frame >> 32)
	t := g.reg[R_TEST + n]
	tw := u32(t)
	zbuf := g.reg[R_ZBUF + n]
	xy := g.reg[R_XYOFFSET + n]
	sc := g.reg[R_SCISSOR + n]
	fog := g.reg[R_FOGCOL]
	alpha := g.reg[R_ALPHA + n]

	c.fbp = field(frame, 0, 0x1ff) * 32
	c.fba = g.reg[R_FBA + n] != 0
	c.flayout = layout_of(c.fpsm)
	c.fpages = pages_in_row(c.flayout, fbw)
	c.fword = c.fcolor == .CT32 || c.fcolor == .CT24
	c.fbits = c.fcolor == .CT24 ? 0xffffff : 0xffffffff
	c.is16 = c.fcolor == .CT16 || c.fcolor == .CT16S

	c.zte = on(tw, 16)
	c.ztst = field(t, 17, 3)
	c.zpsm = Psm(0x30 | field(zbuf, 24, 15))
	c.zbp = field(zbuf, 0, 0x1ff) * 32
	// a draw with ZTE=0, which the manual prohibits, writes no depth
	c.zmsk = field(zbuf, 32, 1) != 0 || !c.zte
	#partial switch c.zpsm {
	case .Z24: c.zmax = 0xffffff
	case .Z16, .Z16S: c.zmax = 0xffff
	case: c.zmax = 0xffffffff
	}
	c.zlayout = layout_of(c.zpsm)
	c.zpages = pages_in_row(c.zlayout, fbw)
	c.zword = c.zpsm == .Z32 || c.zpsm == .Z24
	c.zbits = c.zpsm == .Z24 ? 0xffffff : 0xffffffff
	c.ztest = c.zte && c.ztst >= 2
	c.zgreater = c.ztst == 3

	c.ofx, c.ofy = i32(field(xy, 0, 0xffff)), i32(field(xy, 32, 0xffff))
	c.sx0, c.sx1 = i32(field(sc, 0, 0x7ff)), i32(field(sc, 16, 0x7ff))
	c.sy0, c.sy1 = i32(field(sc, 32, 0x7ff)), i32(field(sc, 48, 0x7ff))
	c.ate = on(tw, 0)
	c.atst = field(t, 1, 7)
	c.aref = i32(field(t, 4, 0xff))
	c.afail = field(t, 12, 3)
	c.date = on(tw, 14) && c.fcolor != .CT24
	c.datm = on(tw, 15)
	c.iip, c.tme, c.fge = on(attrs, 3), on(attrs, 4), on(attrs, 5)
	c.abe, c.fst = on(attrs, 6), on(attrs, 8)
	c.pabe = g.reg[R_PABE] != 0
	c.colclamp = g.reg[R_COLCLAMP] != 0
	c.dthe = g.reg[R_DTHE] != 0 && c.is16
	c.dimx = g.reg[R_DIMX]
	c.fog = {i32(field(fog, 0, 0xff)), i32(field(fog, 8, 0xff)), i32(field(fog, 16, 0xff))}
	c.blend_a, c.blend_b = field(alpha, 0, 3), field(alpha, 2, 3)
	c.blend_c, c.blend_d = field(alpha, 4, 3), field(alpha, 6, 3)
	c.fix = i32(field(alpha, 32, 0xff))
	c.lerp_blend = c.blend_a == 0 && c.blend_b == 1 && c.blend_d == 1 && c.colclamp
	c.read_frame = c.date || c.fbmsk != 0
	return
}

@(private = "file")
setup_texture :: proc(g: ^Gs, c: ^Context, n: int) {
	t := Tex0(g.reg[R_TEX0 + n])
	c.tpsm = t.psm
	c.tcolor = color_format(c.tpsm)
	c.tcc = t.tcc
	c.tfx = t.tfx
	c.tlayout = layout_of(c.tpsm)
	cl := g.reg[R_CLAMP + n]
	c.wms, c.wmt = field(cl, 0, 3), field(cl, 2, 3)
	c.minu, c.maxu = i32(field(cl, 4, 0x3ff)), i32(field(cl, 14, 0x3ff))
	c.minv, c.maxv = i32(field(cl, 24, 0x3ff)), i32(field(cl, 34, 0x3ff))
	texa := g.reg[R_TEXA]
	c.ta0 = u8(field(texa, 0, 0xff))
	c.aem = field(texa, 15, 1) != 0
	c.ta1 = u8(field(texa, 32, 0xff))
	if is_indexed(c.tpsm) do make_palette(g, c, t)
	// mipmapping
	t1 := g.reg[R_TEX1 + n]
	c.lcm = field(t1, 0, 1) != 0
	c.mxl = min(field(t1, 2, 7), 6)
	c.linear = field(t1, 5, 1) != 0
	c.mmin = field(t1, 6, 7)
	c.lod_l = field(t1, 19, 3)
	c.lod_k = f64(i32(u32(t1 >> 32) << 20) >> 20) / 16
	min_linear := c.mmin == 1 || c.mmin >= 4
	// the LOD matters when it changes the filter or the level
	c.mipmap = min_linear != c.linear || (c.mxl > 0 && c.mmin >= 2)
	// the size is at most 1024
	tw, th := min(t.tw, 10), min(t.th, 10)
	c.level[0] = {tbp = t.tbp, pages = pages_in_row(c.tlayout, t.tbw), tw = tw, th = th}
	finish_level(&c.level[0], c, 0)
	if !c.mipmap || c.mxl == 0 do return
	auto_base := field(t1, 9, 1) != 0
	tbw := t.tbw
	for i in 1 ..= c.mxl {
		p := c.level[i - 1]
		l := Level{tw = tw > i ? tw - i : 0, th = th > i ? th - i : 0}
		if auto_base && i <= 3 {
			size := ((u32(1) << (p.tw + p.th)) * storage_bits(c.tpsm)) >> 5
			l.tbp = (p.tbp + size >> 6) & 0x3fff
			tbw = tbw > 3 ? tbw >> 1 : 1
		} else {
			f := g.reg[(i <= 3 ? R_MIPTBP1 : R_MIPTBP2) + n] >> (((i - 1) % 3) * 20)
			l.tbp = u32(f) & 0x3fff
			tbw = field(f, 14, 63)
		}
		l.pages = pages_in_row(c.tlayout, tbw)
		finish_level(&l, c, i)
		c.level[i] = l
	}
}

// Decodes the CLUT entries of the texture unless they are the last ones.
@(private = "file")
make_palette :: proc(g: ^Gs, c: ^Context, t: Tex0) {
	psm := clut_format(t)
	start := clut_start(t)
	count: u32 = pixel_bits(c.tpsm) == 8 ? 256 : 16
	source := u32(psm) | start << 8 | count << 20
	texa := g.reg[R_TEXA]
	if g.pal_changes == g.clut_changes && g.pal_source == source && g.pal_texa == texa do return
	g.pal_changes, g.pal_source, g.pal_texa = g.clut_changes, source, texa
	for i in 0 ..< count do g.palette[i] = texel_color(c, psm, g.clut[(start + i) & 511])
}

gs_draw :: proc(g: ^Gs, kind: Prim, attrs: u32) {
	n := int(attrs >> 9 & 1)
	c := setup(g, n, attrs)
	if c.zte && c.ztst == 0 do return
	if !c.tme {
		primitive(.None, g, &c, kind)
		return
	}
	setup_texture(g, &c, n)
	#partial switch c.tpsm {
	case .CT32: primitive(.T32, g, &c, kind)
	case .T8: primitive(.T8, g, &c, kind)
	case .T4: primitive(.T4, g, &c, kind)
	case: primitive(.Any, g, &c, kind)
	}
}

@(private = "file")
primitive :: proc($tex: Texture, g: ^Gs, c: ^Context, kind: Prim) {
	v0, v1, v2 := &g.vert[g.order[0]], &g.vert[g.order[1]], &g.vert[g.order[2]]
	#partial switch kind {
	case .Point: point(tex, g, c, v2)
	case .Line, .Line_Strip: line(tex, g, c, v1, v2)
	case .Sprite: sprite(tex, g, c, v1, v2)
	case: triangle(tex, g, c, v0, v1, v2)
	}
}

// ---- primitives ----

@(private = "file")
colors :: #force_inline proc "contextless" (v: ^Vertex) -> [4]i32 {
	return {v.r, v.g, v.b, v.a}
}

@(private = "file")
point :: proc($tex: Texture, g: ^Gs, c: ^Context, v: ^Vertex) {
	x, y := (v.x - c.ofx) >> 4, (v.y - c.ofy) >> 4
	if x < c.sx0 || x > c.sx1 || y < c.sy0 || y > c.sy1 do return
	f := Frag {
		z    = i64(v.z),
		rgba = colors(v),
		f    = v.f,
		s    = float_bits(v.s),
		t    = float_bits(v.t),
		q    = float_bits(v.q),
		uv   = {f64(v.u) / 16, f64(v.v) / 16},
	}
	pixel(tex, g, c, pixel_row(c, u32(y)), u32(x), f)
}

@(private = "file")
line :: proc($tex: Texture, g: ^Gs, c: ^Context, a, b: ^Vertex) {
	x0, y0 := f64(a.x - c.ofx) / 16, f64(a.y - c.ofy) / 16
	dx, dy := f64(b.x - c.ofx) / 16 - x0, f64(b.y - c.ofy) / 16 - y0
	steps := i32(math.ceil(max(abs(dx), abs(dy))))
	sa, ta, qa := float_bits(a.s), float_bits(a.t), float_bits(a.q)
	for i in 0 ..< steps {
		t := f64(i) / f64(steps)
		x, y := floor_int(x0 + dx * t), floor_int(y0 + dy * t)
		if x < c.sx0 || x > c.sx1 || y < c.sy0 || y > c.sy1 do continue
		f := Frag {
			z    = i64(math.round(f64(a.z) + (f64(b.z) - f64(a.z)) * t)),
			rgba = colors(b),
			f    = lerp_int(a.f, b.f, t),
			s    = sa + (float_bits(b.s) - sa) * t,
			t    = ta + (float_bits(b.t) - ta) * t,
			q    = qa + (float_bits(b.q) - qa) * t,
			uv   = {(f64(a.u) + f64(b.u - a.u) * t) / 16, (f64(a.v) + f64(b.v - a.v) * t) / 16},
		}
		if c.iip {
			from, to := colors(a), colors(b)
			for &v, k in f.rgba do v = lerp_int(from[k], to[k], t)
		}
		pixel(tex, g, c, pixel_row(c, u32(y)), u32(x), f)
	}
}

// `a` is the upper left corner and `b` the lower right one.
@(private = "file")
sprite :: proc($tex: Texture, g: ^Gs, c: ^Context, a, b: ^Vertex) {
	x0, y0 := a.x - c.ofx, a.y - c.ofy
	x1, y1 := b.x - c.ofx, b.y - c.ofy
	left, right := min(x0, x1), max(x0, x1)
	top, bottom := min(y0, y1), max(y0, y1)
	if left == right || top == bottom do return
	width, height := f64(right - left), f64(bottom - top)
	// The GS samples a pixel at its integer coordinate: the sprite covers the pixels from the one at or after its left/top edge up to the one before its right/bottom edge.
	px0, py0 := max((left + 15) >> 4, c.sx0), max((top + 15) >> 4, c.sy0)
	px1, py1 := min((right - 1) >> 4, c.sx1), min((bottom - 1) >> 4, c.sy1)
	sa, ta := float_bits(a.s), float_bits(a.t)
	ds, dt := float_bits(b.s) - sa, float_bits(b.t) - ta
	f := Frag{z = i64(b.z), rgba = colors(b), f = b.f, q = float_bits(b.q)}
	for py in py0 ..= py1 {
		at := pixel_row(c, u32(py))
		if c.tme {
			ty := f64(py * 16 - top) / height
			if c.fst {
				f.uv.y = (f64(a.v) + f64(b.v - a.v) * ty) / 16
			} else {
				f.t = ta + dt * ty
			}
		}
		for px in px0 ..= px1 {
			if c.tme {
				tx := f64(px * 16 - left) / width
				if c.fst {
					f.uv.x = (f64(a.u) + f64(b.u - a.u) * tx) / 16
				} else {
					f.s = sa + ds * tx
				}
			}
			pixel(tex, g, c, at, u32(px), f)
		}
	}
}

// Limits the run of pixels `from`..=`to` to those where `e` + `d` * k is not negative. The result is not ok when none is left.
@(private = "file")
clip_run :: proc "contextless" (e, d, from, to: i64) -> (first, last: i64, ok: bool) {
	first, last = from, to
	switch {
	case d == 0: return first, last, e >= 0
	case d > 0:
		if e < 0 do first = max(first, (d - 1 - e) / d)
	case:
		if e < 0 do return
		last = min(last, e / -d)
	}
	return first, last, first <= last
}

@(private = "file")
triangle :: proc($tex: Texture, g: ^Gs, c: ^Context, a, v1, v2: ^Vertex) {
	ax, ay := a.x - c.ofx, a.y - c.ofy
	// the products need more than 32 bits
	turn := i64(v1.x - a.x) * i64(v2.y - a.y) - i64(v1.y - a.y) * i64(v2.x - a.x)
	if turn == 0 do return
	// make the orientation positive by swapping the other two
	vb, vc := v1, v2
	if turn < 0 do vb, vc = v2, v1
	bx, by := vb.x - c.ofx, vb.y - c.ofy
	cx, cy := vc.x - c.ofx, vc.y - c.ofy
	area := abs(turn)
	min_x, max_x := max(min(ax, bx, cx) >> 4, c.sx0), min((max(ax, bx, cx) + 15) >> 4, c.sx1)
	min_y, max_y := max(min(ay, by, cy) >> 4, c.sy0), min((max(ay, by, cy) + 15) >> 4, c.sy1)
	// An edge that is not a top or left one leaves out its points: its value 0 does not pass.
	min_ab := i64(!top_left(bx - ax, by - ay))
	min_bc := i64(!top_left(cx - bx, cy - by))
	min_ca := i64(!top_left(ax - cx, ay - cy))
	inv := 1 / f64(area)
	d_ab, d_bc, d_ca := i64(ay - by) * 16, i64(by - cy) * 16, i64(cy - ay) * 16
	need_stq := c.tme && !c.fst
	// the values of the three vertices as arrays, which interpolate in one expression each
	stq_a := [3]f64{float_bits(a.s), float_bits(a.t), float_bits(a.q)}
	stq_b := [3]f64{float_bits(vb.s), float_bits(vb.t), float_bits(vb.q)}
	stq_c := [3]f64{float_bits(vc.s), float_bits(vc.t), float_bits(vc.q)}
	rgba_a := linalg.array_cast(colors(a), f64)
	rgba_b := linalg.array_cast(colors(vb), f64)
	rgba_c := linalg.array_cast(colors(vc), f64)
	uv_a := [2]f64{f64(a.u), f64(a.v)}
	uv_b := [2]f64{f64(vb.u), f64(vb.v)}
	uv_c := [2]f64{f64(vc.u), f64(vc.v)}
	z := [3]f64{f64(a.z), f64(vb.z), f64(vc.z)}
	f := Frag{rgba = colors(v2), q = 1}
	for py in min_y ..= max_y {
		// the pixel's integer coordinate is its sample point
		qy, qx := py * 16, min_x * 16
		eab0 := i64(bx - ax) * i64(qy - ay) - i64(by - ay) * i64(qx - ax) - min_ab
		ebc0 := i64(cx - bx) * i64(qy - by) - i64(cy - by) * i64(qx - bx) - min_bc
		eca0 := i64(ax - cx) * i64(qy - cy) - i64(ay - cy) * i64(qx - cx) - min_ca
		// The pixels inside are one run: each edge gives it a first or a last pixel.
		from, to := i64(0), i64(max_x - min_x)
		from, to = clip_run(eab0, d_ab, from, to) or_continue
		from, to = clip_run(ebc0, d_bc, from, to) or_continue
		from, to = clip_run(eca0, d_ca, from, to) or_continue
		eab := eab0 + min_ab + d_ab * from
		ebc := ebc0 + min_bc + d_bc * from
		eca := eca0 + min_ca + d_ca * from
		at := pixel_row(c, u32(py))
		for k in from ..= to {
			x := u32(i64(min_x) + k)
			w := [3]f64{f64(ebc), f64(eca), f64(eab)} * inv
			eab += d_ab
			ebc += d_bc
			eca += d_ca
			f.z = i64(z.x * w.x + z.y * w.y + z.z * w.z + 0.5)
			// the depth test needs no other value, so it comes first
			if c.ztest && !depth_passes(g, c, at, x, f.z) do continue
			if c.iip {
				rgba := rgba_a * w.x + rgba_b * w.y + rgba_c * w.z + 0.5
				f.rgba = linalg.array_cast(rgba, i32)
			}
			if c.fge do f.f = i32(f64(a.f) * w.x + f64(vb.f) * w.y + f64(vc.f) * w.z + 0.5)
			if tex != .None {
				if need_stq {
					stq := stq_a * w.x + stq_b * w.y + stq_c * w.z
					f.s, f.t, f.q = stq.x, stq.y, stq.z
				} else {
					f.uv = (uv_a * w.x + uv_b * w.y + uv_c * w.z) / 16
				}
			}
			shade(tex, g, c, at, x, f)
		}
	}
}

// ---- pixel pipeline ----

@(private = "file")
pixel_row :: #force_inline proc "contextless" (c: ^Context, y: u32) -> Pixel_Row {
	return {vram_row(c.flayout, c.fbp, c.fpages, y), vram_row(c.zlayout, c.zbp, c.zpages, y), y}
}

@(private = "file")
clamp_depth :: #force_inline proc "contextless" (c: ^Context, z: i64) -> u32 {
	return u32(clamp(z, 0, c.zmax))
}

@(private = "file")
depth_passes :: proc(g: ^Gs, c: ^Context, at: Pixel_Row, x: u32, z: i64) -> bool {
	old: u32
	if c.zword {
		old = vram_word(&g.local, vram_unit32(at.depth, x)) & c.zbits
	} else {
		old = vram_read(&g.local, c.zpsm, vram_unit_in(c.zlayout, at.depth, x))
	}
	v := clamp_depth(c, z)
	return c.zgreater ? v > old : v >= old
}

@(private = "file")
pixel :: proc($tex: Texture, g: ^Gs, c: ^Context, at: Pixel_Row, x: u32, p: Frag) {
	if c.ztest && !depth_passes(g, c, at, x, p.z) do return
	shade(tex, g, c, at, x, p)
}

@(private = "file")
alpha_passes :: proc(c: ^Context, a: i32) -> bool {
	switch c.atst {
	case 0: return false
	case 1: return true
	case 2: return a < c.aref
	case 3: return a <= c.aref
	case 4: return a == c.aref
	case 5: return a >= c.aref
	case 6: return a > c.aref
	}
	return a != c.aref
}

@(private = "file")
blend :: proc(c: ^Context, cs, cd, coef: i32) -> i32 {
	pick :: #force_inline proc(select: u32, cs, cd: i32) -> i32 {
		return select == 0 ? cs : select == 1 ? cd : 0
	}
	v := ((pick(c.blend_a, cs, cd) - pick(c.blend_b, cs, cd)) * coef) >> 7 + pick(c.blend_d, cs, cd)
	return c.colclamp ? clamp8(v) : v & 0xff
}

// Colors and writes a pixel that has passed the depth test.
@(private = "file")
shade :: proc($tex: Texture, g: ^Gs, c: ^Context, at: Pixel_Row, x: u32, p: Frag) {
	rgb := p.rgba.rgb
	a := p.rgba.a
	if tex != .None {
		texel := linalg.array_cast(transmute([4]u8)sample(tex, g, c, p), i32)
		if c.tfx == 1 {
			rgb = texel.rgb
			if c.tcc do a = texel.a
		} else {
			add: i32 = c.tfx >= 2 ? a : 0
			for &v, k in rgb do v = clamp8((texel[k] * v) >> 7 + add)
			if c.tcc {
				switch c.tfx {
				case 0: a = clamp8((texel.a * a) >> 7)
				case 2: a = clamp8(texel.a + a)
				case: a = texel.a
				}
			}
		}
	}
	if c.fge {
		for &v, k in rgb do v = (p.f * v + (255 - p.f) * c.fog[k]) >> 8
	}
	write_color, write_z, keep_alpha := true, !c.zmsk, false
	if c.ate && !alpha_passes(c, a) {
		switch c.afail {
		case 0: return
		case 1: write_z = false
		case 2: write_color = false
		case:
			write_z = false
			keep_alpha = true
		}
	}
	fi := c.fword ? vram_unit32(at.frame, x) : vram_unit_in(c.flayout, at.frame, x)
	blending := c.abe && (!c.pabe || a & 0x80 != 0)
	// the read stays ahead of the depth write, as the frame and depth buffers can share memory
	old: u32
	if blending || c.read_frame || keep_alpha {
		old = c.fword ? vram_word(&g.local, fi) & c.fbits : vram_read(&g.local, c.fpsm, fi)
	}
	if c.date && on(old, c.is16 ? 15 : 31) != c.datm do return
	if write_z {
		z := clamp_depth(c, p.z)
		if c.zword {
			zi := vram_unit32(at.depth, x)
			if c.zbits == 0xffffffff {
				vram_set_word(&g.local, zi, z)
			} else {
				vram_merge(&g.local, zi, c.zbits, z)
			}
		} else {
			vram_write(&g.local, c.zpsm, vram_unit_in(c.zlayout, at.depth, x), z)
		}
	}
	if !write_color do return
	if blending {
		d: [3]i32
		da: i32
		if c.is16 {
			for &v, k in d do v = i32((old >> u32(5 * k) & 31) << 3)
			da = on(old, 15) ? 0x80 : 0
		} else {
			o := linalg.array_cast(transmute([4]u8)old, i32)
			d = o.rgb
			da = c.fcolor == .CT24 ? 0x80 : o.a
		}
		coef := c.blend_c == 0 ? a : c.blend_c == 1 ? da : c.fix
		for &v, k in rgb {
			v = c.lerp_blend ? clamp8(((v - d[k]) * coef) >> 7 + d[k]) : blend(c, v, d[k], coef)
		}
	}
	if c.dthe {
		// a signed 3-bit entry of the 4x4 matrix
		entry := u32(c.dimx >> ((at.y & 3) * 16 + (x & 3) * 4))
		d := i32(entry << 29) >> 29
		for &v in rgb do v = c.colclamp ? clamp8(v + d) : (v + d) & 0xff
	}
	out := linalg.array_cast(rgb, u32) & 0xff
	alpha := u32(a) & 0xff
	color := out.r | out.g << 8 | out.b << 16
	mask := c.fbmsk
	if c.is16 {
		color = out.r >> 3 | (out.g >> 3) << 5 | (out.b >> 3) << 10 | (alpha >> 7) << 15
		if c.fba do color |= 0x8000
		if keep_alpha do mask |= 0x8000
	} else if c.fcolor != .CT24 {
		color |= alpha << 24
		if c.fba do color |= 0x80000000
		if keep_alpha do mask |= 0xff000000
	}
	merged := old & mask | color &~ mask
	if c.fword && c.fbits == 0xffffffff {
		vram_set_word(&g.local, fi, merged)
	} else {
		vram_write(&g.local, c.fpsm, fi, merged)
	}
}

// ---- texturing ----

@(private = "file")
sample :: proc($tex: Texture, g: ^Gs, c: ^Context, p: Frag) -> u32 {
	uv := p.uv
	if !c.fst {
		q := p.q == 0 ? 1 : p.q
		uv = {finite(p.s / q * f64(c.level[0].width)), finite(p.t / q * f64(c.level[0].height))}
	}
	if c.mipmap do return sample_mipmap(tex, g, c, uv, p.q)
	return sample_level(tex, g, c, 0, uv, c.linear)
}

// The bilinear mix of four RGBA texels.
@(private = "file")
bilinear :: proc(t: [4]u32, fu, fv: f64) -> u32 {
	channels :: #force_inline proc(v: u32) -> [4]f64 {
		return linalg.array_cast(transmute([4]u8)v, f64)
	}
	top := channels(t[0]) * (1 - fu) + channels(t[1]) * fu
	bottom := channels(t[2]) * (1 - fu) + channels(t[3]) * fu
	v := top * (1 - fv) + bottom * fv + 0.5
	return transmute(u32)linalg.array_cast(v, u8)
}

// The texel at `uv` of level 0 with the LOD of TEX1.
@(private = "file")
sample_mipmap :: proc($tex: Texture, g: ^Gs, c: ^Context, uv: [2]f64, q: f64) -> u32 {
	lod := c.lod_k
	// UV coordinates carry no Q, so their LOD is K
	aq := c.fst ? 1 : abs(q)
	if !c.lcm && aq != 0 do lod = -log(aq) / math.LN2 * f64(i32(1) << c.lod_l) + c.lod_k
	if lod <= 0 do return sample_level(tex, g, c, 0, uv, c.linear)
	linear := c.mmin == 1 || c.mmin >= 4
	if c.mmin < 2 || c.mxl == 0 do return sample_level(tex, g, c, 0, uv, linear)
	top := min(lod, f64(c.mxl))
	if c.mmin != 3 && c.mmin != 5 do return sample_level(tex, g, c, u32(top + 0.5), uv, linear)
	n := u32(top)
	c0 := sample_level(tex, g, c, n, uv, linear)
	frac := top - f64(n)
	if frac == 0 || n >= c.mxl do return c0
	c1 := sample_level(tex, g, c, n + 1, uv, linear)
	return bilinear({c0, c1, c0, c1}, frac, 0)
}

// Samples level `n` at the level 0 coordinates `uv0`.
@(private = "file")
sample_level :: proc($tex: Texture, g: ^Gs, c: ^Context, n: u32, uv0: [2]f64, linear: bool) -> u32 {
	uv := uv0
	if n != 0 do uv *= 1 / f64(i32(1) << n)
	l := &c.level[n]
	if !linear {
		row := texel_row(tex, c, l, wrap(l.wrap_v, floor_int(uv.y)))
		return texel_at(tex, g, c, row, wrap(l.wrap_u, floor_int(uv.x)))
	}
	ui, vi := floor_int(uv.x - 0.5), floor_int(uv.y - 0.5)
	fu, fv := uv.x - 0.5 - f64(ui), uv.y - 0.5 - f64(vi)
	ua, ub := wrap(l.wrap_u, ui), wrap(l.wrap_u, ui + 1)
	ra := texel_row(tex, c, l, wrap(l.wrap_v, vi))
	rb := texel_row(tex, c, l, wrap(l.wrap_v, vi + 1))
	t := [4]u32{texel_at(tex, g, c, ra, ua), texel_at(tex, g, c, ra, ub), texel_at(tex, g, c, rb, ua), texel_at(tex, g, c, rb, ub)}
	// equal texels mix to the same texel within the rounding
	if t[0] == t[1] && t[0] == t[2] && t[0] == t[3] do return t[0]
	return bilinear(t, fu, fv)
}

// log2 of the page size and of the units in a word, which are constants of the group but for `Any`.
@(private = "file")
shape :: #force_inline proc "contextless" ($tex: Texture, c: ^Context) -> (x, y, unit: u32) {
	when tex == .T8 {
		return 7, 6, 2
	} else when tex == .T4 {
		return 7, 7, 3
	} else when tex == .Any {
		return c.tlayout.x_bits, c.tlayout.y_bits, c.tlayout.unit_shift
	} else {
		return 6, 5, 0
	}
}

@(private = "file")
texel_row :: #force_inline proc($tex: Texture, c: ^Context, l: ^Level, v: u32) -> Row_Units {
	x, y, _ := shape(tex, c)
	return {l.base + (v >> y) * l.stride, c.tlayout.table + (v & (1 << y - 1)) << x}
}

// The texel `u` of the row `r` in RGBA8888.
@(private = "file")
texel_at :: #force_inline proc($tex: Texture, g: ^Gs, c: ^Context, r: Row_Units, u: u32) -> u32 {
	x, _, shift := shape(tex, c)
	unit := r.base + (u >> x) << (11 + shift) + u32(page_table[r.table + u & (1 << x - 1)])
	when tex == .T32 {
		return vram_word(&g.local, unit)
	} else when tex == .T8 {
		return g.palette[vram_read(&g.local, .T8, unit)]
	} else when tex == .T4 {
		return g.palette[vram_read(&g.local, .T4, unit)]
	} else when tex == .Any {
		raw := vram_read(&g.local, c.tpsm, unit)
		return is_indexed(c.tpsm) ? g.palette[raw & 255] : texel_color(c, c.tcolor, raw)
	} else {
		return 0
	}
}
