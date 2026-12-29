//! The CDVD controller. N commands complete asynchronously through I_STAT and the CDVD interrupt; S commands return data through a FIFO. See cdvd.dart for the sources of the timing.

const std = @import("std");
const bits = @import("bits.zig");
const disc = @import("disc.zig");
const iopio = @import("iopio.zig");
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;

const iop_clock: i64 = 36864000;

const spin_up: i64 = 12275712;
const fast_seek: i64 = 1105920;
const full_seek: i64 = 3686400;
const stop_time: i64 = 6119424;

pub const Cdvd = struct {
    istat: u32 = 0,
    key: [15]u8 = @splat(0),
    key_valid: u32 = 0,
    n_params: [256]u32 = @splat(0),
    n_count: u32 = 0,
    s_params: [256]u32 = @splat(0),
    s_count: u32 = 0,
    results: [64]u32 = @splat(0),
    r_at: u32 = 0,
    r_count: u32 = 0,
    last_command: u32 = 0,
    /// seconds from the clock of the host
    rtc: i64 = 0,
    /// the sector under the head
    pos: u32 = 0,
    spinning: bool = false,
    drive: u32 = 0,
    sticky: u32 = 0,
    err: u32 = 0,
    busy: i64 = 0,
    reading: bool = false,
    lba: u32 = 0,
    left: u32 = 0,
    block: u32 = 0,
    wait: i64 = 0,
    data: [2400]u8 = @splat(0),
    data_pos: u32 = 0,
    data_len: u32 = 0,
    raw: [2400]u8 = @splat(0),
    first: [2400]u8 = @splat(0),

    // the disc, set by the host
    ready: bool = false,
    disc: disc.Info = .{},
    sectors: u32 = 0,
    /// the clock of the host in seconds from 2000, JST
    host_clock: i64 = 0,

    pub fn state(c: *Cdvd, s: *State) void {
        s.section("cdvd");
        s.count(14);
        s.ints(.{ &c.istat, &c.key_valid, &c.last_command, &c.rtc, &c.drive, &c.sticky, &c.err, &c.busy, &c.lba, &c.left, &c.block, &c.wait, &c.data_pos, &c.pos });
        s.flag(&c.reading);
        s.flag(&c.spinning);
        s.array(&c.key);
        c.n_count = @intCast(s.length(c.n_count, c.n_params.len));
        for (c.n_params[0..c.n_count]) |*v| s.int(v);
        c.s_count = @intCast(s.length(c.s_count, c.s_params.len));
        for (c.s_params[0..c.s_count]) |*v| s.int(v);
        const n: u32 = @intCast(s.length(c.r_count - c.r_at, c.results.len));
        if (s.loading) {
            c.r_at = 0;
            c.r_count = n;
        }
        for (c.results[c.r_at..][0..n]) |*v| s.int(v);
        c.data_len = @intCast(s.length(c.data_len, c.data.len));
        s.bytes(c.data[0..c.data_len]);
    }

    pub fn active(c: *const Cdvd) bool {
        return c.busy > 0 or c.reading;
    }

    fn driveStatus(c: *const Cdvd) u32 {
        if (!c.ready) return c.drive;
        if (!c.spinning) return 0;
        if (c.busy > 0) return 0x12;
        return if (c.reading) 0x06 else 0x0a;
    }

    /// the IOP clocks to read one block
    fn blockCycles(c: *const Cdvd, size: u32) i64 {
        const rate: i64 = if (c.disc.dvd) 5529600 else 3686400;
        return @divTrunc(iop_clock * size, rate);
    }

    /// The IOP clocks to move the head, at least 1. A stopped drive spins up first, and a short way is read through.
    fn seek(c: *Cdvd, to: u32, size: u32) i64 {
        const delta: i64 = @intCast(@abs(@as(i64, to) - c.pos));
        c.pos = to;
        if (!c.spinning) {
            c.spinning = true;
            return spin_up;
        }
        const through = delta * c.blockCycles(size);
        if (through < fast_seek) return @max(through, 1);
        const near: i64 = if (c.disc.dvd) 14764 else 4371;
        return if (delta < near) fast_seek else full_seek;
    }

    /// The first four bytes of the N command parameters from `at`.
    fn param(c: *const Cdvd, at: u32) u32 {
        var v: u32 = 0;
        for (0..4) |i| {
            if (at + i < c.n_count) v |= c.n_params[at + i] << @intCast(i * 8);
        }
        return v;
    }

    /// Makes a disc key of the disc ID that the BIOS browser accepts: four 7-bit letters and a 17-bit number.
    fn readKey(c: *Cdvd) void {
        c.key = @splat(0);
        c.key_valid = 0;
        const id = c.disc.id orelse return;
        // the disc key has the letters from the last one on, packed across the bytes
        const a: u32 = id.letters[0];
        const b: u32 = id.letters[1];
        const x: u32 = id.letters[2];
        const d: u32 = id.letters[3];
        const n = id.number;
        const mix = [5]u32{
            ((d & 1) << 7) | ((n >> 10) & 0x7f),
            ((x & 3) << 6) | ((d >> 1) & 0x3f),
            ((b & 7) << 5) | ((x >> 2) & 0x1f),
            ((a & 15) << 4) | ((b >> 3) & 15),
            ((n & 31) << 3) | ((a >> 4) & 7),
        };
        for (c.key[0..5], mix) |*to, v| to.* = @intCast(v);
        c.key[14] = @intCast((n >> 5 & 31) << 3);
        c.key_valid = 7;
    }

    /// The boot logo of sectors 0 to 11 is stored XORed with `key` and rotated right by 3; the drive returns it plain.
    fn decrypt(c: *Cdvd, key: u8) void {
        const start: usize = switch (c.block) {
            2064 => 12,
            2048 => 0,
            else => return,
        };
        for (c.data[start..][0..2048]) |*v| v.* = std.math.rotl(u8, v.* ^ key, 3);
    }

    fn copy(c: *Cdvd, to: usize, from: usize, n: usize) void {
        @memcpy(c.data[to..][0..n], c.raw[from..][0..n]);
    }

    fn be32(c: *Cdvd, at: usize, v: u32) void {
        std.mem.writeInt(u32, c.data[at..][0..4], v, .big);
    }

    /// Makes the block of a read from the raw sector. A block of ReadDvd has the layer plus 0x20 and the physical sector number in front, where each layer starts at 0x30000.
    fn userBytes(c: *Cdvd, lba: u32) void {
        const mode2: usize = if (c.raw[15] == 2) 24 else 16;
        c.data_len = c.block;
        switch (c.block) {
            2064 => {
                @memset(c.data[0..2064], 0);
                const second = c.disc.layer0 > 0 and lba >= c.disc.layer0;
                const sector = (if (second) lba - c.disc.layer0 else lba) +% 0x30000;
                c.be32(0, @as(u32, if (second) 0x21000000 else 0x20000000) | sector);
                c.copy(12, mode2, 2048);
            },
            2352 => c.copy(0, 0, 2352),
            2328 => c.copy(0, 24, 2328),
            2340 => c.copy(0, 12, 2340),
            else => c.copy(0, mode2, c.block),
        }
    }

    /// The GetToc block: for a DVD the physical format information from byte 12, for a CD zeros.
    fn toc(c: *Cdvd) void {
        @memset(c.data[0..2064], 0);
        c.data_len = if (c.disc.dvd) 2064 else 1024;
        if (!c.disc.dvd) return;
        const sectors = c.sectors;
        const layer0 = if (c.disc.layer0 > 0 and c.disc.layer0 < sectors) c.disc.layer0 else sectors;
        const last = 0x30000 + (if (layer0 > 0) layer0 - 1 else 0);
        c.data[12] = 1;
        c.data[13] = 2;
        c.data[14] = if (layer0 < sectors) 0x21 else 0x01;
        c.be32(16, 0x30000);
        c.be32(20, last);
        c.be32(24, last);
    }

    fn result(c: *Cdvd, v: u32) void {
        c.results[c.r_count] = v;
        c.r_count += 1;
    }

    fn sParam(c: *const Cdvd, i: u32) i64 {
        return if (i < c.s_count) fromBcd(c.s_params[i]) else 0;
    }

    fn sCommand(c: *Cdvd, code: u32) void {
        c.last_command = code;
        const version = c.s_count > 0 and c.s_params[0] == 0;
        c.r_at = 0;
        c.r_count = 0;
        // the commands without another answer give a zero status byte
        if (code == 3 and version) {
            for ([_]u32{ 3, 6, 2 }) |v| c.result(v);
        }
        c.result(0);
        switch (code) {
            0x05 => c.sticky = c.driveStatus(),
            0x84, 0x85 => for (0..12) |_| c.result(0),
            0x41 => for (0..15) |_| c.result(0),
            0x08 => c.readClock(),
            0x09 => {
                const days = daysOf(2000 + c.sParam(7), c.sParam(6), c.sParam(5));
                const t = days * 86400 + c.sParam(3) * 3600 + c.sParam(2) * 60 + c.sParam(1);
                c.rtc = t - c.host_clock;
            },
            else => {},
        }
        c.s_count = 0;
    }

    fn readClock(c: *Cdvd) void {
        const t = c.host_clock + c.rtc;
        var days = @divTrunc(t, 86400);
        var rest = @rem(t, 86400);
        if (rest < 0) {
            rest += 86400;
            days -= 1;
        }
        var y: i64 = 2000 + @divTrunc(days, 366);
        while (daysOf(y + 1, 1, 1) <= days) y += 1;
        var month: i64 = 1;
        while (month < 12 and daysOf(y, month + 1, 1) <= days) month += 1;
        for ([_]i64{ @rem(rest, 60), @rem(@divTrunc(rest, 60), 60), @divTrunc(rest, 3600) }) |v| c.result(bcd(v));
        c.result(0);
        c.result(bcd(days - daysOf(y, month, 1) + 1));
        c.result(bcd(month));
        c.result(bcd(@rem(y, 100)));
    }
};

/// The days from 2000-01-01 to a date, where the month may be out of range.
fn daysOf(y: i64, m: i64, d: i64) i64 {
    const ym = y * 12 + (m - 1);
    const year = @divTrunc(ym, 12);
    const month = @rem(ym, 12) + 1;
    const y1 = if (month <= 2) year - 1 else year;
    const era = @divTrunc(y1, 400);
    const yoe = y1 - era * 400;
    const doy = @divTrunc(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + d - 1;
    return era * 146097 + yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy - 730425;
}

fn bcd(v: i64) u32 {
    return @truncate(@as(u64, @bitCast(@divTrunc(v, 10) * 16 + @rem(v, 10))));
}

fn fromBcd(v: u32) i64 {
    return (v >> 4) * 10 + (v & 15);
}

// ---- the registers and the drive, which need the machine ----

pub fn read(m: *Machine, a: u32) u32 {
    const c = &m.cdvd;
    switch (a) {
        0x1f402005 => return if (c.active()) 0xce else 0x4e,
        0x1f402006 => return c.err,
        0x1f402008 => return c.istat,
        0x1f40200a => return c.driveStatus(),
        0x1f40200b => {
            c.sticky |= c.driveStatus();
            return c.sticky;
        },
        0x1f40200f => return if (!c.ready) 0 else if (c.disc.dvd) 0x14 else 0x12,
        0x1f402017 => return if (c.r_at == c.r_count) 0x40 else 0,
        0x1f402018 => {
            if (c.r_at == c.r_count) return 0;
            c.r_at += 1;
            return c.results[c.r_at - 1];
        },
        0x1f402016 => return c.last_command,
        0x1f402038 => return c.key_valid,
        // three groups of five bytes
        0x1f402020...0x1f402037 => {
            const o = a - 0x1f402020;
            return if (o & 7 < 5) c.key[(o >> 3) * 5 + (o & 7)] else 0;
        },
        else => return 0,
    }
}

pub fn write(m: *Machine, a: u32, v: u32) void {
    const c = &m.cdvd;
    switch (a) {
        0x1f402005 => if (c.n_count < c.n_params.len) {
            c.n_params[c.n_count] = v;
            c.n_count += 1;
        },
        0x1f402004 => command(m, v),
        0x1f402007 => {
            c.reading = false;
            c.busy = 0;
        },
        0x1f402008 => c.istat &= ~v,
        0x1f402017 => if (c.s_count < c.s_params.len) {
            c.s_params[c.s_count] = v;
            c.s_count += 1;
        },
        0x1f402016 => c.sCommand(v),
        else => {},
    }
}

fn command(m: *Machine, code: u32) void {
    const c = &m.cdvd;
    const lba = c.param(0);
    const count = c.param(4);
    const selector = if (c.n_count > 10) c.n_params[10] else 0;
    c.n_count = 0;
    c.reading = false;
    c.err = 0;
    const whole: u32 = if (c.disc.dvd) 2064 else 2048;
    switch (code) {
        0x06, 0x07, 0x08 => {
            if (!c.ready) {
                c.err = 1;
                complete(m);
                return;
            }
            c.lba = lba;
            c.left = count;
            c.block = switch (code) {
                7 => 2352,
                8 => 2064,
                else => switch (selector) {
                    1 => 2328,
                    2 => 2340,
                    else => 2048,
                },
            };
            c.data_pos = 0;
            c.data_len = 0;
            c.busy = c.seek(lba, c.block);
            c.reading = true;
            c.wait = 0;
        },
        0x09 => {
            c.toc();
            c.data_pos = 0;
            c.busy = c.seek(0, 2064);
        },
        0x05 => {
            c.lba = lba;
            c.busy = c.seek(lba, whole);
        },
        0x02 => c.busy = c.seek(0, whole),
        0x03 => {
            c.pos = 0;
            c.spinning = false;
            c.busy = stop_time;
        },
        0x0c => {
            c.readKey();
            c.busy = fast_seek;
        },
        else => c.busy = 1000,
    }
}

fn complete(m: *Machine) void {
    m.cdvd.istat |= 2;
    iopio.raise(m, iopio.irq_cdvd);
}

/// Advances the drive by IOP clocks.
pub fn advance(m: *Machine, cycles: i64) void {
    const c = &m.cdvd;
    c.sticky |= c.driveStatus();
    if (c.busy > 0) {
        c.busy -= cycles;
        if (c.busy > 0) return;
        c.busy = 0;
        if (!c.reading) complete(m);
        return;
    }
    if (!c.reading or c.data_pos < c.data_len) return;
    if (c.left == 0) {
        c.reading = false;
        c.istat |= 1;
        complete(m);
        return;
    }
    c.wait += cycles;
    if (c.wait < c.blockCycles(c.block)) return;
    const lba = c.lba;
    // -1: the drive has not read it yet
    const n = m.host(lba, &c.raw);
    if (n < 0) return;
    var n0: i32 = 0;
    if (lba < 12) {
        n0 = m.host(0, &c.first);
        if (n0 < 0) return;
    }
    c.wait = 0;
    if (n < 2352) {
        c.reading = false;
        c.err = 1;
        complete(m);
        return;
    }
    c.userBytes(lba);
    if (n0 >= 2352) c.decrypt(c.first[if (c.first[15] == 2) 24 else 16]);
    c.data_pos = 0;
    c.lba +%= 1;
    c.pos = c.lba;
    c.left -= 1;
}
