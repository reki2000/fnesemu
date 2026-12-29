//! Small helpers on integers and on memories.

const std = @import("std");

/// Bit `n` of `v`.
pub inline fn on(v: u32, n: u5) bool {
    return (v >> n) & 1 != 0;
}

/// A value of type `T` at a byte offset, which needs no alignment.
pub inline fn load(comptime T: type, mem: anytype, at: usize) T {
    return std.mem.readInt(T, mem[at..][0..@sizeOf(T)], .little);
}

pub inline fn store(comptime T: type, mem: anytype, at: usize, v: T) void {
    std.mem.writeInt(T, mem[at..][0..@sizeOf(T)], v, .little);
}

/// The low bits of an integer of any size and sign as `T`.
pub inline fn low(comptime T: type, v: anytype) T {
    const from = @typeInfo(@TypeOf(v)).int;
    // a narrower signed value is sign-extended first
    const wide: std.meta.Int(from.signedness, @max(from.bits, @typeInfo(T).int.bits)) = v;
    const u: std.meta.Int(.unsigned, @max(from.bits, @typeInfo(T).int.bits)) = @bitCast(wide);
    const out: std.meta.Int(.unsigned, @typeInfo(T).int.bits) = @truncate(u);
    return @bitCast(out);
}

/// The value of the signed 32-bit integer of the low bits, as 64 bits.
pub inline fn sext32(v: anytype) i64 {
    return low(i32, v);
}

/// A 16-bit color with 5 bits for each of red, green and blue as RGBA8888.
pub fn rgba5551(v: u32, alpha: u8) u32 {
    const r = (v & 31) << 3;
    const g = ((v >> 5) & 31) << 3;
    const b = ((v >> 10) & 31) << 3;
    return (@as(u32, alpha) << 24) | (b << 16) | (g << 8) | r;
}
