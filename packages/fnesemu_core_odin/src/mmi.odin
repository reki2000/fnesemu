// The packed instructions of the EE. HI and LO are 128 bits wide, with HI1 and LO1 as their upper halves. What they leave in the words that the manual does not specify is described in mmi.dart.
package ps2

import "base:intrinsics"
import "core:simd"

@(private = "file")
HI :: 0
@(private = "file")
LO :: 1
@(private = "file")
HI1 :: 2
@(private = "file")
LO1 :: 3

@(private = "file")
lanes :: #force_inline proc(e: ^Ee, n: u32, $V: typeid) -> V {
	return transmute(V)e.gpr[n]
}

// rs and rt as lanes of one vector type
@(private = "file")
operands :: #force_inline proc(e: ^Ee, i: Instruction, $V: typeid) -> (V, V) {
	return lanes(e, i.rs, V), lanes(e, i.rt, V)
}

@(private = "file")
set :: #force_inline proc(e: ^Ee, n: u32, v: $V) where size_of(V) == 16 {
	q := transmute([2]i64)v
	set128(e, n, q[0], q[1])
}

// Lane 2i of rd is lane base + i of rt, and lane 2i + 1 that of rs.
@(private = "file")
interleave :: proc(e: ^Ee, i: Instruction, $T: typeid, upper: bool) {
	N :: 16 / size_of(T)
	a, b := transmute([N]T)e.gpr[i.rs], transmute([N]T)e.gpr[i.rt]
	base := upper ? N / 2 : 0
	r: [N]T
	for k in 0 ..< N / 2 do r[2 * k], r[2 * k + 1] = b[base + k], a[base + k]
	set(e, i.rd, r)
}

// The even lanes of rt, then those of rs.
@(private = "file")
pack :: proc(e: ^Ee, i: Instruction, $T: typeid) {
	N :: 16 / size_of(T)
	a, b := transmute([N]T)e.gpr[i.rs], transmute([N]T)e.gpr[i.rt]
	r: [N]T
	for k in 0 ..< N / 2 do r[k], r[N / 2 + k] = b[2 * k], a[2 * k]
	set(e, i.rd, r)
}

// The lanes of rt in an order of 4 bits per lane, lane 0 lowest.
@(private = "file")
reorder :: proc(e: ^Ee, i: Instruction, $T: typeid, order: u32) {
	N :: 16 / size_of(T)
	b := transmute([N]T)e.gpr[i.rt]
	r: [N]T
	for &lane, k in r do lane = b[order >> (4 * uint(k)) & 15]
	set(e, i.rd, r)
}

// The bits after the sign bit that equal it.
@(private = "file")
leading_signs :: proc(v: i32) -> i64 {
	return i64(intrinsics.count_leading_zeros(v ~ (v >> 31))) - 1
}

// HI and LO, or HI1 and LO1, as one 64-bit accumulator.
@(private = "file")
accumulator :: proc(e: ^Ee, at: int) -> i64 {
	return e.mul[at] << 32 | i64(u32(e.mul[at + 1]))
}

@(private = "file")
with_low :: proc(v, l: i64) -> i64 {
	return v &~ 0xffffffff | i64(u32(l))
}

@(private = "file")
pair :: proc(high, l: i64) -> i64 {
	return with_low(high << 32, l)
}

@(private = "file")
clamp32 :: proc(v: i64) -> i64 {
	return clamp(v, i64(min(i32)), i64(max(i32)))
}

// The halfwords 0 and 2 of LO and of HI, or their saturated words.
@(private = "file")
halves :: proc(lo, hi: i64, saturated: bool) -> (r: i64) {
	for k in uint(0) ..< 4 {
		source := k < 2 ? lo : hi
		v := sext32(source >> ((k & 1) * 32))
		if saturated do v = clamp(v, i64(min(i16)), i64(max(i16)))
		r |= (v & 0xffff) << (16 * k)
	}
	return
}

@(private = "file")
pmfhl :: proc(e: ^Ee, i: Instruction) -> bool {
	hi, lo, hi1, lo1 := e.mul[HI], e.mul[LO], e.mul[HI1], e.mul[LO1]
	switch i.sa {
	case 0: set128(e, i.rd, pair(hi, lo), pair(hi1, lo1))
	case 1: set128(e, i.rd, pair(hi >> 32, lo >> 32), pair(hi1 >> 32, lo1 >> 32))
	case 2: set128(e, i.rd, clamp32(accumulator(e, 0)), clamp32(accumulator(e, 2)))
	case 3: set128(e, i.rd, halves(lo, hi, false), halves(lo1, hi1, false))
	case 4: set128(e, i.rd, halves(lo, hi, true), halves(lo1, hi1, true))
	case: return false
	}
	return true
}

// Sets words 0 and 2 of LO and HI and keeps the others.
@(private = "file")
set_even :: proc(e: ^Ee, v: [4]i64) {
	e.mul[LO] = with_low(e.mul[LO], v[0])
	e.mul[HI] = with_low(e.mul[HI], v[1])
	e.mul[LO1] = with_low(e.mul[LO1], v[2])
	e.mul[HI1] = with_low(e.mul[HI1], v[3])
}

// The products of the signed halfwords.
@(private = "file")
half_products :: proc(e: ^Ee, i: Instruction) -> (p: [8]i64) {
	a, b := transmute([8]i16)e.gpr[i.rs], transmute([8]i16)e.gpr[i.rt]
	for &v, k in p do v = i64(a[k]) * i64(b[k])
	return
}

// PMULTH (sign 0), PMADDH (1) and PMSUBH (-1).
@(private = "file")
half_multiply :: proc(e: ^Ee, i: Instruction, sign: i64) {
	p := half_products(e, i)
	old := [4]i64{e.mul[LO], e.mul[HI], e.mul[LO1], e.mul[HI1]}
	r: [8]i64
	for &v, k in r {
		o := old[k >> 1] >> (uint(k & 1) * 32)
		v = sign == 0 ? p[k] : o + sign * p[k]
	}
	e.mul[LO] = pair(r[1], r[0])
	e.mul[HI] = pair(r[3], r[2])
	e.mul[LO1] = pair(r[5], r[4])
	e.mul[HI1] = pair(r[7], r[6])
	set128(e, i.rd, pair(r[2], r[0]), pair(r[6], r[4]))
}

// PHMADH (sign 1) and PHMSBH (-1).
@(private = "file")
half_pairs :: proc(e: ^Ee, i: Instruction, sign: i64) {
	p := half_products(e, i)
	r: [4]i64
	for &v, k in r do v = p[2 * k + 1] + sign * p[2 * k]
	set_even(e, r)
	set128(e, i.rd, pair(r[1], r[0]), pair(r[3], r[2]))
}

@(private = "file")
divide_packed :: proc(e: ^Ee, i: Instruction) {
	a := transmute([4]i32)e.gpr[i.rs]
	d := i32((transmute([8]i16)e.gpr[i.rt])[0])
	q, r: [4]i32
	for k in 0 ..< 4 do q[k], r[k] = divide(a[k], d)
	e.mul[LO] = pair(i64(q[1]), i64(q[0]))
	e.mul[HI] = pair(i64(r[1]), i64(r[0]))
	e.mul[LO1] = pair(i64(q[3]), i64(q[2]))
	e.mul[HI1] = pair(i64(r[3]), i64(r[2]))
}

// The product of the low word of one half of rs and rt.
@(private = "file")
product :: proc(e: ^Ee, i: Instruction, half: int, signed: bool) -> i64 {
	a, b := e.gpr[i.rs][half], e.gpr[i.rt][half]
	if signed do return i64(i32(a)) * i64(i32(b))
	return i64(u64(u32(a)) * u64(u32(b)))
}

@(private = "file")
set_products :: proc(e: ^Ee, rd: u32, p0, p1: i64) {
	e.mul = {sext32(p0 >> 32), sext32(p0), sext32(p1 >> 32), sext32(p1)}
	set128(e, rd, p0, p1)
}

@(private = "file")
pmult :: proc(e: ^Ee, i: Instruction, signed: bool) {
	set_products(e, i.rd, product(e, i, 0, signed), product(e, i, 1, signed))
}

@(private = "file")
pmadd :: proc(e: ^Ee, i: Instruction, signed: bool, sign: i64) {
	set_products(e, i.rd, accumulator(e, 0) + sign * product(e, i, 0, signed), accumulator(e, 2) + sign * product(e, i, 1, signed))
}

@(private = "file")
madd :: proc(e: ^Ee, i: Instruction, signed: bool, at: int) {
	ee_mult(e, at, i.rd, accumulator(e, at) + product(e, i, 0, signed))
}

// Converts from the 16-bit colors of the low halves to RGBA8888.
@(private = "file")
widen_colors :: proc(e: ^Ee, i: Instruction) {
	v := transmute([4]u32)e.gpr[i.rt]
	for &c in v do c = rgba5551(c, u8((c >> 8) & 0x80))
	set(e, i.rd, v)
}

// An RGBA8888 color with the top 5 bits of red, green and blue and the top bit of alpha.
@(private = "file")
narrow_colors :: proc(e: ^Ee, i: Instruction) {
	v := transmute([4]u32)e.gpr[i.rt]
	for &c in v do c = c >> 16 & 0x8000 | c >> 9 & 0x7c00 | c >> 6 & 0x3e0 | c >> 3 & 0x1f
	set(e, i.rd, v)
}

// PADSBH: subtracts the low lanes and adds the high ones.
@(private = "file")
add_subtract :: proc(e: ^Ee, i: Instruction) {
	a, b := transmute([8]u16)e.gpr[i.rs], transmute([8]u16)e.gpr[i.rt]
	r: [8]u16
	for &lane, k in r do lane = k < 4 ? a[k] - b[k] : a[k] + b[k]
	set(e, i.rd, r)
}

// QFSRV: the 16 bytes from byte SA of rs:rt.
@(private = "file")
funnel_shift :: proc(e: ^Ee, i: Instruction) {
	v := transmute([32]u8)[2][2]i64{e.gpr[i.rt], e.gpr[i.rs]}
	r: [16]u8
	copy(r[:], v[e.sa & 15:])
	set(e, i.rd, r)
}

mmi_execute :: proc(m: ^Machine, i: Instruction) -> bool {
	e := &m.ee
	a := e.gpr[i.rs]
	switch i.funct {
	case 0x00: madd(e, i, true, 0)
	case 0x01: madd(e, i, false, 0)
	case 0x04:
		v := a[0]
		set_reg(e, i.rd, leading_signs(i32(v >> 32)) << 32 | leading_signs(i32(v)))
	case 0x08: return mmi0(e, i)
	case 0x09: return mmi2(e, i)
	case 0x10: set_reg(e, i.rd, e.mul[HI1])
	case 0x11: e.mul[HI1] = a[0]
	case 0x12: set_reg(e, i.rd, e.mul[LO1])
	case 0x13: e.mul[LO1] = a[0]
	case 0x18: ee_mult(e, 2, i.rd, product(e, i, 0, true))
	case 0x19: ee_mult(e, 2, i.rd, product(e, i, 0, false))
	case 0x1a: ee_div(e, 2, i32(a[0]), i32(reg(e, i.rt)))
	case 0x1b: ee_divu(e, 2, u32(a[0]), u32(reg(e, i.rt)))
	case 0x20: madd(e, i, true, 2)
	case 0x21: madd(e, i, false, 2)
	case 0x28: return mmi1(e, i)
	case 0x29: return mmi3(e, i)
	case 0x30: return pmfhl(e, i)
	case 0x31:
		if i.sa != 0 do return false
		v := transmute([4]i32)a
		set_even(e, {i64(v[0]), i64(v[1]), i64(v[2]), i64(v[3])})
	case 0x34: set(e, i.rd, simd.shl(lanes(e, i.rt, simd.u16x8), simd.u16x8(u16(i.sa & 15))))
	case 0x36: set(e, i.rd, simd.shr(lanes(e, i.rt, simd.u16x8), simd.u16x8(u16(i.sa & 15))))
	case 0x37: set(e, i.rd, simd.shr(lanes(e, i.rt, simd.i16x8), simd.u16x8(u16(i.sa & 15))))
	case 0x3c: set(e, i.rd, simd.shl(lanes(e, i.rt, simd.u32x4), simd.u32x4(i.sa)))
	case 0x3e: set(e, i.rd, simd.shr(lanes(e, i.rt, simd.u32x4), simd.u32x4(i.sa)))
	case 0x3f: set(e, i.rd, simd.shr(lanes(e, i.rt, simd.i32x4), simd.u32x4(i.sa)))
	case: return false
	}
	return true
}

@(private = "file")
mmi0 :: proc(e: ^Ee, i: Instruction) -> bool {
	switch i.sa {
	case 0x00: a, b := operands(e, i, simd.u32x4); set(e, i.rd, simd.add(a, b))
	case 0x01: a, b := operands(e, i, simd.u32x4); set(e, i.rd, simd.sub(a, b))
	case 0x02: a, b := operands(e, i, simd.i32x4); set(e, i.rd, simd.lanes_gt(a, b))
	case 0x03: a, b := operands(e, i, simd.i32x4); set(e, i.rd, simd.max(a, b))
	case 0x04: a, b := operands(e, i, simd.u16x8); set(e, i.rd, simd.add(a, b))
	case 0x05: a, b := operands(e, i, simd.u16x8); set(e, i.rd, simd.sub(a, b))
	case 0x06: a, b := operands(e, i, simd.i16x8); set(e, i.rd, simd.lanes_gt(a, b))
	case 0x07: a, b := operands(e, i, simd.i16x8); set(e, i.rd, simd.max(a, b))
	case 0x08: a, b := operands(e, i, simd.u8x16); set(e, i.rd, simd.add(a, b))
	case 0x09: a, b := operands(e, i, simd.u8x16); set(e, i.rd, simd.sub(a, b))
	case 0x0a: a, b := operands(e, i, simd.i8x16); set(e, i.rd, simd.lanes_gt(a, b))
	case 0x10: a, b := operands(e, i, simd.i32x4); set(e, i.rd, simd.saturating_add(a, b))
	case 0x11: a, b := operands(e, i, simd.i32x4); set(e, i.rd, simd.saturating_sub(a, b))
	case 0x12: interleave(e, i, u32, false)
	case 0x13: pack(e, i, u32)
	case 0x14: a, b := operands(e, i, simd.i16x8); set(e, i.rd, simd.saturating_add(a, b))
	case 0x15: a, b := operands(e, i, simd.i16x8); set(e, i.rd, simd.saturating_sub(a, b))
	case 0x16: interleave(e, i, u16, false)
	case 0x17: pack(e, i, u16)
	case 0x18: a, b := operands(e, i, simd.i8x16); set(e, i.rd, simd.saturating_add(a, b))
	case 0x19: a, b := operands(e, i, simd.i8x16); set(e, i.rd, simd.saturating_sub(a, b))
	case 0x1a: interleave(e, i, u8, false)
	case 0x1b: pack(e, i, u8)
	case 0x1e: widen_colors(e, i)
	case 0x1f: narrow_colors(e, i)
	case: return false
	}
	return true
}

@(private = "file")
mmi1 :: proc(e: ^Ee, i: Instruction) -> bool {
	switch i.sa {
	// the most negative value of PABSW and PABSH saturates
	case 0x01: b := lanes(e, i.rt, simd.i32x4); set(e, i.rd, simd.max(b, simd.saturating_sub(simd.i32x4(0), b)))
	case 0x02: a, b := operands(e, i, simd.u32x4); set(e, i.rd, simd.lanes_eq(a, b))
	case 0x03: a, b := operands(e, i, simd.i32x4); set(e, i.rd, simd.min(a, b))
	case 0x04: add_subtract(e, i)
	case 0x05: b := lanes(e, i.rt, simd.i16x8); set(e, i.rd, simd.max(b, simd.saturating_sub(simd.i16x8(0), b)))
	case 0x06: a, b := operands(e, i, simd.u16x8); set(e, i.rd, simd.lanes_eq(a, b))
	case 0x07: a, b := operands(e, i, simd.i16x8); set(e, i.rd, simd.min(a, b))
	case 0x0a: a, b := operands(e, i, simd.u8x16); set(e, i.rd, simd.lanes_eq(a, b))
	case 0x10: a, b := operands(e, i, simd.u32x4); set(e, i.rd, simd.saturating_add(a, b))
	case 0x11: a, b := operands(e, i, simd.u32x4); set(e, i.rd, simd.saturating_sub(a, b))
	case 0x12: interleave(e, i, u32, true)
	case 0x14: a, b := operands(e, i, simd.u16x8); set(e, i.rd, simd.saturating_add(a, b))
	case 0x15: a, b := operands(e, i, simd.u16x8); set(e, i.rd, simd.saturating_sub(a, b))
	case 0x16: interleave(e, i, u16, true)
	case 0x18: a, b := operands(e, i, simd.u8x16); set(e, i.rd, simd.saturating_add(a, b))
	case 0x19: a, b := operands(e, i, simd.u8x16); set(e, i.rd, simd.saturating_sub(a, b))
	case 0x1a: interleave(e, i, u8, true)
	case 0x1b: funnel_shift(e, i)
	case: return false
	}
	return true
}

// PINTH: interleaves the low lanes of rt with the high ones of rs.
@(private = "file")
interleave_halves :: proc(e: ^Ee, i: Instruction) {
	a, b := transmute([8]u16)e.gpr[i.rs], transmute([8]u16)e.gpr[i.rt]
	r: [8]u16
	for k in 0 ..< 4 do r[2 * k], r[2 * k + 1] = b[k], a[4 + k]
	set(e, i.rd, r)
}

// PINTEH: interleaves the even lanes.
@(private = "file")
interleave_even :: proc(e: ^Ee, i: Instruction) {
	a, b := transmute([8]u16)e.gpr[i.rs], transmute([8]u16)e.gpr[i.rt]
	r: [8]u16
	for k in 0 ..< 4 do r[2 * k], r[2 * k + 1] = b[2 * k], a[2 * k]
	set(e, i.rd, r)
}

@(private = "file")
Shift_Kind :: enum {
	Left,
	Right,
	Arithmetic,
}

// The variable shifts of the low words of each half.
@(private = "file")
shift_words :: proc(e: ^Ee, i: Instruction, kind: Shift_Kind) {
	a, b := e.gpr[i.rs], e.gpr[i.rt]
	r: [2]i64
	for &to, k in r {
		n := u32(a[k]) & 31
		switch kind {
		case .Left: to = sext32(u32(b[k]) << n)
		case .Right: to = sext32(u32(b[k]) >> n)
		case .Arithmetic: to = i64(i32(b[k]) >> n)
		}
	}
	set128(e, i.rd, r[0], r[1])
}

@(private = "file")
mmi2 :: proc(e: ^Ee, i: Instruction) -> bool {
	a, b := e.gpr[i.rs], e.gpr[i.rt]
	switch i.sa {
	case 0x00: pmadd(e, i, true, 1)
	case 0x02: shift_words(e, i, .Left)
	case 0x03: shift_words(e, i, .Right)
	case 0x04: pmadd(e, i, true, -1)
	case 0x08: set128(e, i.rd, e.mul[HI], e.mul[HI1])
	case 0x09: set128(e, i.rd, e.mul[LO], e.mul[LO1])
	case 0x0a: interleave_halves(e, i)
	case 0x0c: pmult(e, i, true)
	case 0x0d:
		ee_div(e, 0, i32(a[0]), i32(b[0]))
		ee_div(e, 2, i32(a[1]), i32(b[1]))
	case 0x0e: set128(e, i.rd, b[0], a[0])
	case 0x10: half_multiply(e, i, 1)
	case 0x11: half_pairs(e, i, 1)
	case 0x12: set128(e, i.rd, a[0] & b[0], a[1] & b[1])
	case 0x13: set128(e, i.rd, a[0] ~ b[0], a[1] ~ b[1])
	case 0x14: half_multiply(e, i, -1)
	case 0x15: half_pairs(e, i, -1)
	case 0x1a: reorder(e, i, u16, 0x74563012)
	case 0x1b: reorder(e, i, u16, 0x45670123)
	case 0x1c: half_multiply(e, i, 0)
	case 0x1d: divide_packed(e, i)
	case 0x1e: reorder(e, i, u32, 0x3012)
	case 0x1f: reorder(e, i, u32, 0x3021)
	case: return false
	}
	return true
}

@(private = "file")
mmi3 :: proc(e: ^Ee, i: Instruction) -> bool {
	a, b := e.gpr[i.rs], e.gpr[i.rt]
	switch i.sa {
	case 0x00: pmadd(e, i, false, 1)
	case 0x03: shift_words(e, i, .Arithmetic)
	case 0x08: e.mul[HI], e.mul[HI1] = a[0], a[1]
	case 0x09: e.mul[LO], e.mul[LO1] = a[0], a[1]
	case 0x0a: interleave_even(e, i)
	case 0x0c: pmult(e, i, false)
	case 0x0d:
		ee_divu(e, 0, u32(a[0]), u32(b[0]))
		ee_divu(e, 2, u32(a[1]), u32(b[1]))
	case 0x0e: set128(e, i.rd, a[1], b[1])
	case 0x12: set128(e, i.rd, a[0] | b[0], a[1] | b[1])
	case 0x13: set128(e, i.rd, ~(a[0] | b[0]), ~(a[1] | b[1]))
	case 0x1a: reorder(e, i, u16, 0x75643120)
	case 0x1b: reorder(e, i, u16, 0x44440000)
	case 0x1e: reorder(e, i, u32, 0x3120)
	case: return false
	}
	return true
}
