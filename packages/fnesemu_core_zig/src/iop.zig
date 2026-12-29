//! The I/O processor: a MIPS I (R3000A class) CPU without the GTE, and its memory map. A load lands after the next instruction, unless that writes the register itself.

const std = @import("std");
const bits = @import("bits.zig");
const iopio = @import("iopio.zig");
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;

const low = bits.low;
const on = bits.on;

pub const ram_size = 0x200000;
const c0_badvaddr = 8;
const c0_status = 12;
const c0_cause = 13;
const c0_epc = 14;
const c0_prid = 15;

const Exception = enum(u32) {
    interrupt = 0,
    address_load = 4,
    address_store = 5,
    syscall = 8,
    breakpoint = 9,
    reserved = 10,
    unusable = 11,
    overflow = 12,
};

const Instruction = packed struct(u32) { funct: u6, sa: u5, rd: u5, rt: u5, rs: u5, op: u6 };

pub const Iop = struct {
    ram: *align(16) [ram_size]u8,
    r: [32]u32 = @splat(0),
    cop0: [32]u32 = @splat(0),
    pc: u32 = 0xbfc00000,
    next_pc: u32 = 0xbfc00004,
    inst_pc: u32 = 0,
    hi: u32 = 0,
    lo: u32 = 0,
    clocks: i64 = 0,
    next_delay_reg: u32 = 0,
    delay_reg: u32 = 0,
    next_delay_val: i64 = 0,
    delay_val: i64 = 0,
    imm_reg: u32 = 0,
    imm_val: u32 = 0,
    in_branch_delay: bool = false,
    in_delay_slot: bool = false,
    line: bool = false,
    scratch: [1024]u8 = @splat(0),

    pub fn reset(c: *Iop) void {
        c.r = @splat(0);
        c.cop0 = @splat(0);
        c.cop0[c0_status] = 0x00400000;
        c.cop0[c0_prid] = 0x1f;
        c.pc = 0xbfc00000;
        c.next_pc = 0xbfc00004;
        c.hi = 0;
        c.lo = 0;
        c.in_delay_slot = false;
        c.in_branch_delay = false;
        c.next_delay_reg = 0;
        c.delay_reg = 0;
        c.line = false;
    }

    pub fn state(c: *Iop, s: *State) void {
        s.section("iop");
        s.array(&c.r);
        s.array(&c.cop0);
        s.count(10);
        s.ints(.{ &c.pc, &c.next_pc, &c.hi, &c.lo, &c.clocks, &c.next_delay_reg, &c.next_delay_val, &c.delay_reg, &c.delay_val, &c.inst_pc });
        s.flag(&c.in_delay_slot);
        s.flag(&c.in_branch_delay);
        s.flag(&c.line);
    }

    fn isolated(c: *const Iop) bool {
        return on(c.cop0[c0_status], 16);
    }

    inline fn lineBit(c: *const Iop) u32 {
        return if (c.line) 0x400 else 0;
    }

    fn pending(c: *const Iop) bool {
        const sr = c.cop0[c0_status];
        if (sr & 1 == 0) return false;
        return ((c.cop0[c0_cause] & 0x300) | c.lineBit()) & sr & 0xff00 != 0;
    }

    /// Cause.IP2 mirrors the interrupt line.
    inline fn mirror(c: *Iop) void {
        c.cop0[c0_cause] = (c.cop0[c0_cause] & ~@as(u32, 0x400)) | c.lineBit();
    }

    fn exception(c: *Iop, code: Exception, cop: u32) void {
        const sr = c.cop0[c0_status];
        var cause = c.cop0[c0_cause] & ~@as(u32, 0xb000007c);
        cause |= (@intFromEnum(code) << 2) | (cop << 28);
        if (c.in_delay_slot) {
            c.cop0[c0_epc] = c.inst_pc -% 4;
            cause |= 0x80000000;
        } else {
            c.cop0[c0_epc] = c.inst_pc;
        }
        c.cop0[c0_cause] = cause;
        c.cop0[c0_status] = (sr & ~@as(u32, 0x3f)) | ((sr << 2) & 0x3c);
        const vector: u32 = if (on(sr, 22)) 0xbfc00180 else 0x80000080;
        c.pc = vector;
        c.next_pc = vector + 4;
        c.in_delay_slot = false;
        c.in_branch_delay = false;
        c.next_delay_reg = 0;
    }

    /// Writes a register at the end of the instruction.
    inline fn set(c: *Iop, n: u32, v: u32) void {
        c.imm_reg = n;
        c.imm_val = v;
    }

    /// Writes a register after the delay slot.
    fn delay(c: *Iop, n: u32, v: i64) void {
        if (n == c.delay_reg) {
            c.delay_reg = 0;
            c.delay_val = 0;
        }
        c.next_delay_reg = n;
        c.next_delay_val = v;
    }

    fn jump(c: *Iop, to: u32) void {
        c.in_branch_delay = true;
        c.next_pc = to;
    }

    fn branch(c: *Iop, taken: bool, rel: i32) void {
        c.in_branch_delay = true;
        if (taken) c.next_pc = c.pc +% low(u32, rel << 2);
    }

    fn link(c: *Iop, taken: bool, rd: u32, to: u32) void {
        c.set(rd, c.pc +% 4);
        c.in_branch_delay = true;
        if (taken) c.next_pc = to;
    }

    fn misaligned(c: *Iop, addr: u32, code: Exception) void {
        c.cop0[c0_badvaddr] = addr;
        c.exception(code, 0);
    }

    /// What LWL and LWR merge into: the register, or a load of it on its way.
    fn mergeBase(c: *const Iop, n: u5) u32 {
        return if (n == c.delay_reg) low(u32, c.delay_val) else c.r[n];
    }

    fn cop0Op(c: *Iop, i: Instruction, b: u32) void {
        if (i.rs == 0) {
            c.delay(i.rt, c.cop0[i.rd]);
        } else if (i.rs == 4) {
            switch (i.rd) {
                13 => c.cop0[13] = (c.cop0[13] & ~@as(u32, 0x300)) | (b & 0x300),
                12, 3, 5...7, 9, 11 => c.cop0[i.rd] = b,
                else => {},
            }
        } else if (i.funct == 0x10) {
            // RFE
            const sr = c.cop0[c0_status];
            c.cop0[c0_status] = (sr & ~@as(u32, 0x0f)) | ((sr >> 2) & 0x0f);
        } else {
            c.exception(.reserved, 0);
        }
    }

    fn div(c: *Iop, a: u32, b: u32) void {
        if (b == 0) {
            c.lo = if (on(a, 31)) 1 else 0xffffffff;
            c.hi = a;
        } else if (a == 0x80000000 and b == 0xffffffff) {
            c.lo = 0x80000000;
            c.hi = 0;
        } else {
            const x = low(i32, a);
            const y = low(i32, b);
            c.lo = low(u32, @divTrunc(x, y));
            c.hi = low(u32, @rem(x, y));
        }
    }
};

// ---- memory ----

/// The memory outside the RAM at a physical address, or null for a device.
inline fn place(m: *Machine, phys: u32, writing: bool) ?[*]u8 {
    if (phys >= 0x1fc00000) {
        if (writing) return null;
        return m.bus.bios[(phys - 0x1fc00000) & m.bios_mask ..].ptr;
    }
    if (phys >= 0x1f800000 and phys < 0x1f800400) return m.iop.scratch[phys - 0x1f800000 ..].ptr;
    return null;
}

pub fn read(m: *Machine, comptime T: type, a: u32) T {
    const phys = a & 0x1fffffff;
    if (phys < 0x00800000) return bits.load(T, m.iop.ram, phys & (ram_size - 1) & ~@as(u32, @sizeOf(T) - 1));
    if (place(m, phys, false)) |p| return bits.load(T, p, 0);
    return low(T, iopio.read(m, phys, @sizeOf(T)));
}

pub fn write(m: *Machine, comptime T: type, a: u32, v: T) void {
    const phys = a & 0x1fffffff;
    if (phys < 0x00800000) {
        bits.store(T, m.iop.ram, phys & (ram_size - 1) & ~@as(u32, @sizeOf(T) - 1), v);
        return;
    }
    if (place(m, phys, true)) |p| {
        bits.store(T, p, 0, v);
    } else {
        iopio.write(m, phys, @sizeOf(T), low(u32, @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(v))));
    }
}

// ---- the CPU ----

/// Runs `steps` steps at once while the IOP waits for an interrupt in a jump to itself with a NOP in its delay slot. Returns false, without a step, when it does not wait so.
pub fn idle(m: *Machine, steps: u32) bool {
    const c = &m.iop;
    if (c.next_delay_reg != 0 or c.isolated() or c.pending()) return false;
    const pc = c.pc;
    const loop_at = if (!c.in_branch_delay and c.next_pc == pc +% 4)
        pc
    else if (c.in_branch_delay and c.next_pc == pc -% 4)
        pc -% 4
    else
        return false;
    const ins = read(m, u32, loop_at);
    const same = ins == 0x1000ffff or (ins >> 26 == 2 and (ins & 0x3ffffff) << 2 == loop_at & 0x0ffffffc);
    if (!same or loop_at & 0xf0000000 != (loop_at +% 4) & 0xf0000000 or read(m, u32, loop_at +% 4) != 0) return false;
    c.clocks += steps;
    c.mirror();
    // the instruction that runs last is the NOP after an even count from the jump
    const count = steps + @intFromBool(loop_at != pc);
    if (count & 1 == 0) {
        c.inst_pc = loop_at +% 4;
        c.in_delay_slot = true;
        c.pc = loop_at;
        c.next_pc = loop_at +% 4;
        c.in_branch_delay = false;
    } else {
        c.inst_pc = loop_at;
        c.in_delay_slot = false;
        c.pc = loop_at +% 4;
        c.next_pc = loop_at;
        c.in_branch_delay = true;
    }
    return true;
}

pub fn step(m: *Machine) void {
    const c = &m.iop;
    c.clocks += 1;
    const ip = (c.cop0[c0_cause] & 0x300) | c.lineBit();
    c.mirror();
    const sr = c.cop0[c0_status];
    const at = c.pc;
    c.inst_pc = at;
    c.in_delay_slot = c.in_branch_delay;
    if (sr & 1 != 0 and ip & sr & 0xff00 != 0) {
        // the interrupted instruction does not run; the load before it still completes
        if (c.next_delay_reg != 0) c.r[c.next_delay_reg] = low(u32, c.next_delay_val);
        c.r[0] = 0;
        c.exception(.interrupt, 0);
        return;
    }
    const ins: Instruction = @bitCast(read(m, u32, at));
    c.pc = c.next_pc;
    c.next_pc = c.pc +% 4;
    c.in_branch_delay = false;
    c.delay_reg = c.next_delay_reg;
    c.delay_val = c.next_delay_val;
    c.next_delay_reg = 0;
    c.imm_reg = 0;
    c.imm_val = 0;
    execute(m, ins);
    const d = c.delay_reg;
    if (d != 0 and c.next_delay_reg != d) c.r[d] = low(u32, c.delay_val);
    c.delay_reg = 0;
    if (c.imm_reg != 0) c.r[c.imm_reg] = c.imm_val;
    c.r[0] = 0;
}

/// Loads a `T` into a register after the delay slot.
fn load(m: *Machine, comptime T: type, n: u5, ea: u32) void {
    if (ea & (@sizeOf(T) - 1) != 0) {
        m.iop.misaligned(ea, .address_load);
    } else {
        m.iop.delay(n, read(m, T, ea));
    }
}

fn store(m: *Machine, comptime T: type, ea: u32, v: u32) void {
    if (ea & (@sizeOf(T) - 1) != 0) {
        m.iop.misaligned(ea, .address_store);
    } else if (!m.iop.isolated()) {
        write(m, T, ea, @truncate(v));
    }
}

/// LWL (`left`) and LWR.
fn loadPart(m: *Machine, n: u5, ea: u32, comptime left: bool) void {
    const v = read(m, u32, ea & ~@as(u32, 3));
    const sh: u5 = @intCast((ea & 3) * 8);
    const to = if (left)
        (if (sh == 24) v else (v << (24 - sh)) | (m.iop.mergeBase(n) & (@as(u32, 0xffffff) >> sh)))
    else
        (if (sh == 0) v else (v >> sh) | (m.iop.mergeBase(n) & ~(@as(u32, 0xffffffff) >> sh)));
    m.iop.delay(n, to);
}

/// SWL (`left`) and SWR.
fn storePart(m: *Machine, ea: u32, b: u32, comptime left: bool) void {
    const at = ea & ~@as(u32, 3);
    const sh: u5 = @intCast((ea & 3) * 8);
    var v = b;
    if (left) {
        if (sh != 24) v = (b >> (24 - sh)) | (read(m, u32, at) & (@as(u32, 0xffffff00) << sh));
    } else {
        if (sh != 0) v = (b << sh) | (read(m, u32, at) & ((@as(u32, 1) << sh) - 1));
    }
    if (!m.iop.isolated()) write(m, u32, at, v);
}

fn execute(m: *Machine, i: Instruction) void {
    const c = &m.iop;
    const ins: u32 = @bitCast(i);
    const rel: i32 = low(i16, ins);
    const imm = ins & 0xffff;
    const a = c.r[i.rs];
    const b = c.r[i.rt];
    const sa = low(i32, a);
    const urel = low(u32, rel);
    const ea = a +% urel;
    const region = (c.pc & 0xf0000000) | ((ins & 0x3ffffff) << 2);
    switch (i.op) {
        0x00 => special(m, i, a, b),
        0x01 => {
            const taken = if (i.rt & 1 != 0) sa >= 0 else sa < 0;
            if (i.rt & 0x1e == 0x10) c.link(taken, 31, c.pc +% low(u32, rel << 2)) else c.branch(taken, rel);
        },
        0x02 => c.jump(region),
        0x03 => c.link(true, 31, region),
        0x04 => c.branch(a == b, rel),
        0x05 => c.branch(a != b, rel),
        0x06 => c.branch(sa <= 0, rel),
        0x07 => c.branch(sa > 0, rel),
        0x08 => if (on(~(a ^ urel) & (ea ^ a), 31)) c.exception(.overflow, 0) else c.set(i.rt, ea),
        0x09 => c.set(i.rt, ea),
        0x0a => c.set(i.rt, @intFromBool(sa < rel)),
        0x0b => c.set(i.rt, @intFromBool(a < urel)),
        0x0c => c.set(i.rt, a & imm),
        0x0d => c.set(i.rt, a | imm),
        0x0e => c.set(i.rt, a ^ imm),
        0x0f => c.set(i.rt, imm << 16),
        0x10 => c.cop0Op(i, b),
        0x11...0x13, 0x32, 0x3a => c.exception(.unusable, i.op & 3),
        0x20 => load(m, i8, i.rt, ea),
        0x21 => load(m, i16, i.rt, ea),
        0x22 => loadPart(m, i.rt, ea, true),
        0x23 => load(m, u32, i.rt, ea),
        0x24 => load(m, u8, i.rt, ea),
        0x25 => load(m, u16, i.rt, ea),
        0x26 => loadPart(m, i.rt, ea, false),
        0x28 => store(m, u8, ea, b),
        0x29 => store(m, u16, ea, b),
        0x2a => storePart(m, ea, b, true),
        0x2b => store(m, u32, ea, b),
        0x2e => storePart(m, ea, b, false),
        else => c.exception(.reserved, 0),
    }
}

fn special(m: *Machine, i: Instruction, a: u32, b: u32) void {
    const c = &m.iop;
    const rd = i.rd;
    const sh: u5 = i.sa;
    const n = low(u5, a);
    const sa = low(i32, a);
    const sb = low(i32, b);
    switch (i.funct) {
        0x00 => c.set(rd, b << sh),
        0x02 => c.set(rd, b >> sh),
        0x03 => c.set(rd, low(u32, sb >> sh)),
        0x04 => c.set(rd, b << n),
        0x06 => c.set(rd, b >> n),
        0x07 => c.set(rd, low(u32, sb >> n)),
        0x08 => c.jump(a),
        0x09 => c.link(true, rd, a),
        0x0c => c.exception(.syscall, 0),
        0x0d => c.exception(.breakpoint, 0),
        0x10 => c.set(rd, c.hi),
        0x11 => c.hi = a,
        0x12 => c.set(rd, c.lo),
        0x13 => c.lo = a,
        0x18 => {
            const p: u64 = @bitCast(@as(i64, sa) * sb);
            c.lo = @truncate(p);
            c.hi = @truncate(p >> 32);
        },
        0x19 => {
            const p = @as(u64, a) * b;
            c.lo = @truncate(p);
            c.hi = @truncate(p >> 32);
        },
        0x1a => c.div(a, b),
        0x1b => {
            c.lo = if (b == 0) 0xffffffff else a / b;
            c.hi = if (b == 0) a else a % b;
        },
        0x20 => {
            const r = a +% b;
            if (on(~(a ^ b) & (r ^ a), 31)) c.exception(.overflow, 0) else c.set(rd, r);
        },
        0x21 => c.set(rd, a +% b),
        0x22 => {
            const r = a -% b;
            if (on((a ^ b) & (r ^ a), 31)) c.exception(.overflow, 0) else c.set(rd, r);
        },
        0x23 => c.set(rd, a -% b),
        0x24 => c.set(rd, a & b),
        0x25 => c.set(rd, a | b),
        0x26 => c.set(rd, a ^ b),
        0x27 => c.set(rd, ~(a | b)),
        0x2a => c.set(rd, @intFromBool(sa < sb)),
        0x2b => c.set(rd, @intFromBool(a < b)),
        else => c.exception(.reserved, 0),
    }
}
