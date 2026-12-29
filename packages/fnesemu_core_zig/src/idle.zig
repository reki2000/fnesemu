//! Skips the passes of a loop of the EE that waits. ee_idle_loop.dart tells which loops these are.

const std = @import("std");
const bits = @import("bits.zig");
const bus = @import("bus.zig");
const dev = @import("dev.zig");
const ee = @import("ee.zig");
const Machine = @import("machine.zig").Machine;

const low = bits.low;

/// A loop that starts with a load and branches back to it.
const Loop = struct {
    pc: u32,
    load_word: u32,
    branch_at: u32,
    branch_word: u32,
    /// the instructions of one pass
    pass: u32,
    rt: u5,
    size: u32,
    device: u32,
    signed: bool,
};

/// A loop of NOPs that branches to itself.
const Spin = struct { pc: u32, word: u32, pass: u32, branch: u32 };

pub const Idle = struct {
    loop: ?Loop = null,
    /// two passes have left the same registers
    same: bool = false,
    /// the clocks after the last load, and the registers then
    clocks: i64 = 0,
    regs: [32][2]i64 = @splat(.{ 0, 0 }),
    // Addresses that do not start such a loop, by their low bits. They are kept with bit 0 set, as 0 is an empty slot.
    rejected: [2048]u32 = @splat(0),
    spin: ?Spin = null,
    spin_rejected: [2048]u32 = @splat(0),

    pub fn reset(x: *Idle) void {
        x.loop = null;
        x.same = false;
        x.spin = null;
        x.rejected = @splat(0);
        x.spin_rejected = @splat(0);
    }

    fn sameRegisters(x: *const Idle, e: *const ee.Ee) bool {
        return std.mem.eql(u8, std.mem.asBytes(&x.regs), std.mem.asBytes(&e.gpr));
    }
};

/// Registers whose reads have no side effects and change only when the devices run.
fn isPure(d: u32) bool {
    return d == 0x1000f000 or d == 0x1000f010 or (d >= 0x1000e000 and d <= 0x1000e050 and d & 15 == 0) or d == 0x1000f520 or
        (d >= 0x1000f200 and d <= 0x1000f260 and d & 15 == 0) or d == 0x12001000;
}

/// Whether an instruction is a conditional branch without a link.
fn isBranch(w: u32) bool {
    return switch (w >> 26) {
        1 => (w >> 16) & 31 <= 3,
        4...7, 20...23 => true,
        else => false,
    };
}

fn branchTarget(w: u32, at: u32) u32 {
    return at +% 4 +% low(u32, @as(i32, low(i16, w)) << 2);
}

/// Whether an instruction only computes in general registers, without traps.
fn onlyComputes(w: u32) bool {
    const op = w >> 26;
    if (op == 0) {
        return switch (w & 63) {
            0, 2, 3, 0x21, 0x23...0x27, 0x2a, 0x2b => true,
            else => false,
        };
    }
    return op >= 9 and op <= 15;
}

fn samePage(a: u32, b: u32) bool {
    return a & ~@as(u32, 0xfff) == b & ~@as(u32, 0xfff);
}

/// The passes of `pass` instructions up to `limit`, without the one that reaches the compare value of COP0.
fn passesTo(m: *const Machine, limit: i64, pass: u32) i64 {
    const n = @divTrunc(limit - m.ee.clocks + pass - 1, pass);
    const until = m.ee.cop0[ee.c0.compare] -% m.ee.cop0[ee.c0.count];
    if (until != 0 and n * pass >= until) return (until - 1) / pass;
    return n;
}

/// Whether the instructions may be skipped from the pc: no branch is pending and no interrupt waits.
fn ready(e: *const ee.Ee) bool {
    return !e.branch_pending and e.next_pc == e.pc +% 4 and !e.interruptReady();
}

pub fn skipSpin(m: *Machine, limit: i64) bool {
    const x = &m.idle;
    const pc = m.ee.pc;
    if (x.spin == null or x.spin.?.pc != pc) {
        const slot = &x.spin_rejected[(pc >> 2) & 2047];
        if (slot.* == pc | 1) return false;
        if (!watchSpin(m, pc)) {
            slot.* = pc | 1;
            return false;
        }
    }
    if (!m.bus.user_identity or !ready(&m.ee)) return false;
    const spin = x.spin.?;
    const w = spin.word;
    const branch = spin.pass - 2;
    for (0..branch) |i| {
        if (bits.load(u32, m.bus.ram, w + i * 4) != 0) return false;
    }
    if (bits.load(u32, m.bus.ram, w + branch * 4) != spin.branch or bits.load(u32, m.bus.ram, w + branch * 4 + 4) != 0) return false;
    const passes = passesTo(m, limit, spin.pass);
    if (passes <= 0) return false;
    m.ee.idleClocks(@as(u32, @truncate(@as(u64, @intCast(passes)))) *% spin.pass);
    return true;
}

/// Starts to watch a loop of NOPs at `at` in the main memory.
fn watchSpin(m: *Machine, at: u32) bool {
    m.idle.spin = null;
    if (at & 3 != 0 or !m.bus.user_identity) return false;
    const base = at & 0x1fffffff;
    for (0..16) |k| {
        const i: u32 = @intCast(k);
        const a = at +% i * 4;
        // the words of the loop stay on one page
        if (!samePage(a +% 4, at) or base + i * 4 + 4 >= bus.ee_ram) return false;
        const w = bits.load(u32, m.bus.ram, base + i * 4);
        if (w == 0) continue;
        if (w >> 26 != 4 or (w >> 21) & 31 != (w >> 16) & 31 or branchTarget(w, a) != at) return false;
        if (bits.load(u32, m.bus.ram, base + i * 4 + 4) != 0) return false;
        m.idle.spin = .{ .pc = at, .word = base, .pass = i + 2, .branch = w };
        return true;
    }
    return false;
}

/// Called after the interpreter has run the instruction at `at`.
pub inline fn observe(m: *Machine, at: u32) void {
    const x = &m.idle;
    if (x.loop == null or x.loop.?.pc != at) {
        const slot = &x.rejected[(at >> 2) & 2047];
        if (slot.* == at | 1) return;
        if (!watch(m, at)) {
            slot.* = at | 1;
            return;
        }
    } else {
        x.same = m.ee.pc == at +% 4 and m.ee.clocks - x.clocks == x.loop.?.pass and x.sameRegisters(&m.ee) and sameCode(m, x.loop.?);
    }
    x.clocks = m.ee.clocks;
    x.regs = m.ee.gpr;
}

fn sameCode(m: *Machine, loop: Loop) bool {
    const load = ee.read(m, u32, loop.pc) catch return false;
    const branch = ee.read(m, u32, loop.branch_at) catch return false;
    return load == loop.load_word and branch == loop.branch_word;
}

/// Accounts whole passes of the loop while it reads the same value. A pass loads before `read_before`, from when a register may depend on the clock. Returns false when the instructions must run.
pub inline fn skip(m: *Machine, limit: i64, read_before: i64) bool {
    const x = &m.idle;
    if (!x.same) return false;
    const loop = x.loop.?;
    if (m.ee.pc != loop.pc +% 4 or !ready(&m.ee) or
        (m.ee.clocks != x.clocks and !x.sameRegisters(&m.ee)) or !sameCode(m, loop) or
        value(m, loop) != m.ee.reg(loop.rt))
    {
        x.same = false;
        return false;
    }
    // the load of pass k runs at clocks + k * pass - 1
    const passes = @min(passesTo(m, limit, loop.pass), @divTrunc(read_before - m.ee.clocks, loop.pass));
    if (passes <= 0) return false;
    m.ee.idleClocks(@as(u32, @truncate(@as(u64, @intCast(passes)))) *% loop.pass);
    x.clocks = m.ee.clocks;
    return true;
}

/// the value that the load gives now
fn value(m: *Machine, loop: Loop) i64 {
    const raw = dev.read(m, loop.device, loop.size);
    return switch (loop.size) {
        1 => if (loop.signed) low(i8, raw) else low(u8, raw),
        2 => if (loop.signed) low(i16, raw) else low(u16, raw),
        else => if (loop.signed) low(i32, raw) else low(u32, raw),
    };
}

/// Starts to watch a loop that begins at the load at `at`, which the interpreter has just run.
fn watch(m: *Machine, at: u32) bool {
    const loop = find(m, at) catch null;
    m.idle.same = false;
    // a loop that is watched stays until another one is found
    m.idle.loop = loop;
    return loop != null;
}

fn find(m: *Machine, at: u32) bus.Fault!?Loop {
    if (at & 3 != 0) return null;
    const word = try ee.read(m, u32, at);
    const op = word >> 26;
    const size: u32 = switch (op) {
        32, 36 => 1,
        33, 37 => 2,
        35, 39 => 4,
        else => return null,
    };
    const base: u5 = @truncate(word >> 21);
    const rt: u5 = @truncate(word >> 16);
    if (rt == 0 or base == rt) return null;
    const address = low(u32, m.ee.reg(base)) +% low(u32, @as(i32, low(i16, word)));
    if (address & (size - 1) != 0) return null;
    const device = m.bus.deviceAddress(address) orelse return null;
    if (!isPure(device)) return null;
    for (1..17) |k| {
        const i: u32 = @intCast(k);
        const a = at +% i * 4;
        if (!samePage(a +% 4, at)) return null;
        const w = try ee.read(m, u32, a);
        if (!isBranch(w)) {
            if (!onlyComputes(w)) return null;
            continue;
        }
        if (branchTarget(w, a) != at or !onlyComputes(try ee.read(m, u32, a +% 4))) return null;
        return .{ .pc = at, .load_word = word, .branch_at = a, .branch_word = w, .pass = i + 2, .rt = rt, .size = size, .device = device, .signed = op < 36 };
    }
    return null;
}
