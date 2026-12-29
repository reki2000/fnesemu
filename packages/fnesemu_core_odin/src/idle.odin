// Skips the passes of a loop of the EE that waits. ee_idle_loop.dart tells which loops these are.
package ps2

// A loop that starts with a load and branches back to it.
@(private = "file")
Loop :: struct {
	pc, load_word:          u32,
	branch_at, branch_word: u32,
	// the instructions of one pass
	pass:                   u32,
	rt, size, device:       u32,
	signed:                 bool,
}

// A loop of NOPs that branches to itself.
@(private = "file")
Spin :: struct {
	pc, word, pass, branch: u32,
}

Idle :: struct {
	loop:          Maybe(Loop),
	// two passes have left the same registers
	same:          bool,
	// the clocks after the last load, and the registers then
	clocks:        i64,
	regs:          [32][2]i64,
	// Addresses that do not start such a loop, by their low bits. They are kept with bit 0 set, as 0 is an empty slot.
	rejected:      [2048]u32,
	spin:          Maybe(Spin),
	spin_rejected: [2048]u32,
}

idle_reset :: proc(x: ^Idle) {
	x.loop, x.spin = nil, nil
	x.same = false
	x.rejected = {}
	x.spin_rejected = {}
}

// Registers whose reads have no side effects and change only when the devices run.
@(private = "file")
is_pure :: proc(d: u32) -> bool {
	switch {
	case d == 0x1000f000, d == 0x1000f010, d == 0x1000f520, d == 0x12001000:
		return true
	case d >= 0x1000e000 && d <= 0x1000e050, d >= 0x1000f200 && d <= 0x1000f260:
		return d & 15 == 0
	}
	return false
}

// Whether an instruction is a conditional branch without a link.
@(private = "file")
is_branch :: proc(w: u32) -> bool {
	switch w >> 26 {
	case 1: return w >> 16 & 31 <= 3
	case 4 ..= 7, 20 ..= 23: return true
	}
	return false
}

@(private = "file")
branch_target :: proc(w, at: u32) -> u32 {
	return at + 4 + u32(i32(i16(w)) << 2)
}

// Whether an instruction only computes in general registers, without traps.
@(private = "file")
only_computes :: proc(w: u32) -> bool {
	switch w >> 26 {
	case 0:
		switch w & 63 {
		case 0, 2, 3, 0x21, 0x23 ..= 0x27, 0x2a, 0x2b: return true
		}
		return false
	case 9 ..= 15:
		return true
	}
	return false
}

@(private = "file")
same_page :: proc(a, b: u32) -> bool {
	return a &~ 0xfff == b &~ 0xfff
}

// The passes of `pass` instructions up to `limit`, without the one that reaches the compare value of COP0.
@(private = "file")
passes_to :: proc(m: ^Machine, limit: i64, pass: u32) -> i64 {
	n := (limit - m.ee.clocks + i64(pass) - 1) / i64(pass)
	until := m.ee.cop0[C0_COMPARE] - m.ee.cop0[C0_COUNT]
	if until != 0 && n * i64(pass) >= i64(until) do return i64((until - 1) / pass)
	return n
}

// Whether the instructions may be skipped from the pc: no branch is pending and no interrupt waits.
@(private = "file")
ready :: proc(e: ^Ee) -> bool {
	return !e.branch_pending && e.next_pc == e.pc + 4 && !ee_interrupt_ready(e)
}

idle_skip_spin :: proc(m: ^Machine, limit: i64) -> bool {
	x := &m.idle
	pc := m.ee.pc
	if known, watched := x.spin.?; !watched || known.pc != pc {
		slot := &x.spin_rejected[pc >> 2 & 2047]
		if slot^ == pc | 1 do return false
		if !watch_spin(m, pc) {
			slot^ = pc | 1
			return false
		}
	}
	if !m.bus.user_identity || !ready(&m.ee) do return false
	spin := x.spin.?
	ram := m.bus.ram[:]
	branch := int(spin.pass) - 2
	for i in 0 ..< branch {
		if load(ram, int(spin.word) + i * 4, u32) != 0 do return false
	}
	at := int(spin.word) + branch * 4
	if load(ram, at, u32) != spin.branch || load(ram, at + 4, u32) != 0 do return false
	passes := passes_to(m, limit, spin.pass)
	if passes <= 0 do return false
	ee_idle_clocks(&m.ee, u32(passes) * spin.pass)
	return true
}

// Starts to watch a loop of NOPs at `at` in the main memory.
@(private = "file")
watch_spin :: proc(m: ^Machine, at: u32) -> bool {
	m.idle.spin = nil
	if at & 3 != 0 || !m.bus.user_identity do return false
	base := at & 0x1fffffff
	ram := m.bus.ram[:]
	for i in u32(0) ..< 16 {
		a := at + i * 4
		// the words of the loop stay on one page
		if !same_page(a + 4, at) || base + i * 4 + 4 >= EE_RAM do return false
		w := load(ram, int(base + i * 4), u32)
		if w == 0 do continue
		if w >> 26 != 4 || w >> 21 & 31 != w >> 16 & 31 || branch_target(w, a) != at do return false
		if load(ram, int(base + i * 4 + 4), u32) != 0 do return false
		m.idle.spin = Spin{pc = at, word = base, pass = i + 2, branch = w}
		return true
	}
	return false
}

// Called after the interpreter has run the instruction at `at`.
idle_observe :: #force_inline proc(m: ^Machine, at: u32) {
	x := &m.idle
	if loop, watched := x.loop.?; !watched || loop.pc != at {
		slot := &x.rejected[at >> 2 & 2047]
		if slot^ == at | 1 do return
		if !watch(m, at) {
			slot^ = at | 1
			return
		}
	} else {
		x.same = m.ee.pc == at + 4 && m.ee.clocks - x.clocks == i64(loop.pass) && x.regs == m.ee.gpr && same_code(m, loop)
	}
	x.clocks = m.ee.clocks
	x.regs = m.ee.gpr
}

@(private = "file")
same_code :: proc(m: ^Machine, loop: Loop) -> bool {
	first, fault := ee_read(m, loop.pc, u32)
	if fault != nil do return false
	branch, fault2 := ee_read(m, loop.branch_at, u32)
	return fault2 == nil && first == loop.load_word && branch == loop.branch_word
}

// Accounts whole passes of the loop while it reads the same value. A pass loads before `read_before`, from when a register may depend on the clock. Returns false when the instructions must run.
idle_skip :: #force_inline proc(m: ^Machine, limit, read_before: i64) -> bool {
	x := &m.idle
	if !x.same do return false
	loop := x.loop.?
	if m.ee.pc != loop.pc + 4 || !ready(&m.ee) || (m.ee.clocks != x.clocks && x.regs != m.ee.gpr) || !same_code(m, loop) || value(m, loop) != reg(&m.ee, loop.rt) {
		x.same = false
		return false
	}
	// the load of pass k runs at clocks + k * pass - 1
	passes := min(passes_to(m, limit, loop.pass), (read_before - m.ee.clocks) / i64(loop.pass))
	if passes <= 0 do return false
	ee_idle_clocks(&m.ee, u32(passes) * loop.pass)
	x.clocks = m.ee.clocks
	return true
}

// the value that the load gives now
@(private = "file")
value :: proc(m: ^Machine, loop: Loop) -> i64 {
	raw := dev_read(m, loop.device, loop.size)
	switch loop.size {
	case 1: return loop.signed ? i64(i8(raw)) : i64(u8(raw))
	case 2: return loop.signed ? i64(i16(raw)) : i64(u16(raw))
	}
	return loop.signed ? i64(i32(raw)) : i64(u32(raw))
}

// Starts to watch a loop that begins at the load at `at`, which the interpreter has just run.
@(private = "file")
watch :: proc(m: ^Machine, at: u32) -> bool {
	loop, found, fault := find_loop(m, at)
	m.idle.same = false
	// a loop that is watched stays until another one is found
	if found && fault == nil {
		m.idle.loop = loop
		return true
	}
	m.idle.loop = nil
	return false
}

@(private = "file")
find_loop :: proc(m: ^Machine, at: u32) -> (loop: Loop, found: bool, fault: Fault) {
	if at & 3 != 0 do return
	word := ee_read(m, at, u32) or_return
	op := word >> 26
	size: u32
	switch op {
	case 32, 36: size = 1
	case 33, 37: size = 2
	case 35, 39: size = 4
	case: return
	}
	base, rt := word >> 21 & 31, word >> 16 & 31
	if rt == 0 || base == rt do return
	address := u32(reg(&m.ee, base)) + u32(i32(i16(word)))
	if address & (size - 1) != 0 do return
	device, at_device := bus_device_address(&m.bus, address)
	if !at_device || !is_pure(device) do return
	for i in u32(1) ..< 17 {
		a := at + i * 4
		if !same_page(a + 4, at) do return
		w := ee_read(m, a, u32) or_return
		if !is_branch(w) {
			if !only_computes(w) do return
			continue
		}
		if branch_target(w, a) != at do return
		delay := ee_read(m, a + 4, u32) or_return
		if !only_computes(delay) do return
		return {pc = at, load_word = word, branch_at = a, branch_word = w, pass = i + 2, rt = rt, size = size, device = device, signed = op < 36}, true, nil
	}
	return
}
