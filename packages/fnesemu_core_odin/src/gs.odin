// The general registers of the GS, the vertex queue and the transfers.
package ps2

Prim :: enum u32 {
	Point,
	Line,
	Line_Strip,
	Triangle,
	Triangle_Strip,
	Triangle_Fan,
	Sprite,
	Undefined,
}

// The registers that are read by name; those of the second context follow the first.
R_PRIM :: 0x00
R_TEX0 :: 0x06
R_CLAMP :: 0x08
R_TEX1 :: 0x14
R_XYOFFSET :: 0x18
R_PRMODECONT :: 0x1a
R_PRMODE :: 0x1b
R_TEXCLUT :: 0x1c
R_MIPTBP1 :: 0x34
R_MIPTBP2 :: 0x36
R_TEXA :: 0x3b
R_FOGCOL :: 0x3d
R_SCISSOR :: 0x40
R_ALPHA :: 0x42
R_DIMX :: 0x44
R_DTHE :: 0x45
R_COLCLAMP :: 0x46
R_TEST :: 0x47
R_PABE :: 0x49
R_FBA :: 0x4a
R_FRAME :: 0x4c
R_ZBUF :: 0x4e
R_BITBLTBUF :: 0x50
R_TRXPOS :: 0x51
R_TRXREG :: 0x52
R_TRXDIR :: 0x53

// The TEX0 fields that TEX2 replaces: PSM and the CLUT fields.
@(private = "file")
TEX2_MASK :: u64(0xffffffe003f00000)

Tex0 :: bit_field u64 {
	tbp:  u32  | 14,
	tbw:  u32  | 6,
	psm:  Psm  | 6,
	tw:   u32  | 4,
	th:   u32  | 4,
	tcc:  bool | 1,
	tfx:  u32  | 2,
	cbp:  u32  | 14,
	cpsm: u32  | 4,
	csm:  bool | 1,
	csa:  u32  | 5,
	cld:  u32  | 3,
}

clut_format :: proc(t: Tex0) -> Psm {
	switch t.cpsm {
	case 0: return .CT32
	case 1: return .CT24
	case 10: return .CT16S
	}
	return .CT16
}

// The first buffer entry of the texture: CSA selects a group of 16 entries for the 4-bit formats and for the 16-bit CLUT formats.
clut_start :: proc(t: Tex0) -> u32 {
	if storage_bits(clut_format(t)) == 16 do return t.csa * 16
	if pixel_bits(t.psm) == 4 do return (t.csa & 15) * 16
	return 0
}

@(private = "file")
Bit_Blt_Buf :: bit_field u64 {
	sbp:  u32 | 14,
	_:    u32 | 2,
	sbw:  u32 | 6,
	_:    u32 | 2,
	spsm: Psm | 6,
	_:    u32 | 2,
	dbp:  u32 | 14,
	_:    u32 | 2,
	dbw:  u32 | 6,
	_:    u32 | 2,
	dpsm: Psm | 6,
}

// The bits of a register value from `at`.
field :: #force_inline proc "contextless" (v: u64, at, mask: u32) -> u32 {
	return u32(v >> at) & mask
}

// A vertex of the primitive being assembled. The position is in 12.4 fixed point before the offset is applied, as are the texel coordinates.
Vertex :: struct {
	x, y:       i32,
	z:          u32,
	r, g, b, a: i32,
	f:          i32,
	s, t, q:    u32,
	u, v:       i32,
}

@(private = "file")
vertex_state :: proc(v: ^Vertex, s: ^State) {
	st_count(s, 10)
	st_ints(s, &v.x, &v.y)
	st_int(s, &v.z)
	st_ints(s, &v.r, &v.g, &v.b, &v.a, &v.f, &v.u, &v.v)
	st_count(s, 3)
	st_float(s, &v.s)
	st_float(s, &v.t)
	st_float(s, &v.q)
}

// The order of the registers of a context in a state, by that of the first.
@(private = "file", rodata)
context_regs := [12]int{0x06, 0x14, 0x08, 0x18, 0x40, 0x42, 0x47, 0x4a, 0x4c, 0x4e, 0x34, 0x36}
// The order of the other registers in a state.
@(private = "file", rodata)
state_regs := [15]int{0x00, 0x1b, 0x1a, 0x1c, 0x22, 0x3b, 0x3d, 0x44, 0x45, 0x46, 0x49, 0x50, 0x51, 0x52, 0x53}

Gs :: struct {
	reg:           [128]u64,
	clut:          [512]u32,
	cbp0, cbp1:    u32,
	// the attributes of the next vertex; the position is not used
	cur:           Vertex,
	// the vertices, by the order of `order`: the three of the queue and the one that is filled next
	vert:          [4]Vertex,
	order:         [4]u8,
	count:         u32,
	trx_x, trx_y:  u32,
	trx_left:      u32,
	acc_bits:      u32,
	acc:           u64,
	local:         Vram,
	// the decoded entries of the CLUT of the last indexed texture, and what they were made of
	palette:       [256]u32,
	clut_changes:  u32,
	pal_changes:   u32,
	pal_source:    u32,
	pal_texa:      u64,
}

// Sets what is not 0 after a power on, in a cleared GS.
gs_power_on :: proc(g: ^Gs) {
	g.cur.q = 0x3f800000
	g.order = {0, 1, 2, 3}
	g.clut_changes = 1
	g.reg[R_PRMODECONT] = 1
	g.reg[R_COLCLAMP] = 1
	g.reg[R_TRXDIR] = 3
}

gs_write_register :: proc(g: ^Gs, r: u32, data: u64) {
	switch r {
	case R_PRIM:
		g.reg[R_PRIM] = data & 0x7ff
		g.count = 0
	case 0x01:
		c := transmute([4]u8)u32(data)
		g.cur.r, g.cur.g, g.cur.b, g.cur.a = i32(c.r), i32(c.g), i32(c.b), i32(c.a)
		g.cur.q = u32(data >> 32)
	case 0x02: g.cur.s, g.cur.t = u32(data), u32(data >> 32)
	case 0x03: g.cur.u, g.cur.v = i32(data & 0x3fff), i32(data >> 16 & 0x3fff)
	case 0x04: vertex_kick(g, data, true, true)
	case 0x05: vertex_kick(g, data, false, true)
	case 0x06, 0x07:
		g.reg[r] = data
		load_clut(g, data)
	case 0x0a: g.cur.f = i32(data >> 56)
	case 0x0c: vertex_kick(g, data, true, false)
	case 0x0d: vertex_kick(g, data, false, false)
	case 0x16, 0x17:
		v := g.reg[r - 0x10] &~ TEX2_MASK | data & TEX2_MASK
		g.reg[r - 0x10] = v
		load_clut(g, v)
	case R_PRMODECONT, R_DTHE, R_COLCLAMP, R_PABE, R_FBA, 0x4b: g.reg[r] = data & 1
	case R_PRMODE: g.reg[r] = data & 0x7ff
	case R_TRXDIR: start_transfer(g, u32(data) & 3)
	case 0x54:
		gs_host_word(g, u32(data))
		gs_host_word(g, u32(data >> 32))
	case: g.reg[r & 0x7f] = data
	}
}

// Takes a vertex with the current attributes.
@(private = "file")
vertex_kick :: proc(g: ^Gs, data: u64, with_fog, drawing: bool) {
	n := g.cur
	n.x, n.y = i32(data & 0xffff), i32(data >> 16 & 0xffff)
	if with_fog {
		n.z = u32(data >> 32) & 0xffffff
		n.f = i32(data >> 56)
	} else {
		n.z = u32(data >> 32)
	}
	g.vert[g.order[3]] = n
	push_vertex(g, drawing)
}

@(private = "file")
push_vertex :: proc(g: ^Gs, drawing: bool) {
	kind := Prim(g.reg[R_PRIM] & 7)
	o := g.order
	if kind == .Triangle_Fan && g.count >= 3 {
		// the first vertex of a fan stays; the newest replaces the second
		g.order = {o[0], o[2], o[3], o[1]}
		g.count = 3
	} else {
		g.order = o.yzwx
		if g.count < 3 do g.count += 1
	}
	// the vertices that a primitive takes; a list starts again after it
	need: u32
	switch kind {
	case .Point: need = 1
	case .Line, .Line_Strip, .Sprite: need = 2
	case .Triangle, .Triangle_Strip, .Triangle_Fan: need = 3
	case .Undefined: need = 4
	}
	if g.count < need do return
	if !drawing {
		// a vertex without the drawing kick still completes the vertices of a primitive of a list
		#partial switch kind {
		case .Point, .Line, .Sprite, .Triangle: g.count = 0
		}
		return
	}
	attrs := u32(g.reg[R_PRMODECONT] != 0 ? g.reg[R_PRIM] : g.reg[R_PRMODE])
	gs_draw(g, kind, attrs)
	#partial switch kind {
	case .Point, .Line, .Triangle, .Sprite: g.count = 0
	case .Triangle_Strip: g.count = 2
	}
}

// ---- transfers ----

@(private = "file")
start_transfer :: proc(g: ^Gs, direction: u32) {
	g.reg[R_TRXDIR] = u64(direction)
	g.trx_x, g.trx_y, g.acc_bits, g.acc = 0, 0, 0, 0
	r := g.reg[R_TRXREG]
	g.trx_left = field(r, 0, 0xfff) * field(r, 32, 0xfff)
	if direction == 2 do local_to_local(g)
	if direction >= 2 do g.trx_left = 0
}

// Copies the rectangle in the order of DIR of TRXPOS, which matters when the source and the destination overlap.
@(private = "file")
local_to_local :: proc(g: ^Gs) {
	blt := Bit_Blt_Buf(g.reg[R_BITBLTBUF])
	pos := g.reg[R_TRXPOS]
	sx, sy := field(pos, 0, 0x7ff), field(pos, 16, 0x7ff)
	dx, dy := field(pos, 32, 0x7ff), field(pos, 48, 0x7ff)
	dir := field(pos, 59, 3)
	w, h := field(g.reg[R_TRXREG], 0, 0xfff), field(g.reg[R_TRXREG], 32, 0xfff)
	sl, dl := layout_of(blt.spsm), layout_of(blt.dpsm)
	sp, dp := pages_in_row(sl, blt.sbw), pages_in_row(dl, blt.dbw)
	for j in 0 ..< h {
		y := dir & 1 != 0 ? h - 1 - j : j
		for i in 0 ..< w {
			x := dir & 2 != 0 ? w - 1 - i : i
			from := vram_unit(sl, blt.sbp, sp, (sx + x) & 0x7ff, (sy + y) & 0x7ff)
			v := vram_read(&g.local, blt.spsm, from)
			to := vram_unit(dl, blt.dbp, dp, (dx + x) & 0x7ff, (dy + y) & 0x7ff)
			vram_write(&g.local, blt.dpsm, to, v)
		}
	}
}

@(private = "file")
transfer_step :: proc(g: ^Gs, w: u32) {
	g.trx_left -= 1
	g.trx_x += 1
	if g.trx_x >= w {
		g.trx_x = 0
		g.trx_y += 1
	}
}

// Receives 32 bits of image data for a host to local transfer.
gs_host_word :: proc(g: ^Gs, word: u32) {
	if g.reg[R_TRXDIR] != 0 || g.trx_left == 0 do return
	blt := Bit_Blt_Buf(g.reg[R_BITBLTBUF])
	psm := blt.dpsm
	size := pixel_bits(psm)
	l := layout_of(psm)
	pages := pages_in_row(l, blt.dbw)
	pos := g.reg[R_TRXPOS]
	dx, dy := field(pos, 32, 0x7ff), field(pos, 48, 0x7ff)
	w := field(g.reg[R_TRXREG], 0, 0xfff)
	mask := u64(1) << size - 1
	g.acc |= u64(word) << g.acc_bits
	g.acc_bits += 32
	for g.acc_bits >= size && g.trx_left > 0 {
		at := vram_unit(l, blt.dbp, pages, (dx + g.trx_x) & 0x7ff, (dy + g.trx_y) & 0x7ff)
		vram_write(&g.local, psm, at, u32(g.acc & mask))
		g.acc >>= size
		g.acc_bits -= size
		transfer_step(g, w)
	}
	if g.trx_left == 0 do g.acc, g.acc_bits = 0, 0
}

// Supplies 32 bits of a local to host transfer.
gs_read_word :: proc(g: ^Gs) -> u32 {
	if g.reg[R_TRXDIR] != 1 do return 0
	blt := Bit_Blt_Buf(g.reg[R_BITBLTBUF])
	psm := blt.spsm
	size := pixel_bits(psm)
	l := layout_of(psm)
	pages := pages_in_row(l, blt.sbw)
	pos := g.reg[R_TRXPOS]
	sx, sy := field(pos, 0, 0x7ff), field(pos, 16, 0x7ff)
	w := field(g.reg[R_TRXREG], 0, 0xfff)
	for g.acc_bits < 32 && g.trx_left > 0 {
		at := vram_unit(l, blt.sbp, pages, (sx + g.trx_x) & 0x7ff, (sy + g.trx_y) & 0x7ff)
		g.acc |= u64(vram_read(&g.local, psm, at)) << g.acc_bits
		g.acc_bits += size
		transfer_step(g, w)
	}
	word := u32(g.acc)
	g.acc >>= 32
	g.acc_bits = g.acc_bits > 32 ? g.acc_bits - 32 : 0
	return word
}

// ---- CLUT ----

// Loads the CLUT buffer from local memory when CLD of a TEX0 or TEX2 write asks for it. The load is done for the indexed formats only.
@(private = "file")
load_clut :: proc(g: ^Gs, data: u64) {
	t := Tex0(data)
	if !is_indexed(t.psm) do return
	cbp := t.cbp
	switch t.cld {
	case 1:
	case 2: g.cbp0 = cbp
	case 3: g.cbp1 = cbp
	case 4:
		if cbp == g.cbp0 do return
		g.cbp0 = cbp
	case 5:
		if cbp == g.cbp1 do return
		g.cbp1 = cbp
	case: return
	}
	cpsm := clut_format(t)
	start := clut_start(t)
	count: u32 = pixel_bits(t.psm) == 8 ? 256 : 16
	l := layout_of(cpsm)
	tc := g.reg[R_TEXCLUT]
	pages := pages_in_row(l, t.csm ? field(tc, 0, 63) : 1)
	cou, cov := field(tc, 6, 63) * 16, field(tc, 12, 0x3ff)
	g.clut_changes += 1
	for i in 0 ..< count {
		// CSM1 swaps bits 3 and 4 in the 16x16 image, which gives the 8x2 image for the first 16 entries
		x := t.csm ? cou + i : i & 7 | (i & 0x10) >> 1
		y := t.csm ? cov : (i & 0xe0) >> 4 | i >> 3 & 1
		g.clut[(start + i) & 511] = vram_read(&g.local, cpsm, vram_unit(l, cbp, pages, x, y))
	}
}

// Takes the quadwords of a PACKED tag whose descriptors are all RGBAQ, ST, UV, a vertex or NOP.
gs_packed_run :: proc(g: ^Gs, src: []u32, regs: u64, nreg, first: u32) {
	index := first
	for at := 0; at < len(src); at += 4 {
		d := src[at:][:4]
		desc := u32(regs >> (index * 4)) & 15
		index += 1
		if index == nreg do index = 0
		switch desc {
		case 1: g.cur.r, g.cur.g, g.cur.b, g.cur.a = i32(d[0] & 0xff), i32(d[1] & 0xff), i32(d[2] & 0xff), i32(d[3] & 0xff)
		case 2: g.cur.s, g.cur.t, g.cur.q = d[0], d[1], d[2]
		case 3: g.cur.u, g.cur.v = i32(d[0] & 0x3fff), i32(d[1] & 0x3fff)
		case 15:
		case:
			xy := u64(d[0] & 0xffff | d[1] << 16)
			drawing := desc < 6 && !on(d[3], 15)
			if desc == 4 || desc == 12 {
				z := u64(d[2] >> 4 & 0xffffff) << 32
				f := u64(d[3] >> 4 & 0xff) << 56
				vertex_kick(g, xy | z | f, true, drawing)
			} else {
				vertex_kick(g, xy | u64(d[2]) << 32, false, drawing)
			}
		}
	}
}

gs_words_in :: proc(g: ^Gs, src: []u32) {
	for w in src do gs_host_word(g, w)
}

// The registers and the attributes of the next vertex.
gs_state_registers :: proc(g: ^Gs, s: ^State) {
	for r in state_regs do st_int(s, &g.reg[r])
	c := &g.cur
	st_ints(s, &c.r, &c.g, &c.b, &c.a, &c.u, &c.v, &c.f)
	st_ints(s, &g.count, &g.trx_x, &g.trx_y, &g.trx_left)
	st_int(s, &g.acc)
	st_int(s, &g.acc_bits)
	st_count(s, 3)
	st_float(s, &c.q)
	st_float(s, &c.s)
	st_float(s, &c.t)
}

// The contexts, the vertices, the local memory and the CLUT.
gs_state_memory :: proc(g: ^Gs, s: ^State) {
	for n in 0 ..< 2 {
		st_count(s, 12)
		for r in context_regs do st_int(s, &g.reg[r + n])
	}
	if s.loading do g.order = {0, 1, 2, 3}
	for k in g.order do vertex_state(&g.vert[k], s)
	st_array(s, g.local[:])
	st_array(s, g.clut[:])
	st_count(s, 2)
	st_ints(s, &g.cbp0, &g.cbp1)
	if s.loading do g.clut_changes += 1
}
