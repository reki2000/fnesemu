//! A quadword that is written to a FIFO port in smaller parts.

const std = @import("std");
const State = @import("state.zig").State;

pub const Quad = struct {
    q: [2]u64 = .{ 0, 0 },

    /// Returns true when the write completed a quadword.
    pub fn write(x: *Quad, a: u32, size: u32, v: u64) bool {
        if (size == 4) {
            const words = std.mem.asBytes(&x.q);
            const w = (a >> 2) & 3;
            std.mem.writeInt(u32, words[w * 4 ..][0..4], @truncate(v), .little);
            return w == 3;
        }
        if (size == 8) {
            x.q[(a >> 3) & 1] = v;
            return a & 8 != 0;
        }
        return false;
    }

    pub fn state(x: *Quad, s: *State) void {
        s.array(&x.q);
    }
};
