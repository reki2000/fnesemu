// Small helpers on integers and on memories.
package ps2

import "base:intrinsics"

// Bit `n` of `v`.
on :: #force_inline proc "contextless" (v: u32, n: u32) -> bool {
	return (v >> n) & 1 != 0
}

// A value of type `T` at a byte offset, which needs no alignment.
load :: #force_inline proc(mem: []u8, at: int, $T: typeid) -> T {
	return intrinsics.unaligned_load((^T)(raw_data(mem[at:][:size_of(T)])))
}

store :: #force_inline proc(mem: []u8, at: int, v: $T) {
	intrinsics.unaligned_store((^T)(raw_data(mem[at:][:size_of(T)])), v)
}

// The value of the signed 32-bit integer of the low bits, as 64 bits.
sext32 :: #force_inline proc "contextless" (v: $T) -> i64 {
	return i64(i32(v))
}

// A float as a signed integer: out of range values saturate and NaN is 0. The conversion of the language leaves them undefined.
saturate_i32 :: #force_inline proc "contextless" (v: f64) -> i32 {
	switch {
	case v != v:
		return 0
	case v >= f64(max(i32)):
		return max(i32)
	case v <= f64(min(i32)):
		return min(i32)
	}
	return i32(v)
}

saturate_u32 :: #force_inline proc "contextless" (v: f64) -> u32 {
	switch {
	case !(v > 0):
		return 0
	case v >= f64(max(u32)):
		return max(u32)
	}
	return u32(v)
}

// A 16-bit color with 5 bits for each of red, green and blue.
RGBA5551 :: bit_field u16 {
	r: u32 | 5,
	g: u32 | 5,
	b: u32 | 5,
	a: u32 | 1,
}

// The color as RGBA8888.
rgba5551 :: proc "contextless" (v: u32, alpha: u8) -> u32 {
	c := RGBA5551(v)
	return u32(alpha) << 24 | c.b << 19 | c.g << 11 | c.r << 3
}
