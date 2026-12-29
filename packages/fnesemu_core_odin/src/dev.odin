// The interrupt controller, the timers, the link to the IOP and the register map of the EE.
package ps2

import "core:slice"

// The interrupt lines of the EE.
INT_GS :: 0
@(private = "file")
INT_SBUS :: 1
INT_VBLANK_START :: 2
INT_VBLANK_END :: 3
INT_VIF0 :: 4
INT_IPU :: 8
@(private = "file")
INT_TIMER0 :: 9

// Tn_MODE.
@(private = "file")
Timer_Mode :: bit_field u32 {
	clock:            u32  | 2,
	gate_on_vblank:   bool | 1,
	gate:             u32  | 1,
	gate_mode:        u32  | 2,
	zero_return:      bool | 1,
	enable:           bool | 1,
	compare_irq:      bool | 1,
	overflow_irq:     bool | 1,
	compare_reached:  bool | 1,
	overflow_reached: bool | 1,
}

@(private = "file")
TM_ENABLE :: 0x80
@(private = "file")
TM_COMPARE :: 0x400
@(private = "file")
TM_OVERFLOW :: 0x800

Intc :: struct {
	stat, mask: u32,
	// a register changed the output since it was last read
	dirty:      bool,
}

intc_raise :: proc(c: ^Intc, line: u32) {
	c.stat |= 1 << line
	c.dirty = true
}

@(private = "file")
intc_write :: proc(c: ^Intc, a, v: u32) {
	if a == 0x1000f000 {
		c.stat &~= v
	} else {
		c.mask = (c.mask ~ v) & 0x7fff
	}
	c.dirty = true
}

@(private = "file")
Timer :: struct {
	count, mode, compare, hold: u32,
	prescale:                   i64,
}

// The timers take the clocks lazily: `waiting` collects them until `quiet`, before which no timer can reach its compare value or overflow.
Timers :: struct {
	t:              [4]Timer,
	waiting, quiet: i64,
	vblank:         bool,
}

timers_state :: proc(tm: ^Timers, s: ^State) {
	st_count(s, 4)
	for &t in tm.t do st_int(s, &t.count)
	st_count(s, 4)
	for &t in tm.t do st_int(s, &t.mode)
	st_count(s, 4)
	for &t in tm.t do st_int(s, &t.compare)
	st_count(s, 4)
	for &t in tm.t do st_int(s, &t.hold)
	st_count(s, 4)
	for &t in tm.t do st_int(s, &t.prescale)
	st_count(s, 3)
	st_int(s, &tm.waiting)
	st_int(s, &tm.quiet)
	st_int(s, &tm.vblank)
}

// The bus clocks until the next compare or overflow.
timers_next :: proc(tm: ^Timers) -> i64 {
	return tm.quiet > tm.waiting ? tm.quiet - tm.waiting : 1
}

@(private = "file")
counts :: proc(tm: ^Timers, i: int) -> bool {
	m := tm.t[i].mode
	// gate mode 0 on the vertical blank stops the count in it
	return m & TM_ENABLE != 0 && !(tm.vblank && m & 0x3c == 12)
}

@(private = "file")
set_quiet :: proc(tm: ^Timers) {
	quiet := i64(1) << 40
	for t, i in tm.t {
		select := t.mode & 3
		if !counts(tm, i) || select == 3 do continue
		c, k := i64(t.count), i64(t.compare)
		ticks := k > c ? k - c : 0x10000 - c
		quiet = min(quiet, ticks << (select * 4) - t.prescale)
	}
	tm.quiet = quiet
}

// ---- the timers, whose interrupts need the machine ----

dev_timers_advance :: proc(m: ^Machine, clocks: i64) {
	m.tm.waiting += clocks
	if m.tm.waiting >= m.tm.quiet do dev_timers_flush(m)
}

dev_timers_flush :: proc(m: ^Machine) {
	tm := &m.tm
	clocks := tm.waiting
	tm.waiting = 0
	if clocks != 0 {
		for &t, i in tm.t {
			select := t.mode & 3
			if !counts(tm, i) || select == 3 do continue
			t.prescale += clocks
			shift := select * 4
			ticks := t.prescale >> shift
			t.prescale -= ticks << shift
			if ticks > 0 do tick(m, i, ticks)
		}
	}
	set_quiet(tm)
}

dev_timers_hblank :: proc(m: ^Machine) {
	dev_timers_flush(m)
	for &t, i in m.tm.t {
		if t.mode & TM_ENABLE == 0 do continue
		if t.mode & 3 == 3 do tick(m, i, 1)
		if t.mode & 12 == 4 && t.mode & 0x30 != 0 do t.count = 0
	}
	set_quiet(&m.tm)
}

dev_timers_vblank :: proc(m: ^Machine, active: bool) {
	dev_timers_flush(m)
	m.tm.vblank = active
	edge: u32 = active ? 0x10 : 0x20
	for &t in m.tm.t {
		if t.mode & TM_ENABLE != 0 && t.mode & 12 == 12 && t.mode & edge != 0 do t.count = 0
	}
	set_quiet(&m.tm)
}

@(private = "file")
tick :: proc(m: ^Machine, i: int, ticks: i64) {
	t := &m.tm.t[i]
	left := ticks
	c, k := i64(t.count), i64(t.compare)
	for left > 0 {
		step := 0x10000 - c
		if k > c do step = min(step, k - c)
		step = min(step, left)
		left -= step
		c += step
		if c == k {
			timer_event(m, i, TM_COMPARE)
			if t.mode & 0x40 != 0 do c = 0
		}
		if c == 0x10000 {
			c = 0
			timer_event(m, i, TM_OVERFLOW)
			if k == 0 do timer_event(m, i, TM_COMPARE)
		}
	}
	t.count = u32(c)
}

// The enable bit of the interrupt is two below the flag.
@(private = "file")
timer_event :: proc(m: ^Machine, i: int, flag: u32) {
	t := &m.tm.t[i]
	rising := t.mode & flag == 0
	t.mode |= flag
	if rising && t.mode & (flag >> 2) != 0 do intc_raise(&m.intc, INT_TIMER0 + u32(i))
}

@(private = "file")
timer_read :: proc(m: ^Machine, a: u32) -> u32 {
	dev_timers_flush(m)
	i := a >> 11 & 3
	t := &m.tm.t[i]
	switch a >> 4 & 15 {
	case 0: return t.count
	case 1: return t.mode
	case 2: return t.compare
	case 3: return i < 2 ? t.hold : 0
	}
	return 0
}

@(private = "file")
timer_write :: proc(m: ^Machine, a, v: u32) {
	dev_timers_flush(m)
	t := &m.tm.t[a >> 11 & 3]
	switch a >> 4 & 15 {
	case 0: t.count = v & 0xffff
	case 1: t.mode = v & 0x3ff | t.mode & 0xc00 &~ v
	case 2: t.compare = v & 0xffff
	}
	set_quiet(&m.tm)
}

// ---- the link to the IOP ----

@(private = "file")
RING_ROOM :: 0x100000

Ring :: struct {
	at, count: u32,
	data:      [RING_ROOM]u32,
}

ring_push :: #force_inline proc(r: ^Ring, v: u32) {
	r.data[(r.at + r.count) & (RING_ROOM - 1)] = v
	if r.count < RING_ROOM do r.count += 1
}

ring_pop :: #force_inline proc(r: ^Ring) -> u32 {
	v := r.data[r.at]
	r.at = (r.at + 1) & (RING_ROOM - 1)
	r.count -= 1
	return v
}

@(private = "file")
ring_state :: proc(r: ^Ring, s: ^State) {
	n := u32(st_length(s, int(r.count), RING_ROOM))
	if s.loading do r.at, r.count = 0, n
	for i in 0 ..< n do st_int(s, &r.data[(r.at + i) & (RING_ROOM - 1)])
}

Sif :: struct {
	mscom, smcom, msflg, smflg, control, bd6: u32,
	// the words from the IOP and to it
	f0, f1:                                   Ring,
}

sif_state :: proc(f: ^Sif, s: ^State) {
	st_count(s, 6)
	st_ints(s, &f.mscom, &f.smcom, &f.msflg, &f.smflg, &f.control, &f.bd6)
	ring_state(&f.f0, s)
	ring_state(&f.f1, s)
}

sif_iop_read :: proc(f: ^Sif, offset: u32) -> u32 {
	switch offset {
	case 0x00: return f.mscom
	case 0x10: return f.smcom
	case 0x20: return f.msflg
	case 0x30: return f.smflg
	case 0x40: return f.control
	case 0x60: return f.bd6
	}
	return 0
}

@(private = "file")
sif_ee_write :: proc(f: ^Sif, offset, v: u32) {
	switch offset {
	case 0x00: f.mscom = v
	case 0x20: f.msflg |= v
	case 0x30: f.smflg &~= v
	case 0x40: f.control = v
	case 0x60: f.bd6 = v
	}
}

sif_iop_write :: proc(m: ^Machine, offset, v: u32) {
	f := &m.sif
	switch offset {
	case 0x10:
		f.smcom = v
		sif_interrupt(m)
	case 0x20: f.msflg &~= v
	case 0x30:
		f.smflg |= v
		sif_interrupt(m)
	case 0x40: f.control = v
	case 0x60: f.bd6 = v
	}
}

// The SBUS interrupt, which also latches the counts of T0 and T1.
@(private = "file")
sif_interrupt :: proc(m: ^Machine) {
	dev_timers_flush(m)
	m.tm.t[0].hold = m.tm.t[0].count
	m.tm.t[1].hold = m.tm.t[1].count
	intc_raise(&m.intc, INT_SBUS)
}

// ---- the registers that keep what was written ----

// The registers that read back as written, and the two RDRAM devices.
Sys :: struct {
	regs:     Kept,
	rdram:    [2]Kept,
	vif_fifo: Quad,
}

@(private = "file")
sys_read :: proc(y: ^Sys, a: u32) -> u64 {
	v := kept_get(&y.regs, a)
	// the commands of the memory controller finish at once
	return a == 0x1000f430 || a == 0x1000f410 ? v & 0x7fffffff : v
}

// A command of MCH_RICM reaches the first RDRAM device whose id is its low 6 bits, or all of them for another value.
@(private = "file")
sys_write :: proc(y: ^Sys, a: u32, v: u64) {
	kept_put(&y.regs, a, v)
	if a != 0x1000f430 do return
	reg := u32(v >> 16) & 0xfff
	target := u64(v & 63)
	found: Maybe(int)
	for &device, i in y.rdram {
		if kept_get(&device, 0x21) & 63 == target {
			found = i
			break
		}
	}
	if v >> 28 == 0xb {
		i, ok := found.?
		kept_put(&y.regs, 0x1000f440, ok ? kept_get(&y.rdram[i], reg) : 0)
	} else {
		data := kept_get(&y.regs, 0x1000f440)
		for &device, i in y.rdram {
			if found == nil || found == i do kept_put(&device, reg, data)
		}
	}
}

// ---- the register map ----

// What a physical address of the EE reaches outside the RAM.
@(private = "file")
Device :: enum {
	None,
	Timer,
	Ipu,
	Gif,
	Vif,
	Vif_Fifo,
	Ipu_Fifo,
	Dmac,
	Intc,
	Sif,
	Sys,
	Vu_Memory,
	Gs,
	Iop_Ram,
	Cdvd,
}

@(private = "file")
device_at :: proc(a: u32) -> Device {
	switch a {
	case 0x10000000 ..= 0x10001fff: return .Timer
	case 0x10002000 ..= 0x1000203f: return .Ipu
	case 0x10003000 ..= 0x100030ff, 0x10006000 ..= 0x10006fff: return .Gif
	case 0x10003800 ..= 0x10003fff: return .Vif
	case 0x10004000 ..= 0x10005fff: return .Vif_Fifo
	case 0x10007000 ..= 0x1000701f: return .Ipu_Fifo
	case 0x10008000 ..= 0x1000efff, 0x1000f520, 0x1000f590: return .Dmac
	case 0x1000f000, 0x1000f010: return .Intc
	case 0x1000f200 ..= 0x1000f27f: return .Sif
	case 0x1000f001 ..= 0x1000f00f, 0x1000f011 ..= 0x1000f1ff, 0x1000f280 ..= 0x1000f51f, 0x1000f521 ..= 0x1000f58f, 0x1000f591 ..= 0x1000ffff: return .Sys
	case 0x1a000000 ..= 0x1a00ffff, 0x1f801400 ..= 0x1f8014ff, 0x1f803800 ..= 0x1f8038ff: return .Sys
	case 0x11000000 ..= 0x1100ffff: return .Vu_Memory
	case 0x12000000 ..= 0x12001fff: return .Gs
	case 0x1c000000 ..= 0x1c1fffff: return .Iop_Ram
	case 0x1f402000 ..= 0x1f40203f: return .Cdvd
	}
	return .None
}

// The 32-bit registers that byte and halfword accesses reach as a part of the aligned word.
@(private = "file")
is_word :: proc(a: u32) -> bool {
	#partial switch device_at(a &~ 3) {
	case .Timer, .Intc, .Dmac, .Vif, .Sif: return true
	case .Gif: return a < 0x10003100
	}
	return false
}

dev_read :: proc(m: ^Machine, a, size: u32) -> u64 {
	if a & 3 != 0 && size < 4 && is_word(a) do return get(m, a &~ 3, 4) >> ((a & 3) * 8)
	if a & 7 != 0 && device_at(a) == .Gs do return gspriv_read(m, a &~ 7) >> ((a & 7) * 8)
	return get(m, a, size)
}

@(private = "file")
get :: proc(m: ^Machine, a, size: u32) -> u64 {
	switch device_at(a) {
	case .Timer:
		machine_sync_devices(m)
		return u64(timer_read(m, a))
	case .Dmac:
		machine_sync_devices(m)
		return u64(dmac_read(&m.dma, a))
	case .Gif:
		machine_sync_devices(m)
		return u64(gif_read(m, a))
	case .Sif:
		machine_sync_devices(m)
		return u64(sif_iop_read(&m.sif, a & 0xff))
	case .Vif: return u64(vif_read(m, a))
	case .Intc: return u64(a == 0x1000f000 ? m.intc.stat | machine_upcoming_vblank(m) : m.intc.mask)
	case .Gs: return gspriv_read(m, a)
	case .Ipu: return ipu_read(m, a, size)
	case .Ipu_Fifo: return ipu_read_fifo(m, a)
	case .Vu_Memory:
		if a >= 0x11008000 do gspriv_sync(m)
		p, ok := vu_memory(m, a)
		if !ok do return 0
		return size == 8 ? load(p, 0, u64) : u64(load(p, 0, u32))
	case .Iop_Ram:
		at := int(a - 0x1c000000)
		switch size {
		case 1: return u64(m.iop.ram[at])
		case 2: return u64(load(m.iop.ram[:], at, u16))
		case 4: return u64(load(m.iop.ram[:], at, u32))
		}
		return load(m.iop.ram[:], at, u64)
	case .Cdvd: return u64(cdvd_read(m, a))
	case .Sys: return sys_read(&m.sys, a)
	case .Vif_Fifo, .None:
	}
	return 0
}

// The memory of a VU from the word at a physical address.
@(private = "file")
vu_memory :: proc(m: ^Machine, a: u32) -> ([]u8, bool) {
	words: []u32
	switch a {
	case 0x11000000 ..= 0x11000fff: words = m.vu[0].code
	case 0x11004000 ..= 0x11004fff: words = m.vu[0].data
	case 0x11008000 ..= 0x1100bfff: words = m.vu[1].code
	case 0x1100c000 ..= 0x1100ffff: words = m.vu[1].data
	case: return nil, false
	}
	all := slice.to_bytes(words)
	return all[int(a) & (len(all) - 1) &~ 3:], true
}

dev_write :: proc(m: ^Machine, a, size: u32, v: u64) {
	if size < 4 && is_word(a) {
		at := a &~ 3
		shift := (a & 3) * 8
		mask := u64(size == 1 ? 0xff : 0xffff) << shift
		// the bytes that a narrow write does not cover clear nothing
		old := device_at(at) == .Intc || at == 0x1000e010 ? 0 : get(m, at, 4)
		set(m, at, 4, old &~ mask | (v << shift) & mask)
		return
	}
	if size < 8 && device_at(a) == .Gs {
		at := a &~ 7
		shift := (a & 7) * 8
		mask := (u64(1) << (size * 8) - 1) << shift
		old := at & 0x1fff == 0x1000 ? 0 : gspriv_read(m, at)
		gspriv_write(m, at, old &~ mask | (v << shift) & mask)
		return
	}
	set(m, a, size, v)
}

@(private = "file")
set :: proc(m: ^Machine, a, size: u32, v: u64) {
	#partial switch device_at(a) {
	case .Intc: intc_write(&m.intc, a, u32(v))
	case .Gs: gspriv_write(m, a, v)
	case .Vu_Memory: vu_memory_write(m, a, size, v)
	case .Sys: sys_write(&m.sys, a, v)
	case .Vif_Fifo:
		if quad_write(&m.sys.vif_fifo, a, size, v) {
			machine_sync_devices(m)
			vif_put(m, a >= 0x10005000 ? 1 : 0, m.sys.vif_fifo.q)
			machine_shorten_quantum(m)
		}
	case:
		machine_sync_devices(m)
		if set_timed(m, a, size, v) do machine_shorten_quantum(m)
	}
}

// Writes to a device that the other processors can notice. Returns false for an address without one.
@(private = "file")
set_timed :: proc(m: ^Machine, a, size: u32, v: u64) -> bool {
	w := u32(v)
	#partial switch device_at(a) {
	case .Timer: timer_write(m, a, w)
	case .Dmac: dmac_write(m, a, w)
	case .Gif: gif_write(m, a, size, v)
	case .Sif: sif_ee_write(&m.sif, a & 0xff, w)
	case .Ipu: ipu_write(m, a, w)
	case .Ipu_Fifo: ipu_write_fifo(m, a, size, v)
	case .Vif: vif_write(m, a >= 0x10003c00 ? 1 : 0, a & 0x3ff, w)
	case .Cdvd: cdvd_write(m, a, w)
	case .Iop_Ram:
		at := int(a - 0x1c000000)
		switch size {
		case 1: m.iop.ram[at] = u8(v)
		case 2: store(m.iop.ram[:], at, u16(v))
		case 4: store(m.iop.ram[:], at, w)
		case: store(m.iop.ram[:], at, v)
		}
		m.iop_quiet = false
	case: return false
	}
	return true
}

@(private = "file")
vu_memory_write :: proc(m: ^Machine, a, size: u32, v: u64) {
	second := a >= 0x11008000
	if second do gspriv_sync(m)
	if a < 0x11001000 || (second && a < 0x1100c000) {
		vu := &m.vu[second ? 1 : 0]
		w := (a & 0x3fff) >> 2
		vu_write_micro(vu, w, u32(v))
		if size == 8 do vu_write_micro(vu, w + 1, u32(v >> 32))
		return
	}
	p, ok := vu_memory(m, a)
	if !ok do return
	if size == 8 {
		store(p, 0, v)
	} else {
		store(p, 0, u32(v))
	}
}

// ---- the physical accesses of the DMA ----

dev_phys_read64 :: proc(m: ^Machine, a: u32) -> u64 {
	if a <= EE_RAM - 8 do return load(m.bus.ram[:], int(a), u64)
	if a >= SCRATCH_BASE && a < SCRATCH_BASE + SCRATCH_SIZE do return load(m.bus.scratch[:], int(a - SCRATCH_BASE), u64)
	if a >= 0x1fc00000 && a < 0x20000000 do return load(m.bus.bios[:], int(a - 0x1fc00000), u64)
	if a >= 0x10000000 && a < 0x20000000 do return dev_read(m, a, 8)
	return 0
}

dev_phys_write64 :: proc(m: ^Machine, a: u32, v: u64) {
	switch {
	case a <= EE_RAM - 8: store(m.bus.ram[:], int(a), v)
	case a >= SCRATCH_BASE && a < SCRATCH_BASE + SCRATCH_SIZE: store(m.bus.scratch[:], int(a - SCRATCH_BASE), v)
	case a >= 0x10000000 && a < 0x20000000: dev_write(m, a, 8, v)
	}
}
