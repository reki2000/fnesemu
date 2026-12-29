// The saved states. The bytes are those of the StateWriter of the host, so that a state of any of the cores loads into the others.
package ps2

import "base:intrinsics"
import "core:slice"

// Writes a state, or reads one when `loading` is set, so that one procedure holds the layout of a part for both directions.
State :: struct {
	buf:     []u8,
	at:      int,
	loading: bool,
	// the state is of version 4
	old:     bool,
	failed:  bool,
}

st_bytes :: proc(s: ^State, p: []u8) {
	if s.failed do return
	if len(p) > len(s.buf) - s.at {
		s.failed = true
		return
	}
	part := s.buf[s.at:][:len(p)]
	if s.loading {
		copy(p, part)
	} else {
		copy(part, p)
	}
	s.at += len(p)
}

@(private = "file")
st_raw :: proc(s: ^State, v: $T) -> T {
	x := v
	st_bytes(s, slice.bytes_from_ptr(&x, size_of(T)))
	return x
}

// The number of values or bytes that follow; a loaded one must agree.
st_count :: proc(s: ^State, n: int) {
	if st_raw(s, i32(n)) != i32(n) do s.failed = true
}

// The number of values or bytes that follow, of at most `most`.
st_length :: proc(s: ^State, n: int, most: int) -> int {
	v := int(u32(st_raw(s, i32(n))))
	if v > most {
		s.failed = true
		return 0
	}
	return v
}

st_long :: proc(s: ^State, v: i64) -> i64 {
	return st_raw(s, v)
}

// An integer, an enumeration or a boolean behind `p`, which takes 64 bits.
st_int :: proc(s: ^State, p: ^$T) {
	when intrinsics.type_is_boolean(T) {
		p^ = st_long(s, i64(p^)) != 0
	} else {
		p^ = T(st_long(s, i64(p^)))
	}
}

// Integers of one type, one after another.
st_ints :: proc(s: ^State, list: ..^$T) {
	for p in list do st_int(s, p)
}

// A boolean, which takes 32 bits.
st_flag :: proc(s: ^State, v: ^bool) {
	v^ = st_raw(s, i32(v^)) != 0
}

st_flags :: proc(s: ^State, list: ..^bool) {
	for v in list do st_flag(s, v)
}

// The elements of numbers in their memory layout, after their size.
st_array :: proc(s: ^State, items: []$T) {
	view := slice.to_bytes(items)
	st_count(s, len(view))
	st_bytes(s, view)
}

// An f32 that the state keeps as an f64.
st_float :: proc(s: ^State, v: ^u32) {
	d := st_raw(s, f64(transmute(f32)v^))
	if s.loading do v^ = transmute(u32)f32(d)
}

// The tag of a part.
st_section :: proc(s: ^State, name: string) {
	st_count(s, len(name))
	for want in transmute([]u8)name {
		if st_raw(s, want) != want do s.failed = true
	}
}

// Numbers by address in the order of their first write, for the registers that only keep what was written.
Kept :: struct {
	n:   int,
	key: [1024]u32,
	val: [1024]u64,
}

@(private = "file")
kept_find :: proc(k: ^Kept, key: u32) -> (int, bool) {
	return slice.linear_search(k.key[:k.n], key)
}

kept_get :: proc(k: ^Kept, key: u32) -> u64 {
	i, found := kept_find(k, key)
	return found ? k.val[i] : 0
}

kept_put :: proc(k: ^Kept, key: u32, v: u64) {
	if i, found := kept_find(k, key); found {
		k.val[i] = v
	} else if k.n < len(k.key) {
		k.key[k.n] = key
		k.val[k.n] = v
		k.n += 1
	}
}

kept_state :: proc(k: ^Kept, s: ^State) {
	k.n = st_length(s, k.n * 2, len(k.key) * 2) / 2
	for i in 0 ..< k.n {
		st_int(s, &k.key[i])
		st_int(s, &k.val[i])
	}
}
