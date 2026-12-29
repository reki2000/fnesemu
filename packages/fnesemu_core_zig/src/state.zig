//! The saved states. The bytes are those of the StateWriter of the host, so that a state of either core loads into the other.

const std = @import("std");
const bits = @import("bits.zig");

/// Writes a state, or reads one when `loading` is set, so that one function holds the layout of a part for both directions.
pub const State = struct {
    buf: []u8,
    at: usize = 0,
    loading: bool,
    /// the state is of version 4
    old: bool = false,
    failed: bool = false,

    pub fn bytes(s: *State, p: []u8) void {
        if (s.failed) return;
        if (p.len > s.buf.len - s.at) {
            s.failed = true;
            return;
        }
        const part = s.buf[s.at..][0..p.len];
        if (s.loading) @memcpy(p, part) else @memcpy(part, p);
        s.at += p.len;
    }

    fn raw(s: *State, comptime T: type, v: T) T {
        var x = v;
        s.bytes(std.mem.asBytes(&x));
        return x;
    }

    /// The number of values or bytes that follow; a loaded one must agree.
    pub fn count(s: *State, n: usize) void {
        const v: i32 = @intCast(n);
        if (s.raw(i32, v) != v) s.failed = true;
    }

    /// The number of values or bytes that follow, of at most `most`.
    pub fn length(s: *State, n: usize, most: usize) usize {
        const v: u32 = @bitCast(s.raw(i32, @intCast(n)));
        if (v > most) {
            s.failed = true;
            return 0;
        }
        return v;
    }

    pub fn long(s: *State, v: i64) i64 {
        return s.raw(i64, v);
    }

    /// An integer or a boolean behind `p`, which takes 64 bits.
    pub fn int(s: *State, p: anytype) void {
        const T = @TypeOf(p.*);
        if (T == bool) {
            p.* = s.long(@intFromBool(p.*)) != 0;
        } else if (@typeInfo(T).int.bits == 64) {
            p.* = @bitCast(s.long(@bitCast(p.*)));
        } else {
            const v = s.long(p.*);
            p.* = bits.low(T, v);
        }
    }

    pub fn ints(s: *State, list: anytype) void {
        inline for (list) |p| s.int(p);
    }

    /// A boolean, which takes 32 bits.
    pub fn flag(s: *State, v: *bool) void {
        v.* = s.raw(i32, @intFromBool(v.*)) != 0;
    }

    /// The elements of an array or a slice of numbers in their memory layout, after their size.
    pub fn array(s: *State, items: anytype) void {
        const view = std.mem.sliceAsBytes(items);
        s.count(view.len);
        s.bytes(view);
    }

    /// An f32 that the state keeps as an f64.
    pub fn float(s: *State, v32: *u32) void {
        const d: f64 = @as(f32, @bitCast(v32.*));
        const v = s.raw(f64, d);
        if (s.loading) v32.* = @bitCast(@as(f32, @floatCast(v)));
    }

    /// The tag of a part.
    pub fn section(s: *State, name: []const u8) void {
        s.count(name.len);
        for (name) |want| {
            if (s.raw(u8, want) != want) s.failed = true;
        }
    }
};

/// Numbers by address in the order of their first write, for the registers that only keep what was written.
pub const Kept = struct {
    n: u32 = 0,
    key: [1024]u32 = undefined,
    val: [1024]u64 = undefined,

    fn find(k: *const Kept, key: u32) ?usize {
        return std.mem.indexOfScalar(u32, k.key[0..k.n], key);
    }

    pub fn get(k: *const Kept, key: u32) u64 {
        return if (k.find(key)) |i| k.val[i] else 0;
    }

    pub fn put(k: *Kept, key: u32, v: u64) void {
        if (k.find(key)) |i| {
            k.val[i] = v;
        } else if (k.n < k.key.len) {
            k.key[k.n] = key;
            k.val[k.n] = v;
            k.n += 1;
        }
    }

    pub fn state(k: *Kept, s: *State) void {
        k.n = @intCast(s.length(k.n * 2, k.key.len * 2) / 2);
        for (k.key[0..k.n], k.val[0..k.n]) |*key, *val| s.ints(.{ key, val });
    }
};
