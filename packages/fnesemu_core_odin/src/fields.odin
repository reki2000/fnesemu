// The output of a picture: a progressive one, or the fields of an interlaced one with the missing rows woven, averaged, or chosen by the motion.
package ps2

Deinterlace :: enum u32 {
	Weave,
	Bob,
	Adaptive,
}

// a pixel moves when its luma changes by more than this against the field of its parity before
@(private = "file")
MOVE_THRESHOLD :: 4
@(private = "file")
PLANE_COUNT :: 8

// The planes of a parity: the latest completed field, the latest one of any kind, and the completed one before.
@(private = "file")
Parity :: struct {
	cur, raw:   int,
	prev:       Maybe(int),
	// `cur` is a part of the history of the filter, and so is `prev`
	has_latest: bool,
	prev_valid: bool,
}

Picture_Size :: struct {
	width, height, display_width, display_height: u32,
}

Fields :: struct {
	mode:                          Deinterlace,
	// PLANE_COUNT planes of `width` * `rows` pixels, the woven or filtered picture, and a byte of motion for each pixel of the two parities
	px, out:                       []u32,
	motion:                        []u8,
	width, rows:                   u32,
	display_width, display_height: u32,
	has_planes:                    bool,
	side:                          [2]Parity,
	stage:                         int,
	last_parity:                   Maybe(int),
	// a field has completed since the filter was cleared
	shown:                         bool,
	// `out` is up to date
	made:                          bool,

	// the progressive picture, which is shown when it is there
	still:                         []u32,
	still_size:                    Picture_Size,
	has_still:                     bool,
}

fields_destroy :: proc(f: ^Fields) {
	delete(f.px)
	delete(f.out)
	delete(f.motion)
	delete(f.still)
}

fields_set_mode :: proc(f: ^Fields, mode: Deinterlace) {
	if mode == f.mode do return
	f.mode = mode
	fields_clear_filter(f)
}

@(private = "file")
fields_clear_filter :: proc(f: ^Fields) {
	f.shown = false
	f.made = false
	f.last_parity = nil
	fields_forget_history(f)
}

@(private = "file")
fields_forget_history :: proc(f: ^Fields) {
	for &side in f.side {
		side.has_latest = false
		side.prev_valid = false
	}
}

// Forgets the fields and keeps the progressive picture.
fields_drop :: proc(f: ^Fields) {
	f.has_planes = false
	fields_clear_filter(f)
}

fields_reset :: proc(f: ^Fields) {
	f.has_still = false
	fields_drop(f)
}

@(private = "file")
plane :: proc(f: ^Fields, n: int) -> []u32 {
	size := int(f.width) * int(f.rows)
	return f.px[n * size:][:size]
}

@(private = "file")
free_plane :: proc(f: ^Fields) -> int {
	search: for n in 0 ..< PLANE_COUNT {
		for s in f.side {
			if s.cur == n || s.raw == n || s.prev == n do continue search
		}
		return n
	}
	unreachable() // two parities use at most six planes
}

// Gives the plane of the next field, which the caller fills before it commits or publishes it.
fields_begin :: proc(f: ^Fields, width, rows, display_width, display_height: u32) -> []u32 {
	same := width == f.width && rows == f.rows
	if !f.has_planes || !same || display_width != f.display_width || display_height != f.display_height {
		if !same {
			size := int(width) * int(rows)
			delete(f.px)
			delete(f.out)
			delete(f.motion)
			f.px = make([]u32, size * PLANE_COUNT)
			f.out = make([]u32, size * 2)
			f.motion = make([]u8, size * 2)
		}
		f.width, f.rows = width, rows
		f.display_width, f.display_height = display_width, display_height
		fields_clear_filter(f)
		for &side, i in f.side {
			side.cur, side.raw, side.prev = i, i, nil
			// black until its field comes
			for &p in plane(f, i) do p = 0xff000000
		}
		f.has_planes = true
	}
	f.stage = free_plane(f)
	return plane(f, f.stage)
}

// The plane is the field of `parity` that the scanout has finished.
fields_commit :: proc(f: ^Fields, parity: int) {
	f.has_still = false
	// twice the same parity is a gap
	if f.last_parity == parity do fields_forget_history(f)
	side := &f.side[parity]
	side.prev = side.cur
	side.cur, side.raw = f.stage, f.stage
	side.prev_valid = side.has_latest
	side.has_latest = true
	f.last_parity = parity
	f.shown = true
	f.made = false
	if f.mode == .Adaptive && side.prev_valid do find_motion(f, parity)
}

// The plane answers a read before a field has completed.
fields_publish :: proc(f: ^Fields, parity: int) {
	f.has_still = false
	f.side[parity].raw = f.stage
	f.made = false
}

// Gives the surface of a progressive picture, which is shown from now on.
fields_picture :: proc(f: ^Fields, of: Picture_Size) -> []u32 {
	fields_drop(f)
	n := int(of.width) * int(of.height)
	if n > len(f.still) {
		delete(f.still)
		f.still = make([]u32, n)
	}
	f.still_size = of
	f.has_still = true
	return f.still[:n]
}

// The size of the picture that `fields_image` gives.
fields_size :: proc(f: ^Fields) -> Picture_Size {
	if f.has_still do return f.still_size
	return {
		width = f.has_planes ? f.width : 0,
		height = f.has_planes ? f.rows * 2 : 0,
		display_width = f.display_width,
		display_height = f.display_height,
	}
}

fields_image :: proc(f: ^Fields) -> []u32 {
	shown := fields_size(f)
	n := int(shown.width) * int(shown.height)
	if f.has_still do return f.still[:n]
	if f.has_planes && !f.made {
		if f.mode == .Weave || !f.shown {
			weave(f)
		} else {
			filter(f)
		}
		f.made = true
	}
	return f.out[:n]
}

@(private = "file")
row :: #force_inline proc(px: []$T, w, k: int) -> []T {
	return px[k * w:][:w]
}

@(private = "file")
weave :: proc(f: ^Fields) {
	w := int(f.width)
	for side, parity in f.side {
		from := plane(f, side.raw)
		for k in 0 ..< int(f.rows) do copy(row(f.out, w, k * 2 + parity), row(from, w, k))
	}
}

@(private = "file")
find_motion :: proc(f: ^Fields, parity: int) {
	size := int(f.width) * int(f.rows)
	now := plane(f, f.side[parity].cur)
	before := plane(f, f.side[parity].prev.?)
	for &to, i in f.motion[parity * size:][:size] {
		to = u8(abs(luma(now[i]) - luma(before[i])) > MOVE_THRESHOLD)
	}
}

// Keeps the rows of the last field, and puts the average of the rows around it into a missing one, or where nothing moves the other field.
@(private = "file")
filter :: proc(f: ^Fields) {
	parity := f.last_parity.?
	other := parity ~ 1
	w, rows := int(f.width), int(f.rows)
	fresh := plane(f, f.side[parity].cur)
	theirs := plane(f, f.side[other].raw)
	adaptive := f.mode == .Adaptive && f.side[parity].prev_valid
	both := adaptive && f.side[other].prev_valid
	for k in 0 ..< rows {
		above := parity == 0 ? k : max(k - 1, 0)
		below := parity == 1 || k + 1 == rows ? k : k + 1
		copy(row(f.out, w, k * 2 + parity), row(fresh, w, k))
		to := row(f.out, w, k * 2 + other)
		p := row(fresh, w, above)
		q := row(fresh, w, below)
		if !adaptive {
			for &t, x in to do t = average(p[x], q[x])
			continue
		}
		still := row(theirs, w, k)
		a := row(f.motion, w, parity * rows + above)
		b := row(f.motion, w, parity * rows + below)
		c := row(f.motion, w, other * rows + k)
		// a pixel moves when one beside it does
		left: u8
		mid := a[0] | b[0] | (both ? c[0] : 0)
		for x in 0 ..< w {
			right := x + 1 < w ? a[x + 1] | b[x + 1] | (both ? c[x + 1] : 0) : 0
			to[x] = left | mid | right != 0 ? average(p[x], q[x]) : still[x]
			left, mid = mid, right
		}
	}
}

// Takes a woven picture as the rows of both parities, with no history. The caller fills the picture that this returns, then calls `fields_split`.
fields_begin_woven :: proc(f: ^Fields, width, rows, display_width, display_height: u32) -> []u32 {
	f.has_still = false
	f.has_planes = false
	fields_begin(f, width, rows, display_width, display_height)
	return f.out[:int(width) * int(rows) * 2]
}

fields_split :: proc(f: ^Fields) {
	w := int(f.width)
	for side, parity in f.side {
		to := plane(f, side.raw)
		for k in 0 ..< int(f.rows) do copy(row(to, w, k), row(f.out, w, k * 2 + parity))
	}
	f.made = false
}

@(private = "file")
luma :: #force_inline proc "contextless" (c: u32) -> i32 {
	return i32((c >> 16 & 0xff + c >> 7 & 0x1fe + c & 0xff) >> 2)
}

// The average of two pixels, by channel.
@(private = "file")
average :: #force_inline proc "contextless" (p, q: u32) -> u32 {
	return (p | q) - ((p ~ q) & 0xfefefefe) >> 1
}
