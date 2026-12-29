// The memory map and the TLB of the EE. An access that is not possible returns a fault and takes no effect.
package ps2

EE_RAM :: 0x2000000
SCRATCH_BASE :: 0x70000000
SCRATCH_SIZE :: 0x4000
BIOS_SIZE :: 0x400000
TLB_COUNT :: 48

Fault_Kind :: enum {
	Tlb_Modified,
	Tlb_Load,
	Tlb_Store,
	Tlb_Load_Refill,
	Tlb_Store_Refill,
	Address_Load,
	Address_Store,
}

// nil when there is no fault, which `or_return` can pass on
Fault :: Maybe(Fault_Kind)

Tlb_Entry :: struct {
	mask, vpn2, asid, lo0, lo1: u32,
	global:                     bool,
}

@(private = "file")
tlb_matches :: proc "contextless" (e: ^Tlb_Entry, a, asid: u32) -> bool {
	return a & ~(e.mask | 0x1fff) == e.vpn2 && (e.global || e.asid == asid)
}

Cached_Page :: struct {
	tag:   u64,
	phys:  u32,
	dirty: bool,
}

// A physical address of a device register.
Phys :: distinct u32

// Where an address of the EE leads. With nil nothing answers, and reads give 0.
Place :: union {
	[^]u8,
	Phys,
}

Bus :: struct {
	ram:           ^[EE_RAM]u8,
	scratch:       ^[SCRATCH_SIZE]u8,
	bios:          ^[BIOS_SIZE]u8,
	tlb:           [TLB_COUNT]Tlb_Entry,
	active:        bool,
	asid:          u32,
	// the entries map the user addresses below 0x30000000 to the address without its top three bits
	user_identity: bool,
	cache:         [4096]Cached_Page,
	// the address that the last fault was for
	fault_address: u32,
}

bus_clear :: proc(b: ^Bus) {
	b.tlb = {}
	b.active = false
	b.asid = 0
	b.user_identity = true
	bus_flush(b)
}

@(private = "file")
bus_flush :: proc(b: ^Bus) {
	for &c in b.cache do c = {tag = max(u64)}
}

bus_state :: proc(b: ^Bus, s: ^State) {
	for &e in b.tlb {
		st_count(s, 5)
		st_ints(s, &e.mask, &e.vpn2, &e.asid, &e.lo0, &e.lo1)
		st_flag(s, &e.global)
	}
	st_flag(s, &b.active)
	st_int(s, &b.asid)
	if s.loading {
		bus_update_identity(b)
		bus_flush(b)
	}
}

@(private = "file")
bus_update_identity :: proc(b: ^Bus) {
	b.user_identity = true
	for e in b.tlb {
		size := e.mask >> 1 + 0x1000
		for lo, i in ([2]u32{e.lo0, e.lo1}) {
			half := u32(i) * size
			if lo & 2 != 0 && e.vpn2 < 0x30000000 && (lo >> 6) << 12 != (e.vpn2 + half) & 0x1fffffff {
				b.user_identity = false
				return
			}
		}
	}
}

bus_set_asid :: proc(b: ^Bus, v: u32) {
	b.asid = v & 0xff
}

bus_write_entry :: proc(b: ^Bus, i, mask, hi, lo0, lo1: u32) {
	m := mask & 0x1ffe000
	b.tlb[i] = {mask = m, vpn2 = hi & ~(m | 0x1fff), asid = hi & 0xff, lo0 = lo0, lo1 = lo1, global = lo0 & lo1 & 1 != 0}
	b.active = true
	bus_update_identity(b)
	bus_flush(b)
}

bus_entry :: proc(b: ^Bus, i: u32) -> Tlb_Entry {
	return b.tlb[i % TLB_COUNT]
}

bus_probe :: proc(b: ^Bus, hi: u32) -> (u32, bool) {
	for &e, i in b.tlb {
		if tlb_matches(&e, hi & 0xffffe000, hi & 0xff) do return u32(i), true
	}
	return 0, false
}

@(private = "file")
bus_translate :: proc(b: ^Bus, a: u32, write: bool) -> (u32, Fault) {
	vpn := a >> 12
	slot := &b.cache[vpn & 0xfff]
	tag := u64(vpn) << 8 | u64(b.asid)
	if slot.tag == tag {
		if write && !slot.dirty do return 0, .Tlb_Modified
		return slot.phys | a & 0xfff, nil
	}
	for &e in b.tlb {
		if !tlb_matches(&e, a, b.asid) do continue
		size := e.mask >> 1 + 0x1000
		lo := a & size != 0 ? e.lo1 : e.lo0
		if lo & 2 == 0 do return 0, write ? .Tlb_Store : .Tlb_Load
		phys := (lo >> 6) << 12 &~ (size - 1) | a & (size - 1)
		if write && lo & 4 == 0 do return 0, .Tlb_Modified
		slot^ = {tag = tag, phys = phys &~ 0xfff, dirty = lo & 4 != 0}
		return phys, nil
	}
	return 0, write ? .Tlb_Store_Refill : .Tlb_Load_Refill
}

@(private = "file")
bus_physical :: proc(b: ^Bus, a: u32, write: bool) -> (phys: u32, fault: Fault) {
	if a >= 0x80000000 && a < 0xc0000000 do return a & 0x1fffffff, nil
	if !b.active do return a, nil
	phys, fault = bus_translate(b, a, write)
	if fault != nil do b.fault_address = a
	return
}

// The memory or the device at a virtual address.
bus_place :: proc(b: ^Bus, a: u32, write: bool) -> (place: Place, fault: Fault) {
	if a >= SCRATCH_BASE && a < SCRATCH_BASE + SCRATCH_SIZE do return raw_data(b.scratch[a - SCRATCH_BASE:]), nil
	phys := bus_physical(b, a, write) or_return
	switch {
	case phys < EE_RAM:
		return raw_data(b.ram[phys:]), nil
	case !write && phys >= 0x1fc00000 && phys < 0x20000000:
		return raw_data(b.bios[phys - 0x1fc00000:]), nil
	case phys >= 0x10000000 && phys < 0x20000000:
		return Phys(phys), nil
	}
	return nil, nil
}

// The register that a read of a virtual address reaches.
bus_device_address :: proc(b: ^Bus, a: u32) -> (u32, bool) {
	if a >= SCRATCH_BASE && a < SCRATCH_BASE + SCRATCH_SIZE do return 0, false
	phys, fault := bus_physical(b, a, false)
	return phys, fault == nil && phys >= 0x10000000 && phys < 0x20000000
}
