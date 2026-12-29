// The IPU: decodes MPEG-1 and MPEG-2 using ISO/IEC 11172-2 and 13818-2. The sources of its behavior are named in ipu.dart. Commands wait for missing input and retry when it arrives: a step that runs out of data returns false, which `or_return` passes up, and its effects on the stream are taken back.
package ps2

import "core:math"
import "core:slice"

@(private = "file")
DCT_END :: 0xfe
@(private = "file")
DCT_ESCAPE :: 0xff
@(private = "file")
IN_ROOM :: 65536
@(private = "file")
OUT_ROOM :: 524288
@(private = "file")
CODE_ROOM :: 409600
@(private = "file")
BUSY_BIT :: u64(1) << 63

// IPU_CMD.CODE.
@(private = "file")
Command :: enum u32 {
	BCLR,
	IDEC,
	BDEC,
	VDEC,
	FDEC,
	SETIQ,
	SETVQ,
	CSC,
	PACK,
	SETTH,
}

Ipu :: struct {
	idp, cbp, picture:        u32,
	command, option, result:  u32,
	in_len:                   u32,
	bit, step_bit:            i64,
	want_quads:               u32,
	read_high:                u64,
	th0, th1:                 i32,
	left, qsc:                u32,
	alternate, vlc1:          bool,
	nonlinear, mpeg1:         bool,
	ecd, scd:                 bool,
	busy, running:            bool,
	idle, skip:               bool,
	// the bits from `bit` that the last step ran out of data before
	stall:                    i64,
	need_end, reach:          i64,
	in_cap:                   u32,
	dc:                       [3]i32,
	intra_q, inter_q:         [64]u8,
	vq:                       [16]u16,
	block:                    [64]i32,
	mb:                       [384]i16,
	fifo:                     Quad,
	pending:                  [256]u64,
	pending_count:            u32,
	out_at, out_count:        u32,
	input:                    [IN_ROOM + 16]u8,
	out:                      [OUT_ROOM]u64,
	// where the table of each kind of code starts, and the entries by the next bits
	table_at:                 [13]u32,
	codes:                    [CODE_ROOM]u32,
}

ipu_power_on :: proc(x: ^Ipu) {
	x.idle = true
	x.in_cap = 4096
	// the lookup tables of the codes
	at: u32
	for &first, t in x.table_at {
		first = at
		width := vlc_index_bits[t]
		for i in vlc_from[t] ..< vlc_from[t + 1] {
			e := vlc_entry[i]
			n := u32(1) << (width - e & 0xff)
			slice.fill(x.codes[at + vlc_at[i]:][:n], e)
		}
		at += 1 << width
	}
}

ipu_state :: proc(x: ^Ipu, s: ^State) {
	st_section(s, "ipu")
	st_count(s, 15)
	st_ints(s, &x.idp, &x.cbp, &x.picture, &x.command, &x.option, &x.result, &x.in_len)
	st_ints(s, &x.bit, &x.step_bit)
	st_int(s, &x.want_quads)
	st_int(s, &x.read_high)
	st_ints(s, &x.th0, &x.th1)
	st_ints(s, &x.left, &x.qsc)
	st_flags(s, &x.alternate, &x.vlc1, &x.nonlinear, &x.mpeg1, &x.ecd, &x.scd, &x.busy, &x.running, &x.idle, &x.skip)
	x.in_len = u32(st_length(s, int(x.in_len), IN_ROOM))
	st_bytes(s, x.input[:x.in_len])
	if s.loading {
		x.in_cap = max(x.in_len, 4096)
		x.stall = 0
	}
	n := u32(st_length(s, int(x.out_count), OUT_ROOM))
	if s.loading do x.out_at, x.out_count = 0, n
	for i in 0 ..< n do st_int(s, &x.out[(x.out_at + i) & (OUT_ROOM - 1)])
	x.pending_count = u32(st_length(s, int(x.pending_count), len(x.pending)))
	for &v in x.pending[:x.pending_count] do st_int(s, &v)
	quad_state(&x.fifo, s)
	st_array(s, x.dc[:])
	st_array(s, x.intra_q[:])
	st_array(s, x.inter_q[:])
	st_array(s, x.vq[:])
	st_array(s, x.block[:])
	st_array(s, x.mb[:])
}

@(private = "file")
clear_input :: proc(x: ^Ipu) {
	x.in_len, x.want_quads = 0, 0
	x.bit, x.stall = 0, 0
}

@(private = "file")
reset :: proc(x: ^Ipu) {
	clear_input(x)
	x.out_count, x.pending_count = 0, 0
	x.busy, x.ecd, x.scd = false, false, false
	x.cbp, x.result = 0, 0
	x.idle = true
}

// the read position that the registers show
@(private = "file")
shown :: proc(x: ^Ipu) -> i64 {
	return x.stall > 0 && x.reach > x.bit ? x.reach : x.bit
}

@(private = "file")
input_quads :: proc(x: ^Ipu) -> i64 {
	return i64(x.in_len >> 4) - shown(x) >> 7
}

@(private = "file")
fp :: proc(x: ^Ipu) -> u32 {
	return u32(clamp(input_quads(x), 0, 2))
}

@(private = "file")
ifc :: proc(x: ^Ipu) -> u32 {
	return u32(clamp(input_quads(x) - i64(fp(x)), 0, 8))
}

@(private = "file")
ctrl :: proc(x: ^Ipu) -> u32 {
	v := ifc(x) | min(x.out_count >> 1, 8) << 4 | x.cbp << 8 | x.idp << 16 | x.picture << 24
	if x.ecd do v |= 1 << 14
	if x.scd do v |= 1 << 15
	if x.alternate do v |= 1 << 20
	if x.vlc1 do v |= 1 << 21
	if x.nonlinear do v |= 1 << 22
	if x.mpeg1 do v |= 1 << 23
	if x.busy do v |= 1 << 31
	return v
}

ipu_can_put :: proc(x: ^Ipu) -> bool {
	return input_quads(x) < i64(max(x.want_quads, 10))
}

// Takes a quadword into the input.
ipu_put :: proc(x: ^Ipu, q: [2]u64) {
	if x.in_len + 16 > x.in_cap {
		compact(x)
		if x.in_len + 16 > x.in_cap {
			if x.in_cap * 2 > IN_ROOM do return
			x.in_cap *= 2
		}
	}
	store(x.input[:], int(x.in_len), q)
	x.in_len += 16
}

// Drops the consumed quadwords.
@(private = "file")
compact :: proc(x: ^Ipu) {
	from := x.running && x.step_bit < x.bit ? x.step_bit : x.bit
	drop := from >> 7 << 4
	if drop <= 0 || drop > i64(x.in_len) do return
	copy(x.input[:], x.input[drop:x.in_len])
	x.in_len -= u32(drop)
	x.bit -= drop * 8
	x.step_bit -= drop * 8
	x.reach -= drop * 8
}

ipu_pop :: proc(x: ^Ipu) -> u64 {
	v := x.out[x.out_at]
	x.out_at = (x.out_at + 1) & (OUT_ROOM - 1)
	x.out_count -= 1
	return v
}

@(private = "file")
available :: proc(x: ^Ipu) -> i64 {
	return i64(x.in_len) * 8 - x.bit
}

// The next `n` (up to 32) bits; bits past the data read as 0.
@(private = "file")
peek :: proc(x: ^Ipu, n: u32) -> u32 {
	at := u64(x.bit >> 3)
	v: u64
	for i in u64(0) ..< 5 do v = v << 8 | u64(at + i < u64(x.in_len) ? x.input[at + i] : 0)
	skip := u64(x.bit & 7)
	return u32(v >> (40 - skip - u64(n)) & (u64(1) << n - 1))
}

@(private = "file")
reset_dc :: proc(x: ^Ipu) {
	x.dc = i32(1) << (7 + (x.mpeg1 ? 0 : x.idp))
}

@(private = "file")
emit :: proc(x: ^Ipu, v: u64) {
	x.pending[x.pending_count & 255] = v
	x.pending_count += 1
}

@(private = "file")
clip9 :: proc "contextless" (v: f64) -> i32 {
	return i32(clamp(v, -256, 255))
}

// The 8x8 inverse DCT, rounded and saturated to -256..=255.
@(private = "file")
idct :: proc(x: ^Ipu) {
	if slice.all_of(x.block[1:], 0) {
		x.block = clip9(math.round(f64(x.block[0]) / 8))
		return
	}
	t: [64]f64 = ---
	for v in 0 ..< 8 {
		for col in 0 ..< 8 {
			s := 0.0
			for u in 0 ..< 8 {
				if f := x.block[v * 8 + u]; f != 0 do s += f64(f) * ipu_basis[col * 8 + u]
			}
			t[v * 8 + col] = s
		}
	}
	for col in 0 ..< 8 {
		for y in 0 ..< 8 {
			s := 0.0
			for v in 0 ..< 8 do s += t[v * 8 + col] * ipu_basis[y * 8 + v]
			x.block[y * 8 + col] = clip9(math.round(s))
		}
	}
}

@(private = "file")
clip8 :: proc "contextless" (v: i32) -> i32 {
	return clamp(v, 0, 255)
}

@(private = "file")
to_rgb16 :: proc "contextless" (rgb: [3]i32, alpha: u32, d: i32) -> u32 {
	red := u32(clip8(rgb.r + d) >> 3)
	green := u32(clip8(rgb.g + d) >> 3)
	blue := u32(clip8(rgb.b + d) >> 3)
	return red | green << 5 | blue << 10 | (alpha != 0 ? 0x8000 : 0)
}

// Converts a macroblock of 8-bit Y, Cb and Cr to RGB32 or RGB16.
@(private = "file")
convert :: proc(x: ^Ipu, rgb16, dither, signed: bool) {
	word: u64
	used: u32
	for y in 0 ..< 16 {
		for col in 0 ..< 16 {
			c := (y >> 1) * 8 + col >> 1
			l := (i32(x.mb[y * 16 + col]) - 16) * 76309
			cb := i32(x.mb[256 + c]) - 128
			cr := i32(x.mb[320 + c]) - 128
			rgb := [3]i32{l + 104597 * cr, l - 25675 * cb - 53279 * cr, l + 132201 * cb}
			for &v in rgb do v = clip8((v + 0x8000) >> 16)
			alpha: u32 = 0x80
			switch {
			case rgb.r < x.th0 && rgb.g < x.th0 && rgb.b < x.th0: alpha = 0
			case rgb.r < x.th1 && rgb.g < x.th1 && rgb.b < x.th1: alpha = 0x40
			}
			if signed {
				for &v in rgb do v = (v - 128) & 0xff
			}
			if rgb16 {
				d := dither ? ipu_dither[(y & 3) * 4 + col & 3] : 0
				word |= u64(to_rgb16(rgb, alpha, d)) << used
				used += 16
			} else {
				word |= u64(u32(rgb.r) | u32(rgb.g) << 8 | u32(rgb.b) << 16 | alpha << 24) << used
				used += 32
			}
			if used == 64 {
				emit(x, word)
				word, used = 0, 0
			}
		}
	}
}

// The index of the closest color of the VQ table.
@(private = "file")
nearest :: proc(x: ^Ipu, rgb: [3]i32) -> u32 {
	best: u32
	distance := i32(1) << 30
	for c, i in x.vq {
		entry := RGBA5551(c)
		delta := [3]i32{i32(entry.r), i32(entry.g), i32(entry.b)} * 8 - rgb
		squares := delta * delta
		if d := squares.r + squares.g + squares.b; d < distance {
			distance = d
			best = u32(i)
		}
	}
	return best
}

// ---- registers ----

ipu_read :: proc(m: ^Machine, a, size: u32) -> u64 {
	ipu_service(m)
	x := &m.ipu
	switch a & 0xff {
	case 0x00:
		if x.idle && !x.busy && available(x) >= 32 do return u64(peek(x, 32))
		return u64(x.result) | (size == 8 && x.busy ? BUSY_BIT : 0)
	case 0x04: return x.busy ? 0x80000000 : 0
	case 0x10: return u64(ctrl(x))
	case 0x20: return u64(shown(x) & 0x7f) | u64(ifc(x)) << 8 | u64(fp(x)) << 16
	case 0x30:
		fill(m, 32)
		ready := available(x) >= 32
		return u64(peek(x, 32)) | (size == 8 && !ready ? BUSY_BIT : 0)
	case 0x34: return available(x) >= 32 ? 0 : 0x80000000
	}
	return 0
}

ipu_write :: proc(m: ^Machine, a, v: u32) {
	x := &m.ipu
	switch a & 0xff {
	case 0x00: start(m, v)
	case 0x10:
		if on(v, 30) {
			// a reset during a command raises the interrupt
			was := x.busy
			reset(x)
			if was do intc_raise(&m.intc, INT_IPU)
		}
		x.idp = v >> 16 & 3
		x.alternate, x.vlc1 = on(v, 20), on(v, 21)
		x.nonlinear, x.mpeg1 = on(v, 22), on(v, 23)
		x.picture = v >> 24 & 7
	}
}

ipu_read_fifo :: proc(m: ^Machine, a: u32) -> u64 {
	x := &m.ipu
	if a & 8 != 0 do return x.read_high
	if x.out_count == 0 {
		x.read_high = 0
		return 0
	}
	low_half := ipu_pop(x)
	x.read_high = ipu_pop(x)
	return low_half
}

ipu_write_fifo :: proc(m: ^Machine, a, size: u32, v: u64) {
	if a < 0x10007010 do return
	if quad_write(&m.ipu.fifo, a, size, v) {
		ipu_put(&m.ipu, m.ipu.fifo.q)
		ipu_service(m)
	}
}

// ---- bit reader ----

// Asks DMA for data until `n` bits are in the buffer.
@(private = "file")
fill :: proc(m: ^Machine, n: i64) {
	x := &m.ipu
	if available(x) >= n do return
	x.want_quads = u32((x.bit + n + 127) >> 7 - x.bit >> 7)
	dmac_service_ipu(m)
	x.want_quads = 0
}

// Records how far a step that runs out of data wanted to read. Returns false for the caller to pass on.
@(private = "file")
under :: proc(x: ^Ipu, n: u32) -> bool {
	x.need_end = x.bit + i64(n)
	x.reach = x.bit
	return false
}

@(private = "file")
need :: proc(m: ^Machine, n: u32) -> bool {
	x := &m.ipu
	if available(x) >= i64(n) do return true
	fill(m, i64(n))
	return available(x) >= i64(n) || under(x, n)
}

@(private = "file")
take :: proc(m: ^Machine, n: u32) -> (v: u32, ok: bool) {
	if n == 0 do return 0, true
	need(m, n) or_return
	v = peek(&m.ipu, n)
	m.ipu.bit += i64(n)
	return v, true
}

@(private = "file")
discard :: proc(m: ^Machine, n: u32) -> bool {
	need(m, n) or_return
	m.ipu.bit += i64(n)
	return true
}

// The entry of the next code of a table; `found` is false when no code matches.
@(private = "file")
code :: proc(m: ^Machine, table: u32) -> (e: u32, found: bool, ok: bool) {
	x := &m.ipu
	width := vlc_index_bits[table]
	fill(m, i64(width))
	e = x.codes[x.table_at[table] + peek(x, width)]
	if e == 0 {
		if available(x) < i64(width) do return 0, false, under(x, width)
		return 0, false, true
	}
	discard(m, e & 0xff) or_return
	return e, true, true
}

// ---- commands ----

@(private = "file")
start :: proc(m: ^Machine, v: u32) {
	x := &m.ipu
	x.command = v >> 28
	x.option = v & 0x0fffffff
	x.busy = true
	x.stall = 0
	x.ecd, x.scd, x.idle = false, false, false
	x.left = v & 0x7ff
	x.qsc = v >> 16 & 31
	// IDEC and BDEC skip FB bits before their first step
	if Command(x.command) == .IDEC || Command(x.command) == .BDEC do x.skip = true
	ipu_service(m)
}

@(private = "file")
drain :: proc(m: ^Machine) {
	if m.ipu.out_count > 1 do dmac_service_ipu(m)
}

// Runs the command as far as the data allows.
ipu_service :: proc(m: ^Machine) {
	x := &m.ipu
	if !x.busy || x.running {
		if !x.busy do drain(m)
		return
	}
	x.running = true
	defer {
		x.running = false
		drain(m)
	}
	if x.stall > 0 {
		fill(m, x.stall)
		if available(x) < x.stall do return
		x.stall = 0
	}
	for x.busy {
		x.step_bit = x.bit
		dc, skip := x.dc, x.skip
		done, ok := step(m)
		if !ok {
			x.stall = x.need_end - x.step_bit
			x.bit, x.dc, x.skip = x.step_bit, dc, skip
			x.pending_count = 0
			return
		}
		for v in x.pending[:x.pending_count] {
			x.out[(x.out_at + x.out_count) & (OUT_ROOM - 1)] = v
			x.out_count += 1
		}
		x.pending_count = 0
		if done {
			x.busy = false
			intc_raise(&m.intc, INT_IPU)
		}
	}
}

// One step of the command: a whole command, or one macroblock of IDEC, CSC and PACK. `done` when the command is done.
@(private = "file")
step :: proc(m: ^Machine) -> (done: bool, ok: bool) {
	x := &m.ipu
	option := x.option
	fb := option & 0x3f
	#partial switch Command(x.command) {
	case .BCLR:
		clear_input(x)
		x.bit = i64(option & 0x7f)
		x.idle = true
	case .IDEC: return idec(m)
	case .BDEC: bdec(m) or_return
	case .VDEC:
		discard(m, fb) or_return
		vdec(m) or_return
	case .FDEC:
		discard(m, fb) or_return
		need(m, 32) or_return
		x.result = peek(x, 32)
	case .SETIQ:
		discard(m, fb) or_return
		to := on(option, 27) ? &x.inter_q : &x.intra_q
		for pos in ipu_zigzag do to[pos] = u8(take(m, 8) or_return)
	case .SETVQ:
		for &color in x.vq {
			low_byte := take(m, 8) or_return
			high_byte := take(m, 8) or_return
			color = u16(low_byte | high_byte << 8)
		}
	case .CSC: return csc(m)
	case .PACK: return pack(m)
	case .SETTH: x.th0, x.th1 = i32(option & 0x1ff), i32(option >> 16 & 0x1ff)
	}
	return true, true
}

@(private = "file")
vdec :: proc(m: ^Machine) -> bool {
	x := &m.ipu
	picture := x.picture == 0 ? 0 : x.picture > 4 ? 3 : x.picture - 1
	table: u32
	switch x.option >> 26 & 3 {
	case 0: table = VLC_MBAI
	case 1: table = VLC_MB_TYPE + picture
	case 2: table = VLC_MOTION
	case: table = VLC_DM
	}
	e, found := code(m, table) or_return
	if !found {
		x.ecd = true
		x.result = 0
		return true
	}
	x.result = (e & 0xff) << 16 | e >> 16
	return true
}

// ---- macroblocks ----

// BDEC: one macroblock as 16-bit values.
@(private = "file")
bdec :: proc(m: ^Machine) -> bool {
	x := &m.ipu
	option := x.option
	if x.skip {
		discard(m, option & 0x3f) or_return
		x.skip = false
	}
	if on(option, 26) do reset_dc(x)
	intra := on(option, 27)
	cbp: u32 = 0x3f
	if !intra {
		e, found := code(m, VLC_CBP) or_return
		if !found {
			x.ecd = true
			return true
		}
		cbp = e >> 16
	}
	x.cbp = cbp
	macroblock(m, intra, cbp, x.qsc, false) or_return
	for w in transmute([96]u64)x.mb do emit(x, w)
	return true
}

// Decodes the coded blocks of a macroblock into `mb`: the luminance as a 16x16 raster, then Cb and Cr. With `field` the luminance blocks hold the two fields and are interleaved into frame lines.
@(private = "file")
macroblock :: proc(m: ^Machine, intra: bool, cbp, qsc: u32, field_dct: bool) -> bool {
	x := &m.ipu
	for b in 0 ..< 6 {
		if cbp & (32 >> u32(b)) == 0 {
			x.block = 0
		} else {
			decode_block(m, u32(b), intra, qsc) or_return
			idct(x)
		}
		if b < 4 {
			x0 := (b & 1) * 8
			for y in 0 ..< 8 {
				row := field_dct ? b >> 1 + y * 2 : (b >> 1) * 8 + y
				for &to, k in x.mb[row * 16 + x0:][:8] do to = i16(x.block[y * 8 + k])
			}
		} else {
			base := b == 4 ? 256 : 320
			for &to, k in x.mb[base:][:64] do to = i16(x.block[k])
		}
	}
	return true
}

// Decodes and dequantises block `b` into `block`.
@(private = "file")
decode_block :: proc(m: ^Machine, b: u32, intra: bool, qsc: u32) -> bool {
	x := &m.ipu
	x.block = 0
	mpeg1 := x.mpeg1
	alternate := x.alternate && !mpeg1
	scale := x.nonlinear && !mpeg1 ? ipu_nonlinear[qsc & 31] : i32(qsc) * 2
	i: u32
	sum: i32
	if intra {
		c := b < 4 ? 0 : b - 3
		e, found := code(m, c == 0 ? VLC_DC_LUMA : VLC_DC_CHROMA) or_return
		if !found {
			x.ecd = true
			return true
		}
		size := e >> 16
		diff: i32
		if size > 0 {
			diff = i32(take(m, size) or_return)
			if diff < i32(1) << (size - 1) do diff -= i32(1) << size - 1
		}
		x.dc[c] += diff
		sum = x.dc[c] * (mpeg1 ? 8 : i32(8) >> x.idp)
		x.block[0] = sum
		i = 1
	}
	table: u32 = intra && x.vlc1 && !mpeg1 ? VLC_DCT1 : VLC_DCT0
	first := !intra
	for {
		e, found := code(m, first ? VLC_DCT0_FIRST : table) or_return
		if !found {
			x.ecd = true
			break
		}
		first = false
		run := e >> 8 & 0xff
		level := i32(e) >> 16
		if run == DCT_END do break
		if run == DCT_ESCAPE {
			run = take(m, 6) or_return
			if mpeg1 {
				level = i32(take(m, 8) or_return)
				switch {
				case level == 0: level = i32(take(m, 8) or_return)
				case level == 0x80: level = i32(take(m, 8) or_return) - 256
				case level > 0x80: level -= 256
				}
			} else {
				level = i32(take(m, 12) or_return)
				if level >= 0x800 do level -= 0x1000
			}
		}
		i += run
		if i > 63 {
			x.ecd = true
			break
		}
		pos := alternate ? ipu_alternate[i] : ipu_zigzag[i]
		i += 1
		q := i32(intra ? x.intra_q[pos] : x.inter_q[pos])
		doubled := intra ? 2 * level : 2 * level + (level > 0 ? 1 : -1)
		v := doubled * q * scale / 32
		if mpeg1 && v & 1 == 0 && v != 0 do v -= v > 0 ? 1 : -1
		v = clamp(v, -2048, 2047)
		x.block[pos] = v
		sum += v
	}
	// MPEG-2 mismatch control
	if !mpeg1 && sum & 1 == 0 do x.block[63] ~= 1
	return true
}

// One macroblock of an I-picture slice, converted to RGB. `done` at the end of the slice.
@(private = "file")
idec :: proc(m: ^Machine) -> (done: bool, ok: bool) {
	x := &m.ipu
	option := x.option
	if x.skip {
		discard(m, option & 0x3f) or_return
		reset_dc(x)
		x.skip = false
	}
	// macroblock_address_increment with stuffing and escapes
	for {
		e, found := code(m, VLC_MBAI) or_return
		if !found {
			x.ecd = true
			return true, true
		}
		if e >> 16 < 0x22 do break
	}
	kind, found := code(m, VLC_MB_TYPE) or_return
	if !found {
		x.ecd = true
		return true, true
	}
	field_dct := false
	if on(option, 24) do field_dct = (take(m, 1) or_return) == 1
	qsc := x.qsc
	if kind >> 16 & 16 != 0 do qsc = take(m, 5) or_return
	macroblock(m, true, 0x3f, qsc, field_dct) or_return
	x.cbp = 0x3f
	for &v in x.mb do v = i16(clip8(i32(v)))
	convert(x, on(option, 27), on(option, 26), on(option, 25))
	// the slice ends at the next start code: 23 zero bits
	need(m, 23) or_return
	ended := peek(x, 23) == 0
	if ended do x.scd = true
	x.qsc = qsc
	return ended, true
}

@(private = "file")
csc :: proc(m: ^Machine) -> (done: bool, ok: bool) {
	x := &m.ipu
	if x.left == 0 do return true, true
	for &v in x.mb do v = i16(take(m, 8) or_return)
	convert(x, on(x.option, 27), on(x.option, 26), false)
	x.left -= 1
	return x.left == 0, true
}

// PACK: a macroblock of RGB32 to RGB16 or to 4-bit indices of the VQ color table.
@(private = "file")
pack :: proc(m: ^Machine) -> (done: bool, ok: bool) {
	x := &m.ipu
	if x.left == 0 do return true, true
	rgb16 := on(x.option, 27)
	dither := on(x.option, 26)
	word: u64
	used: u32
	for p in 0 ..< 256 {
		rgb: [3]i32
		for &v in rgb do v = i32(take(m, 8) or_return)
		a := take(m, 8) or_return
		if rgb16 {
			d := dither ? ipu_dither[(p >> 4 & 3) * 4 + p & 3] : 0
			word |= u64(to_rgb16(rgb, a, d)) << used
			used += 16
		} else {
			word |= u64(nearest(x, rgb)) << used
			used += 4
		}
		if used == 64 {
			emit(x, word)
			word, used = 0, 0
		}
	}
	x.left -= 1
	return x.left == 0, true
}
