//! The two VUs. The timing rules and what is not verified are described in vu.dart. A micro program runs to its end when it starts.

const std = @import("std");
const libm = @import("libm.zig");
const bits = @import("bits.zig");
const fpu = @import("fpu.zig");
const State = @import("state.zig").State;

const low = bits.low;
const on = bits.on;
const decode = fpu.decode;
const encode = fpu.encode;

const s_i = 0;
const s_q = 1;
const s_r = 2;
const s_status = 3;
const s_mac = 4;
const s_clip = 5;

const fmac_latency = 4;
const all_cycles: i64 = 0x4000000000000000;

/// A micro instruction of either pipeline.
const Micro = packed struct(u32) {
    op: u6,
    fd: u5,
    fs: u5,
    ft: u5,
    mask: u4,
    top: u7,

    fn word(m: Micro) u32 {
        return @bitCast(m);
    }

    /// The code of an instruction of the special group: its bits 6 to 10, then 0 and 1.
    fn special(m: Micro) u7 {
        return (@as(u7, m.fd) << 2) | @as(u7, m.op & 3);
    }

    fn lower(m: Micro) u7 {
        return @intCast(m.word() >> 25);
    }

    /// The field selectors of a scalar operand.
    fn fsf(m: Micro) u2 {
        return @truncate(m.word() >> 21);
    }

    fn ftf(m: Micro) u2 {
        return @truncate(m.word() >> 23);
    }
};

/// Whether a field mask, which has x in its highest bit, has lane `c`.
inline fn hasLane(mask: u4, c: usize) bool {
    return mask & (@as(u4, 8) >> @intCast(c)) != 0;
}

/// The fields of fs and of ft that an upper instruction reads.
const Reads = struct { fs: u4 = 0, ft: u4 = 0 };

fn upperReads(i: Micro) Reads {
    const col = @as(u4, 8) >> @as(u2, @truncate(i.op));
    const m = i.mask;
    return switch (i.op) {
        0...0x1b => .{ .fs = m, .ft = col },
        0x1c...0x27 => .{ .fs = m },
        0x2e => .{ .fs = 14, .ft = 14 },
        0x28...0x2d, 0x2f => .{ .fs = m, .ft = m },
        0x30...0x3b => .{},
        0x3c...0x3f => switch (i.fd) {
            0...3, 6 => .{ .fs = m, .ft = col },
            4, 5, 8, 9 => .{ .fs = m },
            7 => if (@as(u2, @truncate(i.op)) == 3) .{ .fs = 14, .ft = 1 } else .{ .fs = m },
            10 => if (@as(u2, @truncate(i.op)) == 3) .{ .fs = m } else .{ .fs = m, .ft = m },
            11 => switch (@as(u2, @truncate(i.op))) {
                2 => .{ .fs = 14, .ft = 14 },
                3 => .{},
                else => .{ .fs = m, .ft = m },
            },
            else => .{},
        },
    };
}

/// What a pair waits for: up to four registers with the fields that are read, and the pending results.
const Stall = struct {
    regs: [4]struct { reg: u5 = 0, fields: u4 = 0 } = @splat(.{}),
    n: u8 = 0,
    q: bool = false,
    p: bool = false,

    fn add(s: *Stall, reg: u5, fields: u4) void {
        if (reg == 0 or fields == 0) return;
        s.regs[s.n] = .{ .reg = reg, .fields = fields };
        s.n += 1;
    }

    fn decodePair(upper: Micro, lower_word: u32) Stall {
        const i: Micro = @bitCast(if (upper.word() >> 31 != 0) 0 else lower_word);
        var s: Stall = .{};
        const read = upperReads(upper);
        s.add(upper.fs, read.fs);
        s.add(upper.ft, read.ft);
        const op = i.lower();
        if (op == 1) {
            s.add(i.fs, i.mask);
        } else if (op == 0x40 and i.word() & 0x3c == 0x3c) {
            const fsf = @as(u4, 8) >> i.fsf();
            const ftf = @as(u4, 8) >> i.ftf();
            switch (i.special()) {
                0x30, 0x35, 0x37 => s.add(i.fs, i.mask),
                0x31 => s.add(i.fs, std.math.rotl(u4, i.mask, 3)),
                0x3c, 0x42, 0x43 => s.add(i.fs, fsf),
                0x38, 0x3a => {
                    s.add(i.fs, fsf);
                    s.add(i.ft, ftf);
                    s.q = true;
                },
                0x39 => {
                    s.add(i.ft, ftf);
                    s.q = true;
                },
                0x3b => s.q = true,
                0x7b => s.p = true,
                0x70...0x75 => s.add(i.fs, 14),
                0x76 => s.add(i.fs, 15),
                else => |code| if (code >= 0x78) s.add(i.fs, fsf),
            }
        }
        return s;
    }
};

/// The next value of R: a shift register of 23 bits in the mantissa of a float from 1 to 2.
fn nextRandom(r: u32) u32 {
    const feedback = ((r >> 4) ^ (r >> 22)) & 1;
    return 0x3f800000 | (((r << 1) | feedback) & 0x7fffff);
}

/// The MAC flag bits of lane `c`: overflow, underflow, sign and zero from the top, with x in the highest bit of each group.
inline fn macBits(c: usize, r: fpu.Encoded) u32 {
    const at: u5 = @intCast(3 - c);
    var m = (r.bits >> 31) << (4 + at);
    if (r.bits & 0x7fffffff == 0) m |= @as(u32, 1) << at;
    if (r.cause & fpu.cause_u != 0) m |= @as(u32, 0x100) << at;
    if (r.cause & fpu.cause_o != 0) m |= @as(u32, 0x1000) << at;
    return m;
}

/// The lane selected by a destination mask, where x has priority.
fn maskLane(mask: u4) usize {
    return @min(@clz(mask), 3);
}

/// The status flag after MAC results of which the last is `mac` and all together have the bits `all`.
fn statusOf(status: u32, mac: u32, all: u32) u32 {
    var st = status & 0xff0;
    for (0..4) |k| {
        if ((mac >> @intCast(4 * k)) & 15 != 0) st |= @as(u32, 1) << @intCast(k);
        if ((all >> @intCast(4 * k)) & 15 != 0) st |= @as(u32, 0x40) << @intCast(k);
    }
    return st;
}

const Kind = enum { add, sub, madd, msub, max, mini, mul };

/// The second operand of an FMAC instruction.
const Operand = union(enum) { lane: u2, q, i, vector };

const Flags = struct { ready: i64 = 0, mac: ?u32 = null, clip: ?u32 = null };

/// The upper instruction of a pair: its flags and its VF result, which is written after the lower one.
const Upper = struct {
    reg: u5 = 0,
    mask: u4 = 0,
    mac: ?u32 = null,
    clip: ?u32 = null,
    res: [4]u32 = @splat(0),
};

pub const Vu = struct {
    code: []align(16) u32,
    data: []align(16) u32,
    /// VU1 has the program memory of 4096 words and its own paths to the GIF.
    second: bool,

    vf: [32][4]u32 align(16) = @splat(@splat(0)),
    acc: [4]u32 align(16) = @splat(0),
    vi: [16]u16 = @splat(0),
    scalar: [8]u32 = @splat(0),
    /// the cycle at which each field of a VF register holds its newest value
    ready: [32][4]i64 = @splat(@splat(0)),
    p: u32 = 0,
    pc: u32 = 0,
    cmsar0: u32 = 0,
    top: u32 = 0,
    itop: u32 = 0,
    running: bool = false,
    ending: bool = false,
    /// a micro program runs, so Q and the VF results are delayed
    micro: bool = false,
    q_busy: bool = false,
    p_busy: bool = false,
    cycles: i64 = 0,
    pending: ?u32 = null,
    /// the address of an XGKICK that goes to the GIF after the next pair
    kick: ?u32 = null,
    q_value: u32 = 0,
    p_value: u32 = 0,
    q_ready: i64 = 0,
    p_ready: i64 = 0,
    // The flag results that are on their way, in the order of their issue.
    flag_head: u32 = 0,
    flag_count: u32 = 0,
    flags: [16]Flags = @splat(.{ .mac = 0, .clip = 0 }),
    /// the upper instruction that runs
    up: Upper = .{},
    /// at least the latest cycle in `ready` of each register
    reg_ready: [32]i64 = @splat(0),

    fn words(v: *const Vu) u32 {
        return @intCast(v.code.len);
    }

    fn top_quad(v: *const Vu) u32 {
        return @intCast(v.data.len / 4 - 1);
    }

    pub inline fn i(v: *const Vu, n: anytype) u32 {
        return v.vi[@as(usize, n) & 15];
    }

    pub inline fn setI(v: *Vu, n: anytype, x: u32) void {
        v.vi[@as(usize, n) & 15] = @truncate(x);
    }

    pub fn reset(v: *Vu) void {
        v.vf = @splat(@splat(0));
        v.vf[0][3] = 0x3f800000;
        v.ready = @splat(@splat(0));
        v.vi = @splat(0);
        v.acc = @splat(0);
        v.scalar = @splat(0);
        v.scalar[s_q] = 0x3f800000;
        v.scalar[s_r] = 0x3f800000;
        v.reg_ready = @splat(0);
        v.pc = 0;
        v.running = false;
        v.pending = null;
        v.ending = false;
        v.kick = null;
        v.p = 0;
        v.q_busy = false;
        v.p_busy = false;
        v.flag_count = 0;
    }

    pub fn state(v: *Vu, s: *State) void {
        s.section(if (v.second) "vu1" else "vu0");
        s.array(v.code);
        s.array(v.data);
        s.array(std.mem.asBytes(&v.vf));
        s.array(&v.vi);
        s.array(&v.acc);
        s.array(std.mem.asBytes(&v.ready));

        // the queued flags are three arrays in the state, with -1 for none
        var ready: [16]i64 = undefined;
        var mac: [16]i32 = undefined;
        var clip: [16]i32 = undefined;
        for (v.flags, &ready, &mac, &clip) |f, *r, *m, *c| {
            r.* = f.ready;
            m.* = if (f.mac) |x| @intCast(x) else -1;
            c.* = if (f.clip) |x| @intCast(x) else -1;
        }
        s.array(&ready);
        s.array(&mac);
        s.array(&clip);
        if (s.loading) {
            for (&v.flags, ready, mac, clip) |*f, r, m, c| {
                f.* = .{ .ready = r, .mac = if (m < 0) null else @intCast(m), .clip = if (c < 0) null else @intCast(c) };
            }
        }

        s.count(17);
        s.ints(.{ &v.scalar[s_i], &v.scalar[s_q], &v.scalar[s_r], &v.p, &v.scalar[s_mac], &v.scalar[s_status], &v.scalar[s_clip], &v.pc, &v.cmsar0, &v.cycles });
        var pending: i32 = if (v.pending) |x| @intCast(x) else -1;
        s.int(&pending);
        v.pending = if (pending < 0) null else @intCast(pending);
        s.ints(.{ &v.q_value, &v.q_ready, &v.p_value, &v.p_ready, &v.flag_head, &v.flag_count });
        s.flag(&v.running);
        s.flag(&v.ending);
        s.flag(&v.micro);
        s.flag(&v.q_busy);
        s.flag(&v.p_busy);
        if (s.loading) {
            for (&v.reg_ready, v.ready) |*latest, fields| latest.* = @max(0, @reduce(.Max, @as(@Vector(4, i64), fields)));
        }
    }

    pub fn writeMicro(v: *Vu, word: u32, value: u32) void {
        v.code[word & (v.words() - 1)] = value;
    }

    // ---- the results on their way ----

    fn finishDivision(v: *Vu) void {
        if (!v.q_busy) return;
        v.scalar[s_q] = v.q_value;
        v.q_busy = false;
    }

    fn finishEfu(v: *Vu) void {
        if (!v.p_busy) return;
        v.p = v.p_value;
        v.p_busy = false;
    }

    fn setP(v: *Vu, x: f64, latency: i64) void {
        const r = encode(x).bits;
        if (!v.micro) {
            v.p = r;
            return;
        }
        if (v.p_busy) {
            v.cycles = @max(v.cycles, v.p_ready);
            v.finishEfu();
        }
        v.p_busy = true;
        v.p_value = r;
        v.p_ready = v.cycles - 1 + latency;
    }

    fn setQ(v: *Vu, r: u32, latency: i64) void {
        if (!v.micro) {
            v.scalar[s_q] = r;
            return;
        }
        if (v.q_busy) {
            v.cycles = @max(v.cycles, v.q_ready);
            v.finishDivision();
        }
        v.q_busy = true;
        v.q_value = r;
        v.q_ready = v.cycles - 1 + latency;
    }

    fn queueFlags(v: *Vu, f: Flags) void {
        if (v.flag_count == 16) v.commitFlags(all_cycles);
        v.flags[(v.flag_head + v.flag_count) & 15] = f;
        v.flag_count += 1;
    }

    /// Applies the queued flag results that are visible at cycle `now`.
    fn commitFlags(v: *Vu, now: i64) void {
        while (v.flag_count > 0) {
            const f = v.flags[v.flag_head];
            if (f.ready > now) return;
            v.applyFlags(f.mac, f.clip);
            v.flag_head = (v.flag_head + 1) & 15;
            v.flag_count -= 1;
        }
    }

    fn applyFlags(v: *Vu, mac: ?u32, clip: ?u32) void {
        if (mac) |x| {
            v.scalar[s_mac] = x;
            v.scalar[s_status] = statusOf(v.scalar[s_status], x, x);
        }
        if (clip) |x| v.scalar[s_clip] = ((v.scalar[s_clip] << 6) | x) & 0xffffff;
    }

    pub fn settle(v: *Vu) void {
        v.micro = false;
        v.commitFlags(all_cycles);
        v.finishDivision();
        v.finishEfu();
    }

    fn setReady(v: *Vu, reg: u5, fields: u4, cycle: i64) void {
        v.reg_ready[reg] = @max(v.reg_ready[reg], cycle);
        for (0..4) |c| {
            if (hasLane(fields, c)) v.ready[reg][c] = cycle;
        }
    }

    /// The fields of a VF register that a lower instruction writes.
    fn lowered(v: *Vu, reg: u5, mask: u4) void {
        if (reg != 0) v.setReady(reg, mask, v.cycles - 1 + fmac_latency);
    }

    /// Waits for the operands of a pair.
    fn stall(v: *Vu, high: Micro, lower_word: u32) void {
        const d = Stall.decodePair(high, lower_word);
        var t = v.cycles;
        for (d.regs[0..d.n]) |r| {
            if (v.reg_ready[r.reg] <= t) continue;
            for (0..4) |c| {
                if (hasLane(r.fields, c)) t = @max(t, v.ready[r.reg][c]);
            }
        }
        if (d.q and v.q_busy) t = @max(t, v.q_ready);
        if (d.p and v.p_busy) t = @max(t, v.p_ready);
        v.cycles = t;
    }

    /// Runs one pair. Returns the address of an XGKICK for the GIF.
    pub fn step(v: *Vu) ?u32 {
        const lower_word = v.code[v.pc * 2];
        const upper_word = v.code[v.pc * 2 + 1];
        const target = v.pending;
        v.pending = null;
        // the pair after an XGKICK can still store the last quadword
        const kick = v.kick;
        v.kick = null;
        const was_ending = v.ending;
        const up: Micro = @bitCast(upper_word);
        v.stall(up, lower_word);
        if (v.q_busy and v.cycles >= v.q_ready) v.finishDivision();
        if (v.p_busy and v.cycles >= v.p_ready) v.finishEfu();
        if (v.flag_count > 0 and v.flags[v.flag_head].ready <= v.cycles) v.commitFlags(v.cycles);
        const issued = v.cycles;
        v.cycles += 1;
        if (on(upper_word, 30)) v.ending = true;

        // the high instruction reads before the lower one writes
        const writes = v.upper(up);
        const mac = v.up.mac;
        const clip = v.up.clip;
        if (on(upper_word, 31)) v.scalar[s_i] = lower_word else v.lower(@bitCast(lower_word));
        if (writes and v.up.reg != 0) {
            v.writeResult();
            v.setReady(v.up.reg, v.up.mask, issued + fmac_latency);
        }
        if (mac != null or clip != null) v.queueFlags(.{ .ready = issued + fmac_latency, .mac = mac, .clip = clip });
        v.vi[0] = 0;
        v.pc = (target orelse v.pc + 1) & (v.words() / 2 - 1);
        if (was_ending) v.running = false;
        return kick;
    }

    fn writeResult(v: *Vu) void {
        for (0..4) |c| {
            if (hasLane(v.up.mask, c)) v.vf[v.up.reg][c] = v.up.res[c];
        }
    }

    // ---- high instructions ----

    /// Runs the high instruction. Its VF result, when there is one, is left for `writeResult` and it returns true.
    fn upper(v: *Vu, m: Micro) bool {
        v.up = .{ .reg = m.fd, .mask = m.mask, .res = v.up.res };
        const column: Operand = .{ .lane = @truncate(m.op) };
        switch (m.op) {
            0x00...0x03 => v.fmac(.add, column, m, false),
            0x04...0x07 => v.fmac(.sub, column, m, false),
            0x08...0x0b => v.fmac(.madd, column, m, false),
            0x0c...0x0f => v.fmac(.msub, column, m, false),
            0x10...0x13 => v.fmac(.max, column, m, false),
            0x14...0x17 => v.fmac(.mini, column, m, false),
            0x18...0x1b => v.fmac(.mul, column, m, false),
            0x1c => v.fmac(.mul, .q, m, false),
            0x1d => v.fmac(.max, .i, m, false),
            0x1e => v.fmac(.mul, .i, m, false),
            0x1f => v.fmac(.mini, .i, m, false),
            0x20 => v.fmac(.add, .q, m, false),
            0x21 => v.fmac(.madd, .q, m, false),
            0x22 => v.fmac(.add, .i, m, false),
            0x23 => v.fmac(.madd, .i, m, false),
            0x24 => v.fmac(.sub, .q, m, false),
            0x25 => v.fmac(.msub, .q, m, false),
            0x26 => v.fmac(.sub, .i, m, false),
            0x27 => v.fmac(.msub, .i, m, false),
            0x28 => v.fmac(.add, .vector, m, false),
            0x29 => v.fmac(.madd, .vector, m, false),
            0x2a => v.fmac(.mul, .vector, m, false),
            0x2b => v.fmac(.max, .vector, m, false),
            0x2c => v.fmac(.sub, .vector, m, false),
            0x2d => v.fmac(.msub, .vector, m, false),
            0x2e => v.outer(m, false),
            0x2f => v.fmac(.mini, .vector, m, false),
            else => return v.upperSpecial(m),
        }
        return true;
    }

    fn operand(v: *const Vu, b: Operand, ft: u5, c: usize) u32 {
        return switch (b) {
            .lane => |l| v.vf[ft][l],
            .q => v.scalar[s_q],
            .i => v.scalar[s_i],
            .vector => v.vf[ft][c],
        };
    }

    fn fmac(v: *Vu, kind: Kind, b: Operand, m: Micro, to_acc: bool) void {
        // the operands are read before the accumulator or a result changes
        var second: [4]u32 = undefined;
        for (&second, 0..) |*x, c| x.* = v.operand(b, m.ft, c);
        if (kind == .max or kind == .mini) {
            for (0..4) |c| {
                if (!hasLane(m.mask, c)) continue;
                const a = v.vf[m.fs][c];
                const x = decode(a);
                const y = decode(second[c]);
                v.up.res[c] = if (if (kind == .max) x >= y else x <= y) a else second[c];
            }
            return;
        }
        var mac: u32 = 0;
        for (0..4) |c| {
            // a lane outside the mask is neither written nor flagged
            if (!hasLane(m.mask, c)) continue;
            const x = decode(v.vf[m.fs][c]);
            const y = decode(second[c]);
            const r = encode(switch (kind) {
                .add => x + y,
                .sub => x - y,
                .madd => decode(v.acc[c]) + x * y,
                .msub => decode(v.acc[c]) - x * y,
                else => x * y,
            });
            mac |= macBits(c, r);
            if (to_acc) v.acc[c] = r.bits else v.up.res[c] = r.bits;
        }
        v.up.mac = mac;
    }

    /// OPMSUB, or OPMULA with `to_acc`: lane c reads the lanes (c + 1) % 3 of fs and (c + 2) % 3 of ft.
    fn outer(v: *Vu, m: Micro, to_acc: bool) void {
        var mac: u32 = 0;
        for (0..3) |c| {
            const p = decode(v.vf[m.fs][(c + 1) % 3]) * decode(v.vf[m.ft][(c + 2) % 3]);
            const r = encode(if (to_acc) p else decode(v.acc[c]) - p);
            mac |= macBits(c, r);
            if (to_acc) v.acc[c] = r.bits else v.up.res[c] = r.bits;
        }
        v.up.mask = 14;
        v.up.mac = mac;
    }

    fn upperSpecial(v: *Vu, m: Micro) bool {
        const sub = m.fd;
        const col: Operand = .{ .lane = @truncate(m.op) };
        switch (sub) {
            0 => v.fmac(.add, col, m, true),
            1 => v.fmac(.sub, col, m, true),
            2 => v.fmac(.madd, col, m, true),
            3 => v.fmac(.msub, col, m, true),
            6 => v.fmac(.mul, col, m, true),
            // ITOF and FTOI
            4, 5 => {
                v.up.reg = m.ft;
                const scales = [4]f64{ 1, 16, 4096, 32768 };
                const scale = scales[@as(u2, @truncate(m.op))];
                for (&v.up.res, v.vf[m.fs]) |*res, x| {
                    res.* = if (sub == 4)
                        encode(@as(f64, @floatFromInt(low(i32, x))) / scale).bits
                    else
                        fpu.saturate(@trunc(decode(x) * scale));
                }
                return true;
            },
            else => switch (m.special()) {
                0x1c => v.fmac(.mul, .q, m, true),
                // ABS
                0x1d => {
                    v.up.reg = m.ft;
                    for (&v.up.res, v.vf[m.fs]) |*res, x| res.* = x & 0x7fffffff;
                    return true;
                },
                0x1e => v.fmac(.mul, .i, m, true),
                // CLIP
                0x1f => {
                    const w = @abs(decode(v.vf[m.ft][3]));
                    var clip: u32 = 0;
                    for (0..3) |c| {
                        const x = decode(v.vf[m.fs][c]);
                        if (x > w) clip |= @as(u32, 1) << @intCast(c * 2);
                        if (x < 0.0 - w) clip |= @as(u32, 2) << @intCast(c * 2);
                    }
                    v.up.clip = clip;
                },
                0x20 => v.fmac(.add, .q, m, true),
                0x21 => v.fmac(.madd, .q, m, true),
                0x22 => v.fmac(.add, .i, m, true),
                0x23 => v.fmac(.madd, .i, m, true),
                0x24 => v.fmac(.sub, .q, m, true),
                0x25 => v.fmac(.msub, .q, m, true),
                0x26 => v.fmac(.sub, .i, m, true),
                0x27 => v.fmac(.msub, .i, m, true),
                0x28 => v.fmac(.add, .vector, m, true),
                0x29 => v.fmac(.madd, .vector, m, true),
                0x2a => v.fmac(.mul, .vector, m, true),
                0x2c => v.fmac(.sub, .vector, m, true),
                0x2d => v.fmac(.msub, .vector, m, true),
                0x2e => v.outer(m, true),
                else => {},
            },
        }
        return false;
    }

    // ---- lower instructions ----

    fn address(v: *const Vu, base: u32, offset: u32) u32 {
        return (base +% offset) & v.top_quad();
    }

    fn quad(v: *Vu, at: u32) *[4]u32 {
        return v.data[at * 4 ..][0..4];
    }

    fn loadQuad(v: *Vu, reg: u5, mask: u4, at: u32) void {
        if (reg == 0) return;
        v.lowered(reg, mask);
        for (0..4, v.quad(at)) |c, x| {
            if (hasLane(mask, c)) v.vf[reg][c] = x;
        }
    }

    fn storeQuad(v: *Vu, reg: u5, mask: u4, at: u32) void {
        for (0..4, v.quad(at)) |c, *x| {
            if (hasLane(mask, c)) x.* = v.vf[reg][c];
        }
    }

    /// Fills the fields of a quadword of the data memory with VI `n`.
    fn storeInt(v: *Vu, n: u5, mask: u4, at: u32) void {
        for (0..4, v.quad(at)) |c, *x| {
            if (hasLane(mask, c)) x.* = v.i(n);
        }
    }

    fn splat(v: *Vu, reg: u5, mask: u4, value: u32) void {
        if (reg == 0) return;
        for (0..4) |c| {
            if (hasLane(mask, c)) v.vf[reg][c] = value;
        }
    }

    fn branch(v: *Vu, to: u32) void {
        v.pending = to & (v.words() / 2 - 1);
    }

    fn link(v: *Vu, reg: u5, to: u32) void {
        v.setI(reg, v.pc + 2);
        v.branch(to);
    }

    fn lower(v: *Vu, m: Micro) void {
        const word = m.word();
        const it = m.ft;
        const fs = m.fs;
        const mask = m.mask;
        const imm = low(u32, @as(i32, low(i11, word)));
        const imm15 = ((@as(u32, mask) << 11) | (word & 0x7ff)) & 0x7fff;
        const imm12 = ((word >> 10) & 0x800) | (word & 0x7ff);
        const isv = v.i(fs);
        const signed = low(i16, isv);
        const to = v.pc +% 1 +% imm;
        const status = v.scalar[s_status];
        const clip = v.scalar[s_clip];
        const mac = v.scalar[s_mac];
        switch (m.lower()) {
            0x00 => v.loadQuad(it, mask, v.address(isv, imm)),
            0x01 => v.storeQuad(fs, mask, v.address(v.i(it), imm)),
            0x04 => v.setI(it, v.quad(v.address(isv, imm))[maskLane(mask)]),
            0x05 => v.storeInt(it, mask, v.address(isv, imm)),
            0x08 => v.setI(it, isv +% imm15),
            0x09 => v.setI(it, isv -% imm15),
            0x10 => v.setI(1, @intFromBool(clip & 0xffffff == word & 0xffffff)),
            0x11 => v.scalar[s_clip] = word & 0xffffff,
            0x12 => v.setI(1, @intFromBool(clip & word & 0xffffff != 0)),
            0x13 => v.setI(1, @intFromBool((clip | word) & 0xffffff == 0xffffff)),
            0x14 => v.setI(it, @intFromBool(status & 0xfff == imm12)),
            0x15 => v.scalar[s_status] = (status & 0x3f) | (imm12 & 0xfc0),
            0x16 => v.setI(it, status & imm12),
            0x17 => v.setI(it, status | imm12),
            0x18 => v.setI(it, @intFromBool(mac == isv)),
            0x1a => v.setI(it, mac & isv),
            0x1b => v.setI(it, mac | isv),
            0x1c => v.setI(it, clip & 0xfff),
            0x20 => v.branch(to),
            0x21 => v.link(it, to),
            0x24 => v.branch(isv),
            0x25 => v.link(it, isv),
            0x28 => if (v.i(it) == isv) v.branch(to),
            0x29 => if (v.i(it) != isv) v.branch(to),
            0x2c => if (signed < 0) v.branch(to),
            0x2d => if (signed > 0) v.branch(to),
            0x2e => if (signed <= 0) v.branch(to),
            0x2f => if (signed >= 0) v.branch(to),
            0x40 => v.lowerSpecial(m),
            else => {},
        }
    }

    pub fn lowerSpecial(v: *Vu, m: Micro) void {
        const word = m.word();
        const it = m.ft;
        const fs = m.fs;
        const mask = m.mask;
        const id = m.fd;
        const a = v.i(fs);
        const b = v.i(it);
        switch (m.op) {
            0x30 => v.setI(id, a +% b),
            0x31 => v.setI(id, a -% b),
            0x32 => v.setI(it, a +% low(u32, @as(i32, low(i5, word >> 6)))),
            0x34 => v.setI(id, a & b),
            0x35 => v.setI(id, a | b),
            else => {},
        }
        if (m.op < 0x3c) return;
        const top = v.top_quad();
        const fsf = m.fsf();
        const source = v.vf[fs][fsf];
        switch (m.special()) {
            0x30 => v.moveQuad(it, mask, fs, 0),
            0x31 => v.moveQuad(it, mask, fs, 1),
            0x34 => {
                v.loadQuad(it, mask, a & top);
                v.setI(fs, a +% 1);
            },
            0x35 => {
                v.storeQuad(fs, mask, b & top);
                v.setI(it, b +% 1);
            },
            0x36 => {
                v.setI(fs, a -% 1);
                v.loadQuad(it, mask, v.i(fs) & top);
            },
            0x37 => {
                v.setI(it, b -% 1);
                v.storeQuad(fs, mask, v.i(it) & top);
            },
            0x38 => v.div(decode(source), decode(v.vf[it][m.ftf()])),
            0x39 => {
                const x = decode(v.vf[it][m.ftf()]);
                v.scalar[s_status] = (v.scalar[s_status] & ~@as(u32, 0x30)) | @as(u32, if (x < 0) 0x10 else 0);
                v.setQ(encode(@sqrt(@abs(x))).bits, 7);
            },
            0x3a => v.rsqrt(decode(source), decode(v.vf[it][m.ftf()])),
            0x3c => v.setI(it, source),
            0x3d => v.splat(it, mask, low(u32, @as(i32, low(i16, a)))),
            0x3e => v.setI(it, v.quad(a & top)[maskLane(mask)]),
            0x3f => v.storeInt(it, mask, a & top),
            0x40 => {
                v.scalar[s_r] = nextRandom(v.scalar[s_r]);
                v.scalarTo(it, mask, v.scalar[s_r]);
            },
            0x41 => v.scalarTo(it, mask, v.scalar[s_r]),
            0x42 => v.scalar[s_r] = 0x3f800000 | (source & 0x7fffff),
            0x43 => v.scalar[s_r] = 0x3f800000 | ((v.scalar[s_r] ^ source) & 0x7fffff),
            0x64 => v.scalarTo(it, mask, v.p),
            0x68 => v.setI(it, v.top),
            0x69 => v.setI(it, v.itop & 0x3ff),
            0x6c => v.kick = a & top,
            else => |code| if (code >= 0x70) v.efu(code, fs, fsf),
        }
    }

    /// Copies the lanes of `from`, each from the lane `turn` places on.
    fn moveQuad(v: *Vu, reg: u5, mask: u4, from: u5, turn: usize) void {
        v.lowered(reg, mask);
        if (reg == 0) return;
        const copy = v.vf[from];
        for (0..4) |c| {
            if (hasLane(mask, c)) v.vf[reg][c] = copy[(c + turn) & 3];
        }
    }

    fn scalarTo(v: *Vu, reg: u5, mask: u4, value: u32) void {
        v.lowered(reg, mask);
        v.splat(reg, mask, value);
    }

    fn div(v: *Vu, a: f64, b: f64) void {
        const st = v.scalar[s_status] & ~@as(u32, 0x30);
        v.scalar[s_status] = st;
        if (b == 0) {
            v.scalar[s_status] = st | @as(u32, if (a == 0) 0x10 else 0x20);
            v.setQ(@as(u32, if (a < 0) 0x80000000 else 0) | 0x7fffffff, 7);
            return;
        }
        v.setQ(encode(a / b).bits, 7);
    }

    fn rsqrt(v: *Vu, a: f64, b: f64) void {
        var st = v.scalar[s_status] & ~@as(u32, 0x30);
        if (b < 0) st |= 0x10;
        const root = @sqrt(@abs(b));
        if (root == 0) {
            v.scalar[s_status] = st | @as(u32, if (a == 0) 0x10 else 0x20);
            v.setQ(@as(u32, if (a < 0) 0x80000000 else 0) | 0x7fffffff, 13);
            return;
        }
        v.scalar[s_status] = st;
        v.setQ(encode(a / root).bits, 13);
    }

    fn efu(v: *Vu, code: u7, fs: u5, fsf: u2) void {
        const x = decode(v.vf[fs][0]);
        const y = decode(v.vf[fs][1]);
        const z = decode(v.vf[fs][2]);
        const s = decode(v.vf[fs][fsf]);
        const squares = x * x + y * y + z * z;
        switch (code) {
            0x70 => v.setP(squares, 11),
            0x71 => v.setP(1.0 / squares, 18),
            0x72 => v.setP(@sqrt(squares), 18),
            0x73 => v.setP(1.0 / @sqrt(squares), 24),
            0x74 => v.setP(libm.atan(y / x), 54),
            0x75 => v.setP(libm.atan(z / x), 54),
            0x76 => v.setP(x + y + z + decode(v.vf[fs][3]), 12),
            0x78 => v.setP(@sqrt(@abs(s)), 12),
            0x79 => v.setP(1.0 / @sqrt(@abs(s)), 18),
            0x7a => v.setP(1.0 / s, 12),
            0x7c => v.setP(libm.sin(s), 29),
            0x7d => v.setP(libm.atan(s), 54),
            0x7e => v.setP(libm.exp(0.0 - s), 44),
            else => {},
        }
    }

    // ---- the macro instructions and the control registers ----

    /// Runs a COP2 macro instruction other than the calls of micro programs.
    pub fn macro(v: *Vu, word: u32) void {
        const m: Micro = @bitCast(word);
        if ((m.op >= 0x30 and m.op < 0x36) or (m.op >= 0x3c and m.fd >= 0x0c)) {
            v.lowerSpecial(m);
            v.vi[0] = 0;
            return;
        }
        if (v.upper(m) and v.up.reg != 0) v.writeResult();
        v.applyFlags(v.up.mac, v.up.clip);
    }

    pub fn readControl(v: *const Vu, r: u5) u32 {
        return switch (r) {
            0...15 => v.i(r),
            16 => v.scalar[s_status],
            17 => v.scalar[s_mac],
            18 => v.scalar[s_clip],
            20 => v.scalar[s_r],
            21 => v.scalar[s_i],
            22 => v.scalar[s_q],
            27 => v.cmsar0,
            else => 0,
        };
    }

    /// Writes a control register other than FBRST and CMSAR1, which act on the machine.
    pub fn writeControl(v: *Vu, r: u5, value: u32) void {
        switch (r) {
            1...15 => v.setI(r, value),
            16 => v.scalar[s_status] = value & 0xfff,
            17 => v.scalar[s_mac] = value & 0xffff,
            18 => v.scalar[s_clip] = value & 0xffffff,
            20 => v.scalar[s_r] = value,
            21 => v.scalar[s_i] = value,
            22 => {
                v.scalar[s_q] = value;
                v.q_busy = false;
            },
            27 => v.cmsar0 = value & 0xffff,
            else => {},
        }
    }
};
