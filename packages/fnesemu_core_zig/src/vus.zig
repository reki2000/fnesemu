//! How the machine runs the VUs: the micro programs, their XGKICKs, and the COP2 instructions of the EE.

const std = @import("std");
const bits = @import("bits.zig");
const gif = @import("gif.zig");
const Machine = @import("machine.zig").Machine;

const low = bits.low;

/// a start at the present PC
pub const vu_continue = 0xffffffff;

/// Starts the micro program at pair `address` and runs it to its end.
pub fn start(m: *Machine, n: usize, address: u32, top: u32, itop: u32) void {
    const vu = &m.vu[n];
    vu.top = top;
    vu.itop = itop;
    const pairs: u32 = @intCast(vu.code.len / 2);
    vu.pc = (if (address == vu_continue) vu.pc else address) & (pairs - 1);
    vu.running = true;
    vu.pending = null;
    vu.ending = false;
    vu.micro = true;
    var steps: u32 = 0;
    while (vu.running and steps < 1048576) : (steps += 1) {
        if (vu.step()) |quad| kick(m, n, quad);
    }
    vu.running = false;
    const last = vu.kick;
    vu.kick = null;
    if (last) |quad| kick(m, n, quad);
    vu.settle();
}

/// Sends the packet at a quadword of the data memory of VU1 to the GIF.
fn kick(m: *Machine, n: usize, quad: u32) void {
    if (n != 1) return;
    m.gif.pathReset(0);
    gif.kick(m, m.vu[1].data, quad);
}

/// Starts VU1 at a pair, with the TOP and ITOP of VIF1.
pub fn startSecond(m: *Machine, address: u32) void {
    m.delivery.work();
    start(m, 1, address, m.vif[1].top, m.vif[1].itop);
}

/// Runs the instruction word of a COP2 macro instruction on VU0.
pub fn macro(m: *Machine, word: u32) void {
    switch (word & 63) {
        // VCALLMS
        0x38 => start(m, 0, (word >> 6) & 0x7fff, m.vif[0].top, m.vif[0].itop),
        // VCALLMSR
        0x39 => start(m, 0, m.vu[0].cmsar0, m.vif[0].top, m.vif[0].itop),
        else => m.vu[0].macro(word),
    }
}

/// CTC2: the writes of FBRST and CMSAR1 act on the other VU.
pub fn writeControl(m: *Machine, n: usize, r: u5, v: u32) void {
    switch (r) {
        28 => if (v & 2 != 0) m.vu[n].reset(),
        31 => startSecond(m, v & 0xffff),
        else => m.vu[n].writeControl(r, v),
    }
}
