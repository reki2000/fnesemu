// The picture of the GS: the read circuit that is enabled, 2 before 1, at the size of its display rectangle. The merge of both circuits is not there.
package ps2

@(private = "file")
P_PMODE :: 0
@(private = "file")
P_DISPFB1 :: 7
@(private = "file")
VISIBLE_LINES :: 240

// What the picture reads from the local memory.
@(private = "file")
Scan :: struct {
	width, height:           u32,
	psm:                     Psm,
	bp, bw, x, y, magv:      u32,
	interlaced, consecutive: bool,
	parity:                  u32,
}

@(private = "file")
scan :: proc(m: ^Machine) -> (c: Scan, ok: bool) {
	reg := &m.gsp.reg
	mode := reg[P_PMODE]
	if mode & 3 == 0 do return
	second := mode & 2 != 0 ? 2 : 0
	fb := reg[P_DISPFB1 + second]
	area := reg[P_DISPFB1 + 1 + second]
	smode2 := reg[P_SMODE2]
	c.interlaced = smode2 & 1 != 0
	c.consecutive = smode2 & 2 != 0
	c.magv = field(area, 27, 3)
	c.width = (field(area, 32, 0xfff) + 1) / (field(area, 23, 15) + 1)
	// the CRT shows at most the visible lines of an NTSC frame
	visible: u32 = c.interlaced ? VISIBLE_LINES * 2 : VISIBLE_LINES
	shown := min(field(area, 44, 0x7ff) + 1, visible)
	c.height = c.interlaced ? (shown + 1) / 2 : shown / (c.magv + 1)
	if c.width == 0 || c.height == 0 || c.width > 2048 do return
	c.psm = Psm(field(fb, 15, 31))
	c.bp = field(fb, 0, 0x1ff) * 32
	c.bw = field(fb, 9, 63)
	c.x = field(fb, 32, 0x7ff)
	c.y = field(fb, 43, 0x7ff)
	c.parity = m.gsp.field & 1
	return c, true
}

// Reads a row of the picture as RGBA pixels.
@(private = "file")
read_row :: proc(local: ^Vram, c: Scan, y: u32, to: []u32) {
	l := layout_of(c.psm)
	r := vram_row(l, c.bp, pages_in_row(l, c.bw), y)
	if c.psm == .CT32 || c.psm == .CT24 {
		for &p, i in to do p = 0xff000000 | vram_word(local, vram_unit32(r, c.x + u32(i))) & 0xffffff
		return
	}
	narrow := c.psm == .CT16 || c.psm == .CT16S
	for &p, i in to {
		v := vram_read(local, c.psm, vram_unit_in(l, r, c.x + u32(i)))
		p = narrow ? rgba5551(v, 0xff) : 0xff000000 | v & 0xffffff
	}
}

// Makes the picture of the display, or the field that ends when it is interlaced. A field that has not `completed` only answers a read.
display_read_picture :: proc(m: ^Machine, completed: bool) {
	f := &m.fields
	c, ok := scan(m)
	if !ok {
		fields_picture(f, {})
		return
	}
	#partial switch c.psm {
	case .CT32, .CT24, .CT16, .CT16S, .T8, .T4, .T8H:
	case:
		blank := fields_picture(f, {c.width, c.height, c.width, c.height})
		for &p in blank do p = 0
		return
	}
	to := c.interlaced ? fields_begin(f, c.width, c.height, 320, c.height) : fields_picture(f, {c.width, c.height, 320, c.height})
	for y in 0 ..< c.height {
		// FFMD tells whether the field takes every row or every other
		line := c.interlaced && !c.consecutive ? y * 2 + c.parity : y
		at := c.y + (c.interlaced ? line / (c.magv + 1) : line)
		read_row(&m.gs.local, c, at, to[y * c.width:][:c.width])
	}
	if c.interlaced {
		if completed {
			fields_commit(f, int(c.parity))
		} else {
			fields_publish(f, int(c.parity))
		}
	}
}

// Makes the picture for the host when no field has completed.
display_show :: proc(m: ^Machine) {
	if m.gsp.reg[P_SMODE2] & 1 != 0 && m.fields.has_planes do return
	gspriv_sync(m)
	display_read_picture(m, false)
}
