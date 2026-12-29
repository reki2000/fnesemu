// VIF0 and VIF1, which decode the commands of their DMA channels and FIFOs. What they do not model is described in vif.dart.
package ps2

import "core:slice"

@(private = "file")
Vif_Stat :: enum u32 {
	Stop       = 8, // VSS
	Force      = 9, // VFS
	Interrupted = 10, // VIS
	Interrupt  = 11,
	Error1     = 13,
}

@(private = "file")
STALLS :: 0x2700
@(private = "file")
HELD_ROOM :: 4096

// A VIF code, as its command byte and fields.
@(private = "file")
Code :: bit_field u32 {
	imm:       u32  | 16,
	num:       u32  | 8,
	cmd:       u32  | 7,
	interrupt: bool | 1,
}

// The mask value of one field of an UNPACK.
@(private = "file")
Write_Mode :: enum u32 {
	Data,
	Row,
	Column,
	Protect,
}

Vif :: struct {
	stat, fbrst, err, mark, code:    u32,
	cl, wl, mode, mask:              u32,
	itops, base, ofst, tops:         u32,
	itop, top:                       u32,
	fdr:                             bool,
	// the VIF waits at FLUSHA
	waiting:                         bool,
	// STP was written and the VIF stalls after the current code
	stop:                            bool,
	// TOPS is BASE + OFST
	dbf:                             bool,
	row, col:                        [4]u32,
	left, cmd, num, imm:             u32,
	buf:                             [1024]u32,
	count:                           u32,
	quad:                            [4]u32,
	quad_count:                      u32,
	// the bits of a vector of the last UNPACK
	vector_bits:                     u32,
	fifo:                            Quad,
	// the words that arrived while the VIF could not take them
	held:                            [HELD_ROOM]u32,
	held_at, held_count:             u32,
}

vif_state :: proc(v: ^Vif, s: ^State, name: string) {
	st_section(s, name)
	st_count(s, 22)
	st_ints(s, &v.stat, &v.fbrst, &v.err, &v.mark, &v.code, &v.cl, &v.wl, &v.mode, &v.mask, &v.itops, &v.base)
	st_ints(s, &v.ofst, &v.tops, &v.itop, &v.top, &v.left, &v.cmd, &v.num, &v.imm, &v.count, &v.quad_count, &v.vector_bits)
	st_flags(s, &v.fdr, &v.waiting, &v.stop, &v.dbf)
	st_array(s, v.row[:])
	st_array(s, v.col[:])
	st_array(s, v.buf[:])
	st_array(s, v.quad[:])
	quad_state(&v.fifo, s)
	v.held_count = u32(st_length(s, int(v.held_count), HELD_ROOM))
	for i in 0 ..< v.held_count do st_int(s, &v.held[(v.held_at + i) & (HELD_ROOM - 1)])
}

vif_reset :: proc(v: ^Vif) {
	v.held_count, v.left, v.count, v.quad_count, v.stat, v.mode = 0, 0, 0, 0, 0, 0
	v.waiting, v.stop = false, false
	v.cl, v.wl = 1, 1
}

@(private = "file")
hold :: proc(v: ^Vif, w: u32) {
	if v.held_count == HELD_ROOM do return
	v.held[(v.held_at + v.held_count) & (HELD_ROOM - 1)] = w
	v.held_count += 1
}

@(private = "file")
hold_first :: proc(v: ^Vif, w: u32) {
	if v.held_count == HELD_ROOM do return
	v.held_at = (v.held_at - 1) & (HELD_ROOM - 1)
	v.held[v.held_at] = w
	v.held_count += 1
}

vif_can_put :: proc(v: ^Vif) -> bool {
	return !v.waiting && v.stat & STALLS == 0
}

@(private = "file")
is_direct :: proc(v: ^Vif) -> bool {
	return v.cmd == 0x50 || v.cmd == 0x51
}

@(private = "file")
expect_words :: proc(v: ^Vif, words: u32) {
	v.left = words
	v.count, v.quad_count = 0, 0
}

@(private = "file")
vectors :: proc(v: ^Vif) -> u32 {
	return v.num == 0 ? 256 : v.num
}

// The vectors that read data; a filling write reads only the first CL of each WL.
@(private = "file")
data_vectors :: proc(v: ^Vif) -> u32 {
	n := vectors(v)
	if v.cl >= v.wl do return n
	return n / v.wl * v.cl + min(n % v.wl, v.cl)
}

@(private = "file")
begin_unpack :: proc(v: ^Vif) {
	// the bits of a vector
	v.vector_bits = v.cmd & 3 == 3 ? 16 : ((v.cmd >> 2 & 3) + 1) * (32 >> (v.cmd & 3))
	expect_words(v, (data_vectors(v) * v.vector_bits + 31) >> 5)
}

// The vectors or doublewords that UNPACK or MPG has not received yet.
@(private = "file")
num_left :: proc(v: ^Vif) -> u32 {
	if v.left == 0 do return 0
	if v.cmd == 0x4a do return (v.left + 1) >> 1 & 0xff
	if v.cmd & 0x60 != 0x60 || v.vector_bits == 0 do return 0
	return (v.left * 32 + v.vector_bits - 1) / v.vector_bits & 0xff
}

// One component of 32, 16 or 8 bits at a byte offset, sign-extended unless `plain`. `size` is 0, 1 or 2 in that order.
@(private = "file")
component :: #force_inline proc(src: []u8, index, size: u32, plain: bool) -> u32 {
	switch size {
	case 0: return load(src, int(index) * 4, u32)
	case 1:
		h := load(src, int(index) * 2, u16)
		return plain ? u32(h) : u32(i32(i16(h)))
	}
	b := src[index]
	return plain ? u32(b) : u32(i32(i8(b)))
}

// Writes the data of an UNPACK into the data memory of its VU.
@(private = "file")
unpack :: proc(v: ^Vif, src: []u32, data: []u32, second: bool) {
	comps := (v.cmd >> 2 & 3) + 1
	size := v.cmd & 3
	plain := v.imm & 0x4000 != 0
	addr := v.imm & 0x3ff
	if v.imm & 0x8000 != 0 && second do addr += v.tops
	masked := v.cmd & 16 != 0
	span := v.wl == 0 ? 1 : v.wl
	cycle := max(v.cl, span)
	filling := v.cl < span
	whole := u32(len(data) / 4)
	source := slice.to_bytes(src)
	x: [4]u32
	k: u32
	for i in 0 ..< vectors(v) {
		slot := i % span
		at := ((addr + i / span * cycle + slot) & (whole - 1)) * 4
		to := data[at:][:4]
		j := min(slot, 3)
		if filling && slot >= v.cl {
			for &t, c in to {
				#partial switch masked ? mask_field(v, j, u32(c)) : .Data {
				case .Row: t = v.row[c]
				case .Column: t = v.col[j]
				}
			}
			continue
		}
		n := k
		k += 1
		if size == 3 {
			raw := component(source, n * 2, 1, true)
			value := plain ? raw : u32(i32(i16(raw)))
			for c in 0 ..< 3 do x[c] = (value >> (5 * uint(c)) & 31) << 3
			x.w = (value >> 15 & 1) << 7
		} else {
			first := n * comps
			for c in u32(0) ..< 4 {
				x[c] = c < comps || comps == 1 ? component(source, comps == 1 ? first : first + c, size, plain) : 0
			}
		}
		for &t, c in to {
			switch masked ? mask_field(v, j, u32(c)) : .Data {
			case .Data:
				sum := x[c]
				if v.mode != 0 {
					sum += v.row[c]
					if v.mode == 2 do v.row[c] = sum
				}
				t = sum
			case .Row: t = v.row[c]
			case .Column: t = v.col[j]
			case .Protect:
			}
		}
	}
}

@(private = "file")
mask_field :: proc(v: ^Vif, j, c: u32) -> Write_Mode {
	return Write_Mode(v.mask >> (2 * (j * 4 + c)) & 3)
}

@(private = "file")
read_register :: proc(v: ^Vif, offset, limit: u32) -> u32 {
	k := offset >> 4 & 3
	switch offset & 0xff0 {
	case 0x000:
		return v.stat | u32(v.left > 0) | u32(v.waiting) << 3 | u32(v.dbf) << 7 | u32(v.fdr) << 23 | min((v.held_count + 3) >> 2, limit) << 24
	case 0x020: return v.err
	case 0x030: return v.mark
	case 0x040: return v.cl | v.wl << 8
	case 0x050: return v.mode
	case 0x060: return num_left(v)
	case 0x070: return v.mask
	case 0x080: return v.code
	case 0x090: return v.itops
	case 0x0a0: return v.base
	case 0x0b0: return v.ofst
	case 0x0c0: return v.tops
	case 0x0d0: return v.itop
	case 0x0e0: return v.top
	case 0x100, 0x110, 0x120, 0x130: return v.row[k]
	case 0x200, 0x210, 0x220, 0x230: return v.col[k]
	}
	return 0
}

vif_put :: proc(m: ^Machine, n: int, q: [2]u64) {
	v := &m.vif[n]
	words := transmute([4]u32)q
	if v.left >= 4 && vif_can_put(v) && v.held_count == 0 {
		if is_direct(v) {
			if v.quad_count == 0 {
				gif_sent_quad(&m.gif.sent[1], q[0])
				gif_send_quad(m, 1, q)
				v.left -= 4
				if v.left == 0 do done(m, n)
				return
			}
		} else {
			copy(v.buf[v.count:], words[:])
			v.count += 4
			v.left -= 4
			if v.left == 0 {
				buffered(m, n)
				done(m, n)
			}
			return
		}
	}
	for w in words do word(m, n, w)
}

vif_put_tag :: proc(m: ^Machine, n: int, high: u64) {
	word(m, n, u32(high))
	word(m, n, u32(high >> 32))
}

// Takes quadwords from memory. Returns how many; 0 when the next must go through `vif_put`.
vif_quads :: proc(m: ^Machine, n: int, src: []u32) -> u32 {
	v := &m.vif[n]
	if len(src) == 0 || !vif_can_put(v) || v.held_count != 0 do return 0
	end := u32(len(src))
	pos: u32
	for pos < end {
		if !vif_can_put(v) || v.held_count != 0 {
			for ; pos & 3 != 0; pos += 1 do hold(v, src[pos])
			break
		}
		left := v.left
		avail := end - pos
		if left == 0 {
			w := src[pos]
			pos += 1
			if w == 0 && v.stat & (1 << u32(Vif_Stat.Interrupt)) == 0 && !v.stop {
				v.code, v.imm, v.num, v.cmd = 0, 0, 0, 0
			} else {
				process(m, n, w)
			}
			continue
		}
		if is_direct(v) {
			if v.quad_count == 0 && left >= 4 && avail >= 4 {
				count := min(left, avail) >> 2
				part := src[pos:][:count * 4]
				gif_sent_follow(&m.gif.sent[1], part, false)
				gif_send(m, 1, part)
				pos += count * 4
				v.left = left - count * 4
				if v.left == 0 do done(m, n)
			} else {
				pos += 1
				process(m, n, src[pos - 1])
			}
			continue
		}
		if v.count == 0 && avail >= left {
			finish(m, n, src[pos:][:left])
			pos += left
			v.left = 0
			done(m, n)
			continue
		}
		take := min(left, avail)
		copy(v.buf[v.count:], src[pos:][:take])
		v.count += take
		pos += take
		v.left = left - take
		if v.left == 0 {
			buffered(m, n)
			done(m, n)
		}
	}
	return pos >> 2
}

// Continues after FLUSHA when PATH3 is idle.
vif_resume_flush :: proc(m: ^Machine, n: int) {
	if !m.vif[n].waiting || m.dma.gif_finishing do return
	m.vif[n].waiting = false
	drain(m, n)
}

@(private = "file")
drain :: proc(m: ^Machine, n: int) {
	v := &m.vif[n]
	for v.held_count > 0 && vif_can_put(v) {
		w := v.held[v.held_at]
		v.held_at = (v.held_at + 1) & (HELD_ROOM - 1)
		v.held_count -= 1
		process(m, n, w)
	}
}

@(private = "file")
word :: proc(m: ^Machine, n: int, w: u32) {
	v := &m.vif[n]
	if !vif_can_put(v) || v.held_count != 0 {
		hold(v, w)
	} else {
		process(m, n, w)
	}
}

@(private = "file")
process :: proc(m: ^Machine, n: int, w: u32) {
	v := &m.vif[n]
	if v.left == 0 {
		if v.stat & (1 << u32(Vif_Stat.Interrupt)) != 0 && w >> 24 & 0x7f != 7 {
			// the code after an interrupt bit waits for STC
			v.stat |= 1 << u32(Vif_Stat.Interrupted)
			hold_first(v, w)
			return
		}
		decode_code(m, n, w)
		if v.left == 0 do done(m, n)
		return
	}
	if is_direct(v) {
		v.quad[v.quad_count] = w
		v.quad_count += 1
		if v.quad_count == 4 {
			v.quad_count = 0
			q := transmute([2]u64)v.quad
			gif_sent_quad(&m.gif.sent[1], q[0])
			gif_send_quad(m, 1, q)
		}
	} else {
		v.buf[v.count] = w
		v.count += 1
	}
	v.left -= 1
	if v.left == 0 {
		buffered(m, n)
		done(m, n)
	}
}

// Ends a code: raises its interrupt, and stalls for a STP.
@(private = "file")
done :: proc(m: ^Machine, n: int) {
	v := &m.vif[n]
	if v.stop {
		v.stop = false
		v.stat |= 1 << u32(Vif_Stat.Stop)
	}
	if !on(v.code, 31) || v.err & 1 != 0 do return
	v.stat |= 1 << u32(Vif_Stat.Interrupt)
	intc_raise(&m.intc, INT_VIF0 + u32(n))
}

@(private = "file")
decode_code :: proc(m: ^Machine, n: int, w: u32) {
	v := &m.vif[n]
	c := Code(w)
	imm := c.imm
	v.code, v.imm, v.num, v.cmd = w, imm, c.num, c.cmd
	// VIF0 skips the codes that only VIF1 defines
	if n == 0 {
		switch c.cmd {
		case 0x02, 0x03, 0x06, 0x11, 0x13, 0x15, 0x50, 0x51: return
		}
	}
	switch c.cmd {
	case 0x00, 0x10, 0x11:
	case 0x01: v.cl, v.wl = imm & 0xff, imm >> 8
	case 0x04: v.itops = imm & 0x3ff
	case 0x05: v.mode = imm & 3
	case 0x07:
		v.mark = imm
		v.stat |= 0x40
	case 0x14, 0x15: program(m, n, imm)
	case 0x17: program(m, n, VU_CONTINUE)
	case 0x02:
		v.ofst = imm & 0x3ff
		v.dbf = false
		v.tops = v.base
	case 0x03: v.base = imm & 0x3ff
	case 0x06:
		m.gif.vif_mask = imm & 0x8000 != 0
		gif_path3_resume(m)
	case 0x13: v.waiting = m.dma.gif_finishing
	case 0x20: expect_words(v, 1)
	case 0x30, 0x31: expect_words(v, 4)
	case 0x4a: expect_words(v, vectors(v) * 2)
	case 0x50, 0x51: expect_words(v, (imm == 0 ? 65536 : imm) * 4)
	case:
		// UNPACK formats 3, 7 and 11 are undefined
		format := c.cmd & 15
		if c.cmd & 0x60 == 0x60 && format != 3 && format != 7 && format != 11 {
			begin_unpack(v)
		} else if v.err & 4 == 0 {
			v.stat |= 1 << u32(Vif_Stat.Error1)
		}
	}
}

// MSCAL, MSCALF and MSCNT.
@(private = "file")
program :: proc(m: ^Machine, n: int, address: u32) {
	v := &m.vif[n]
	if n == 1 {
		v.top = v.tops
		v.dbf = !v.dbf
		v.tops = v.dbf ? v.base + v.ofst : v.base
	}
	v.itop = v.itops
	if n == 1 {
		vus_start_second(m, address)
	} else {
		vus_start(m, 0, address, v.top, v.itop)
	}
}

// Runs the code whose data is complete in `buf`.
@(private = "file")
buffered :: proc(m: ^Machine, n: int) {
	finish(m, n, m.vif[n].buf[:m.vif[n].count])
}

// Runs the code with its data.
@(private = "file")
finish :: proc(m: ^Machine, n: int, src: []u32) {
	v := &m.vif[n]
	// the data of VIF1 is work of the drawing
	if n == 1 && v.cmd != 0x20 do delivery_work(&m.delivery)
	switch v.cmd {
	case 0x20: v.mask = src[0]
	case 0x30: copy(v.row[:], src)
	case 0x31: copy(v.col[:], src)
	case 0x4a:
		base := v.imm * 2
		for w, k in src do vu_write_micro(&m.vu[n], base + u32(k), w)
	case 0x50, 0x51:
	case: unpack(v, src, m.vu[n].data, n == 1)
	}
}

vif_write :: proc(m: ^Machine, n: int, offset, value: u32) {
	v := &m.vif[n]
	k := offset >> 4 & 3
	switch offset & 0xff0 {
	case 0x000: v.fdr = on(value, 23)
	case 0x010:
		if on(value, 0) do vif_reset(v)
		v.fbrst = value
		if on(value, 1) do v.stat |= 1 << u32(Vif_Stat.Force)
		if on(value, 2) {
			if v.left == 0 {
				v.stat |= 1 << u32(Vif_Stat.Stop)
			} else {
				v.stop = true
			}
		}
		if on(value, 3) {
			v.stat &~= 0x3f00
			v.stop = false
			drain(m, n)
			dmac_service_channel(m, Dma_Id(n))
		}
	case 0x020: v.err = value & 7
	case 0x030:
		v.mark = value & 0xffff
		v.stat &~= 0x40
	case 0x100, 0x110, 0x120, 0x130:
		if n == 1 do gspriv_sync(m)
		v.row[k] = value
	case 0x200, 0x210, 0x220, 0x230:
		if n == 1 do gspriv_sync(m)
		v.col[k] = value
	}
}

// The value of a register. The data of VIF1 has 16 quadwords of FIFO and that of VIF0 8.
vif_read :: proc(m: ^Machine, a: u32) -> u32 {
	n := a >= 0x10003c00 ? 1 : 0
	// the drawing has the rows and the columns
	if n == 1 && a & 0x300 != 0 do gspriv_sync(m)
	return read_register(&m.vif[n], a & 0x3ff, n == 0 ? 8 : 16)
}
