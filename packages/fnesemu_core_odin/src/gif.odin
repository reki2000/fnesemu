// The GIF: three paths that each parse their own stream of GIF tags and write to the GS. They are not arbitrated. PATH3 has the FIFO of 16 quadwords.
package ps2

// The FLG field of a tag.
@(private = "file")
Format :: enum u32 {
	Packed,
	Reg_List,
	Image,
	Image_Again,
}

// A GIF tag, the low doubleword of a quadword. The high one has the register descriptors.
@(private = "file")
Tag :: bit_field u64 {
	loops: u32    | 15,
	eop:   bool   | 1,
	_:     u64    | 30,
	pre:   bool   | 1,
	prim:  u64    | 11,
	flg:   Format | 2,
	nreg:  u32    | 4,
}

@(private = "file")
Path :: struct {
	regs:      u64,
	loops:     u32,
	flg:       Format,
	nreg:      u32,
	index:     u32,
	left:      u32,
	last_eop:  bool,
	// whether `gs_packed_run` takes the descriptors of the tag
	takes_run: bool,
}

@(private = "file")
path_state :: proc(p: ^Path, s: ^State) {
	st_count(s, 6)
	st_int(s, &p.loops)
	st_int(s, &p.flg)
	st_int(s, &p.nreg)
	st_int(s, &p.regs)
	st_int(s, &p.index)
	st_int(s, &p.left)
	st_flag(s, &p.last_eop)
	if s.loading do p.takes_run = run_taken(p.regs, p.nreg)
}

@(private = "file")
loops_left :: proc(p: ^Path) -> u32 {
	if p.left == 0 do return 0
	return p.flg <= .Reg_List ? (p.left + p.nreg - 1) / p.nreg : p.left
}

// Whether `gs_packed_run` takes what the packet still has.
@(private = "file")
runs :: proc(p: ^Path) -> bool {
	return p.left > 0 && p.takes_run
}

// Starts a packet of `loops` loops, which is not 0.
@(private = "file")
open :: proc(p: ^Path, flg: Format, nreg: u32, regs: u64) {
	p.flg, p.nreg, p.regs = flg, nreg, regs
	p.index = 0
	p.takes_run = flg == .Packed && run_taken(regs, nreg)
	p.left = flg <= .Reg_List ? p.loops * nreg : p.loops
}

// Goes on by `run` registers.
@(private = "file")
advance :: proc(p: ^Path, run: u32) {
	p.index = (p.index + run) % p.nreg
	p.left -= run
}

// The descriptor of the next register.
@(private = "file")
next_descriptor :: proc(p: ^Path) -> u32 {
	d := u32(p.regs >> (p.index * 4)) & 15
	p.index += 1
	if p.index == p.nreg do p.index = 0
	p.left -= 1
	return d
}

// Whether every register of a PACKED tag is RGBAQ, ST, UV, a vertex or NOP.
@(private = "file")
run_taken :: proc(regs: u64, nreg: u32) -> bool {
	for i in 0 ..< nreg {
		switch regs >> (i * 4) & 15 {
		case 1 ..= 5, 12, 13, 15:
		case: return false
		}
	}
	return true
}

// The place in the packets of a path, as the sender follows it before the path has taken them.
Sent :: struct {
	// the quadwords that the packet still has, and whether it is the last one
	left: u32,
	last: bool,
}

// Follows up to `len(src) / 4` quadwords. With `one`, it stops at the end of the last packet.
gif_sent_follow :: proc(sent: ^Sent, src: []u32, one: bool) -> u32 {
	quads := u32(len(src) / 4)
	n: u32
	for n < quads {
		if sent.left > 0 {
			run := min(sent.left, quads - n)
			sent.left -= run
			n += run
			continue
		}
		if one && sent.last do break
		sent_tag(sent, u64(src[n * 4]) | u64(src[n * 4 + 1]) << 32)
		n += 1
	}
	return n
}

@(private = "file")
sent_tag :: proc(sent: ^Sent, word: u64) {
	t := Tag(word)
	nreg := t.nreg == 0 ? 16 : t.nreg
	sent.last = t.eop
	#partial switch t.flg {
	case .Packed: sent.left = t.loops * nreg
	case .Reg_List: sent.left = (t.loops * nreg + 1) / 2
	case: sent.left = t.loops
	}
}

gif_sent_quad :: proc(sent: ^Sent, word: u64) {
	if sent.left > 0 {
		sent.left -= 1
	} else {
		sent_tag(sent, word)
	}
}

Gif :: struct {
	path:              [3]Path,
	ctrl, mode:        u32,
	vif_mask:          bool,
	tag_low, tag_high: u64,
	last_path:         u32,
	fifo:              Quad,
	// the quadwords that wait in PATH3
	wait:              [16][2]u64,
	wait_at:           u32,
	wait_count:        u32,
	// what the EE has sent on each path
	sent:              [3]Sent,
}

gif_power_on :: proc(g: ^Gif) {
	for &p in g.path do p.last_eop = true
	for &s in g.sent do s.last = true
}

gif_state :: proc(g: ^Gif, s: ^State) {
	st_section(s, "gif")
	st_count(s, 6)
	st_int(s, &g.ctrl)
	st_int(s, &g.mode)
	st_int(s, &g.vif_mask)
	st_int(s, &g.tag_low)
	st_int(s, &g.tag_high)
	st_int(s, &g.last_path)
	for &p in g.path do path_state(&p, s)
	n := u32(st_length(s, int(g.wait_count) * 2, 32))
	for i in 0 ..< n do st_int(s, &g.wait[(g.wait_at * 2 + i) & 31 / 2][i & 1])
	g.wait_count = n / 2
	quad_state(&g.fifo, s)
}

gif_path_reset :: proc(g: ^Gif, i: int) {
	g.path[i].left = 0
	g.path[i].last_eop = true
	if i == 2 do g.wait_count = 0
}

@(private = "file")
masked :: proc(g: ^Gif) -> bool {
	return g.mode & 1 != 0 || g.vif_mask || g.ctrl & 8 != 0
}

// Whether PATH3 is masked or stopped, which takes effect between packets.
@(private = "file")
path3_holds :: proc(g: ^Gif) -> bool {
	return masked(g) && g.sent[2].left == 0 && g.sent[2].last
}

gif_path3_can_put :: proc(g: ^Gif) -> bool {
	return g.wait_count < 16
}

// Takes the places in the packets from the paths themselves.
gif_paths_follow :: proc(g: ^Gif) {
	for &sent, i in g.sent {
		p := &g.path[i]
		sent.left = p.flg == .Reg_List ? (p.left + 1) / 2 : p.left
		sent.last = p.last_eop
	}
}

// Takes quadwords of a path that VIF1, VU1 or the GIF sent.
gif_send :: proc(m: ^Machine, i: int, src: []u32) {
	delivery_work(&m.delivery)
	p := &m.gif.path[i]
	quads := u32(len(src) / 4)
	for n: u32 = 0; n < quads; {
		rest := src[n * 4:]
		switch {
		case p.left > 0 && p.flg == .Image: n += image(m, i, rest)
		case runs(p):
			run := min(p.left, quads - n)
			packed_run(m, i, rest[:run * 4])
			n += run
		case:
			put(m, i, rest[:4])
			n += 1
		}
	}
}

gif_send_quad :: proc(m: ^Machine, i: int, q: [2]u64) {
	words := transmute([4]u32)q
	gif_send(m, i, words[:])
}

// Takes a quadword on a path, without the FIFO of PATH3.
@(private = "file")
put :: proc(m: ^Machine, i: int, words: []u32) {
	low_half := u64(words[0]) | u64(words[1]) << 32
	high_half := u64(words[2]) | u64(words[3]) << 32
	p := &m.gif.path[i]
	if p.left == 0 {
		tag(m, i, low_half, high_half)
		return
	}
	#partial switch p.flg {
	case .Packed: packed_data(m, i, low_half, high_half)
	case .Reg_List:
		value(m, i, low_half)
		if p.left > 0 do value(m, i, high_half)
	case:
		gs_words_in(&m.gs, words)
		p.left -= 1
	}
}

// Takes the quadwords of image data at once. Returns how many.
@(private = "file")
image :: proc(m: ^Machine, i: int, src: []u32) -> u32 {
	p := &m.gif.path[i]
	n := min(u32(len(src) / 4), p.left)
	gs_words_in(&m.gs, src[:n * 4])
	p.left -= n
	return n
}

@(private = "file")
tag :: proc(m: ^Machine, i: int, word, high: u64) {
	g := &m.gif
	p := &g.path[i]
	g.tag_low, g.tag_high = word, high
	g.last_path = u32(i + 1)
	t := Tag(word)
	p.loops = t.loops
	p.last_eop = t.eop
	m.gs.cur.q = 0x3f800000
	if t.loops == 0 do return
	if t.flg <= .Reg_List && t.pre do gspriv_write_gs(m, 0, t.prim)
	open(p, t.flg, t.nreg == 0 ? 16 : t.nreg, high)
}

// Sends the PATH1 packet from quadword `quad` of a data memory on, until it ends or the memory has been wrapped once.
gif_kick :: proc(m: ^Machine, data: []u32, quad: u32) {
	quads := u32(len(data) / 4)
	p := &m.gif.path[0]
	q := quad
	for n: u32 = 0; n < quads; {
		if runs(p) {
			run := min(p.left, quads - n, quads - q)
			packed_run(m, 0, data[q * 4:][:run * 4])
			n += run
			q = (q + run) & (quads - 1)
		} else {
			put(m, 0, data[q * 4:][:4])
			n += 1
			q = (q + 1) & (quads - 1)
		}
		if p.left == 0 && p.last_eop do break
	}
}

@(private = "file")
packed_run :: proc(m: ^Machine, i: int, src: []u32) {
	p := &m.gif.path[i]
	gs_packed_run(&m.gs, src, p.regs, p.nreg, p.index)
	advance(p, u32(len(src) / 4))
}

@(private = "file")
packed_data :: proc(m: ^Machine, i: int, word, high: u64) {
	d := next_descriptor(&m.gif.path[i])
	// a register has x or red in its lowest bits
	x := word & 0xffff
	y := word >> 32 & 0xffff
	adc := high & (1 << 47) != 0
	fog := high >> 36 & 0xff
	z := high >> 4 & 0xffffff
	xy := x | y << 16
	switch d {
	case 0: gspriv_write_gs(m, 0, word & 0x7ff)
	case 1:
		c := transmute([16]u8)[2]u64{word, high}
		rgba := transmute(u32)[4]u8{c[0], c[4], c[8], c[12]}
		gspriv_write_gs(m, 1, u64(rgba) | u64(m.gs.cur.q) << 32)
	case 2:
		gspriv_write_gs(m, 2, word)
		m.gs.cur.q = u32(high)
	case 3: gspriv_write_gs(m, 3, word & 0x3fff | (word >> 32 & 0x3fff) << 16)
	case 4, 12: gspriv_write_gs(m, adc ? 12 : d, xy | z << 32 | fog << 56)
	case 5, 13: gspriv_write_gs(m, adc ? 13 : d, xy | high << 32)
	case 6 ..= 9: gspriv_write_gs(m, d, word)
	case 10: gspriv_write_gs(m, 10, fog << 56)
	case 14: gspriv_write_gs(m, u32(high & 0xff), word)
	}
}

@(private = "file")
value :: proc(m: ^Machine, i: int, v: u64) {
	d := next_descriptor(&m.gif.path[i])
	if d <= 0x0d && d != 0x0b do gspriv_write_gs(m, d, v)
}

// ---- PATH3 ----

gif_path3_put :: proc(m: ^Machine, q: [2]u64) {
	g := &m.gif
	if g.wait_count == 0 && !path3_holds(g) {
		gif_sent_quad(&g.sent[2], q[0])
		gif_send_quad(m, 2, q)
		return
	}
	if g.wait_count < 16 {
		g.wait[(g.wait_at + g.wait_count) & 15] = q
		g.wait_count += 1
	}
}

// Takes quadwords from memory. Returns how many; 0 when the next must go through `gif_path3_put`.
gif_path3_quads :: proc(m: ^Machine, src: []u32) -> u32 {
	g := &m.gif
	if g.wait_count > 0 || path3_holds(g) do return 0
	n := gif_sent_follow(&g.sent[2], src, masked(g))
	gif_send(m, 2, src[:n * 4])
	return n
}

// Sends the queued data on once the mask is lifted, and lets the DMA continue.
gif_path3_resume :: proc(m: ^Machine) {
	g := &m.gif
	for g.wait_count > 0 && !path3_holds(g) {
		q := g.wait[g.wait_at]
		g.wait_at = (g.wait_at + 1) & 15
		g.wait_count -= 1
		gif_sent_quad(&g.sent[2], q[0])
		gif_send_quad(m, 2, q)
	}
	if gif_path3_can_put(g) do dmac_service_channel(m, .Gif)
}

// ---- registers ----

gif_read :: proc(m: ^Machine, a: u32) -> u32 {
	// the drawing has the paths
	if a & 0xfff0 >= 0x3040 do gspriv_sync(m)
	g := &m.gif
	last := g.last_path
	switch a & 0xfff0 {
	case 0x3010: return g.mode
	case 0x3020:
		// a packet of PATH1 has ended with its program
		active: u32 = g.sent[1].left > 0 ? 2 : g.sent[2].left > 0 ? 3 : 0
		return g.mode & 5 | (g.vif_mask ? 2 : 0) | g.ctrl & 8 | (g.wait_count > 0 ? 0x40 : 0) | (active != 0 ? 0x200 : 0) | active << 10 | g.wait_count << 24
	case 0x3040: return u32(g.tag_low)
	case 0x3050: return u32(g.tag_low >> 32)
	case 0x3060: return u32(g.tag_high)
	case 0x3070: return u32(g.tag_high >> 32)
	case 0x3080: return last == 0 ? 0 : loops_left(&g.path[last - 1]) & 0x7fff | g.path[last - 1].index << 16
	case 0x3090: return loops_left(&g.path[2]) & 0x7fff
	case 0x30a0: return last == 3 ? u32(g.tag_low) : 0
	}
	return 0
}

gif_write :: proc(m: ^Machine, a, size: u32, v: u64) {
	g := &m.gif
	if a >= 0x10006000 {
		if quad_write(&g.fifo, a, size, v) do gif_path3_put(m, g.fifo.q)
		return
	}
	switch a & 0xfff0 {
	case 0x3000:
		g.ctrl = u32(v) & 8
		if v & 1 != 0 {
			gspriv_sync(m)
			for i in 0 ..< 3 do gif_path_reset(g, i)
			gif_paths_follow(g)
			g.vif_mask = false
			g.mode = 0
		}
		gif_path3_resume(m)
	case 0x3010:
		g.mode = u32(v) & 5
		gif_path3_resume(m)
	}
}
