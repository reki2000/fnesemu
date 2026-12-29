// The number format of the EE and of the VUs: single precision with exponent 255 as an ordinary one, without denormals, and rounding toward zero.
package ps2

import "core:math"

FPU_CONDITION :: 0x800000
FPU_CAUSE_O :: 0x8000
FPU_CAUSE_U :: 0x4000
@(private = "file")
CAUSE_D :: 0x10000
@(private = "file")
CAUSE_I :: 0x20000

// The fields of a number as the EE reads them.
@(private = "file")
Single :: bit_field u32 {
	fraction: u64  | 23,
	exponent: u64  | 8,
	negative: bool | 1,
}

// The value of a register.
decode :: #force_inline proc "contextless" (v: u32) -> f64 {
	f := Single(v)
	if f.exponent == 0 do return 0
	return transmute(f64)(u64(v & 0x80000000) << 32 | (f.exponent + 896) << 52 | f.fraction << 29)
}

// The register image of a value, and the cause bits of the rounding.
encode :: #force_inline proc "contextless" (v: f64) -> (image: u32, cause: u32) {
	raw := transmute(u64)v
	sign := u32(raw >> 63) << 31
	if v == 0 do return sign, 0
	exponent := i32(raw >> 52 & 0x7ff) - 896
	switch {
	case exponent <= 0: return sign, FPU_CAUSE_U
	case exponent >= 256: return sign | 0x7fffffff, FPU_CAUSE_O
	}
	return sign | u32(exponent) << 23 | u32(raw >> 29 & 0x7fffff), 0
}

// The integer of a value, saturated.
saturate :: proc "contextless" (v: f64) -> u32 {
	if v >= 2147483648.0 do return 0x7fffffff
	if v <= -2147483648.0 do return 0x80000000
	return u32(saturate_i32(v))
}

@(private = "file")
raise :: proc(e: ^Ee, cause: u32) {
	if cause == 0 do return
	// the sticky flags follow the cause bits at a distance of 11
	e.fctl[1] |= cause | cause >> 11 & 0x78
}

@(private = "file")
result :: proc(e: ^Ee, v: f64) -> u32 {
	image, cause := encode(v)
	raise(e, cause)
	return image
}

@(private = "file")
quotient :: proc(e: ^Ee, x, y: f64, sign: u32) -> u32 {
	if y == 0 {
		raise(e, x == 0 ? CAUSE_I : CAUSE_D)
		return sign | 0x7fffffff
	}
	return result(e, x / y)
}

@(private = "file")
compare :: proc(e: ^Ee, c: bool) {
	if c {
		e.fctl[1] |= FPU_CONDITION
	} else {
		e.fctl[1] &~= FPU_CONDITION
	}
}

// Runs a COP1 instruction other than BC1.
fpu_execute :: proc(e: ^Ee, i: Instruction) -> bool {
	format, ft, fs, fd := i.rs, i.rt, i.rd, i.sa
	switch format {
	case 0: set_reg(e, ft, sext32(e.fpr[fs]))
	case 2:
		control: u32
		switch fs {
		case 31: control = e.fctl[1]
		case 0: control = 0x2e00
		}
		set_reg(e, ft, sext32(control))
	case 4: e.fpr[fs] = u32(reg(e, ft))
	case 6:
		if fs == 31 do e.fctl[1] = u32(reg(e, ft)) & 0x0183ffff
	case 16: return single(e, i)
	case 20:
		if i.funct != 0x20 do return false
		e.fpr[fd] = result(e, f64(i32(e.fpr[fs])))
	case: return false
	}
	return true
}

@(private = "file")
single :: proc(e: ^Ee, i: Instruction) -> bool {
	s, t := e.fpr[i.rd], e.fpr[i.rt]
	a, b, acc := decode(s), decode(t), decode(e.fctl[0])
	fd := &e.fpr[i.sa]
	op := i.funct
	// the arithmetic clears the cause bits
	if op < 0x20 && op != 6 do e.fctl[1] &~= CAUSE_I | CAUSE_D | FPU_CAUSE_O | FPU_CAUSE_U
	switch op {
	case 0x00: fd^ = result(e, a + b)
	case 0x01: fd^ = result(e, a - b)
	case 0x02: fd^ = result(e, a * b)
	case 0x03: fd^ = quotient(e, a, b, (s ~ t) & 0x80000000)
	case 0x04:
		if b < 0 do raise(e, CAUSE_I)
		fd^ = result(e, math.sqrt(abs(b)))
	case 0x05: fd^ = s & 0x7fffffff
	case 0x06: fd^ = s
	case 0x07: fd^ = s ~ 0x80000000
	case 0x16:
		if b < 0 do raise(e, CAUSE_I)
		fd^ = quotient(e, a, math.sqrt(abs(b)), s & 0x80000000)
	case 0x18: e.fctl[0] = result(e, a + b)
	case 0x19: e.fctl[0] = result(e, a - b)
	case 0x1a: e.fctl[0] = result(e, a * b)
	case 0x1c: fd^ = result(e, acc + a * b)
	case 0x1d: fd^ = result(e, acc - a * b)
	case 0x1e: e.fctl[0] = result(e, acc + a * b)
	case 0x1f: e.fctl[0] = result(e, acc - a * b)
	case 0x24: fd^ = saturate(math.trunc(a))
	case 0x28: fd^ = a >= b ? s : t
	case 0x29: fd^ = a <= b ? s : t
	case 0x30: compare(e, false)
	case 0x32: compare(e, a == b)
	case 0x34: compare(e, a < b)
	case 0x36: compare(e, a <= b)
	case: return false
	}
	return true
}
