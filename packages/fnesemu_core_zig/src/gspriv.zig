//! The privileged registers of the GS, the events that wait for the CPU, and the scanlines at which they arrive.
//!
//! The Silica core draws on its own thread and lets the EE run a number of scanlines ahead. SIGNAL and FINISH reach the CPU that many scanlines after the line in which they were sent. This core has one thread and does the drawing at once, but delivers the events at the same scanlines.

const std = @import("std");
const bits = @import("bits.zig");
const gs_ = @import("gs.zig");
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;
const dev = @import("dev.zig");
const display = @import("display.zig");

const p_pmode = 0;
pub const p_smode2 = 2;
const p_csr = 15;
pub const p_imr = 16;
const p_siglblid = 18;

const csr_signal = 1;
const csr_vsint = 8;

const held_register = 0;
const held_q = 1;
const held_quad = 2;
/// the scanline of an event that the CPU did not clear yet for sure
const no_line = 0xffffffff;

/// The scanlines that the EE may be ahead: while interrupts of the drawing come, while they are enabled but none came for long, and while they are masked. A program that draws the next part after each interrupt loses that time once for each part, so the first lead shrinks by what a frame has lost, down to `lead_least`.
const lead_interrupt = 64;
const lead_least = 16;
const lead_quiet = 131;
const lead_free = 262;
/// How long interrupts are expected after one came, and after a start: 10 seconds and 8 frames.
const expect_lines = 157200;
const start_lines = 2096;
const lead_room = 512;

/// The room for events that the EE did not take yet. Those of `lead_free` scanlines fit; later ones would replace them.
const event_room = 16384;

/// The end of the work before a scanline or a synchronization.
const Answer = struct {
    line: u32 = 0,
    sync: bool = false,
    /// the number of events up to here
    events: u32 = 0,
};

/// A write to SIGNAL, FINISH or LABEL.
const Event = struct { v: u64 = 0, r: u32 = 0 };

fn Queue(comptime T: type, comptime room: u32) type {
    return struct {
        items: [room]T = @splat(.{}),
        at: u32 = 0,
        count: u32 = 0,

        fn push(q: *@This(), v: T) void {
            q.items[(q.at + q.count) % room] = v;
            q.count += 1;
        }

        fn first(q: *const @This()) T {
            return q.items[q.at];
        }

        fn drop(q: *@This()) void {
            q.at = (q.at + 1) % room;
            q.count -= 1;
        }
    };
}

/// What both ends keep about the drawing. It stays when the machine is reset.
pub const Delivery = struct {
    /// no work since the last `sync`
    clean: bool = true,
    /// the scanlines that have ended, and those whose answers were taken
    line: u32 = 0,
    reached: u32 = 0,
    /// the scanline of the latest work
    work_line: u32 = 0,
    /// the last scanline whose flags the CPU has cleared before it saw them
    cleared: [2]u32 = .{ 0, 0 },
    /// the scanline up to which interrupts are expected
    expect_line: u32 = 0,
    /// the scanline at which the CPU saw the last event, and the scanlines that this frame has lost with events sent after the one before was seen
    seen_line: u32 = 0,
    lost: u32 = 0,
    /// the answers that were not taken, and those that the CPU does not see yet
    pending: Queue(Answer, 1024) = .{},
    early: Queue(Answer, lead_room) = .{},
    /// the events that the EE has taken
    event_at: u32 = 0,
    events: [event_room]Event = @splat(.{}),
    event_count: u32 = 0,

    pub fn event(d: *Delivery, r: u32, v: u64) void {
        d.events[d.event_count % event_room] = .{ .v = v, .r = r };
        d.event_count +%= 1;
    }

    /// Notes that work was done in the present scanline.
    pub fn work(d: *Delivery) void {
        d.clean = false;
        d.work_line = d.line;
    }

    fn working(d: *const Delivery) bool {
        return !d.clean and d.reached <= d.work_line;
    }

    fn answer(d: *Delivery, sync_: bool) void {
        d.pending.push(.{ .line = d.line, .sync = sync_, .events = d.event_count });
    }

    /// Takes the next answer. Returns whether it was that to a synchronization.
    fn take(d: *Delivery) bool {
        if (d.pending.count == 0) return true;
        const r = d.pending.first();
        d.pending.drop();
        d.reached = r.line;
        d.early.push(r);
        return r.sync;
    }
};

/// A write that waits for the CPU to clear SIGNAL.
const Held = struct { kind: u64, a: u64, b: u64 };

pub const Priv = struct {
    /// the registers in the order of their addresses
    reg: [19]u64 = @splat(0),
    field: u32 = 0,
    interrupts: u32 = 0,
    /// The events that wait for the CPU to clear SIGNAL, by the kind, the register with its scanline, and the data. A state may also hold writes of the drawing, which `applyHeld` takes out.
    held: std.ArrayListUnmanaged(Held) = .{},
    held_at: usize = 0,

    /// The events in the layout of the Silica core: the number of words plus one, the Q of the drawing, and three words for each event without the scanline of its register.
    pub fn state(p: *Priv, s: *State, q: u32) void {
        const words = s.length((p.held.items.len - p.held_at) * 3 + 1, 0x4000000);
        _ = s.long(q);
        if (s.loading) {
            p.held.resize(std.heap.c_allocator, (words -| 1) / 3) catch @panic("out of memory");
            p.held_at = 0;
        }
        for (p.held.items[p.held_at..]) |*h| {
            s.int(&h.kind);
            var a = h.a & 0xff;
            if (s.loading) a = h.a;
            s.int(&a);
            if (s.loading) h.a = a;
            s.int(&h.b);
        }
    }
};

fn privIndex(a: u32) ?u32 {
    const r = a & 0x1fff;
    if (r & 15 != 0) return null;
    if (r <= 0xe0) return r >> 4;
    return switch (r) {
        0x1000 => 15,
        0x1010 => 16,
        0x1040 => 17,
        0x1080 => 18,
        else => null,
    };
}

pub fn read(m: *Machine, a: u32) u64 {
    const i = privIndex(a) orelse return 0;
    if (i == p_csr or i == p_siglblid) flags(m);
    const v = m.gsp.reg[i];
    if (i != p_csr) return v;
    // a read that ends after the vertical blank starts sees the next field
    const early = m.upcomingVblank() == 1 << dev.int_vblank_start;
    return v | (@as(u64, m.gsp.field ^ @intFromBool(early)) << 13) | 0x551b0000;
}

pub fn write(m: *Machine, a: u32, v: u64) void {
    const i = privIndex(a) orelse return;
    const reg = &m.gsp.reg;
    switch (i) {
        p_smode2 => {
            if ((reg[p_smode2] ^ v) & 3 != 0) {
                sync(m);
                m.fields.dropFields();
            }
            reg[p_smode2] = v;
        },
        p_csr => {
            if (v & 0x200 != 0) reset(m);
            // an event that waits behind a SIGNAL did not come yet
            if (reg[p_csr] & csr_signal == 0) {
                for (&m.delivery.cleared, 0..) |*c, b| {
                    if (bits.on(@truncate(v), @intCast(b))) c.* = m.delivery.line;
                }
            }
            reg[p_csr] &= ~(v & 31);
            m.gsp.interrupts &= ~@as(u32, @truncate(v & 31));
        },
        p_imr => {
            if (~v & reg[p_imr] & 0x300 != 0) expect(m);
            reg[p_imr] = v;
            interrupt(m);
        },
        p_siglblid => {
            sync(m);
            reg[p_siglblid] = v;
        },
        else => reg[i] = v,
    }
}

pub fn reset(m: *Machine) void {
    sync(m);
    const p = &m.gsp;
    p.field = 0;
    m.fields.reset();
    p.reg[p_csr] = 0;
    p.reg[p_imr] = 0xff00;
    p.interrupts = 0;
    p.held.clearRetainingCapacity();
    p.held_at = 0;
    m.gs.count = 0;
    m.gs.trx_left = 0;
    m.gs.reg[gs_.r_trxdir] = 3;
}

fn interrupt(m: *Machine) void {
    const p = &m.gsp;
    const active: u32 = @truncate(p.reg[p_csr] & 31 & ~((p.reg[p_imr] >> 8) & 31));
    if (active & ~p.interrupts != 0) m.intcRaise(dev.int_gs);
    p.interrupts = active;
}

pub fn vblank(m: *Machine) void {
    m.delivery.lost = 0;
    if (m.gsp.reg[p_smode2] & 1 != 0) {
        sync(m);
        display.readPicture(m, true);
    }
    m.gsp.field ^= 1;
    m.gsp.reg[p_csr] |= csr_vsint;
    interrupt(m);
}

/// Takes a write of a path to one of the registers 0x00 to 0x62.
pub fn writeGs(m: *Machine, r: u32, v: u64) void {
    if (r < 0x60) m.gs.writeRegister(r, v) else if (r <= 0x62) m.delivery.event(r, v);
}

// ---- the scanlines ----

fn hold(m: *Machine, kind: u64, a: u64, b: u64) void {
    m.gsp.held.append(std.heap.c_allocator, .{ .kind = kind, .a = a, .b = b }) catch @panic("out of memory");
}

/// Takes the events that were sent up to `line`, and shows them to the CPU.
fn deliver(m: *Machine, line: u32) void {
    const d = &m.delivery;
    while (d.early.count > 0) {
        const r = d.early.first();
        if (r.line > line) break;
        d.early.drop();
        while (d.event_at != r.events) {
            const e = d.events[d.event_at % event_room];
            d.event_at +%= 1;
            const sent: u64 = if (r.sync) no_line else r.line;
            hold(m, held_register, e.r | (sent << 32), e.v);
        }
    }
    next(m);
}

/// Shows the CPU the events up to the next one that waits for it to clear SIGNAL.
fn next(m: *Machine) void {
    const p = &m.gsp;
    const d = &m.delivery;
    while (p.held_at < p.held.items.len) {
        const h = p.held.items[p.held_at];
        const r: u32 = @truncate(h.a & 0xff);
        if (r == 0x60 and p.reg[p_csr] & csr_signal != 0) return;
        p.held_at += 1;
        const mask = h.b >> 32;
        const old = p.reg[p_siglblid];
        if (r == 0x62) {
            const label = ((old >> 32) & ~mask) | (h.b & mask);
            p.reg[p_siglblid] = (old & 0xffffffff) | (label << 32);
            continue;
        }
        if (r == 0x60) p.reg[p_siglblid] = (old & ~mask) | (h.b & mask);
        const b: u5 = @truncate(r & 1);
        d.expect_line = d.line + expect_lines;
        const sent: u32 = @truncate(h.a >> 32);
        if (sent != no_line and sent > d.seen_line) d.lost += d.line - sent;
        d.seen_line = d.line;
        if (sent <= d.cleared[b]) {
            // The CPU cleared the flag before it saw it, but the interrupt came.
            if (r == 0x60) d.cleared[0] = 0;
            if (!bits.on(@truncate(p.reg[p_imr]), 8 + b)) m.intcRaise(dev.int_gs);
            continue;
        }
        p.reg[p_csr] |= @as(u64, 1) << b;
        interrupt(m);
    }
    p.held.clearRetainingCapacity();
    p.held_at = 0;
}

/// Takes over what the drawing has done.
pub fn sync(m: *Machine) void {
    const d = &m.delivery;
    if (d.clean) return;
    d.answer(true);
    while (!d.take()) {}
    deliver(m, d.line);
    d.clean = true;
}

/// Expects interrupts for some frames.
pub fn expect(m: *Machine) void {
    const d = &m.delivery;
    d.expect_line = @max(d.expect_line, d.line + start_lines);
}

/// Ends a scanline, and shows the CPU what it may see now.
pub fn endLine(m: *Machine) void {
    const d = &m.delivery;
    d.line += 1;
    if (!d.working()) d.reached = d.line else d.answer(false);
    const masked = (m.gsp.reg[p_imr] >> 8) & 3 == 3;
    const lead: u32 = if (masked)
        lead_free
    else if (d.line >= d.expect_line)
        lead_quiet
    else if (d.lost + lead_least >= lead_interrupt)
        lead_least
    else
        lead_interrupt - d.lost;
    catchUp(m, lead);
}

/// Brings the flags up to date for a read of the CPU. A program that uses SIGNAL sees them at once: it often waits for each one, and late ones would add up to more than a frame.
fn flags(m: *Machine) void {
    if (m.delivery.line < m.delivery.expect_line) sync(m) else catchUp(m, lead_least);
    next(m);
}

/// Shows the CPU what was sent up to `lead` scanlines before this one.
fn catchUp(m: *Machine, lead: u32) void {
    const d = &m.delivery;
    if (d.line <= lead) return;
    const due = d.line - lead;
    if (d.reached < due and !d.working()) d.reached = due;
    while (d.reached < due and d.pending.count > 0) _ = d.take();
    deliver(m, due);
}

/// Applies the writes of the drawing that a state holds. The events stay.
pub fn applyHeld(m: *Machine) void {
    const p = &m.gsp;
    var to = p.held_at;
    for (p.held.items[p.held_at..]) |h| {
        if (h.kind == held_q) {
            m.gs.cur.q = @truncate(h.b);
        } else if (h.kind == held_quad) {
            const words: [4]u32 = @bitCast([2]u64{ h.a, h.b });
            m.gs.wordsIn(&words);
        } else if (h.a & 0xff < 0x60) {
            writeGs(m, @truncate(h.a & 0xff), h.b);
        } else {
            p.held.items[to] = .{ .kind = h.kind, .a = (h.a & 0xff) | (@as(u64, no_line) << 32), .b = h.b };
            to += 1;
        }
    }
    p.held.items.len = to;
}
