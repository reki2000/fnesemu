// A quadword that is written to a FIFO port in smaller parts.
package ps2

Quad :: struct {
	q: [2]u64,
}

// Returns true when the write completed a quadword.
quad_write :: proc(x: ^Quad, a, size: u32, v: u64) -> bool {
	switch size {
	case 4:
		w := a >> 2 & 3
		(transmute(^[4]u32)&x.q)[w] = u32(v)
		return w == 3
	case 8:
		x.q[a >> 3 & 1] = v
		return a & 8 != 0
	}
	return false
}

quad_state :: proc(x: ^Quad, s: ^State) {
	st_array(s, x.q[:])
}
