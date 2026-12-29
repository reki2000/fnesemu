// The two VUs. The timing rules and what is not verified are described in vu.dart. A micro program runs to its end when it starts.
package ps2

import "base:intrinsics"
import "core:math"
import "core:slice"

// the registers of one word
@(private = "file")
S_I :: 0
@(private = "file")
S_Q :: 1
@(private = "file")
S_R :: 2
@(private = "file")
S_STATUS :: 3
@(private = "file")
S_MAC :: 4
@(private = "file")
S_CLIP :: 5

@(private = "file")
FMAC_LATENCY :: 4
@(private = "file")
ALL_CYCLES :: i64(0x4000000000000000)

// A micro instruction of either pipeline.
@(private = "file")
Micro :: bit_field u32 {
	op:   u32 | 6,
	fd:   u32 | 5,
	fs:   u32 | 5,
	ft:   u32 | 5,
	mask: u32 | 4,
	top:  u32 | 7,
}

// The code of an instruction of the special group: its bits 6 to 10, then 0 and 1.
@(private = "file")
special_code :: proc(m: Micro) -> u32 {
	return m.fd << 2 | m.op & 3
}

// the field selectors of a scalar operand
@(private = "file")
fsf_of :: proc(m: Micro) -> u32 {
	return u32(m) >> 21 & 3
}

@(private = "file")
ftf_of :: proc(m: Micro) -> u32 {
	return u32(m) >> 23 & 3
}

// Whether a field mask, which has x in its highest bit, has lane `c`.
@(private = "file")
has_lane :: #force_inline proc "contextless" (mask: u32, c: int) -> bool {
	return mask & (8 >> uint(c)) != 0
}

// The fields of fs and of ft that an upper instruction reads.
@(private = "file")
upper_reads :: proc(i: Micro) -> (fs, ft: u32) {
	col := u32(8) >> (i.op & 3)
	m := i.mask
	switch i.op {
	case 0 ..= 0x1b: return m, col
	case 0x1c ..= 0x27: return m, 0
	case 0x2e: return 14, 14
	case 0x28 ..= 0x2d, 0x2f: return m, m
	case 0x3c ..= 0x3f:
		switch i.fd {
		case 0 ..= 3, 6: return m, col
		case 4, 5, 8, 9: return m, 0
		case 7:
			if i.op & 3 == 3 do return 14, 1
			return m, 0
		case 10: return m, i.op & 3 == 3 ? 0 : m
		case 11:
			switch i.op & 3 {
			case 2: return 14, 14
			case 3: return 0, 0
			}
			return m, m
		}
	}
	return 0, 0
}

// What a pair waits for: up to four registers with the fields that are read, and the pending results.
@(private = "file")
Stall :: struct {
	regs: [4]struct {
		reg, fields: u32,
	},
	n:    int,
	q, p: bool,
}

@(private = "file")
stall_add :: proc(s: ^Stall, reg, fields: u32) {
	if reg == 0 || fields == 0 do return
	s.regs[s.n] = {reg, fields}
	s.n += 1
}

@(private = "file")
decode_pair :: proc(upper: Micro, lower_word: u32) -> (s: Stall) {
	i := Micro(u32(upper) >> 31 != 0 ? 0 : lower_word)
	fs, ft := upper_reads(upper)
	stall_add(&s, upper.fs, fs)
	stall_add(&s, upper.ft, ft)
	op := u32(i) >> 25
	if op == 1 {
		stall_add(&s, i.fs, i.mask)
	} else if op == 0x40 && u32(i) & 0x3c == 0x3c {
		fsf, ftf := u32(8) >> fsf_of(i), u32(8) >> ftf_of(i)
		switch code := special_code(i); code {
		case 0x30, 0x35, 0x37: stall_add(&s, i.fs, i.mask)
		case 0x31: stall_add(&s, i.fs, (i.mask << 3 | i.mask >> 1) & 15)
		case 0x3c, 0x42, 0x43: stall_add(&s, i.fs, fsf)
		case 0x38, 0x3a:
			stall_add(&s, i.fs, fsf)
			stall_add(&s, i.ft, ftf)
			s.q = true
		case 0x39:
			stall_add(&s, i.ft, ftf)
			s.q = true
		case 0x3b: s.q = true
		case 0x7b: s.p = true
		case 0x70 ..= 0x75: stall_add(&s, i.fs, 14)
		case 0x76: stall_add(&s, i.fs, 15)
		case:
			if code >= 0x78 do stall_add(&s, i.fs, fsf)
		}
	}
	return
}

// The next value of R: a shift register of 23 bits in the mantissa of a float from 1 to 2.
@(private = "file")
next_random :: proc(r: u32) -> u32 {
	feedback := (r >> 4 ~ r >> 22) & 1
	return 0x3f800000 | (r << 1 | feedback) & 0x7fffff
}

// The MAC flag bits of lane `c`: overflow, underflow, sign and zero from the top, with x in the highest bit of each group.
@(private = "file")
mac_bits :: #force_inline proc "contextless" (c: int, image, cause: u32) -> u32 {
	at := uint(3 - c)
	m := image >> 31 << (4 + at)
	if image & 0x7fffffff == 0 do m |= 1 << at
	if cause & FPU_CAUSE_U != 0 do m |= 0x100 << at
	if cause & FPU_CAUSE_O != 0 do m |= 0x1000 << at
	return m
}

// The lane selected by a destination mask, where x has priority.
@(private = "file")
mask_lane :: proc(mask: u32) -> u32 {
	return min(u32(intrinsics.count_leading_zeros(u8(mask))) - 4, 3)
}

// The status flag after MAC results of which the last is `mac` and all together have the bits `all`.
@(private = "file")
status_of :: proc(status, mac, all: u32) -> u32 {
	st := status & 0xff0
	for k in uint(0) ..< 4 {
		if mac >> (4 * k) & 15 != 0 do st |= 1 << k
		if all >> (4 * k) & 15 != 0 do st |= 0x40 << k
	}
	return st
}

@(private = "file")
Fmac :: enum {
	Add,
	Sub,
	Madd,
	Msub,
	Max,
	Mini,
	Mul,
}

// The second operand of an FMAC instruction: one lane of ft, Q, I, or ft lane by lane.
@(private = "file")
Column :: distinct u32
@(private = "file")
Source :: enum {
	Q,
	I,
	Vector,
}
@(private = "file")
Operand :: union {
	Column,
	Source,
}

Flags :: struct {
	ready:     i64,
	mac, clip: Maybe(u32),
}

// The upper instruction of a pair: its flags and its VF result, which is written after the lower one.
Upper :: struct {
	reg, mask: u32,
	mac, clip: Maybe(u32),
	res:       [4]u32,
}

Vu :: struct {
	code, data:           []u32,
	// VU1 has the program memory of 4096 words and its own paths to the GIF.
	second:               bool,
	vf:                   [32][4]u32,
	acc:                  [4]u32,
	vi:                   [16]u16,
	scalar:               [8]u32,
	// the cycle at which each field of a VF register holds its newest value
	ready:                [32][4]i64,
	p, pc, cmsar0:        u32,
	top, itop:            u32,
	running, ending:      bool,
	// a micro program runs, so Q and the VF results are delayed
	micro:                bool,
	q_busy, p_busy:       bool,
	cycles:               i64,
	// the pair to branch to after the next one
	pending:              Maybe(u32),
	// the address of an XGKICK that goes to the GIF after the next pair
	kick:                 Maybe(u32),
	q_value, p_value:     u32,
	q_ready, p_ready:     i64,
	// The flag results that are on their way, in the order of their issue.
	flag_head, flag_count: u32,
	flags:                [16]Flags,
	// the upper instruction that runs
	up:                   Upper,
	// at least the latest cycle in `ready` of each register
	reg_ready:            [32]i64,
}

@(private = "file")
pairs_mask :: proc(v: ^Vu) -> u32 {
	return u32(len(v.code) / 2) - 1
}

@(private = "file")
top_quad :: proc(v: ^Vu) -> u32 {
	return u32(len(v.data) / 4) - 1
}

vu_i :: #force_inline proc "contextless" (v: ^Vu, n: u32) -> u32 {
	return u32(v.vi[n & 15])
}

vu_set_i :: #force_inline proc "contextless" (v: ^Vu, n, x: u32) {
	v.vi[n & 15] = u16(x)
}

vu_reset :: proc(v: ^Vu) {
	v.vf = {}
	v.vf[0][3] = 0x3f800000
	v.ready, v.reg_ready = {}, {}
	v.vi, v.acc, v.scalar = {}, {}, {}
	v.scalar[S_Q], v.scalar[S_R] = 0x3f800000, 0x3f800000
	v.pc, v.p = 0, 0
	v.running, v.ending = false, false
	v.q_busy, v.p_busy = false, false
	v.pending, v.kick = nil, nil
	v.flag_count = 0
}

@(private = "file")
or_minus_one :: proc(x: Maybe(u32)) -> i32 {
	v, ok := x.?
	return ok ? i32(v) : -1
}

@(private = "file")
optional :: proc(x: i32) -> Maybe(u32) {
	if x < 0 do return nil
	return u32(x)
}

vu_state :: proc(v: ^Vu, s: ^State) {
	st_section(s, v.second ? "vu1" : "vu0")
	st_array(s, v.code)
	st_array(s, v.data)
	st_array(s, slice.to_bytes(v.vf[:]))
	st_array(s, v.vi[:])
	st_array(s, v.acc[:])
	st_array(s, slice.to_bytes(v.ready[:]))

	// the queued flags are three arrays in the state, with -1 for none
	ready: [16]i64
	mac, clip: [16]i32
	for f, k in v.flags do ready[k], mac[k], clip[k] = f.ready, or_minus_one(f.mac), or_minus_one(f.clip)
	st_array(s, ready[:])
	st_array(s, mac[:])
	st_array(s, clip[:])
	if s.loading {
		for &f, k in v.flags do f = {ready[k], optional(mac[k]), optional(clip[k])}
	}

	st_count(s, 17)
	st_ints(s, &v.scalar[S_I], &v.scalar[S_Q], &v.scalar[S_R], &v.p, &v.scalar[S_MAC], &v.scalar[S_STATUS], &v.scalar[S_CLIP], &v.pc, &v.cmsar0)
	st_int(s, &v.cycles)
	pending := or_minus_one(v.pending)
	st_int(s, &pending)
	v.pending = optional(pending)
	st_int(s, &v.q_value)
	st_int(s, &v.q_ready)
	st_int(s, &v.p_value)
	st_int(s, &v.p_ready)
	st_ints(s, &v.flag_head, &v.flag_count)
	st_flags(s, &v.running, &v.ending, &v.micro, &v.q_busy, &v.p_busy)
	if s.loading {
		for &latest, k in v.reg_ready {
			f := v.ready[k]
			latest = max(0, f.x, f.y, f.z, f.w)
		}
	}
}

vu_write_micro :: proc(v: ^Vu, word, value: u32) {
	v.code[word & u32(len(v.code) - 1)] = value
}

// ---- the results on their way ----

@(private = "file")
finish_division :: proc(v: ^Vu) {
	if !v.q_busy do return
	v.scalar[S_Q] = v.q_value
	v.q_busy = false
}

@(private = "file")
finish_efu :: proc(v: ^Vu) {
	if !v.p_busy do return
	v.p = v.p_value
	v.p_busy = false
}

@(private = "file")
set_p :: proc(v: ^Vu, x: f64, latency: i64) {
	r, _ := encode(x)
	if !v.micro {
		v.p = r
		return
	}
	if v.p_busy {
		v.cycles = max(v.cycles, v.p_ready)
		finish_efu(v)
	}
	v.p_busy = true
	v.p_value = r
	v.p_ready = v.cycles - 1 + latency
}

@(private = "file")
set_q :: proc(v: ^Vu, r: u32, latency: i64) {
	if !v.micro {
		v.scalar[S_Q] = r
		return
	}
	if v.q_busy {
		v.cycles = max(v.cycles, v.q_ready)
		finish_division(v)
	}
	v.q_busy = true
	v.q_value = r
	v.q_ready = v.cycles - 1 + latency
}

@(private = "file")
queue_flags :: proc(v: ^Vu, f: Flags) {
	if v.flag_count == 16 do commit_flags(v, ALL_CYCLES)
	v.flags[(v.flag_head + v.flag_count) & 15] = f
	v.flag_count += 1
}

// Applies the queued flag results that are visible at cycle `now`.
@(private = "file")
commit_flags :: proc(v: ^Vu, now: i64) {
	for v.flag_count > 0 {
		f := v.flags[v.flag_head]
		if f.ready > now do return
		apply_flags(v, f.mac, f.clip)
		v.flag_head = (v.flag_head + 1) & 15
		v.flag_count -= 1
	}
}

@(private = "file")
apply_flags :: proc(v: ^Vu, mac, clip: Maybe(u32)) {
	if x, ok := mac.?; ok {
		v.scalar[S_MAC] = x
		v.scalar[S_STATUS] = status_of(v.scalar[S_STATUS], x, x)
	}
	if x, ok := clip.?; ok do v.scalar[S_CLIP] = (v.scalar[S_CLIP] << 6 | x) & 0xffffff
}

vu_settle :: proc(v: ^Vu) {
	v.micro = false
	commit_flags(v, ALL_CYCLES)
	finish_division(v)
	finish_efu(v)
}

@(private = "file")
set_ready :: proc(v: ^Vu, reg, fields: u32, cycle: i64) {
	v.reg_ready[reg] = max(v.reg_ready[reg], cycle)
	for c in 0 ..< 4 {
		if has_lane(fields, c) do v.ready[reg][c] = cycle
	}
}

// The fields of a VF register that a lower instruction writes.
@(private = "file")
lowered :: proc(v: ^Vu, reg, mask: u32) {
	if reg != 0 do set_ready(v, reg, mask, v.cycles - 1 + FMAC_LATENCY)
}

// Waits for the operands of a pair.
@(private = "file")
wait_for_operands :: proc(v: ^Vu, upper: Micro, lower_word: u32) {
	d := decode_pair(upper, lower_word)
	t := v.cycles
	for r in d.regs[:d.n] {
		if v.reg_ready[r.reg] <= t do continue
		for c in 0 ..< 4 {
			if has_lane(r.fields, c) do t = max(t, v.ready[r.reg][c])
		}
	}
	if d.q && v.q_busy do t = max(t, v.q_ready)
	if d.p && v.p_busy do t = max(t, v.p_ready)
	v.cycles = t
}

// Runs one pair. Returns the address of an XGKICK for the GIF.
vu_step :: proc(v: ^Vu) -> (kick: Maybe(u32)) {
	lower_word, upper_word := v.code[v.pc * 2], v.code[v.pc * 2 + 1]
	target := v.pending
	v.pending = nil
	// the pair after an XGKICK can still store the last quadword
	kick = v.kick
	v.kick = nil
	was_ending := v.ending
	up := Micro(upper_word)
	wait_for_operands(v, up, lower_word)
	if v.q_busy && v.cycles >= v.q_ready do finish_division(v)
	if v.p_busy && v.cycles >= v.p_ready do finish_efu(v)
	if v.flag_count > 0 && v.flags[v.flag_head].ready <= v.cycles do commit_flags(v, v.cycles)
	issued := v.cycles
	v.cycles += 1
	if on(upper_word, 30) do v.ending = true

	// the high instruction reads before the lower one writes
	writes := upper(v, up)
	mac, clip := v.up.mac, v.up.clip
	if on(upper_word, 31) {
		v.scalar[S_I] = lower_word
	} else {
		lower(v, Micro(lower_word))
	}
	if writes && v.up.reg != 0 {
		write_result(v)
		set_ready(v, v.up.reg, v.up.mask, issued + FMAC_LATENCY)
	}
	if mac != nil || clip != nil do queue_flags(v, {issued + FMAC_LATENCY, mac, clip})
	v.vi[0] = 0
	v.pc = (target.? or_else v.pc + 1) & pairs_mask(v)
	if was_ending do v.running = false
	return
}

@(private = "file")
write_result :: proc(v: ^Vu) {
	for c in 0 ..< 4 {
		if has_lane(v.up.mask, c) do v.vf[v.up.reg][c] = v.up.res[c]
	}
}

// ---- high instructions ----

// Runs the high instruction. Its VF result, when there is one, is left for `write_result` and it returns true.
@(private = "file")
upper :: proc(v: ^Vu, m: Micro) -> bool {
	v.up = {reg = m.fd, mask = m.mask, res = v.up.res}
	column := Operand(Column(m.op & 3))
	switch m.op {
	case 0x00 ..= 0x03: fmac(v, .Add, column, m, false)
	case 0x04 ..= 0x07: fmac(v, .Sub, column, m, false)
	case 0x08 ..= 0x0b: fmac(v, .Madd, column, m, false)
	case 0x0c ..= 0x0f: fmac(v, .Msub, column, m, false)
	case 0x10 ..= 0x13: fmac(v, .Max, column, m, false)
	case 0x14 ..= 0x17: fmac(v, .Mini, column, m, false)
	case 0x18 ..= 0x1b: fmac(v, .Mul, column, m, false)
	case 0x1c: fmac(v, .Mul, .Q, m, false)
	case 0x1d: fmac(v, .Max, .I, m, false)
	case 0x1e: fmac(v, .Mul, .I, m, false)
	case 0x1f: fmac(v, .Mini, .I, m, false)
	case 0x20: fmac(v, .Add, .Q, m, false)
	case 0x21: fmac(v, .Madd, .Q, m, false)
	case 0x22: fmac(v, .Add, .I, m, false)
	case 0x23: fmac(v, .Madd, .I, m, false)
	case 0x24: fmac(v, .Sub, .Q, m, false)
	case 0x25: fmac(v, .Msub, .Q, m, false)
	case 0x26: fmac(v, .Sub, .I, m, false)
	case 0x27: fmac(v, .Msub, .I, m, false)
	case 0x28: fmac(v, .Add, .Vector, m, false)
	case 0x29: fmac(v, .Madd, .Vector, m, false)
	case 0x2a: fmac(v, .Mul, .Vector, m, false)
	case 0x2b: fmac(v, .Max, .Vector, m, false)
	case 0x2c: fmac(v, .Sub, .Vector, m, false)
	case 0x2d: fmac(v, .Msub, .Vector, m, false)
	case 0x2e: outer_product(v, m, false)
	case 0x2f: fmac(v, .Mini, .Vector, m, false)
	case: return upper_special(v, m)
	}
	return true
}

@(private = "file")
operand :: #force_inline proc(v: ^Vu, b: Operand, ft: u32, c: int) -> u32 {
	switch s in b {
	case Column: return v.vf[ft][s]
	case Source:
		switch s {
		case .Q: return v.scalar[S_Q]
		case .I: return v.scalar[S_I]
		case .Vector:
		}
	}
	return v.vf[ft][c]
}

@(private = "file")
fmac :: proc(v: ^Vu, kind: Fmac, b: Operand, m: Micro, to_acc: bool) {
	// the operands are read before the accumulator or a result changes
	second: [4]u32
	for &x, c in second do x = operand(v, b, m.ft, c)
	if kind == .Max || kind == .Mini {
		for c in 0 ..< 4 {
			if !has_lane(m.mask, c) do continue
			a := v.vf[m.fs][c]
			x, y := decode(a), decode(second[c])
			v.up.res[c] = (kind == .Max ? x >= y : x <= y) ? a : second[c]
		}
		return
	}
	mac: u32
	for c in 0 ..< 4 {
		// a lane outside the mask is neither written nor flagged
		if !has_lane(m.mask, c) do continue
		x, y := decode(v.vf[m.fs][c]), decode(second[c])
		value: f64
		#partial switch kind {
		case .Add: value = x + y
		case .Sub: value = x - y
		case .Madd: value = decode(v.acc[c]) + x * y
		case .Msub: value = decode(v.acc[c]) - x * y
		case: value = x * y
		}
		image, cause := encode(value)
		mac |= mac_bits(c, image, cause)
		if to_acc {
			v.acc[c] = image
		} else {
			v.up.res[c] = image
		}
	}
	v.up.mac = mac
}

// OPMSUB, or OPMULA with `to_acc`: lane c reads the lanes (c + 1) % 3 of fs and (c + 2) % 3 of ft.
@(private = "file")
outer_product :: proc(v: ^Vu, m: Micro, to_acc: bool) {
	mac: u32
	for c in 0 ..< 3 {
		p := decode(v.vf[m.fs][(c + 1) % 3]) * decode(v.vf[m.ft][(c + 2) % 3])
		image, cause := encode(to_acc ? p : decode(v.acc[c]) - p)
		mac |= mac_bits(c, image, cause)
		if to_acc {
			v.acc[c] = image
		} else {
			v.up.res[c] = image
		}
	}
	v.up.mask = 14
	v.up.mac = mac
}

@(private = "file")
upper_special :: proc(v: ^Vu, m: Micro) -> bool {
	col := Operand(Column(m.op & 3))
	switch m.fd {
	case 0: fmac(v, .Add, col, m, true)
	case 1: fmac(v, .Sub, col, m, true)
	case 2: fmac(v, .Madd, col, m, true)
	case 3: fmac(v, .Msub, col, m, true)
	case 6: fmac(v, .Mul, col, m, true)
	case 4, 5: // ITOF and FTOI
		v.up.reg = m.ft
		scales := [4]f64{1, 16, 4096, 32768}
		scale := scales[m.op & 3]
		for &res, c in v.up.res {
			x := v.vf[m.fs][c]
			if m.fd == 4 {
				res, _ = encode(f64(i32(x)) / scale)
			} else {
				res = saturate(math.trunc(decode(x) * scale))
			}
		}
		return true
	case:
		switch special_code(m) {
		case 0x1c: fmac(v, .Mul, .Q, m, true)
		case 0x1d: // ABS
			v.up.reg = m.ft
			for &res, c in v.up.res do res = v.vf[m.fs][c] & 0x7fffffff
			return true
		case 0x1e: fmac(v, .Mul, .I, m, true)
		case 0x1f: // CLIP
			w := abs(decode(v.vf[m.ft][3]))
			clip: u32
			for c in 0 ..< 3 {
				x := decode(v.vf[m.fs][c])
				if x > w do clip |= 1 << uint(c * 2)
				if x < 0.0 - w do clip |= 2 << uint(c * 2)
			}
			v.up.clip = clip
		case 0x20: fmac(v, .Add, .Q, m, true)
		case 0x21: fmac(v, .Madd, .Q, m, true)
		case 0x22: fmac(v, .Add, .I, m, true)
		case 0x23: fmac(v, .Madd, .I, m, true)
		case 0x24: fmac(v, .Sub, .Q, m, true)
		case 0x25: fmac(v, .Msub, .Q, m, true)
		case 0x26: fmac(v, .Sub, .I, m, true)
		case 0x27: fmac(v, .Msub, .I, m, true)
		case 0x28: fmac(v, .Add, .Vector, m, true)
		case 0x29: fmac(v, .Madd, .Vector, m, true)
		case 0x2a: fmac(v, .Mul, .Vector, m, true)
		case 0x2c: fmac(v, .Sub, .Vector, m, true)
		case 0x2d: fmac(v, .Msub, .Vector, m, true)
		case 0x2e: outer_product(v, m, true)
		}
	}
	return false
}

// ---- lower instructions ----

@(private = "file")
address :: proc(v: ^Vu, base, offset: u32) -> u32 {
	return (base + offset) & top_quad(v)
}

@(private = "file")
quad_at :: proc(v: ^Vu, at: u32) -> ^[4]u32 {
	return (^[4]u32)(raw_data(v.data[at * 4:][:4]))
}

@(private = "file")
load_quad :: proc(v: ^Vu, reg, mask, at: u32) {
	if reg == 0 do return
	lowered(v, reg, mask)
	for x, c in quad_at(v, at) {
		if has_lane(mask, c) do v.vf[reg][c] = x
	}
}

@(private = "file")
store_quad :: proc(v: ^Vu, reg, mask, at: u32) {
	for &x, c in quad_at(v, at) {
		if has_lane(mask, c) do x = v.vf[reg][c]
	}
}

// Fills the fields of a quadword of the data memory with VI `n`.
@(private = "file")
store_int :: proc(v: ^Vu, n, mask, at: u32) {
	for &x, c in quad_at(v, at) {
		if has_lane(mask, c) do x = vu_i(v, n)
	}
}

@(private = "file")
splat :: proc(v: ^Vu, reg, mask, value: u32) {
	if reg == 0 do return
	for c in 0 ..< 4 {
		if has_lane(mask, c) do v.vf[reg][c] = value
	}
}

@(private = "file")
branch :: proc(v: ^Vu, to: u32) {
	v.pending = to & pairs_mask(v)
}

@(private = "file")
link :: proc(v: ^Vu, reg, to: u32) {
	vu_set_i(v, reg, v.pc + 2)
	branch(v, to)
}

// the low `bits` bits of a word as a signed number
@(private = "file")
signed_bits :: proc(word, bits: u32) -> u32 {
	return u32(i32(word << (32 - bits)) >> (32 - bits))
}

@(private = "file")
lower :: proc(v: ^Vu, m: Micro) {
	word := u32(m)
	it, fs, mask := m.ft, m.fs, m.mask
	imm := signed_bits(word, 11)
	imm15 := (mask << 11 | word & 0x7ff) & 0x7fff
	imm12 := word >> 10 & 0x800 | word & 0x7ff
	isv := vu_i(v, fs)
	signed := i16(isv)
	to := v.pc + 1 + imm
	status, clip, mac := v.scalar[S_STATUS], v.scalar[S_CLIP], v.scalar[S_MAC]
	switch word >> 25 {
	case 0x00: load_quad(v, it, mask, address(v, isv, imm))
	case 0x01: store_quad(v, fs, mask, address(v, vu_i(v, it), imm))
	case 0x04: vu_set_i(v, it, quad_at(v, address(v, isv, imm))[mask_lane(mask)])
	case 0x05: store_int(v, it, mask, address(v, isv, imm))
	case 0x08: vu_set_i(v, it, isv + imm15)
	case 0x09: vu_set_i(v, it, isv - imm15)
	case 0x10: vu_set_i(v, 1, u32(clip & 0xffffff == word & 0xffffff))
	case 0x11: v.scalar[S_CLIP] = word & 0xffffff
	case 0x12: vu_set_i(v, 1, u32(clip & word & 0xffffff != 0))
	case 0x13: vu_set_i(v, 1, u32((clip | word) & 0xffffff == 0xffffff))
	case 0x14: vu_set_i(v, it, u32(status & 0xfff == imm12))
	case 0x15: v.scalar[S_STATUS] = status & 0x3f | imm12 & 0xfc0
	case 0x16: vu_set_i(v, it, status & imm12)
	case 0x17: vu_set_i(v, it, status | imm12)
	case 0x18: vu_set_i(v, it, u32(mac == isv))
	case 0x1a: vu_set_i(v, it, mac & isv)
	case 0x1b: vu_set_i(v, it, mac | isv)
	case 0x1c: vu_set_i(v, it, clip & 0xfff)
	case 0x20: branch(v, to)
	case 0x21: link(v, it, to)
	case 0x24: branch(v, isv)
	case 0x25: link(v, it, isv)
	case 0x28: if vu_i(v, it) == isv do branch(v, to)
	case 0x29: if vu_i(v, it) != isv do branch(v, to)
	case 0x2c: if signed < 0 do branch(v, to)
	case 0x2d: if signed > 0 do branch(v, to)
	case 0x2e: if signed <= 0 do branch(v, to)
	case 0x2f: if signed >= 0 do branch(v, to)
	case 0x40: lower_special(v, m)
	}
}

@(private = "file")
lower_special :: proc(v: ^Vu, m: Micro) {
	word := u32(m)
	it, fs, mask, id := m.ft, m.fs, m.mask, m.fd
	a, b := vu_i(v, fs), vu_i(v, it)
	switch m.op {
	case 0x30: vu_set_i(v, id, a + b)
	case 0x31: vu_set_i(v, id, a - b)
	case 0x32: vu_set_i(v, it, a + signed_bits(word >> 6, 5))
	case 0x34: vu_set_i(v, id, a & b)
	case 0x35: vu_set_i(v, id, a | b)
	}
	if m.op < 0x3c do return
	top := top_quad(v)
	fsf := fsf_of(m)
	source := v.vf[fs][fsf]
	switch code := special_code(m); code {
	case 0x30: move_quad(v, it, mask, fs, 0)
	case 0x31: move_quad(v, it, mask, fs, 1)
	case 0x34:
		load_quad(v, it, mask, a & top)
		vu_set_i(v, fs, a + 1)
	case 0x35:
		store_quad(v, fs, mask, b & top)
		vu_set_i(v, it, b + 1)
	case 0x36:
		vu_set_i(v, fs, a - 1)
		load_quad(v, it, mask, vu_i(v, fs) & top)
	case 0x37:
		vu_set_i(v, it, b - 1)
		store_quad(v, fs, mask, vu_i(v, it) & top)
	case 0x38: div(v, decode(source), decode(v.vf[it][ftf_of(m)]))
	case 0x39:
		x := decode(v.vf[it][ftf_of(m)])
		v.scalar[S_STATUS] = v.scalar[S_STATUS] &~ 0x30 | (x < 0 ? 0x10 : 0)
		root, _ := encode(math.sqrt(abs(x)))
		set_q(v, root, 7)
	case 0x3a: rsqrt(v, decode(source), decode(v.vf[it][ftf_of(m)]))
	case 0x3c: vu_set_i(v, it, source)
	case 0x3d: splat(v, it, mask, u32(i32(i16(a))))
	case 0x3e: vu_set_i(v, it, quad_at(v, a & top)[mask_lane(mask)])
	case 0x3f: store_int(v, it, mask, a & top)
	case 0x40:
		v.scalar[S_R] = next_random(v.scalar[S_R])
		scalar_to(v, it, mask, v.scalar[S_R])
	case 0x41: scalar_to(v, it, mask, v.scalar[S_R])
	case 0x42: v.scalar[S_R] = 0x3f800000 | source & 0x7fffff
	case 0x43: v.scalar[S_R] = 0x3f800000 | (v.scalar[S_R] ~ source) & 0x7fffff
	case 0x64: scalar_to(v, it, mask, v.p)
	case 0x68: vu_set_i(v, it, v.top)
	case 0x69: vu_set_i(v, it, v.itop & 0x3ff)
	case 0x6c: v.kick = a & top
	case:
		if code >= 0x70 do efu(v, code, fs, fsf)
	}
}

// Copies the lanes of `from`, each from the lane `turn` places on.
@(private = "file")
move_quad :: proc(v: ^Vu, reg, mask, from: u32, turn: int) {
	lowered(v, reg, mask)
	if reg == 0 do return
	source := v.vf[from]
	for c in 0 ..< 4 {
		if has_lane(mask, c) do v.vf[reg][c] = source[(c + turn) & 3]
	}
}

@(private = "file")
scalar_to :: proc(v: ^Vu, reg, mask, value: u32) {
	lowered(v, reg, mask)
	splat(v, reg, mask, value)
}

@(private = "file")
div :: proc(v: ^Vu, a, b: f64) {
	st := v.scalar[S_STATUS] &~ 0x30
	v.scalar[S_STATUS] = st
	if b == 0 {
		v.scalar[S_STATUS] = st | (a == 0 ? 0x10 : 0x20)
		set_q(v, (a < 0 ? 0x80000000 : 0) | 0x7fffffff, 7)
		return
	}
	r, _ := encode(a / b)
	set_q(v, r, 7)
}

@(private = "file")
rsqrt :: proc(v: ^Vu, a, b: f64) {
	st := v.scalar[S_STATUS] &~ 0x30
	if b < 0 do st |= 0x10
	root := math.sqrt(abs(b))
	if root == 0 {
		v.scalar[S_STATUS] = st | (a == 0 ? 0x10 : 0x20)
		set_q(v, (a < 0 ? 0x80000000 : 0) | 0x7fffffff, 13)
		return
	}
	v.scalar[S_STATUS] = st
	r, _ := encode(a / root)
	set_q(v, r, 13)
}

@(private = "file")
efu :: proc(v: ^Vu, code, fs, fsf: u32) {
	x, y, z := decode(v.vf[fs][0]), decode(v.vf[fs][1]), decode(v.vf[fs][2])
	s := decode(v.vf[fs][fsf])
	squares := x * x + y * y + z * z
	switch code {
	case 0x70: set_p(v, squares, 11)
	case 0x71: set_p(v, 1.0 / squares, 18)
	case 0x72: set_p(v, math.sqrt(squares), 18)
	case 0x73: set_p(v, 1.0 / math.sqrt(squares), 24)
	case 0x74: set_p(v, atan(y / x), 54)
	case 0x75: set_p(v, atan(z / x), 54)
	case 0x76: set_p(v, x + y + z + decode(v.vf[fs][3]), 12)
	case 0x78: set_p(v, math.sqrt(abs(s)), 12)
	case 0x79: set_p(v, 1.0 / math.sqrt(abs(s)), 18)
	case 0x7a: set_p(v, 1.0 / s, 12)
	case 0x7c: set_p(v, sin(s), 29)
	case 0x7d: set_p(v, atan(s), 54)
	case 0x7e: set_p(v, exp(0.0 - s), 44)
	}
}

// ---- the macro instructions and the control registers ----

// Runs a COP2 macro instruction other than the calls of micro programs.
vu_macro :: proc(v: ^Vu, word: u32) {
	m := Micro(word)
	if (m.op >= 0x30 && m.op < 0x36) || (m.op >= 0x3c && m.fd >= 0x0c) {
		lower_special(v, m)
		v.vi[0] = 0
		return
	}
	if upper(v, m) && v.up.reg != 0 do write_result(v)
	apply_flags(v, v.up.mac, v.up.clip)
}

vu_read_control :: proc(v: ^Vu, r: u32) -> u32 {
	switch r {
	case 0 ..= 15: return vu_i(v, r)
	case 16: return v.scalar[S_STATUS]
	case 17: return v.scalar[S_MAC]
	case 18: return v.scalar[S_CLIP]
	case 20: return v.scalar[S_R]
	case 21: return v.scalar[S_I]
	case 22: return v.scalar[S_Q]
	case 27: return v.cmsar0
	}
	return 0
}

// Writes a control register other than FBRST and CMSAR1, which act on the machine.
vu_write_control :: proc(v: ^Vu, r, value: u32) {
	switch r {
	case 1 ..= 15: vu_set_i(v, r, value)
	case 16: v.scalar[S_STATUS] = value & 0xfff
	case 17: v.scalar[S_MAC] = value & 0xffff
	case 18: v.scalar[S_CLIP] = value & 0xffffff
	case 20: v.scalar[S_R] = value
	case 21: v.scalar[S_I] = value
	case 22:
		v.scalar[S_Q] = value
		v.q_busy = false
	case 27: v.cmsar0 = value & 0xffff
	}
}
