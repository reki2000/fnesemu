// The machine: the memories, the clocks of the EE, the IOP and the devices, the power on and the saved states.
package ps2

import "core:mem"

@(private = "file")
SCANLINES :: 262
@(private = "file")
LINE_CLOCKS :: i64(18740)
@(private = "file")
VBLANK_LINE :: 240
@(private = "file")
QUANTUM :: i64(128)
@(private = "file")
MOST_QUANTUM :: i64(2048)
// while the IOP runs code
@(private = "file")
IOP_QUANTUM :: i64(512)
// the EE clocks of an uncached read of a register, see ps2.dart
@(private = "file")
READ_CLOCKS :: i64(32)

@(private = "file")
UNIX_TO_2000 :: i64(946684800)
@(private = "file")
JST :: i64(32400)

// The bits of the buttons in the order in which the host numbers them: up, down, left, right, triangle, square, cross, circle, L1, R1, L2, R2, L3, R3, start and select.
@(private = "file", rodata)
button_bits := [16]u32{4, 6, 7, 5, 12, 15, 14, 13, 10, 11, 8, 9, 1, 2, 3, 0}
// The sticks as the pad sends them, right X, right Y, left X and left Y, in the order of the host, which starts with the left one.
@(private = "file", rodata)
stick_axes := [4]u32{2, 3, 0, 1}

Run_Result :: enum i32 {
	Done,
	Stopped,
	Failed,
}

// What the host passes in, which stays when the machine is reset.
Host :: struct {
	buttons, axes:           u32,
	unix_seconds:            i64,
	disc_ready:              bool,
	disc_pending:            bool,
	disc_data, disc_sectors: u32,
	disc:                    Disc_Info,
	state_version:           u32,
	// the entry point of a loaded executable
	entry:                   Maybe(u32),
}

// The memories that the parts reach through pointers, which a power on keeps in place.
@(private = "file")
Memories :: struct #align(16) {
	ram:      [EE_RAM]u8,
	scratch:  [SCRATCH_SIZE]u8,
	bios:     [BIOS_SIZE]u8,
	vu0_code: [1024]u32,
	vu0_data: [1024]u32,
	vu1_code: [4096]u32,
	vu1_data: [4096]u32,
	card:     Card,
}

Machine :: struct {
	// ---- what stays over a reset ----

	// reads a sector of the disc
	host:        Reader,
	memory:      ^Memories,
	from_host:   Host,
	fields:      Fields,
	delivery:    Delivery,
	bios_mask:   u32,
	bios_loaded: bool,

	// ---- the clocks, in the order of the saved state ----

	next_line:   i64,
	last_device: i64,
	next_device: i64,
	bus_rest:    i64,
	iop_rest:    i64,
	line:        u32,
	iop_quiet:   bool,
	// the scanlines that the last run has finished
	rendered:    u32,

	// ---- the parts ----

	ee:          Ee,
	bus:         Bus,
	intc:        Intc,
	tm:          Timers,
	dma:         Dmac,
	sif:         Sif,
	sys:         Sys,
	gif:         Gif,
	gsp:         Priv,
	gs:          Gs,
	vif:         [2]Vif,
	vu:          [2]Vu,
	ipu:         Ipu,
	iop:         Iop,
	iio:         Iop_Io,
	cdvd:        Cdvd,
	sio2:        Sio2,
	spu2:        Spu2,
	idle:        Idle,
}

machine_create :: proc(host: Reader) -> ^Machine {
	m := new(Machine)
	memory := new(Memories)
	m.host = host
	m.memory = memory
	m.bios_mask = BIOS_SIZE - 1
	m.delivery.clean = true
	m.bus.ram = &memory.ram
	m.bus.scratch = &memory.scratch
	m.bus.bios = &memory.bios
	m.vu[0].code, m.vu[0].data = memory.vu0_code[:], memory.vu0_data[:]
	m.vu[1].code, m.vu[1].data = memory.vu1_code[:], memory.vu1_data[:]
	m.vu[1].second = true
	card_format(&memory.card)
	machine_power(m)
	return m
}

machine_destroy :: proc(m: ^Machine) {
	fields_destroy(&m.fields)
	priv_destroy(&m.gsp)
	free(m.memory)
	free(m)
}

machine_card :: proc(m: ^Machine) -> ^Card {
	return &m.memory.card
}

// Clears the parts, and keeps their pointers to the memories.
@(private = "file")
clear_parts :: proc(m: ^Machine) {
	ram, scratch, bios := m.bus.ram, m.bus.scratch, m.bus.bios
	vu := m.vu
	priv_destroy(&m.gsp)
	mem.zero_item(&m.ee)
	mem.zero_item(&m.bus)
	mem.zero_item(&m.intc)
	mem.zero_item(&m.tm)
	mem.zero_item(&m.dma)
	mem.zero_item(&m.sif)
	mem.zero_item(&m.sys)
	mem.zero_item(&m.gif)
	mem.zero_item(&m.gsp)
	mem.zero_item(&m.gs)
	mem.zero_item(&m.vif)
	mem.zero_item(&m.vu)
	mem.zero_item(&m.ipu)
	mem.zero_item(&m.iop)
	mem.zero_item(&m.iio)
	mem.zero_item(&m.cdvd)
	mem.zero_item(&m.sio2)
	mem.zero_item(&m.spu2)
	mem.zero_item(&m.idle)
	m.bus.ram, m.bus.scratch, m.bus.bios = ram, scratch, bios
	for &v, i in m.vu {
		v.code, v.data, v.second = vu[i].code, vu[i].data, vu[i].second
	}
}

// Clears the machine but for the memory of the EE and the BIOS, and powers it on.
machine_power :: proc(m: ^Machine) {
	gspriv_sync(m)
	clear_parts(m)
	mem.zero_item(&m.memory.scratch)
	for &v in m.vu {
		mem.zero_slice(v.code)
		mem.zero_slice(v.data)
		for &f in v.flags do f.mac, f.clip = 0, 0
		vu_reset(&v)
	}
	m.last_device, m.bus_rest, m.iop_rest = 0, 0, 0
	m.line, m.rendered = 0, 0
	m.iop_quiet = false
	fields_reset(&m.fields)
	bus_clear(&m.bus)
	gif_power_on(&m.gif)
	gs_power_on(&m.gs)
	for &v in m.vif do vif_reset(&v)
	m.gsp.reg[P_IMR] = 0xff00
	ipu_power_on(&m.ipu)
	for &device in m.sys.rdram do kept_put(&device, 0x21, 0x1f)
	ee_reset(&m.ee)
	iop_reset(&m.iop)
	iopio_power_on(&m.iio)
	sio2_power_on(&m.sio2)
	spu2_power_on(&m.spu2)
	idle_reset(&m.idle)
	m.sio2.card = &m.memory.card
	m.next_line = LINE_CLOCKS
	m.next_device = QUANTUM
	take_disc(m)
	if entry, ok := m.from_host.entry.?; ok do ee_jump(&m.ee, entry)
}

// The vertical blank interrupt that the next scanline raises when it comes within a read of a register.
machine_upcoming_vblank :: proc(m: ^Machine) -> u32 {
	if m.next_line - m.ee.clocks > READ_CLOCKS do return 0
	switch m.line + 1 {
	case VBLANK_LINE: return 1 << INT_VBLANK_START
	case SCANLINES: return 1 << INT_VBLANK_END
	}
	return 0
}

// ---- the clocks ----

@(private = "file")
devices_busy :: proc(m: ^Machine) -> bool {
	return dmac_needs_service(m) || m.ipu.busy || (m.bios_loaded && (m.iio.dirty || iopio_runnable(m) || m.sif.f0.count > 0 || m.sif.f1.count > 0 || cdvd_active(&m.cdvd)))
}

@(private = "file")
next_quantum :: proc(m: ^Machine) -> i64 {
	if devices_busy(m) do return QUANTUM
	q := m.bios_loaded && !m.iop_quiet ? IOP_QUANTUM : MOST_QUANTUM
	q = min(q, timers_next(&m.tm) * 2)
	if m.dma.gif_finishing do q = min(q, m.dma.gif_left * 2)
	if m.bios_loaded do q = min(q, iopio_next_event(m) * 8)
	return max(q, QUANTUM)
}

machine_sync_devices :: proc(m: ^Machine) {
	if m.ee.clocks > m.last_device && m.next_device - m.last_device > QUANTUM do advance_devices(m)
}

machine_shorten_quantum :: proc(m: ^Machine) {
	if m.next_device > m.ee.clocks + QUANTUM do m.next_device = min(m.next_device, m.ee.clocks + next_quantum(m))
}

@(private = "file")
advance_devices :: proc(m: ^Machine) {
	clocks := m.ee.clocks - m.last_device
	// first, as the end of a transfer can lead to a write that asks for the devices again
	m.last_device = m.ee.clocks
	elapsed := clocks + m.bus_rest
	m.bus_rest = elapsed & 1
	dev_timers_advance(m, elapsed >> 1)
	dmac_advance(m, elapsed >> 1)
	dmac_service(m)
	ipu_service(m)
	if m.bios_loaded do advance_iop(m, clocks)
	m.next_device = m.ee.clocks + next_quantum(m)
}

// The IOP runs at 1/8 of the clock of the EE.
@(private = "file")
advance_iop :: proc(m: ^Machine, clocks: i64) {
	m.iop_rest += clocks
	steps := m.iop_rest >> 3
	m.iop_rest &= 7
	if steps <= 0 do return
	// an IOP that waits touches no register, so the slice passes at once
	if iop_skip_idle(m, u32(steps)) {
		iop_devices(m, steps)
		m.iop_quiet = !iopio_asserted(&m.iio)
		return
	}
	m.iop_quiet = false
	for steps > 0 {
		slice := min(steps, IOP_QUANTUM >> 3)
		ran := slice
		if !iop_skip_idle(m, u32(slice)) {
			iop_step(m)
			ran = 1
		}
		steps -= ran
		iop_devices(m, ran)
	}
}

@(private = "file")
iop_devices :: proc(m: ^Machine, clocks: i64) {
	iopio_advance(m, clocks)
	iopio_service(m)
	if m.iio.dirty {
		m.iio.dirty = false
		m.iop.line = iopio_asserted(&m.iio)
	}
}

@(private = "file")
end_of_line :: proc(m: ^Machine) {
	if m.ee.clocks > m.last_device do advance_devices(m)
	dev_timers_hblank(m)
	if m.bios_loaded do iopio_hblank(m)
	m.line += 1
	switch m.line {
	case VBLANK_LINE:
		dev_timers_vblank(m, true)
		intc_raise(&m.intc, INT_VBLANK_START)
		gspriv_vblank(m)
		iopio_raise(m, IRQ_VBLANK_START)
	case SCANLINES:
		m.line = 0
		dev_timers_vblank(m, false)
		intc_raise(&m.intc, INT_VBLANK_END)
		iopio_raise(m, IRQ_VBLANK_END)
	}
	if m.iio.dirty do m.iop_quiet = false
	gspriv_end_line(m)
	machine_shorten_quantum(m)
}

@(private = "file")
update_lines :: proc(m: ^Machine) {
	m.intc.dirty, m.dma.dirty = false, false
	ee_set_line(&m.ee, IP_INTC, m.intc.stat & m.intc.mask != 0)
	ee_set_line(&m.ee, IP_DMAC, dmac_asserted(&m.dma))
}

@(private = "file")
lines_changed :: #force_inline proc(m: ^Machine) -> bool {
	return m.intc.dirty || m.dma.dirty
}

// Runs until `lines` scanlines are finished, or an instruction is not implemented.
@(private = "file")
run_lines :: proc(m: ^Machine, lines: u32) -> Run_Result {
	for m.rendered < lines {
		limit := min(m.next_line, m.next_device)
		for m.ee.clocks < limit {
			if idle_skip(m, limit, m.next_line - READ_CLOCKS) || idle_skip_spin(m, limit) do continue
			at := m.ee.pc
			if !ee_step(m) do return .Stopped
			idle_observe(m, at)
			if lines_changed(m) do update_lines(m)
			if m.next_device < limit do break
		}
		if m.ee.clocks >= m.next_line {
			m.next_line += LINE_CLOCKS
			end_of_line(m)
			m.rendered += 1
		}
		if m.ee.clocks >= m.next_device do advance_devices(m)
		if lines_changed(m) do update_lines(m)
	}
	return .Done
}

machine_run :: proc(m: ^Machine, lines: u32) -> Run_Result {
	machine_look_up_disc(m)
	take_input(m)
	m.rendered = 0
	m.spu2.audio_count = 0
	m.sio2.card_dirty = false
	return run_lines(m, lines)
}

// ---- what the host passes in ----

@(private = "file")
take_input :: proc(m: ^Machine) {
	from := &m.from_host
	held: u32 = 0xffff
	for bit, i in button_bits {
		if on(from.buttons, u32(i)) do held &~= 1 << bit
	}
	for &to, i in m.sio2.stick do to = u32(i32(i8(from.axes >> (stick_axes[i] * 8))) + 0x80)
	m.cdvd.host_clock = from.unix_seconds - UNIX_TO_2000 + JST
	m.sio2.buttons = held
}

@(private = "file")
take_disc :: proc(m: ^Machine) {
	from := &m.from_host
	m.cdvd.ready = from.disc_ready
	m.cdvd.sectors = from.disc_sectors
	m.cdvd.disc = from.disc
}

// A new disc, or none. It is looked up when its sectors can be read.
machine_set_disc :: proc(m: ^Machine, present: bool) {
	from := &m.from_host
	from.disc = {}
	from.disc_ready, from.disc_pending = present, present
	take_disc(m)
}

machine_look_up_disc :: proc(m: ^Machine) {
	from := &m.from_host
	if !from.disc_pending do return
	info, err := disc_look(m.host, from.disc_data, from.disc_sectors)
	if err != .None do return
	from.disc = info
	from.disc_pending = false
	take_disc(m)
}

machine_load_bios :: proc(m: ^Machine, from: []u8) {
	mem.zero_item(&m.memory.bios)
	copy(m.memory.bios[:], from)
	m.bios_loaded = true
	machine_power(m)
}

// Loads a little-endian 32-bit MIPS executable. Returns false when it is not one.
machine_load_elf :: proc(m: ^Machine, elf: []u8) -> bool {
	if len(elf) < 52 || load(elf, 0, u32) != 0x464c457f || load(elf, 4, u16) != 0x0101 || load(elf, 16, u32) != 0x00080002 do return false
	table := int(load(elf, 28, u32))
	step := int(load(elf, 42, u16))
	count := int(load(elf, 44, u16))
	if step < 32 || table + count * step > len(elf) do return false
	// all segments are checked before the memory changes
	for pass in 0 ..< 2 {
		for i in 0 ..< count {
			h := table + i * step
			if load(elf, h, u32) != 1 do continue
			offset := int(load(elf, h + 4, u32))
			to := int(load(elf, h + 8, u32))
			size := int(load(elf, h + 16, u32))
			room := int(load(elf, h + 20, u32))
			if pass == 0 {
				if offset + size > len(elf) || size > room || to + room > EE_RAM do return false
			} else {
				copy(m.memory.ram[to:], elf[offset:][:size])
			}
		}
		if pass == 0 do mem.zero_item(&m.memory.ram)
	}
	m.from_host.entry = load(elf, 24, u32)
	machine_power(m)
	return true
}

// ---- the saved states ----

machine_state :: proc(m: ^Machine, s: ^State) {
	st_section(s, "ps2")
	st_count(s, 7)
	st_ints(s, &m.next_line, &m.last_device, &m.next_device, &m.bus_rest, &m.iop_rest)
	st_int(s, &m.line)
	entry, has_entry := m.from_host.entry.?
	loaded := st_long(s, has_entry ? i64(entry) : -1)
	if loaded >= 0 {
		m.from_host.entry = u32(loaded)
	} else {
		m.from_host.entry = nil
	}
	st_flag(s, &m.bios_loaded)
	st_array(s, m.memory.ram[:])
	st_array(s, m.memory.scratch[:])
	st_array(s, m.iop.ram[:])
	// the EE and its interrupts and timers
	st_array(s, m.iop.scratch[:])
	ee_state(&m.ee, s)
	bus_state(&m.bus, s)
	st_section(s, "ee io")
	st_count(s, 2)
	st_ints(s, &m.intc.stat, &m.intc.mask)
	timers_state(&m.tm, s)
	dmac_state(&m.dma, s)
	state_gs(m, s)
	// the other devices and the IOP
	ipu_state(&m.ipu, s)
	gif_state(&m.gif, s)
	sif_state(&m.sif, s)
	for &v in m.vu do vu_state(&v, s)
	vif_state(&m.vif[0], s, "vif0")
	vif_state(&m.vif[1], s, "vif1")
	quad_state(&m.sys.vif_fifo, s)
	kept_state(&m.sys.regs, s)
	for &device in m.sys.rdram do kept_state(&device, s)
	iop_state(&m.iop, s)
	iopio_state(m, s)
}

@(private = "file")
state_gs :: proc(m: ^Machine, s: ^State) {
	st_section(s, "gs")
	st_count(s, 49)
	for &r in m.gsp.reg do st_int(s, &r)
	st_ints(s, &m.gsp.field, &m.gsp.interrupts)
	gs_state_registers(&m.gs, s)
	gs_state_memory(&m.gs, s)
	state_picture(m, s)
	priv_state(&m.gsp, s, m.gs.cur.q)
}

// The woven or filtered picture of the fields, or nothing.
@(private = "file")
state_picture :: proc(m: ^Machine, s: ^State) {
	f := &m.fields
	n := st_length(s, f.has_planes && !f.has_still ? 4 : 0, 4)
	if n == 0 {
		if s.loading do fields_reset(f)
		return
	}
	width, height := f.width, f.rows * 2
	shown_width, shown_height := f.display_width, f.display_height
	st_ints(s, &width, &height, &shown_width, &shown_height)
	if !s.loading {
		st_array(s, fields_image(f))
		return
	}
	if n != 4 || width == 0 || width > 4096 || height == 0 || height > 4096 || height & 1 != 0 {
		s.failed = true
		return
	}
	st_array(s, fields_begin_woven(f, width, height / 2, shown_width, shown_height))
	fields_split(f)
}

// Restores what follows from a loaded state.
machine_state_loaded :: proc(m: ^Machine) {
	idle_reset(&m.idle)
	m.iop_quiet = false
	m.rendered = 0
	gif_paths_follow(&m.gif)
	gspriv_expect(m)
	update_lines(m)
	m.iop.line = iopio_asserted(&m.iio)
	m.iio.dirty = false
}
