//! The number format of the EE and of the VUs: single precision with exponent 255 as an ordinary one, without denormals, and rounding toward zero.

const std = @import("std");
const bits = @import("bits.zig");
const Ee = @import("ee.zig").Ee;

const low = bits.low;
const sext = bits.sext32;

pub const condition = 0x800000;
pub const cause_o = 0x8000;
pub const cause_u = 0x4000;
const cause_d = 0x10000;
const cause_i = 0x20000;

/// The value of a register.
pub inline fn decode(v: u32) f64 {
    const exponent: u64 = (v >> 23) & 0xff;
    if (exponent == 0) return 0;
    return @bitCast((@as(u64, v & 0x80000000) << 32) | ((exponent + 896) << 52) | (@as(u64, v & 0x7fffff) << 29));
}

/// The register image of a value, and the cause bits of the rounding.
pub const Encoded = struct { bits: u32, cause: u32 = 0 };

pub inline fn encode(v: f64) Encoded {
    const raw: u64 = @bitCast(v);
    const sign: u32 = @intCast((raw >> 63) << 31);
    if (v == 0) return .{ .bits = sign };
    const exponent = @as(i32, @intCast((raw >> 52) & 0x7ff)) - 896;
    if (exponent <= 0) return .{ .bits = sign, .cause = cause_u };
    if (exponent >= 256) return .{ .bits = sign | 0x7fffffff, .cause = cause_o };
    return .{ .bits = sign | (@as(u32, @intCast(exponent)) << 23) | @as(u32, @intCast((raw >> 29) & 0x7fffff)) };
}

/// The integer of a value, saturated.
pub fn saturate(v: f64) u32 {
    if (v >= 2147483648.0) return 0x7fffffff;
    if (v <= -2147483648.0) return 0x80000000;
    return low(u32, @as(i32, @intFromFloat(v)));
}

fn raise(e: *Ee, cause: u32) void {
    if (cause == 0) return;
    // the sticky flags follow the cause bits at a distance of 11
    e.fctl[1] |= cause | ((cause >> 11) & 0x78);
}

fn result(e: *Ee, v: f64) u32 {
    const r = encode(v);
    raise(e, r.cause);
    return r.bits;
}

fn divide(e: *Ee, x: f64, y: f64, sign: u32) u32 {
    if (y == 0) {
        raise(e, if (x == 0) cause_i else cause_d);
        return sign | 0x7fffffff;
    }
    return result(e, x / y);
}

fn compare(e: *Ee, c: bool) void {
    e.fctl[1] = if (c) e.fctl[1] | condition else e.fctl[1] & ~@as(u32, condition);
}

const Instruction = packed struct(u32) { funct: u6, fd: u5, fs: u5, ft: u5, format: u5, op: u6 };

/// Runs a COP1 instruction other than BC1.
pub fn execute(e: *Ee, word: u32) bool {
    const i: Instruction = @bitCast(word);
    switch (i.format) {
        0 => e.setReg(i.ft, sext(e.fpr[i.fs])),
        2 => e.setReg(i.ft, sext(switch (i.fs) {
            31 => e.fctl[1],
            0 => 0x2e00,
            else => 0,
        })),
        4 => e.fpr[i.fs] = low(u32, e.reg(i.ft)),
        6 => if (i.fs == 31) {
            e.fctl[1] = low(u32, e.reg(i.ft)) & 0x0183ffff;
        },
        16 => return single(e, i),
        20 => {
            if (i.funct != 0x20) return false;
            e.fpr[i.fd] = result(e, @floatFromInt(low(i32, e.fpr[i.fs])));
        },
        else => return false,
    }
    return true;
}

fn single(e: *Ee, i: Instruction) bool {
    const s = e.fpr[i.fs];
    const t = e.fpr[i.ft];
    const a = decode(s);
    const b = decode(t);
    const acc = decode(e.fctl[0]);
    const fd = &e.fpr[i.fd];
    const op = i.funct;
    // the arithmetic clears the cause bits
    if (op < 0x20 and op != 6) e.fctl[1] &= ~@as(u32, cause_i | cause_d | cause_o | cause_u);
    switch (op) {
        0x00 => fd.* = result(e, a + b),
        0x01 => fd.* = result(e, a - b),
        0x02 => fd.* = result(e, a * b),
        0x03 => fd.* = divide(e, a, b, (s ^ t) & 0x80000000),
        0x04 => {
            if (b < 0) raise(e, cause_i);
            fd.* = result(e, @sqrt(@abs(b)));
        },
        0x05 => fd.* = s & 0x7fffffff,
        0x06 => fd.* = s,
        0x07 => fd.* = s ^ 0x80000000,
        0x16 => {
            if (b < 0) raise(e, cause_i);
            fd.* = divide(e, a, @sqrt(@abs(b)), s & 0x80000000);
        },
        0x18 => e.fctl[0] = result(e, a + b),
        0x19 => e.fctl[0] = result(e, a - b),
        0x1a => e.fctl[0] = result(e, a * b),
        0x1c => fd.* = result(e, acc + a * b),
        0x1d => fd.* = result(e, acc - a * b),
        0x1e => e.fctl[0] = result(e, acc + a * b),
        0x1f => e.fctl[0] = result(e, acc - a * b),
        0x24 => fd.* = saturate(@trunc(a)),
        0x28 => fd.* = if (a >= b) s else t,
        0x29 => fd.* = if (a <= b) s else t,
        0x30 => compare(e, false),
        0x32 => compare(e, a == b),
        0x34 => compare(e, a < b),
        0x36 => compare(e, a <= b),
        else => return false,
    }
    return true;
}
