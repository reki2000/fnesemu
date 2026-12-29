// The I/O processor: a MIPS I (R3000A class) CPU without the GTE, and its memory map. A load lands after the next instruction, unless that writes the register itself.
package ps2

IOP_RAM_SIZE :: 0x200000

@(private = "file")
C0_BADVADDR :: 8
@(private = "file")
C0_STATUS :: 12
@(private = "file")
C0_CAUSE :: 13
@(private = "file")
C0_EPC :: 14
@(private = "file")
C0_PRID :: 15

@(private = "file")
Exception :: enum u32 {
	Interrupt     = 0,
	Address_Load  = 4,
	Address_Store = 5,
	Syscall       = 8,
	Breakpoint    = 9,
	Reserved      = 10,
	Unusable      = 11,
	Overflow      = 12,
}

Iop :: struct {
	ram:             [IOP_RAM_SIZE]u8,
	r:               [32]u32,
	cop0:            [32]u32,
	pc, next_pc:     u32,
	inst_pc:         u32,
	hi, lo:          u32,
	clocks:          i64,
	next_delay_reg:  u32,
	delay_reg:       u32,
	next_delay_val:  i64,
	delay_val:       i64,
	imm_reg:         u32,
	imm_val:         u32,
	in_branch_delay: bool,
	in_delay_slot:   bool,
	line:            bool,
	scratch:         [1024]u8,
}

iop_reset :: proc(c: ^Iop) {
	c.r = {}
	c.cop0 = {}
	c.cop0[C0_STATUS] = 0x00400000
	c.cop0[C0_PRID] = 0x1f
	c.pc, c.next_pc = 0xbfc00000, 0xbfc00004
	c.hi, c.lo = 0, 0
	c.next_delay_reg, c.delay_reg = 0, 0
	c.in_delay_slot, c.in_branch_delay, c.line = false, false, false
}

iop_state :: proc(c: ^Iop, s: ^State) {
	st_section(s, "iop")
	st_array(s, c.r[:])
	st_array(s, c.cop0[:])
	st_count(s, 10)
	st_ints(s, &c.pc, &c.next_pc, &c.hi, &c.lo)
	st_int(s, &c.clocks)
	st_int(s, &c.next_delay_reg)
	st_int(s, &c.next_delay_val)
	st_int(s, &c.delay_reg)
	st_int(s, &c.delay_val)
	st_int(s, &c.inst_pc)
	st_flags(s, &c.in_delay_slot, &c.in_branch_delay, &c.line)
}

@(private = "file")
isolated :: proc(c: ^Iop) -> bool {
	return on(c.cop0[C0_STATUS], 16)
}

@(private = "file")
line_bit :: #force_inline proc(c: ^Iop) -> u32 {
	return c.line ? 0x400 : 0
}

@(private = "file")
pending :: proc(c: ^Iop) -> bool {
	sr := c.cop0[C0_STATUS]
	if sr & 1 == 0 do return false
	return (c.cop0[C0_CAUSE] & 0x300 | line_bit(c)) & sr & 0xff00 != 0
}

// Cause.IP2 mirrors the interrupt line.
@(private = "file")
mirror :: #force_inline proc(c: ^Iop) {
	c.cop0[C0_CAUSE] = c.cop0[C0_CAUSE] &~ 0x400 | line_bit(c)
}

@(private = "file")
exception :: proc(c: ^Iop, code: Exception, cop: u32 = 0) {
	sr := c.cop0[C0_STATUS]
	cause := c.cop0[C0_CAUSE] &~ 0xb000007c
	cause |= u32(code) << 2 | cop << 28
	if c.in_delay_slot {
		c.cop0[C0_EPC] = c.inst_pc - 4
		cause |= 0x80000000
	} else {
		c.cop0[C0_EPC] = c.inst_pc
	}
	c.cop0[C0_CAUSE] = cause
	c.cop0[C0_STATUS] = sr &~ 0x3f | (sr << 2) & 0x3c
	vector: u32 = on(sr, 22) ? 0xbfc00180 : 0x80000080
	c.pc, c.next_pc = vector, vector + 4
	c.in_delay_slot, c.in_branch_delay = false, false
	c.next_delay_reg = 0
}

// Writes a register at the end of the instruction.
@(private = "file")
set :: #force_inline proc(c: ^Iop, n, v: u32) {
	c.imm_reg, c.imm_val = n, v
}

// Writes a register after the delay slot.
@(private = "file")
delay :: proc(c: ^Iop, n: u32, v: i64) {
	if n == c.delay_reg do c.delay_reg, c.delay_val = 0, 0
	c.next_delay_reg, c.next_delay_val = n, v
}

@(private = "file")
jump :: proc(c: ^Iop, to: u32) {
	c.in_branch_delay = true
	c.next_pc = to
}

@(private = "file")
branch :: proc(c: ^Iop, taken: bool, rel: i32) {
	c.in_branch_delay = true
	if taken do c.next_pc = c.pc + u32(rel << 2)
}

@(private = "file")
link :: proc(c: ^Iop, taken: bool, rd, to: u32) {
	set(c, rd, c.pc + 4)
	c.in_branch_delay = true
	if taken do c.next_pc = to
}

@(private = "file")
misaligned :: proc(c: ^Iop, addr: u32, code: Exception) {
	c.cop0[C0_BADVADDR] = addr
	exception(c, code)
}

// What LWL and LWR merge into: the register, or a load of it on its way.
@(private = "file")
merge_base :: proc(c: ^Iop, n: u32) -> u32 {
	return n == c.delay_reg ? u32(c.delay_val) : c.r[n]
}

@(private = "file")
cop0_op :: proc(c: ^Iop, i: Instruction, b: u32) {
	switch {
	case i.rs == 0: delay(c, i.rt, i64(c.cop0[i.rd]))
	case i.rs == 4:
		switch i.rd {
		case 13: c.cop0[13] = c.cop0[13] &~ 0x300 | b & 0x300
		case 12, 3, 5 ..= 7, 9, 11: c.cop0[i.rd] = b
		}
	case i.funct == 0x10:
		// RFE
		sr := c.cop0[C0_STATUS]
		c.cop0[C0_STATUS] = sr &~ 0x0f | (sr >> 2) & 0x0f
	case: exception(c, .Reserved)
	}
}

// ---- memory ----

// The memory outside the RAM at a physical address, or nil for a device.
@(private = "file")
place :: #force_inline proc(m: ^Machine, phys: u32, writing: bool) -> []u8 {
	if phys >= 0x1fc00000 {
		if writing do return nil
		return m.bus.bios[(phys - 0x1fc00000) & m.bios_mask:]
	}
	if phys >= 0x1f800000 && phys < 0x1f800400 do return m.iop.scratch[phys - 0x1f800000:]
	return nil
}

iop_read :: proc(m: ^Machine, $T: typeid, a: u32) -> T {
	phys := a & 0x1fffffff
	if phys < 0x00800000 do return load(m.iop.ram[:], int(phys & (IOP_RAM_SIZE - 1) &~ (size_of(T) - 1)), T)
	if p := place(m, phys, false); p != nil do return load(p, 0, T)
	return T(iopio_read(m, phys, size_of(T)))
}

iop_write :: proc(m: ^Machine, a: u32, v: $T) {
	phys := a & 0x1fffffff
	if phys < 0x00800000 {
		store(m.iop.ram[:], int(phys & (IOP_RAM_SIZE - 1) &~ (size_of(T) - 1)), v)
		return
	}
	if p := place(m, phys, true); p != nil {
		store(p, 0, v)
	} else {
		iopio_write(m, phys, size_of(T), u32(v))
	}
}

// ---- the CPU ----

// Runs `steps` steps at once while the IOP waits for an interrupt in a jump to itself with a NOP in its delay slot. Returns false, without a step, when it does not wait so.
iop_skip_idle :: proc(m: ^Machine, steps: u32) -> bool {
	c := &m.iop
	if c.next_delay_reg != 0 || isolated(c) || pending(c) do return false
	pc := c.pc
	loop_at: u32
	switch {
	case !c.in_branch_delay && c.next_pc == pc + 4: loop_at = pc
	case c.in_branch_delay && c.next_pc == pc - 4: loop_at = pc - 4
	case: return false
	}
	ins := iop_read(m, u32, loop_at)
	same := ins == 0x1000ffff || (ins >> 26 == 2 && (ins & 0x3ffffff) << 2 == loop_at & 0x0ffffffc)
	if !same || loop_at & 0xf0000000 != (loop_at + 4) & 0xf0000000 || iop_read(m, u32, loop_at + 4) != 0 do return false
	c.clocks += i64(steps)
	mirror(c)
	// the instruction that runs last is the NOP after an even count from the jump
	count := steps + u32(loop_at != pc)
	nop_last := count & 1 == 0
	c.inst_pc = nop_last ? loop_at + 4 : loop_at
	c.in_delay_slot = nop_last
	c.pc = nop_last ? loop_at : loop_at + 4
	c.next_pc = nop_last ? loop_at + 4 : loop_at
	c.in_branch_delay = !nop_last
	return true
}

iop_step :: proc(m: ^Machine) {
	c := &m.iop
	c.clocks += 1
	ip := c.cop0[C0_CAUSE] & 0x300 | line_bit(c)
	mirror(c)
	sr := c.cop0[C0_STATUS]
	at := c.pc
	c.inst_pc = at
	c.in_delay_slot = c.in_branch_delay
	if sr & 1 != 0 && ip & sr & 0xff00 != 0 {
		// the interrupted instruction does not run; the load before it still completes
		if c.next_delay_reg != 0 do c.r[c.next_delay_reg] = u32(c.next_delay_val)
		c.r[0] = 0
		exception(c, .Interrupt)
		return
	}
	ins := Instruction(iop_read(m, u32, at))
	c.pc = c.next_pc
	c.next_pc = c.pc + 4
	c.in_branch_delay = false
	c.delay_reg, c.delay_val = c.next_delay_reg, c.next_delay_val
	c.next_delay_reg, c.imm_reg, c.imm_val = 0, 0, 0
	execute(m, ins)
	d := c.delay_reg
	if d != 0 && c.next_delay_reg != d do c.r[d] = u32(c.delay_val)
	c.delay_reg = 0
	if c.imm_reg != 0 do c.r[c.imm_reg] = c.imm_val
	c.r[0] = 0
}

// Loads a `T` into a register after the delay slot, sign-extended when `T` is signed.
@(private = "file")
load_register :: proc(m: ^Machine, $T: typeid, n, ea: u32) {
	if ea & (size_of(T) - 1) != 0 {
		misaligned(&m.iop, ea, .Address_Load)
	} else {
		delay(&m.iop, n, i64(iop_read(m, T, ea)))
	}
}

@(private = "file")
store_register :: proc(m: ^Machine, $T: typeid, ea, v: u32) {
	if ea & (size_of(T) - 1) != 0 {
		misaligned(&m.iop, ea, .Address_Store)
	} else if !isolated(&m.iop) {
		iop_write(m, ea, T(v))
	}
}

// LWL (`left`) and LWR.
@(private = "file")
load_part :: proc(m: ^Machine, n, ea: u32, $left: bool) {
	v := iop_read(m, u32, ea &~ 3)
	sh := (ea & 3) * 8
	to: u32
	when left {
		to = sh == 24 ? v : v << (24 - sh) | merge_base(&m.iop, n) & (0xffffff >> sh)
	} else {
		to = sh == 0 ? v : v >> sh | merge_base(&m.iop, n) &~ (0xffffffff >> sh)
	}
	delay(&m.iop, n, i64(to))
}

// SWL (`left`) and SWR.
@(private = "file")
store_part :: proc(m: ^Machine, ea, b: u32, $left: bool) {
	at := ea &~ 3
	sh := (ea & 3) * 8
	v := b
	when left {
		if sh != 24 do v = b >> (24 - sh) | iop_read(m, u32, at) & (0xffffff00 << sh)
	} else {
		if sh != 0 do v = b << sh | iop_read(m, u32, at) & (1 << sh - 1)
	}
	if !isolated(&m.iop) do iop_write(m, at, v)
}

@(private = "file")
execute :: proc(m: ^Machine, i: Instruction) {
	c := &m.iop
	ins := u32(i)
	rel := i32(i16(ins))
	imm := ins & 0xffff
	a, b := c.r[i.rs], c.r[i.rt]
	sa := i32(a)
	urel := u32(rel)
	ea := a + urel
	region := c.pc & 0xf0000000 | (ins & 0x3ffffff) << 2
	switch i.op {
	case 0x00: special(m, i, a, b)
	case 0x01:
		taken := i.rt & 1 != 0 ? sa >= 0 : sa < 0
		if i.rt & 0x1e == 0x10 {
			link(c, taken, 31, c.pc + u32(rel << 2))
		} else {
			branch(c, taken, rel)
		}
	case 0x02: jump(c, region)
	case 0x03: link(c, true, 31, region)
	case 0x04: branch(c, a == b, rel)
	case 0x05: branch(c, a != b, rel)
	case 0x06: branch(c, sa <= 0, rel)
	case 0x07: branch(c, sa > 0, rel)
	case 0x08:
		if on(~(a ~ urel) & (ea ~ a), 31) {
			exception(c, .Overflow)
		} else {
			set(c, i.rt, ea)
		}
	case 0x09: set(c, i.rt, ea)
	case 0x0a: set(c, i.rt, u32(sa < rel))
	case 0x0b: set(c, i.rt, u32(a < urel))
	case 0x0c: set(c, i.rt, a & imm)
	case 0x0d: set(c, i.rt, a | imm)
	case 0x0e: set(c, i.rt, a ~ imm)
	case 0x0f: set(c, i.rt, imm << 16)
	case 0x10: cop0_op(c, i, b)
	case 0x11 ..= 0x13, 0x32, 0x3a: exception(c, .Unusable, i.op & 3)
	case 0x20: load_register(m, i8, i.rt, ea)
	case 0x21: load_register(m, i16, i.rt, ea)
	case 0x22: load_part(m, i.rt, ea, true)
	case 0x23: load_register(m, u32, i.rt, ea)
	case 0x24: load_register(m, u8, i.rt, ea)
	case 0x25: load_register(m, u16, i.rt, ea)
	case 0x26: load_part(m, i.rt, ea, false)
	case 0x28: store_register(m, u8, ea, b)
	case 0x29: store_register(m, u16, ea, b)
	case 0x2a: store_part(m, ea, b, true)
	case 0x2b: store_register(m, u32, ea, b)
	case 0x2e: store_part(m, ea, b, false)
	case: exception(c, .Reserved)
	}
}

@(private = "file")
special :: proc(m: ^Machine, i: Instruction, a, b: u32) {
	c := &m.iop
	rd, sh := i.rd, i.sa
	n := a & 31
	sa, sb := i32(a), i32(b)
	switch i.funct {
	case 0x00: set(c, rd, b << sh)
	case 0x02: set(c, rd, b >> sh)
	case 0x03: set(c, rd, u32(sb >> sh))
	case 0x04: set(c, rd, b << n)
	case 0x06: set(c, rd, b >> n)
	case 0x07: set(c, rd, u32(sb >> n))
	case 0x08: jump(c, a)
	case 0x09: link(c, true, rd, a)
	case 0x0c: exception(c, .Syscall)
	case 0x0d: exception(c, .Breakpoint)
	case 0x10: set(c, rd, c.hi)
	case 0x11: c.hi = a
	case 0x12: set(c, rd, c.lo)
	case 0x13: c.lo = a
	case 0x18:
		p := u64(i64(sa) * i64(sb))
		c.lo, c.hi = u32(p), u32(p >> 32)
	case 0x19:
		p := u64(a) * u64(b)
		c.lo, c.hi = u32(p), u32(p >> 32)
	case 0x1a:
		// the overflow of the most negative number by -1 gives itself and no rest
		if b == 0 {
			c.lo = on(a, 31) ? 1 : 0xffffffff
			c.hi = a
		} else {
			c.lo, c.hi = u32(sa / sb), u32(sa % sb)
		}
	case 0x1b:
		c.lo = b == 0 ? 0xffffffff : a / b
		c.hi = b == 0 ? a : a % b
	case 0x20:
		r := a + b
		if on(~(a ~ b) & (r ~ a), 31) {
			exception(c, .Overflow)
		} else {
			set(c, rd, r)
		}
	case 0x21: set(c, rd, a + b)
	case 0x22:
		r := a - b
		if on((a ~ b) & (r ~ a), 31) {
			exception(c, .Overflow)
		} else {
			set(c, rd, r)
		}
	case 0x23: set(c, rd, a - b)
	case 0x24: set(c, rd, a & b)
	case 0x25: set(c, rd, a | b)
	case 0x26: set(c, rd, a ~ b)
	case 0x27: set(c, rd, ~(a | b))
	case 0x2a: set(c, rd, u32(sa < sb))
	case 0x2b: set(c, rd, u32(a < b))
	case: exception(c, .Reserved)
	}
}
