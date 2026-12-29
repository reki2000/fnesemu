// The EE core, an R5900. A general register is two adjacent 64-bit words, and most instructions touch only the low one.
package ps2

import "base:intrinsics"
import "core:slice"

// The fields of an instruction. COP1 names `rs` the format and `rt`, `rd` and `sa` ft, fs and fd.
Instruction :: bit_field u32 {
	funct: u32 | 6,
	sa:    u32 | 5,
	rd:    u32 | 5,
	rt:    u32 | 5,
	rs:    u32 | 5,
	op:    u32 | 6,
}

imm16 :: #force_inline proc "contextless" (i: Instruction) -> u32 {
	return u32(i) & 0xffff
}

simm16 :: #force_inline proc "contextless" (i: Instruction) -> i64 {
	return i64(i16(u32(i)))
}

@(private = "file")
Opcode :: enum u32 {
	Special, Regimm, J, Jal, Beq, Bne, Blez, Bgtz,
	Addi, Addiu, Slti, Sltiu, Andi, Ori, Xori, Lui,
	Cop0, Cop1, Cop2,
	Beql = 20, Bnel, Blezl, Bgtzl, Daddi, Daddiu, Ldl, Ldr,
	Mmi,
	Lq = 30, Sq, Lb, Lh, Lwl, Lw, Lbu, Lhu, Lwr, Lwu,
	Sb, Sh, Swl, Sw, Sdl, Sdr, Swr, Cache,
	Lwc1 = 49, Pref = 51, Lqc2 = 54, Ld, Swc1 = 57, Sqc2 = 62, Sd,
}

@(private = "file")
Special :: enum u32 {
	Sll, Srl = 2, Sra, Sllv, Srlv = 6, Srav, Jr, Jalr, Movz, Movn, Syscall, Break, Sync = 15,
	Mfhi, Mthi, Mflo, Mtlo, Dsllv, Dsrlv = 22, Dsrav, Mult, Multu, Div, Divu,
	Add = 32, Addu, Sub, Subu, And, Or, Xor, Nor, Mfsa, Mtsa, Slt, Sltu, Dadd, Daddu, Dsub, Dsubu,
	Tge, Tgeu, Tlt, Tltu, Teq, Tne = 54, Dsll = 56, Dsrl = 58, Dsra, Dsll32, Dsrl32 = 62, Dsra32,
}

// the numbers of the COP0 registers that the core treats by name
C0_INDEX :: 0
C0_RANDOM :: 1
C0_ENTRYLO0 :: 2
C0_ENTRYLO1 :: 3
C0_CONTEXT :: 4
C0_PAGEMASK :: 5
C0_WIRED :: 6
C0_BADVADDR :: 8
C0_COUNT :: 9
C0_ENTRYHI :: 10
C0_COMPARE :: 11
C0_STATUS :: 12
C0_CAUSE :: 13
C0_EPC :: 14
C0_PRID :: 15
C0_CONFIG :: 16
C0_ERROREPC :: 30

Status :: bit_field u32 {
	ie:  bool | 1,
	exl: bool | 1,
	erl: bool | 1,
	ksu: u32  | 2,
	_:   u32  | 11,
	eie: bool | 1,
	_:   u32  | 5,
	bev: bool | 1,
	_:   u32  | 5,
	cu:  u32  | 4,
}

IP_INTC :: 0x400
IP_DMAC :: 0x800
IP_TIMER :: 0x8000

@(private = "file")
Exception :: enum u32 {
	Interrupt          = 0,
	Tlb_Modified       = 1,
	Tlb_Load           = 2,
	Tlb_Store          = 3,
	Address_Load       = 4,
	Address_Store      = 5,
	Syscall            = 8,
	Breakpoint         = 9,
	Unusable           = 11,
	Overflow           = 12,
	Trap               = 13,
}

Ee :: struct #align (16) {
	gpr:            [32][2]i64,
	// HI, LO, HI1 and LO1
	mul:            [4]i64,
	cop0:           [32]u32,
	fpr:            [32]u32,
	// the accumulator of COP1 and FCR31
	fctl:           [2]u32,
	sa:             u32,
	pc, next_pc:    u32,
	clocks:         i64,
	branch_pending: bool,
	in_delay_slot:  bool,
}

reg :: #force_inline proc "contextless" (e: ^Ee, n: u32) -> i64 {
	return e.gpr[n][0]
}

set_reg :: #force_inline proc "contextless" (e: ^Ee, n: u32, v: i64) {
	if n != 0 do e.gpr[n][0] = v
}

set128 :: #force_inline proc "contextless" (e: ^Ee, n: u32, lo, hi: i64) {
	if n != 0 do e.gpr[n] = {lo, hi}
}

ee_reset :: proc(e: ^Ee) {
	e^ = {}
	e.pc, e.next_pc = 0xbfc00000, 0xbfc00004
	e.cop0[C0_PRID] = 0x2e20
	e.cop0[C0_CONFIG] = 0x440
	e.cop0[C0_RANDOM] = TLB_COUNT - 1
	e.cop0[C0_STATUS] = transmute(u32)Status{erl = true, bev = true, cu = 7}
}

ee_state :: proc(e: ^Ee, s: ^State) {
	st_section(s, "r5900")
	st_array(s, slice.to_bytes(e.gpr[:]))
	st_array(s, e.cop0[:])
	st_array(s, e.fpr[:])
	st_count(s, 10)
	st_ints(s, &e.mul[0], &e.mul[1], &e.mul[2], &e.mul[3])
	st_int(s, &e.sa)
	st_ints(s, &e.pc, &e.next_pc, &e.fctl[0], &e.fctl[1])
	st_int(s, &e.clocks)
	st_flags(s, &e.branch_pending, &e.in_delay_slot)
}

ee_jump :: proc(e: ^Ee, to: u32) {
	e.pc, e.next_pc = to, to + 4
	e.branch_pending = false
}

ee_interrupt_ready :: proc(e: ^Ee) -> bool {
	status := e.cop0[C0_STATUS]
	return status & 0x10007 == 0x10001 && e.cop0[C0_CAUSE] & status & 0xff00 != 0
}

ee_idle_clocks :: proc(e: ^Ee, spent: u32) {
	e.clocks += i64(spent)
	e.cop0[C0_COUNT] += spent
}

ee_set_line :: proc(e: ^Ee, bit: u32, high: bool) {
	if high {
		e.cop0[C0_CAUSE] |= bit
	} else {
		e.cop0[C0_CAUSE] &~= bit
	}
}

@(private = "file")
exception :: proc(e: ^Ee, code: Exception, at, vector: u32) {
	status := Status(e.cop0[C0_STATUS])
	cause := e.cop0[C0_CAUSE] &~ 0x8000007c | u32(code) << 2
	if !status.exl {
		e.cop0[C0_EPC] = e.in_delay_slot ? at - 4 : at
		if e.in_delay_slot do cause |= 0x80000000
	}
	e.cop0[C0_CAUSE] = cause
	base: u32 = status.bev ? 0xbfc00200 : 0x80000000
	status.exl = true
	e.cop0[C0_STATUS] = u32(status)
	ee_jump(e, base + vector)
}

@(private = "file")
branch :: proc(e: ^Ee, taken: bool, at: u32, i: Instruction) {
	e.branch_pending = true
	if taken do e.next_pc = at + 4 + u32(simm16(i) << 2)
}

// Branch likely: a branch that is not taken skips its delay slot.
@(private = "file")
likely :: proc(e: ^Ee, taken: bool, at: u32, i: Instruction) {
	if taken {
		branch(e, true, at, i)
		return
	}
	e.pc = e.next_pc
	e.next_pc = e.pc + 4
}

// BC0, BC1 and BC2 on the condition `c`.
@(private = "file")
branch_cop :: proc(e: ^Ee, c: bool, at: u32, i: Instruction) -> bool {
	switch i.rt {
	case 0: branch(e, !c, at, i)
	case 1: branch(e, c, at, i)
	case 2: likely(e, !c, at, i)
	case 3: likely(e, c, at, i)
	case: return false
	}
	return true
}

@(private = "file")
trap :: proc(e: ^Ee, c: bool, at: u32) {
	if c do exception(e, .Trap, at, 0x180)
}

@(private = "file")
checked :: proc(e: ^Ee, rd: u32, r: i64, overflow: bool, at: u32) {
	if overflow {
		exception(e, .Overflow, at, 0x180)
	} else {
		set_reg(e, rd, r)
	}
}

// The 32-bit ADD and SUB trap when the result does not fit.
@(private = "file")
checked32 :: proc(e: ^Ee, rd: u32, r: i64, at: u32) {
	checked(e, rd, r, r != sext32(r), at)
}

// Raises Coprocessor Unusable when the CU bit of `unit` is clear. COP0 is also usable in kernel mode.
@(private = "file")
unusable :: proc(e: ^Ee, unit, at: u32) -> bool {
	status := Status(e.cop0[C0_STATUS])
	if status.cu & (1 << unit) != 0 do return false
	if unit == 0 && (status.exl || status.erl || status.ksu == 0) do return false
	exception(e, .Unusable, at, 0x180)
	e.cop0[C0_CAUSE] = e.cop0[C0_CAUSE] &~ 0x30000000 | unit << 28
	return true
}

// Puts a product into HI and LO (`at` 0) or HI1 and LO1 (2) and into rd.
ee_mult :: proc(e: ^Ee, at: int, rd: u32, p: i64) {
	e.mul[at + 1] = sext32(p)
	e.mul[at] = sext32(p >> 32)
	set_reg(e, rd, sext32(p))
}

// The quotient and the remainder, with the results of the R5900 for a zero divisor and an overflow.
divide :: proc(n, d: i32) -> (quotient, remainder: i32) {
	switch d {
	case 0: return n < 0 ? 1 : -1, n
	case -1: return 0 - n, 0
	}
	return n / d, n % d
}

ee_div :: proc(e: ^Ee, at: int, n, d: i32) {
	q, r := divide(n, d)
	e.mul[at + 1], e.mul[at] = i64(q), i64(r)
}

ee_divu :: proc(e: ^Ee, at: int, n, d: u32) {
	e.mul[at + 1] = d == 0 ? -1 : sext32(n / d)
	e.mul[at] = d == 0 ? sext32(n) : sext32(n % d)
}

// ---- the accesses to memory ----

ee_read :: proc(m: ^Machine, a: u32, $T: typeid) -> (v: T, fault: Fault) {
	switch p in bus_place(&m.bus, a, false) or_return {
	case [^]u8: return intrinsics.unaligned_load((^T)(p)), nil
	case Phys: return T(dev_read(m, u32(p), size_of(T))), nil
	}
	return 0, nil
}

ee_write :: proc(m: ^Machine, a: u32, v: $T) -> Fault {
	switch p in bus_place(&m.bus, a, true) or_return {
	case [^]u8: intrinsics.unaligned_store((^T)(p), v)
	case Phys: dev_write(m, u32(p), size_of(T), u64(v))
	}
	return nil
}

// Raises the address error of an access that is not aligned.
@(private = "file")
aligned :: proc(m: ^Machine, a, mask: u32, store: bool) -> Fault {
	if a & mask == 0 do return nil
	m.bus.fault_address = a
	return store ? .Address_Store : .Address_Load
}

// LDL, LDR, LWL and LWR: merges the bytes from `a` to the end of its aligned unit into `old`.
@(private = "file")
load_part :: proc(m: ^Machine, a, size: u32, left: bool, old: i64) -> (r: i64, fault: Fault) {
	k := a & (size - 1)
	v := u64(old)
	for j in 0 ..< (left ? k + 1 : size - k) {
		sh := (left ? size - 1 - k + j : j) * 8
		from := left ? a - k + j : a + j
		b := ee_read(m, from, u8) or_return
		v = v &~ (0xff << sh) | u64(b) << sh
	}
	return i64(v), nil
}

@(private = "file")
store_part :: proc(m: ^Machine, a, size: u32, left: bool, v: i64) -> Fault {
	k := a & (size - 1)
	for j in 0 ..< (left ? k + 1 : size - k) {
		sh := (left ? size - 1 - k + j : j) * 8
		to := left ? a - k + j : a + j
		ee_write(m, to, u8(u64(v) >> sh)) or_return
	}
	return nil
}

// ---- the interpreter ----

// Takes the exception of the address fault of the instruction at `at`.
@(private = "file")
take_fault :: proc(m: ^Machine, fault: Fault_Kind, at: u32) {
	e := &m.ee
	address := m.bus.fault_address
	code: Exception
	switch fault {
	case .Tlb_Modified: code = .Tlb_Modified
	case .Tlb_Load, .Tlb_Load_Refill: code = .Tlb_Load
	case .Tlb_Store, .Tlb_Store_Refill: code = .Tlb_Store
	case .Address_Load: code = .Address_Load
	case .Address_Store: code = .Address_Store
	}
	refill := fault == .Tlb_Load_Refill || fault == .Tlb_Store_Refill
	e.cop0[C0_BADVADDR] = address
	e.cop0[C0_ENTRYHI] = e.cop0[C0_ENTRYHI] & 0xff | address & 0xffffe000
	e.cop0[C0_CONTEXT] = e.cop0[C0_CONTEXT] & 0xff800000 | (address >> 13 & 0x7ffff) << 4
	exl := Status(e.cop0[C0_STATUS]).exl
	exception(e, code, at, refill && !exl ? 0 : 0x180)
}

// Runs one instruction. Returns false when it is not implemented; the state then still points at it.
ee_step :: proc(m: ^Machine) -> bool {
	e := &m.ee
	if ee_interrupt_ready(e) {
		e.in_delay_slot = e.branch_pending
		exception(e, .Interrupt, e.pc, 0x200)
	}
	at := e.pc
	e.in_delay_slot = e.branch_pending
	word, fault := ee_read(m, at, u32)
	if kind, faulted := fault.?; faulted {
		take_fault(m, kind, at)
		return true
	}
	e.branch_pending = false
	e.pc = e.next_pc
	e.next_pc = e.pc + 4
	e.clocks += 1
	e.cop0[C0_COUNT] += 1
	if e.cop0[C0_COUNT] == e.cop0[C0_COMPARE] do e.cop0[C0_CAUSE] |= IP_TIMER
	ok, failed := execute(m, Instruction(word), at)
	if kind, faulted := failed.?; faulted {
		take_fault(m, kind, at)
		return true
	}
	if !ok {
		e.pc, e.next_pc = at, at + 4
		e.clocks -= 1
		e.branch_pending = e.in_delay_slot
	}
	return ok
}

@(private = "file")
execute :: proc(m: ^Machine, i: Instruction, at: u32) -> (ok: bool, fault: Fault) {
	e := &m.ee
	rs, rt := i.rs, i.rt
	a, b := reg(e, rs), reg(e, rt)
	simm := simm16(i)
	imm := i64(imm16(i))
	ea := u32(a + simm)
	ok = true
	#partial switch Opcode(i.op) {
	case .Special: return special(m, i, at), nil
	case .Regimm: return regimm(m, i, at), nil
	case .J, .Jal:
		if Opcode(i.op) == .Jal do set_reg(e, 31, sext32(at + 8))
		e.branch_pending = true
		e.next_pc = at & 0xf0000000 | (u32(i) & 0x3ffffff) << 2
	case .Beq: branch(e, a == b, at, i)
	case .Bne: branch(e, a != b, at, i)
	case .Blez: branch(e, a <= 0, at, i)
	case .Bgtz: branch(e, a > 0, at, i)
	case .Addi: checked32(e, rt, i64(i32(a)) + simm, at)
	case .Addiu: set_reg(e, rt, sext32(a + simm))
	case .Slti: set_reg(e, rt, i64(a < simm))
	case .Sltiu: set_reg(e, rt, i64(u64(a) < u64(simm)))
	case .Andi: set_reg(e, rt, a & imm)
	case .Ori: set_reg(e, rt, a | imm)
	case .Xori: set_reg(e, rt, a ~ imm)
	case .Lui: set_reg(e, rt, sext32(u32(i) << 16))
	case .Cop0: return unusable(e, 0, at) || cop0(m, i, at), nil
	case .Cop1:
		if unusable(e, 1, at) do return
		if rs == 8 do return branch_cop(e, e.fctl[1] & FPU_CONDITION != 0, at, i), nil
		return fpu_execute(e, i), nil
	case .Cop2:
		if unusable(e, 2, at) do return
		if rs == 8 do return branch_cop(e, m.vu[0].running, at, i), nil
		return cop2(m, i), nil
	case .Beql: likely(e, a == b, at, i)
	case .Bnel: likely(e, a != b, at, i)
	case .Blezl: likely(e, a <= 0, at, i)
	case .Bgtzl: likely(e, a > 0, at, i)
	case .Daddi:
		r, overflow := intrinsics.overflow_add(a, simm)
		checked(e, rt, r, overflow, at)
	case .Daddiu: set_reg(e, rt, a + simm)
	case .Ldl: set_reg(e, rt, load_part(m, ea, 8, true, b) or_return)
	case .Ldr: set_reg(e, rt, load_part(m, ea, 8, false, b) or_return)
	case .Mmi: return mmi_execute(m, i), nil
	case .Lq:
		lo := ee_read(m, ea &~ 15, i64) or_return
		hi := ee_read(m, ea &~ 15 + 8, i64) or_return
		set128(e, rt, lo, hi)
	case .Sq:
		ee_write(m, ea &~ 15, b) or_return
		ee_write(m, ea &~ 15 + 8, e.gpr[rt][1]) or_return
	case .Lb: set_reg(e, rt, i64(ee_read(m, ea, i8) or_return))
	case .Lh:
		aligned(m, ea, 1, false) or_return
		set_reg(e, rt, i64(ee_read(m, ea, i16) or_return))
	case .Lwl: set_reg(e, rt, sext32(load_part(m, ea, 4, true, b) or_return))
	case .Lw:
		aligned(m, ea, 3, false) or_return
		set_reg(e, rt, i64(ee_read(m, ea, i32) or_return))
	case .Lbu: set_reg(e, rt, i64(ee_read(m, ea, u8) or_return))
	case .Lhu:
		aligned(m, ea, 1, false) or_return
		set_reg(e, rt, i64(ee_read(m, ea, u16) or_return))
	case .Lwr:
		v := load_part(m, ea, 4, false, b) or_return
		set_reg(e, rt, ea & 3 == 0 ? sext32(v) : b &~ 0xffffffff | v & 0xffffffff)
	case .Lwu:
		aligned(m, ea, 3, false) or_return
		set_reg(e, rt, i64(ee_read(m, ea, u32) or_return))
	case .Sb: ee_write(m, ea, u8(b)) or_return
	case .Sh:
		aligned(m, ea, 1, true) or_return
		ee_write(m, ea, u16(b)) or_return
	case .Swl: store_part(m, ea, 4, true, b) or_return
	case .Sw:
		aligned(m, ea, 3, true) or_return
		ee_write(m, ea, u32(b)) or_return
	case .Sdl: store_part(m, ea, 8, true, b) or_return
	case .Sdr: store_part(m, ea, 8, false, b) or_return
	case .Swr: store_part(m, ea, 4, false, b) or_return
	case .Cache, .Pref:
	case .Lwc1:
		if unusable(e, 1, at) do return
		aligned(m, ea, 3, false) or_return
		e.fpr[rt] = ee_read(m, ea, u32) or_return
	case .Lqc2:
		if unusable(e, 2, at) do return
		aligned(m, ea, 15, false) or_return
		if rt != 0 {
			for &lane, k in m.vu[0].vf[rt] do lane = ee_read(m, ea + u32(k) * 4, u32) or_return
		}
	case .Ld:
		aligned(m, ea, 7, false) or_return
		set_reg(e, rt, ee_read(m, ea, i64) or_return)
	case .Swc1:
		if unusable(e, 1, at) do return
		aligned(m, ea, 3, true) or_return
		ee_write(m, ea, e.fpr[rt]) or_return
	case .Sqc2:
		if unusable(e, 2, at) do return
		aligned(m, ea, 15, true) or_return
		for lane, k in m.vu[0].vf[rt] do ee_write(m, ea + u32(k) * 4, lane) or_return
	case .Sd:
		aligned(m, ea, 7, true) or_return
		ee_write(m, ea, b) or_return
	case:
		ok = false
	}
	return
}

@(private = "file")
special :: proc(m: ^Machine, i: Instruction, at: u32) -> bool {
	e := &m.ee
	rd := i.rd
	a, b := reg(e, i.rs), reg(e, i.rt)
	ua, ub := u64(a), u64(b)
	wa, wb := i32(a), i32(b)
	uwa, uwb := u32(a), u32(b)
	sh := i.sa
	#partial switch Special(i.funct) {
	case .Sll: set_reg(e, rd, sext32(uwb << sh))
	case .Srl: set_reg(e, rd, sext32(uwb >> sh))
	case .Sra: set_reg(e, rd, i64(wb >> sh))
	case .Sllv: set_reg(e, rd, sext32(uwb << (uwa & 31)))
	case .Srlv: set_reg(e, rd, sext32(uwb >> (uwa & 31)))
	case .Srav: set_reg(e, rd, i64(wb >> (uwa & 31)))
	case .Jr, .Jalr:
		if Special(i.funct) == .Jalr do set_reg(e, rd, sext32(at + 8))
		e.branch_pending = true
		e.next_pc = uwa
	case .Movz: if b == 0 do set_reg(e, rd, a)
	case .Movn: if b != 0 do set_reg(e, rd, a)
	case .Syscall: exception(e, .Syscall, at, 0x180)
	case .Break: exception(e, .Breakpoint, at, 0x180)
	case .Sync:
	case .Mfhi: set_reg(e, rd, e.mul[0])
	case .Mthi: e.mul[0] = a
	case .Mflo: set_reg(e, rd, e.mul[1])
	case .Mtlo: e.mul[1] = a
	case .Dsllv: set_reg(e, rd, b << (ua & 63))
	case .Dsrlv: set_reg(e, rd, i64(ub >> (ua & 63)))
	case .Dsrav: set_reg(e, rd, b >> (ua & 63))
	case .Mult: ee_mult(e, 0, rd, i64(wa) * i64(wb))
	case .Multu: ee_mult(e, 0, rd, i64(u64(uwa) * u64(uwb)))
	case .Div: ee_div(e, 0, wa, wb)
	case .Divu: ee_divu(e, 0, uwa, uwb)
	case .Add: checked32(e, rd, i64(wa) + i64(wb), at)
	case .Addu: set_reg(e, rd, sext32(a + b))
	case .Sub: checked32(e, rd, i64(wa) - i64(wb), at)
	case .Subu: set_reg(e, rd, sext32(a - b))
	case .And: set_reg(e, rd, a & b)
	case .Or: set_reg(e, rd, a | b)
	case .Xor: set_reg(e, rd, a ~ b)
	case .Nor: set_reg(e, rd, ~(a | b))
	case .Mfsa: set_reg(e, rd, i64(e.sa))
	case .Mtsa: e.sa = uwa & 15
	case .Slt: set_reg(e, rd, i64(a < b))
	case .Sltu: set_reg(e, rd, i64(ua < ub))
	case .Dadd:
		r, overflow := intrinsics.overflow_add(a, b)
		checked(e, rd, r, overflow, at)
	case .Daddu: set_reg(e, rd, a + b)
	case .Dsub:
		r, overflow := intrinsics.overflow_sub(a, b)
		checked(e, rd, r, overflow, at)
	case .Dsubu: set_reg(e, rd, a - b)
	case .Tge: trap(e, a >= b, at)
	case .Tgeu: trap(e, ua >= ub, at)
	case .Tlt: trap(e, a < b, at)
	case .Tltu: trap(e, ua < ub, at)
	case .Teq: trap(e, a == b, at)
	case .Tne: trap(e, a != b, at)
	case .Dsll: set_reg(e, rd, b << sh)
	case .Dsrl: set_reg(e, rd, i64(ub >> sh))
	case .Dsra: set_reg(e, rd, b >> sh)
	case .Dsll32: set_reg(e, rd, b << (sh + 32))
	case .Dsrl32: set_reg(e, rd, i64(ub >> (sh + 32)))
	case .Dsra32: set_reg(e, rd, b >> (sh + 32))
	case: return false
	}
	return true
}

@(private = "file")
regimm :: proc(m: ^Machine, i: Instruction, at: u32) -> bool {
	e := &m.ee
	a := reg(e, i.rs)
	simm := simm16(i)
	switch i.rt {
	case 8: trap(e, a >= simm, at)
	case 9: trap(e, u64(a) >= u64(simm), at)
	case 10: trap(e, a < simm, at)
	case 11: trap(e, u64(a) < u64(simm), at)
	case 12: trap(e, a == simm, at)
	case 14: trap(e, a != simm, at)
	case 0 ..= 3, 16 ..= 19:
		if i.rt >= 16 do set_reg(e, 31, sext32(at + 8))
		taken := i.rt & 1 == 0 ? a < 0 : a >= 0
		if i.rt & 2 == 0 {
			branch(e, taken, at, i)
		} else {
			likely(e, taken, at, i)
		}
	case 24: e.sa = (u32(a) ~ u32(i)) & 15
	case 25: e.sa = ((u32(a) ~ u32(i)) & 7) * 2
	case: return false
	}
	return true
}

@(private = "file")
cop0 :: proc(m: ^Machine, i: Instruction, at: u32) -> bool {
	e := &m.ee
	switch i.rs {
	case 0: set_reg(e, i.rt, sext32(read_c0(e, i.rd)))
	case 4: write_c0(m, i.rd, u32(reg(e, i.rt)))
	case 8: return branch_cop(e, dma_condition(&m.dma), at, i)
	case 16:
		switch i.funct {
		case 0x18: // ERET
			status := Status(e.cop0[C0_STATUS])
			to := e.cop0[status.erl ? C0_ERROREPC : C0_EPC]
			if status.erl {
				status.erl = false
			} else {
				status.exl = false
			}
			e.cop0[C0_STATUS] = u32(status)
			ee_jump(e, to)
		case 0x01: // TLBR
			entry := bus_entry(&m.bus, e.cop0[C0_INDEX])
			g := u32(entry.global)
			e.cop0[C0_PAGEMASK] = entry.mask
			e.cop0[C0_ENTRYHI] = entry.vpn2 | entry.asid
			e.cop0[C0_ENTRYLO0] = entry.lo0 &~ 1 | g
			e.cop0[C0_ENTRYLO1] = entry.lo1 &~ 1 | g
		case 0x02: write_tlb(m, e.cop0[C0_INDEX] & 63)
		case 0x06: write_tlb(m, read_c0(e, C0_RANDOM))
		case 0x08:
			index, found := bus_probe(&m.bus, e.cop0[C0_ENTRYHI])
			e.cop0[C0_INDEX] = found ? index : 0x80000000
		case 0x38: e.cop0[C0_STATUS] |= 0x10000 // EI
		case 0x39: e.cop0[C0_STATUS] &~= 0x10000 // DI
		case: return false
		}
	case: return false
	}
	return true
}

@(private = "file")
read_c0 :: proc(e: ^Ee, n: u32) -> u32 {
	if n != C0_RANDOM do return e.cop0[n]
	span := i64(TLB_COUNT) - i64(e.cop0[C0_WIRED])
	return u32(i64(TLB_COUNT - 1) - e.clocks % span)
}

@(private = "file")
write_tlb :: proc(m: ^Machine, index: u32) {
	if index >= TLB_COUNT do return
	r := &m.ee.cop0
	bus_write_entry(&m.bus, index, r[C0_PAGEMASK], r[C0_ENTRYHI], r[C0_ENTRYLO0], r[C0_ENTRYLO1])
}

@(private = "file")
write_c0 :: proc(m: ^Machine, n, v: u32) {
	r := &m.ee.cop0
	switch n {
	case C0_INDEX: r[n] = v & 0x8000003f
	case C0_WIRED: r[n] = v & 63
	case C0_PAGEMASK: r[n] = v & 0x1ffe000
	case C0_ENTRYHI:
		r[n] = v
		bus_set_asid(&m.bus, v)
	case C0_RANDOM, C0_BADVADDR, C0_PRID:
	case C0_COMPARE:
		r[n] = v
		r[C0_CAUSE] &~= IP_TIMER
	case C0_CAUSE: r[n] = r[n] &~ 0x300 | v & 0x300
	case: r[n] = v
	}
}

// The transfers to and from VU0.
@(private = "file")
cop2 :: proc(m: ^Machine, i: Instruction) -> bool {
	e := &m.ee
	vu := &m.vu[0]
	switch i.rs {
	case 1: // QMFC2
		q := transmute([2]i64)vu.vf[i.rd]
		set128(e, i.rt, q[0], q[1])
	case 2: set_reg(e, i.rt, sext32(vu_read_control(vu, i.rd)))
	case 5: // QMTC2
		if i.rd != 0 do vu.vf[i.rd] = transmute([4]u32)e.gpr[i.rt]
	case 6: vus_write_control(m, 0, i.rd, u32(reg(e, i.rt)))
	case 16 ..< 32: vus_macro(m, u32(i))
	case: return false
	}
	return true
}
