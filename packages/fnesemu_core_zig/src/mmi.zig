//! The packed instructions of the EE. HI and LO are 128 bits wide, with HI1 and LO1 as their upper halves. What they leave in the words that the manual does not specify is described in mmi.dart.

const std = @import("std");
const bits = @import("bits.zig");
const ee_ = @import("ee.zig");
const Ee = ee_.Ee;
const Instruction = ee_.Instruction;
const Machine = @import("machine.zig").Machine;

const low = bits.low;
const sext = bits.sext32;

const hi_ = 0;
const lo_ = 1;
const hi1_ = 2;
const lo1_ = 3;

/// A 128-bit register as lanes of `T`.
fn Lanes(comptime T: type) type {
    return @Vector(16 / @sizeOf(T), T);
}

fn lanes(e: *const Ee, comptime T: type, n: u5) Lanes(T) {
    return @bitCast(e.gpr[n]);
}

fn set(e: *Ee, n: u5, v: anytype) void {
    const q: [2]i64 = @bitCast(v);
    e.set128(n, q[0], q[1]);
}

const Op = enum { add, sub, add_saturate, sub_saturate, greater, equal, max, min };

/// Lane i of rd is an operation on the lanes i of rs and rt.
fn map(e: *Ee, comptime T: type, comptime op: Op, i: Instruction) void {
    const a = lanes(e, T, i.rs);
    const b = lanes(e, T, i.rt);
    const zero: Lanes(T) = @splat(0);
    const ones: Lanes(T) = @splat(~@as(T, 0));
    set(e, i.rd, switch (op) {
        .add => a +% b,
        .sub => a -% b,
        .add_saturate => a +| b,
        .sub_saturate => a -| b,
        .greater => @select(T, a > b, ones, zero),
        .equal => @select(T, a == b, ones, zero),
        .max => @max(a, b),
        .min => @min(a, b),
    });
}

const Shift = enum { left, right };

/// Shifts the lanes of rt; the sign follows the right shift of a signed `T`.
fn shift(e: *Ee, comptime T: type, comptime kind: Shift, i: Instruction) void {
    const b = lanes(e, T, i.rt);
    const n: @Vector(16 / @sizeOf(T), std.math.Log2Int(T)) = @splat(low(std.math.Log2Int(T), @as(u32, i.sa)));
    set(e, i.rd, if (kind == .left) b << n else b >> n);
}

fn abs(e: *Ee, comptime T: type, i: Instruction) void {
    const b = lanes(e, T, i.rt);
    // the most negative value saturates
    const zero: Lanes(T) = @splat(0);
    set(e, i.rd, @max(b, zero -| b));
}

/// Lane 2i of rd is lane base + i of rt, and lane 2i + 1 that of rs.
fn interleave(e: *Ee, comptime T: type, comptime upper: bool, i: Instruction) void {
    const half = 8 / @sizeOf(T);
    const a: [2 * half]T = lanes(e, T, i.rs);
    const b: [2 * half]T = lanes(e, T, i.rt);
    const base = if (upper) half else 0;
    var r: [2 * half]T = undefined;
    for (0..half) |k| {
        r[2 * k] = b[base + k];
        r[2 * k + 1] = a[base + k];
    }
    set(e, i.rd, r);
}

/// The even lanes of rt, then those of rs.
fn pack(e: *Ee, comptime T: type, i: Instruction) void {
    const half = 8 / @sizeOf(T);
    const a: [2 * half]T = lanes(e, T, i.rs);
    const b: [2 * half]T = lanes(e, T, i.rt);
    var r: [2 * half]T = undefined;
    for (0..half) |k| {
        r[k] = b[2 * k];
        r[half + k] = a[2 * k];
    }
    set(e, i.rd, r);
}

/// The lanes of rt in an order of 4 bits per lane, lane 0 lowest.
fn reorder(e: *Ee, comptime T: type, comptime order: u32, i: Instruction) void {
    const n = 16 / @sizeOf(T);
    const mask = comptime blk: {
        var lanes_: [n]i32 = undefined;
        for (&lanes_, 0..) |*m, k| m.* = (order >> (4 * k)) & 15;
        break :blk lanes_;
    };
    set(e, i.rd, @shuffle(T, lanes(e, T, i.rt), undefined, @as(@Vector(n, i32), mask)));
}

/// The bits after the sign bit that equal it.
fn leadingSigns(v: i32) i64 {
    return @as(i64, @clz(v ^ (v >> 31))) - 1;
}

/// HI and LO, or HI1 and LO1, as one 64-bit accumulator.
fn accumulator(e: *const Ee, at: usize) i64 {
    return (e.mul[at] << 32) | low(u32, e.mul[at + 1]);
}

fn withLow(v: i64, l: i64) i64 {
    return (v & ~@as(i64, 0xffffffff)) | low(u32, l);
}

fn pair(high: i64, l: i64) i64 {
    return withLow(high << 32, l);
}

fn clamp32(v: i64) i64 {
    return std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32));
}

/// The halfwords 0 and 2 of LO and of HI, or their saturated words.
fn halves(lo: i64, hi: i64, saturated: bool) i64 {
    var r: i64 = 0;
    for (0..4) |k| {
        const source = if (k < 2) lo else hi;
        var v = sext(source >> @intCast((k & 1) * 32));
        if (saturated) v = std.math.clamp(v, std.math.minInt(i16), std.math.maxInt(i16));
        r |= (v & 0xffff) << @intCast(16 * k);
    }
    return r;
}

fn pmfhl(e: *Ee, i: Instruction) bool {
    const hi = e.mul[hi_];
    const lo = e.mul[lo_];
    const hi1 = e.mul[hi1_];
    const lo1 = e.mul[lo1_];
    switch (i.sa) {
        0 => e.set128(i.rd, pair(hi, lo), pair(hi1, lo1)),
        1 => e.set128(i.rd, pair(hi >> 32, lo >> 32), pair(hi1 >> 32, lo1 >> 32)),
        2 => e.set128(i.rd, clamp32(accumulator(e, 0)), clamp32(accumulator(e, 2))),
        3 => e.set128(i.rd, halves(lo, hi, false), halves(lo1, hi1, false)),
        4 => e.set128(i.rd, halves(lo, hi, true), halves(lo1, hi1, true)),
        else => return false,
    }
    return true;
}

/// Sets words 0 and 2 of LO and HI and keeps the others.
fn setEven(e: *Ee, v: [4]i64) void {
    e.mul[lo_] = withLow(e.mul[lo_], v[0]);
    e.mul[hi_] = withLow(e.mul[hi_], v[1]);
    e.mul[lo1_] = withLow(e.mul[lo1_], v[2]);
    e.mul[hi1_] = withLow(e.mul[hi1_], v[3]);
}

/// The products of the signed halfwords.
fn halfProducts(e: *const Ee, i: Instruction) [8]i64 {
    const a: @Vector(8, i64) = lanes(e, i16, i.rs);
    const b: @Vector(8, i64) = lanes(e, i16, i.rt);
    return a * b;
}

/// PMULTH (sign 0), PMADDH (1) and PMSUBH (-1).
fn halfMultiply(e: *Ee, comptime sign: i64, i: Instruction) void {
    const p = halfProducts(e, i);
    const old = [4]i64{ e.mul[lo_], e.mul[hi_], e.mul[lo1_], e.mul[hi1_] };
    var r: [8]i64 = undefined;
    for (&r, 0..) |*v, k| {
        const o = old[k >> 1] >> @intCast((k & 1) * 32);
        v.* = if (sign == 0) p[k] else o +% sign * p[k];
    }
    e.mul[lo_] = pair(r[1], r[0]);
    e.mul[hi_] = pair(r[3], r[2]);
    e.mul[lo1_] = pair(r[5], r[4]);
    e.mul[hi1_] = pair(r[7], r[6]);
    e.set128(i.rd, pair(r[2], r[0]), pair(r[6], r[4]));
}

/// PHMADH (sign 1) and PHMSBH (-1).
fn halfPairs(e: *Ee, comptime sign: i64, i: Instruction) void {
    const p = halfProducts(e, i);
    var r: [4]i64 = undefined;
    for (&r, 0..) |*v, k| v.* = p[2 * k + 1] + sign * p[2 * k];
    setEven(e, r);
    e.set128(i.rd, pair(r[1], r[0]), pair(r[3], r[2]));
}

fn dividePacked(e: *Ee, i: Instruction) void {
    const a = lanes(e, i32, i.rs);
    const d: i32 = lanes(e, i16, i.rt)[0];
    const q0 = ee_.divide(a[0], d);
    const q1 = ee_.divide(a[1], d);
    const q2 = ee_.divide(a[2], d);
    const q3 = ee_.divide(a[3], d);
    e.mul[lo_] = pair(q1.quotient, q0.quotient);
    e.mul[hi_] = pair(q1.remainder, q0.remainder);
    e.mul[lo1_] = pair(q3.quotient, q2.quotient);
    e.mul[hi1_] = pair(q3.remainder, q2.remainder);
}

/// The product of the low word of one half of rs and rt.
fn product(e: *const Ee, i: Instruction, half: usize, comptime signed: bool) i64 {
    const a = e.gpr[i.rs][half];
    const b = e.gpr[i.rt][half];
    if (signed) return @as(i64, low(i32, a)) * low(i32, b);
    return @bitCast(@as(u64, low(u32, a)) * low(u32, b));
}

fn setProducts(e: *Ee, rd: u5, p0: i64, p1: i64) void {
    e.mul[lo_] = sext(p0);
    e.mul[hi_] = sext(p0 >> 32);
    e.mul[lo1_] = sext(p1);
    e.mul[hi1_] = sext(p1 >> 32);
    e.set128(rd, p0, p1);
}

fn pmult(e: *Ee, i: Instruction, comptime signed: bool) void {
    setProducts(e, i.rd, product(e, i, 0, signed), product(e, i, 1, signed));
}

fn pmadd(e: *Ee, i: Instruction, comptime signed: bool, comptime sign: i64) void {
    setProducts(e, i.rd, accumulator(e, 0) +% sign * product(e, i, 0, signed), accumulator(e, 2) +% sign * product(e, i, 1, signed));
}

fn madd(e: *Ee, i: Instruction, comptime signed: bool, at: usize) void {
    const half: usize = 0;
    const p = if (signed) product(e, i, half, true) else product(e, i, half, false);
    e.mult(at, i.rd, accumulator(e, at) +% p);
}

/// Converts between RGBA8888 and the 16-bit colors of the low halves.
fn widenColors(e: *Ee, i: Instruction) void {
    var v = lanes(e, u32, i.rt);
    for (0..4) |k| v[k] = bits.rgba5551(v[k], @truncate((v[k] >> 8) & 0x80));
    set(e, i.rd, v);
}

/// An RGBA8888 color with the top 5 bits of red, green and blue and the top bit of alpha.
fn narrowColors(e: *Ee, i: Instruction) void {
    var v = lanes(e, u32, i.rt);
    for (0..4) |k| {
        const c = v[k];
        v[k] = ((c >> 16) & 0x8000) | ((c >> 9) & 0x7c00) | ((c >> 6) & 0x3e0) | ((c >> 3) & 0x1f);
    }
    set(e, i.rd, v);
}

/// PADSBH: subtracts the low lanes and adds the high ones.
fn addSubtract(e: *Ee, i: Instruction) void {
    const a = lanes(e, u16, i.rs);
    const b = lanes(e, u16, i.rt);
    const low_half: @Vector(8, bool) = .{ true, true, true, true, false, false, false, false };
    set(e, i.rd, @select(u16, low_half, a -% b, a +% b));
}

/// QFSRV: the 16 bytes from byte SA of rs:rt.
fn funnelShift(e: *Ee, i: Instruction) void {
    var v: [32]u8 = undefined;
    v[0..16].* = @bitCast(e.gpr[i.rt]);
    v[16..].* = @bitCast(e.gpr[i.rs]);
    const n = e.sa[0] & 15;
    set(e, i.rd, v[n..][0..16].*);
}

pub fn execute(m: *Machine, i: Instruction) bool {
    const e = &m.ee;
    switch (i.funct) {
        0x00 => madd(e, i, true, 0),
        0x01 => madd(e, i, false, 0),
        0x04 => {
            const v = e.reg(i.rs);
            e.setReg(i.rd, (leadingSigns(low(i32, v >> 32)) << 32) | leadingSigns(low(i32, v)));
        },
        0x08 => return mmi0(e, i),
        0x09 => return mmi2(e, i),
        0x10 => e.setReg(i.rd, e.mul[hi1_]),
        0x11 => e.mul[hi1_] = e.reg(i.rs),
        0x12 => e.setReg(i.rd, e.mul[lo1_]),
        0x13 => e.mul[lo1_] = e.reg(i.rs),
        0x18 => e.mult(2, i.rd, product(e, i, 0, true)),
        0x19 => e.mult(2, i.rd, product(e, i, 0, false)),
        0x1a => e.div(2, low(i32, e.reg(i.rs)), low(i32, e.reg(i.rt))),
        0x1b => e.divu(2, low(u32, e.reg(i.rs)), low(u32, e.reg(i.rt))),
        0x20 => madd(e, i, true, 2),
        0x21 => madd(e, i, false, 2),
        0x28 => return mmi1(e, i),
        0x29 => return mmi3(e, i),
        0x30 => return pmfhl(e, i),
        0x31 => {
            if (i.sa != 0) return false;
            const a = lanes(e, i32, i.rs);
            setEven(e, .{ a[0], a[1], a[2], a[3] });
        },
        0x34 => shift(e, u16, .left, i),
        0x36 => shift(e, u16, .right, i),
        0x37 => shift(e, i16, .right, i),
        0x3c => shift(e, u32, .left, i),
        0x3e => shift(e, u32, .right, i),
        0x3f => shift(e, i32, .right, i),
        else => return false,
    }
    return true;
}

fn mmi0(e: *Ee, i: Instruction) bool {
    switch (i.sa) {
        0x00 => map(e, u32, .add, i),
        0x01 => map(e, u32, .sub, i),
        0x02 => map(e, i32, .greater, i),
        0x03 => map(e, i32, .max, i),
        0x04 => map(e, u16, .add, i),
        0x05 => map(e, u16, .sub, i),
        0x06 => map(e, i16, .greater, i),
        0x07 => map(e, i16, .max, i),
        0x08 => map(e, u8, .add, i),
        0x09 => map(e, u8, .sub, i),
        0x0a => map(e, i8, .greater, i),
        0x10 => map(e, i32, .add_saturate, i),
        0x11 => map(e, i32, .sub_saturate, i),
        0x12 => interleave(e, u32, false, i),
        0x13 => pack(e, u32, i),
        0x14 => map(e, i16, .add_saturate, i),
        0x15 => map(e, i16, .sub_saturate, i),
        0x16 => interleave(e, u16, false, i),
        0x17 => pack(e, u16, i),
        0x18 => map(e, i8, .add_saturate, i),
        0x19 => map(e, i8, .sub_saturate, i),
        0x1a => interleave(e, u8, false, i),
        0x1b => pack(e, u8, i),
        0x1e => widenColors(e, i),
        0x1f => narrowColors(e, i),
        else => return false,
    }
    return true;
}

fn mmi1(e: *Ee, i: Instruction) bool {
    switch (i.sa) {
        0x01 => abs(e, i32, i),
        0x02 => map(e, u32, .equal, i),
        0x03 => map(e, i32, .min, i),
        0x04 => addSubtract(e, i),
        0x05 => abs(e, i16, i),
        0x06 => map(e, u16, .equal, i),
        0x07 => map(e, i16, .min, i),
        0x0a => map(e, u8, .equal, i),
        0x10 => map(e, u32, .add_saturate, i),
        0x11 => map(e, u32, .sub_saturate, i),
        0x12 => interleave(e, u32, true, i),
        0x14 => map(e, u16, .add_saturate, i),
        0x15 => map(e, u16, .sub_saturate, i),
        0x16 => interleave(e, u16, true, i),
        0x18 => map(e, u8, .add_saturate, i),
        0x19 => map(e, u8, .sub_saturate, i),
        0x1a => interleave(e, u8, true, i),
        0x1b => funnelShift(e, i),
        else => return false,
    }
    return true;
}

/// PINTH: interleaves the low lanes of rt with the high ones of rs.
fn interleaveHalves(e: *Ee, i: Instruction) void {
    const a: [8]u16 = lanes(e, u16, i.rs);
    const b: [8]u16 = lanes(e, u16, i.rt);
    var r: [8]u16 = undefined;
    for (0..4) |k| {
        r[2 * k] = b[k];
        r[2 * k + 1] = a[4 + k];
    }
    set(e, i.rd, r);
}

/// PINTEH: interleaves the even lanes.
fn interleaveEven(e: *Ee, i: Instruction) void {
    const a: [8]u16 = lanes(e, u16, i.rs);
    const b: [8]u16 = lanes(e, u16, i.rt);
    var r: [8]u16 = undefined;
    for (0..4) |k| {
        r[2 * k] = b[2 * k];
        r[2 * k + 1] = a[2 * k];
    }
    set(e, i.rd, r);
}

/// The variable shifts of the low words of each half.
fn shiftWords(e: *Ee, i: Instruction, comptime kind: enum { left, right, arithmetic }) void {
    var r: [2]i64 = undefined;
    for (&r, e.gpr[i.rs], e.gpr[i.rt]) |*to, a, b| {
        const n = low(u5, a);
        to.* = switch (kind) {
            .left => sext(low(u32, b) << n),
            .right => sext(low(u32, b) >> n),
            .arithmetic => low(i32, b) >> n,
        };
    }
    e.set128(i.rd, r[0], r[1]);
}

fn mmi2(e: *Ee, i: Instruction) bool {
    const a = e.gpr[i.rs];
    const b = e.gpr[i.rt];
    switch (i.sa) {
        0x00 => pmadd(e, i, true, 1),
        0x02 => shiftWords(e, i, .left),
        0x03 => shiftWords(e, i, .right),
        0x04 => pmadd(e, i, true, -1),
        0x08 => e.set128(i.rd, e.mul[hi_], e.mul[hi1_]),
        0x09 => e.set128(i.rd, e.mul[lo_], e.mul[lo1_]),
        0x0a => interleaveHalves(e, i),
        0x0c => pmult(e, i, true),
        0x0d => {
            e.div(0, low(i32, a[0]), low(i32, b[0]));
            e.div(2, low(i32, a[1]), low(i32, b[1]));
        },
        0x0e => e.set128(i.rd, b[0], a[0]),
        0x10 => halfMultiply(e, 1, i),
        0x11 => halfPairs(e, 1, i),
        0x12 => e.set128(i.rd, a[0] & b[0], a[1] & b[1]),
        0x13 => e.set128(i.rd, a[0] ^ b[0], a[1] ^ b[1]),
        0x14 => halfMultiply(e, -1, i),
        0x15 => halfPairs(e, -1, i),
        0x1a => reorder(e, u16, 0x74563012, i),
        0x1b => reorder(e, u16, 0x45670123, i),
        0x1c => halfMultiply(e, 0, i),
        0x1d => dividePacked(e, i),
        0x1e => reorder(e, u32, 0x3012, i),
        0x1f => reorder(e, u32, 0x3021, i),
        else => return false,
    }
    return true;
}

fn mmi3(e: *Ee, i: Instruction) bool {
    const a = e.gpr[i.rs];
    const b = e.gpr[i.rt];
    switch (i.sa) {
        0x00 => pmadd(e, i, false, 1),
        0x03 => shiftWords(e, i, .arithmetic),
        0x08 => {
            e.mul[hi_] = a[0];
            e.mul[hi1_] = a[1];
        },
        0x09 => {
            e.mul[lo_] = a[0];
            e.mul[lo1_] = a[1];
        },
        0x0a => interleaveEven(e, i),
        0x0c => pmult(e, i, false),
        0x0d => {
            e.divu(0, low(u32, a[0]), low(u32, b[0]));
            e.divu(2, low(u32, a[1]), low(u32, b[1]));
        },
        0x0e => e.set128(i.rd, a[1], b[1]),
        0x12 => e.set128(i.rd, a[0] | b[0], a[1] | b[1]),
        0x13 => e.set128(i.rd, ~(a[0] | b[0]), ~(a[1] | b[1])),
        0x1a => reorder(e, u16, 0x75643120, i),
        0x1b => reorder(e, u16, 0x44440000, i),
        0x1e => reorder(e, u32, 0x3120, i),
        else => return false,
    }
    return true;
}
