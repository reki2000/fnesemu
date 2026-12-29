//! The EE core, an R5900. A general register is two adjacent 64-bit words, and most instructions touch only the low one.

const std = @import("std");
const bits = @import("bits.zig");
const bus_ = @import("bus.zig");
const Fault = bus_.Fault;
const State = @import("state.zig").State;
const Machine = @import("machine.zig").Machine;
const dev = @import("dev.zig");
const fpu = @import("fpu.zig");
const mmi = @import("mmi.zig");

const sext = bits.sext32;
const low = bits.low;

/// The fields of an instruction.
pub const Instruction = packed struct(u32) {
    funct: u6,
    sa: u5,
    rd: u5,
    rt: u5,
    rs: u5,
    op: u6,

    pub fn word(i: Instruction) u32 {
        return @bitCast(i);
    }

    pub fn imm(i: Instruction) u64 {
        return low(u16, i.word());
    }

    pub fn simm(i: Instruction) i64 {
        return low(i16, i.word());
    }

    fn target(i: Instruction, at: u32) u32 {
        return (at & 0xf0000000) | ((i.word() & 0x3ffffff) << 2);
    }
};

/// The numbers of the COP0 registers that the core treats by name.
pub const c0 = struct {
    pub const index = 0;
    pub const random = 1;
    pub const entrylo0 = 2;
    pub const entrylo1 = 3;
    pub const context = 4;
    pub const pagemask = 5;
    pub const wired = 6;
    pub const badvaddr = 8;
    pub const count = 9;
    pub const entryhi = 10;
    pub const compare = 11;
    pub const status = 12;
    pub const cause = 13;
    pub const epc = 14;
    pub const prid = 15;
    pub const config = 16;
    pub const errorepc = 30;
};

const st_exl = 2;
const st_erl = 4;
const st_eie = 0x10000;
const st_bev = 0x400000;

pub const ip_intc = 0x400;
pub const ip_dmac = 0x800;
pub const ip_timer = 0x8000;

const exc_syscall = 8;
const exc_breakpoint = 9;
const exc_unusable = 11;
const exc_overflow = 12;
const exc_trap = 13;

pub const Ee = struct {
    gpr: [32][2]i64 align(16) = @splat(.{ 0, 0 }),
    /// HI, LO, HI1 and LO1
    mul: [4]i64 = @splat(0),
    cop0: [32]u32 = @splat(0),
    fpr: [32]u32 = @splat(0),
    /// the accumulator of COP1 and FCR31
    fctl: [2]u32 = @splat(0),
    sa: [1]u32 = .{0},
    pc: u32 = 0xbfc00000,
    next_pc: u32 = 0xbfc00004,
    clocks: i64 = 0,
    branch_pending: bool = false,
    in_delay_slot: bool = false,

    pub inline fn reg(e: *const Ee, n: u5) i64 {
        return e.gpr[n][0];
    }

    pub inline fn regHigh(e: *const Ee, n: u5) i64 {
        return e.gpr[n][1];
    }

    pub inline fn setReg(e: *Ee, n: u5, v: i64) void {
        if (n != 0) e.gpr[n][0] = v;
    }

    pub inline fn set128(e: *Ee, n: u5, lo: i64, hi: i64) void {
        if (n != 0) e.gpr[n] = .{ lo, hi };
    }

    pub fn reset(e: *Ee) void {
        e.* = .{};
        e.cop0[c0.prid] = 0x2e20;
        e.cop0[c0.config] = 0x440;
        e.cop0[c0.random] = bus_.tlb_count - 1;
        e.cop0[c0.status] = st_bev | st_erl | 0x70000000;
    }

    pub fn state(e: *Ee, s: *State) void {
        s.section("r5900");
        s.array(std.mem.asBytes(&e.gpr));
        s.array(&e.cop0);
        s.array(&e.fpr);
        s.count(10);
        s.ints(.{ &e.mul[0], &e.mul[1], &e.mul[2], &e.mul[3], &e.sa[0], &e.pc, &e.next_pc, &e.fctl[0], &e.fctl[1], &e.clocks });
        s.flag(&e.branch_pending);
        s.flag(&e.in_delay_slot);
    }

    pub fn jump(e: *Ee, to: u32) void {
        e.pc = to;
        e.next_pc = to +% 4;
        e.branch_pending = false;
    }

    pub fn interruptReady(e: *const Ee) bool {
        const status = e.cop0[c0.status];
        return status & 0x10007 == 0x10001 and e.cop0[c0.cause] & status & 0xff00 != 0;
    }

    pub fn idleClocks(e: *Ee, spent: u32) void {
        e.clocks += spent;
        e.cop0[c0.count] +%= spent;
    }

    pub fn setLine(e: *Ee, bit: u32, high: bool) void {
        const cause = &e.cop0[c0.cause];
        cause.* = if (high) cause.* | bit else cause.* & ~bit;
    }

    pub fn exception(e: *Ee, code: u32, at: u32, vector: u32) void {
        const status = e.cop0[c0.status];
        var cause = (e.cop0[c0.cause] & ~@as(u32, 0x8000007c)) | (code << 2);
        if (status & st_exl == 0) {
            e.cop0[c0.epc] = if (e.in_delay_slot) at -% 4 else at;
            if (e.in_delay_slot) cause |= 0x80000000;
        }
        e.cop0[c0.cause] = cause;
        e.cop0[c0.status] = status | st_exl;
        const base: u32 = if (status & st_bev != 0) 0xbfc00200 else 0x80000000;
        e.jump(base + vector);
    }

    fn branch(e: *Ee, taken: bool, at: u32, i: Instruction) void {
        e.branch_pending = true;
        if (taken) e.next_pc = at +% 4 +% low(u32, i.simm() << 2);
    }

    /// Branch likely: a branch that is not taken skips its delay slot.
    fn likely(e: *Ee, taken: bool, at: u32, i: Instruction) void {
        if (taken) return e.branch(true, at, i);
        e.pc = e.next_pc;
        e.next_pc = e.pc +% 4;
    }

    /// BC0, BC1 and BC2 on the condition `c`.
    fn branchCop(e: *Ee, c: bool, at: u32, i: Instruction) bool {
        switch (i.rt) {
            0 => e.branch(!c, at, i),
            1 => e.branch(c, at, i),
            2 => e.likely(!c, at, i),
            3 => e.likely(c, at, i),
            else => return false,
        }
        return true;
    }

    fn trap(e: *Ee, c: bool, at: u32) void {
        if (c) e.exception(exc_trap, at, 0x180);
    }

    fn checked(e: *Ee, rd: u5, r: anytype, overflow: bool, at: u32) void {
        if (overflow) e.exception(exc_overflow, at, 0x180) else e.setReg(rd, r);
    }

    /// Raises Coprocessor Unusable when the CU bit of `unit` is clear. COP0 is also usable in kernel mode.
    fn unusable(e: *Ee, unit: u5, at: u32) bool {
        const status = e.cop0[c0.status];
        if (status & (@as(u32, 1) << (28 + unit)) != 0) return false;
        if (unit == 0 and (status & 6 != 0 or status & 0x18 == 0)) return false;
        e.exception(exc_unusable, at, 0x180);
        e.cop0[c0.cause] = (e.cop0[c0.cause] & ~@as(u32, 0x30000000)) | (@as(u32, unit) << 28);
        return true;
    }

    /// Puts a product into HI and LO (`at` 0) or HI1 and LO1 (2) and into rd.
    pub fn mult(e: *Ee, at: usize, rd: u5, p: i64) void {
        e.mul[at + 1] = sext(p);
        e.mul[at] = sext(p >> 32);
        e.setReg(rd, sext(p));
    }

    pub fn div(e: *Ee, at: usize, n: i32, d: i32) void {
        const r = divide(n, d);
        e.mul[at + 1] = r.quotient;
        e.mul[at] = r.remainder;
    }

    pub fn divu(e: *Ee, at: usize, n: u32, d: u32) void {
        e.mul[at + 1] = if (d == 0) -1 else sext(n / d);
        e.mul[at] = if (d == 0) sext(n) else sext(n % d);
    }
};

/// The quotient and the remainder, with the results of the R5900 for a zero divisor and an overflow.
pub fn divide(n: i32, d: i32) struct { quotient: i32, remainder: i32 } {
    if (d == 0) return .{ .quotient = if (n < 0) 1 else -1, .remainder = n };
    if (d == -1) return .{ .quotient = 0 -% n, .remainder = 0 };
    return .{ .quotient = @divTrunc(n, d), .remainder = @rem(n, d) };
}

// ---- the accesses to memory ----

pub fn read(m: *Machine, comptime T: type, a: u32) Fault!T {
    switch (try m.bus.place(a, false)) {
        .memory => |mem| return bits.load(T, mem, 0),
        .device => |phys| return low(T, dev.read(m, phys, @sizeOf(T))),
        .open => return 0,
    }
}

pub fn write(m: *Machine, comptime T: type, a: u32, v: T) Fault!void {
    switch (try m.bus.place(a, true)) {
        .memory => |mem| bits.store(T, mem, 0, v),
        .device => |phys| dev.write(m, phys, @sizeOf(T), low(u64, @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(v)))),
        .open => {},
    }
}

/// Raises the address error of an access that is not aligned.
fn aligned(m: *Machine, a: u32, mask: u32, store: bool) Fault!void {
    if (a & mask == 0) return;
    m.bus.fault_address = a;
    return if (store) error.AddressStore else error.AddressLoad;
}

/// LDL, LDR, LWL and LWR: merges the bytes from `a` to the end of its aligned unit into `old`.
fn loadPart(m: *Machine, a: u32, comptime size: u32, comptime left: bool, old: i64) Fault!i64 {
    const k = a & (size - 1);
    var v: u64 = @bitCast(old);
    const n = if (left) k + 1 else size - k;
    for (0..n) |j_| {
        const j: u32 = @intCast(j_);
        const sh: u6 = @intCast((if (left) size - 1 - k + j else j) * 8);
        const from = if (left) a - k + j else a + j;
        v = (v & ~(@as(u64, 0xff) << sh)) | (@as(u64, try read(m, u8, from)) << sh);
    }
    return @bitCast(v);
}

fn storePart(m: *Machine, a: u32, comptime size: u32, comptime left: bool, v: i64) Fault!void {
    const k = a & (size - 1);
    const n = if (left) k + 1 else size - k;
    for (0..n) |j_| {
        const j: u32 = @intCast(j_);
        const sh: u6 = @intCast((if (left) size - 1 - k + j else j) * 8);
        const to = if (left) a - k + j else a + j;
        try write(m, u8, to, @truncate(@as(u64, @bitCast(v)) >> sh));
    }
}

// ---- the interpreter ----

/// Takes the exception of the address fault of the instruction at `at`.
fn takeFault(m: *Machine, err: Fault, at: u32) void {
    const e = &m.ee;
    const address = m.bus.fault_address;
    const code: u32 = switch (err) {
        error.TlbModified => 1,
        error.TlbLoad, error.TlbLoadRefill => 2,
        error.TlbStore, error.TlbStoreRefill => 3,
        error.AddressLoad => 4,
        error.AddressStore => 5,
    };
    const refill = err == error.TlbLoadRefill or err == error.TlbStoreRefill;
    e.cop0[c0.badvaddr] = address;
    e.cop0[c0.entryhi] = (e.cop0[c0.entryhi] & 0xff) | (address & 0xffffe000);
    e.cop0[c0.context] = (e.cop0[c0.context] & 0xff800000) | (((address >> 13) & 0x7ffff) << 4);
    const exl = e.cop0[c0.status] & st_exl != 0;
    e.exception(code, at, if (refill and !exl) 0 else 0x180);
}

/// Runs one instruction. Returns false when it is not implemented; the state then still points at it.
pub fn step(m: *Machine) bool {
    const e = &m.ee;
    if (e.interruptReady()) {
        e.in_delay_slot = e.branch_pending;
        e.exception(0, e.pc, 0x200);
    }
    const at = e.pc;
    e.in_delay_slot = e.branch_pending;
    const ins: Instruction = @bitCast(read(m, u32, at) catch |err| {
        takeFault(m, err, at);
        return true;
    });
    e.branch_pending = false;
    e.pc = e.next_pc;
    e.next_pc = e.pc +% 4;
    e.clocks += 1;
    e.cop0[c0.count] +%= 1;
    if (e.cop0[c0.count] == e.cop0[c0.compare]) e.cop0[c0.cause] |= ip_timer;
    const ok = execute(m, ins, at) catch |err| {
        takeFault(m, err, at);
        return true;
    };
    if (!ok) {
        e.pc = at;
        e.next_pc = at +% 4;
        e.clocks -= 1;
        e.branch_pending = e.in_delay_slot;
    }
    return ok;
}

fn execute(m: *Machine, i: Instruction, at: u32) Fault!bool {
    const e = &m.ee;
    const rs = i.rs;
    const rt = i.rt;
    const a = e.reg(rs);
    const b = e.reg(rt);
    const simm = i.simm();
    const imm: i64 = @intCast(i.imm());
    const ua: u64 = @bitCast(a);
    const ub: u64 = @bitCast(b);
    const ea = low(u32, a +% simm);
    switch (i.op) {
        0 => return special(m, i, at),
        1 => return regimm(m, i, at),
        2, 3 => {
            if (i.op == 3) e.setReg(31, sext(at +% 8));
            e.branch_pending = true;
            e.next_pc = i.target(at);
        },
        4 => e.branch(a == b, at, i),
        5 => e.branch(a != b, at, i),
        6 => e.branch(a <= 0, at, i),
        7 => e.branch(a > 0, at, i),
        8 => {
            const r = @as(i64, low(i32, a)) + simm;
            e.checked(rt, r, r != sext(r), at);
        },
        9 => e.setReg(rt, sext(a +% simm)),
        10 => e.setReg(rt, @intFromBool(a < simm)),
        11 => e.setReg(rt, @intFromBool(ua < @as(u64, @bitCast(simm)))),
        12 => e.setReg(rt, a & imm),
        13 => e.setReg(rt, a | imm),
        14 => e.setReg(rt, a ^ imm),
        15 => e.setReg(rt, sext(i.word() << 16)),
        16 => return e.unusable(0, at) or cop0(m, i, at),
        17 => {
            if (e.unusable(1, at)) return true;
            if (rs == 8) return e.branchCop(e.fctl[1] & fpu.condition != 0, at, i);
            return fpu.execute(e, i.word());
        },
        18 => {
            if (e.unusable(2, at)) return true;
            if (rs == 8) return e.branchCop(m.vu[0].running, at, i);
            return cop2(m, i);
        },
        20 => e.likely(a == b, at, i),
        21 => e.likely(a != b, at, i),
        22 => e.likely(a <= 0, at, i),
        23 => e.likely(a > 0, at, i),
        24 => {
            const r = @addWithOverflow(a, simm);
            e.checked(rt, r[0], r[1] != 0, at);
        },
        25 => e.setReg(rt, a +% simm),
        26 => e.setReg(rt, try loadPart(m, ea, 8, true, b)),
        27 => e.setReg(rt, try loadPart(m, ea, 8, false, b)),
        28 => return mmi.execute(m, i),
        30 => {
            const lo = try read(m, i64, ea & ~@as(u32, 15));
            const hi = try read(m, i64, (ea & ~@as(u32, 15)) + 8);
            e.set128(rt, lo, hi);
        },
        31 => {
            try write(m, i64, ea & ~@as(u32, 15), b);
            try write(m, i64, (ea & ~@as(u32, 15)) + 8, e.regHigh(rt));
        },
        32 => e.setReg(rt, try read(m, i8, ea)),
        33 => {
            try aligned(m, ea, 1, false);
            e.setReg(rt, try read(m, i16, ea));
        },
        34 => e.setReg(rt, sext(try loadPart(m, ea, 4, true, b))),
        35 => {
            try aligned(m, ea, 3, false);
            e.setReg(rt, try read(m, i32, ea));
        },
        36 => e.setReg(rt, try read(m, u8, ea)),
        37 => {
            try aligned(m, ea, 1, false);
            e.setReg(rt, try read(m, u16, ea));
        },
        38 => {
            const v = try loadPart(m, ea, 4, false, b);
            e.setReg(rt, if (ea & 3 == 0) sext(v) else (b & ~@as(i64, 0xffffffff)) | (v & 0xffffffff));
        },
        39 => {
            try aligned(m, ea, 3, false);
            e.setReg(rt, try read(m, u32, ea));
        },
        40 => try write(m, u8, ea, @truncate(ub)),
        41 => {
            try aligned(m, ea, 1, true);
            try write(m, u16, ea, @truncate(ub));
        },
        42 => try storePart(m, ea, 4, true, b),
        43 => {
            try aligned(m, ea, 3, true);
            try write(m, u32, ea, @truncate(ub));
        },
        44 => try storePart(m, ea, 8, true, b),
        45 => try storePart(m, ea, 8, false, b),
        46 => try storePart(m, ea, 4, false, b),
        47, 51 => {},
        49 => {
            if (e.unusable(1, at)) return true;
            try aligned(m, ea, 3, false);
            e.fpr[rt] = try read(m, u32, ea);
        },
        54 => {
            if (e.unusable(2, at)) return true;
            try aligned(m, ea, 15, false);
            if (rt != 0) {
                for (0..4) |lane| m.vu[0].vf[rt][lane] = try read(m, u32, ea + @as(u32, @intCast(lane)) * 4);
            }
        },
        55 => {
            try aligned(m, ea, 7, false);
            e.setReg(rt, try read(m, i64, ea));
        },
        57 => {
            if (e.unusable(1, at)) return true;
            try aligned(m, ea, 3, true);
            try write(m, u32, ea, e.fpr[rt]);
        },
        62 => {
            if (e.unusable(2, at)) return true;
            try aligned(m, ea, 15, true);
            for (0..4) |lane| try write(m, u32, ea + @as(u32, @intCast(lane)) * 4, m.vu[0].vf[rt][lane]);
        },
        63 => {
            try aligned(m, ea, 7, true);
            try write(m, i64, ea, b);
        },
        else => return false,
    }
    return true;
}

fn special(m: *Machine, i: Instruction, at: u32) bool {
    const e = &m.ee;
    const rd = i.rd;
    const a = e.reg(i.rs);
    const b = e.reg(i.rt);
    const ua: u64 = @bitCast(a);
    const ub: u64 = @bitCast(b);
    const wa = low(i32, a);
    const wb = low(i32, b);
    const uwb = low(u32, b);
    const sh: u5 = i.sa;
    const sh64: u6 = i.sa;
    const n = low(u5, a);
    const n64 = low(u6, a);
    switch (i.funct) {
        0 => e.setReg(rd, sext(uwb << sh)),
        2 => e.setReg(rd, sext(uwb >> sh)),
        3 => e.setReg(rd, wb >> sh),
        4 => e.setReg(rd, sext(uwb << n)),
        6 => e.setReg(rd, sext(uwb >> n)),
        7 => e.setReg(rd, wb >> n),
        8, 9 => {
            if (i.funct == 9) e.setReg(rd, sext(at +% 8));
            e.branch_pending = true;
            e.next_pc = low(u32, a);
        },
        10 => if (b == 0) e.setReg(rd, a),
        11 => if (b != 0) e.setReg(rd, a),
        12 => e.exception(exc_syscall, at, 0x180),
        13 => e.exception(exc_breakpoint, at, 0x180),
        15 => {},
        16 => e.setReg(rd, e.mul[0]),
        17 => e.mul[0] = a,
        18 => e.setReg(rd, e.mul[1]),
        19 => e.mul[1] = a,
        20 => e.setReg(rd, b << n64),
        22 => e.setReg(rd, @bitCast(ub >> n64)),
        23 => e.setReg(rd, b >> n64),
        24 => e.mult(0, rd, @as(i64, wa) * wb),
        25 => e.mult(0, rd, @bitCast(@as(u64, low(u32, a)) * uwb)),
        26 => e.div(0, wa, wb),
        27 => e.divu(0, low(u32, a), uwb),
        32 => {
            const r = @as(i64, wa) + wb;
            e.checked(rd, r, r != sext(r), at);
        },
        33 => e.setReg(rd, sext(a +% b)),
        34 => {
            const r = @as(i64, wa) - wb;
            e.checked(rd, r, r != sext(r), at);
        },
        35 => e.setReg(rd, sext(a -% b)),
        36 => e.setReg(rd, a & b),
        37 => e.setReg(rd, a | b),
        38 => e.setReg(rd, a ^ b),
        39 => e.setReg(rd, ~(a | b)),
        40 => e.setReg(rd, e.sa[0]),
        41 => e.sa[0] = low(u32, a) & 15,
        42 => e.setReg(rd, @intFromBool(a < b)),
        43 => e.setReg(rd, @intFromBool(ua < ub)),
        44 => {
            const r = @addWithOverflow(a, b);
            e.checked(rd, r[0], r[1] != 0, at);
        },
        45 => e.setReg(rd, a +% b),
        46 => {
            const r = @subWithOverflow(a, b);
            e.checked(rd, r[0], r[1] != 0, at);
        },
        47 => e.setReg(rd, a -% b),
        48 => e.trap(a >= b, at),
        49 => e.trap(ua >= ub, at),
        50 => e.trap(a < b, at),
        51 => e.trap(ua < ub, at),
        52 => e.trap(a == b, at),
        54 => e.trap(a != b, at),
        56 => e.setReg(rd, b << sh64),
        58 => e.setReg(rd, @bitCast(ub >> sh64)),
        59 => e.setReg(rd, b >> sh64),
        60 => e.setReg(rd, b << (sh64 + 32)),
        62 => e.setReg(rd, @bitCast(ub >> (sh64 + 32))),
        63 => e.setReg(rd, b >> (sh64 + 32)),
        else => return false,
    }
    return true;
}

fn regimm(m: *Machine, i: Instruction, at: u32) bool {
    const e = &m.ee;
    const a = e.reg(i.rs);
    const simm = i.simm();
    const ua: u64 = @bitCast(a);
    const usimm: u64 = @bitCast(simm);
    switch (i.rt) {
        8 => e.trap(a >= simm, at),
        9 => e.trap(ua >= usimm, at),
        10 => e.trap(a < simm, at),
        11 => e.trap(ua < usimm, at),
        12 => e.trap(a == simm, at),
        14 => e.trap(a != simm, at),
        0...3, 16...19 => {
            if (i.rt >= 16) e.setReg(31, sext(at +% 8));
            const taken = if (i.rt & 1 == 0) a < 0 else a >= 0;
            if (i.rt & 2 == 0) e.branch(taken, at, i) else e.likely(taken, at, i);
        },
        24 => e.sa[0] = (low(u32, a) ^ i.word()) & 15,
        25 => e.sa[0] = ((low(u32, a) ^ i.word()) & 7) * 2,
        else => return false,
    }
    return true;
}

fn cop0(m: *Machine, i: Instruction, at: u32) bool {
    const e = &m.ee;
    switch (i.rs) {
        0 => e.setReg(i.rt, sext(readC0(e, i.rd))),
        4 => writeC0(m, i.rd, low(u32, e.reg(i.rt))),
        8 => return e.branchCop(m.dma.condition(), at, i),
        16 => switch (i.funct) {
            // ERET
            0x18 => {
                const status = e.cop0[c0.status];
                const erl = status & st_erl != 0;
                e.cop0[c0.status] = status & ~@as(u32, if (erl) st_erl else st_exl);
                e.jump(e.cop0[if (erl) c0.errorepc else c0.epc]);
            },
            // TLBR
            0x01 => {
                const entry = m.bus.entry(e.cop0[c0.index]);
                const g: u32 = @intFromBool(entry.global);
                e.cop0[c0.pagemask] = entry.mask;
                e.cop0[c0.entryhi] = entry.vpn2 | entry.asid;
                e.cop0[c0.entrylo0] = (entry.lo0 & ~@as(u32, 1)) | g;
                e.cop0[c0.entrylo1] = (entry.lo1 & ~@as(u32, 1)) | g;
            },
            0x02 => writeTlb(m, e.cop0[c0.index] & 63),
            0x06 => writeTlb(m, readC0(e, c0.random)),
            0x08 => e.cop0[c0.index] = m.bus.probe(e.cop0[c0.entryhi]) orelse 0x80000000,
            0x38 => e.cop0[c0.status] |= st_eie,
            0x39 => e.cop0[c0.status] &= ~@as(u32, st_eie),
            else => return false,
        },
        else => return false,
    }
    return true;
}

fn readC0(e: *const Ee, n: u5) u32 {
    if (n != c0.random) return e.cop0[n];
    const span = @as(i64, bus_.tlb_count) - e.cop0[c0.wired];
    return low(u32, bus_.tlb_count - 1 - @rem(e.clocks, span));
}

fn writeTlb(m: *Machine, index: u32) void {
    if (index >= bus_.tlb_count) return;
    const r = &m.ee.cop0;
    m.bus.write_entry(index, r[c0.pagemask], r[c0.entryhi], r[c0.entrylo0], r[c0.entrylo1]);
}

fn writeC0(m: *Machine, n: u5, v: u32) void {
    const r = &m.ee.cop0;
    switch (n) {
        c0.index => r[n] = v & 0x8000003f,
        c0.wired => r[n] = v & 63,
        c0.pagemask => r[n] = v & 0x1ffe000,
        c0.entryhi => {
            r[n] = v;
            m.bus.setAsid(v);
        },
        c0.random, c0.badvaddr, c0.prid => {},
        c0.compare => {
            r[n] = v;
            r[c0.cause] &= ~@as(u32, ip_timer);
        },
        c0.cause => r[n] = (r[n] & ~@as(u32, 0x300)) | (v & 0x300),
        else => r[n] = v,
    }
}

/// The transfers to and from VU0.
fn cop2(m: *Machine, i: Instruction) bool {
    const e = &m.ee;
    const vu = &m.vu[0];
    switch (i.rs) {
        // QMFC2
        1 => {
            const q: [2]i64 = @bitCast(vu.vf[i.rd]);
            e.set128(i.rt, q[0], q[1]);
        },
        2 => e.setReg(i.rt, sext(vu.readControl(i.rd))),
        // QMTC2
        5 => if (i.rd != 0) {
            vu.vf[i.rd] = @bitCast(e.gpr[i.rt]);
        },
        6 => m.writeVuControl(0, i.rd, low(u32, e.reg(i.rt))),
        else => {
            if (i.rs < 16) return false;
            m.vuMacro(i.word());
        },
    }
    return true;
}
