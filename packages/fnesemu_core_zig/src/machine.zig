//! The machine: the memories, the clocks of the EE, the IOP and the devices, the power on and the saved states.

const std = @import("std");
const bits = @import("bits.zig");
const bus = @import("bus.zig");
const dev = @import("dev.zig");
const dmac = @import("dmac.zig");
const ee = @import("ee.zig");
const iop = @import("iop.zig");
const iopio = @import("iopio.zig");
const ipu = @import("ipu.zig");
const gif = @import("gif.zig");
const vif = @import("vif.zig");
const vu = @import("vu.zig");
const vus = @import("vus.zig");
const gs = @import("gs.zig");
const gspriv = @import("gspriv.zig");
const idle = @import("idle.zig");
const cdvd = @import("cdvd.zig");
const disc = @import("disc.zig");
const card = @import("card.zig");
const sio2 = @import("sio2.zig");
const spu2 = @import("spu2.zig");
const iso9660 = @import("iso9660.zig");
const Fields = @import("fields.zig").Fields;
const State = @import("state.zig").State;

const scanlines = 262;
const line_clocks: i64 = 18740;
const vblank_line = 240;
const quantum: i64 = 128;
const most_quantum: i64 = 2048;
/// while the IOP runs code
const iop_quantum: i64 = 512;
/// the EE clocks of an uncached read of a register, see ps2.dart
const read_clocks: i64 = 32;

const unix_to_2000: i64 = 946684800;
const jst: i64 = 32400;

/// The bits of the buttons in the order in which the host numbers them: up, down, left, right, triangle, square, cross, circle, L1, R1, L2, R2, L3, R3, start and select.
const button_bits = [16]u4{ 4, 6, 7, 5, 12, 15, 14, 13, 10, 11, 8, 9, 1, 2, 3, 0 };
/// The sticks as the pad sends them, right X, right Y, left X and left Y, in the order of the host, which starts with the left one.
const stick_axes = [4]u5{ 2, 3, 0, 1 };

pub const RunResult = enum(i32) { done = 0, stopped = 1, failed = 2 };

/// What the host passes in, which stays when the machine is reset.
pub const Host = struct {
    buttons: u32 = 0,
    axes: u32 = 0,
    unix_seconds: i64 = 0,
    disc_ready: bool = false,
    disc_pending: bool = false,
    disc_data: u32 = 0,
    disc_sectors: u32 = 0,
    disc: disc.Info = .{},
    state_version: u32 = 0,
    /// the entry point of a loaded executable
    entry: ?u32 = null,
};

/// The memories that are too large to be fields.
const Memories = struct {
    ram: [bus.ee_ram]u8 align(16),
    scratch: [bus.scratch_size]u8 align(16),
    bios: [bus.bios_size]u8 align(16),
    iop_ram: [iop.ram_size]u8 align(16),
    vu0_code: [1024]u32 align(16),
    vu0_data: [1024]u32 align(16),
    vu1_code: [4096]u32 align(16),
    vu1_data: [4096]u32 align(16),
    card: card.Card,
};

const gpa = std.heap.c_allocator;

pub const Machine = struct {
    // ---- what stays over a reset ----

    /// reads a sector of the disc
    host: iso9660.Reader,
    mem: *Memories,
    from_host: Host,
    fields: Fields,
    delivery: gspriv.Delivery,
    bios_mask: u32,
    bios_loaded: bool,

    // ---- the clocks, in the order of the saved state ----

    next_line: i64,
    last_device: i64,
    next_device: i64,
    bus_rest: i64,
    iop_rest: i64,
    line: u32,
    iop_quiet: bool,
    /// the scanlines that the last run has finished
    rendered: u32,

    // ---- the parts ----

    ee: ee.Ee,
    bus: bus.Bus,
    intc: dev.Intc,
    tm: dev.Timers,
    dma: dmac.Dmac,
    sif: dev.Sif,
    sys: dev.Sys,
    gif: gif.Gif,
    gsp: gspriv.Priv,
    gs: gs.Gs,
    vif: [2]vif.Vif,
    vu: [2]vu.Vu,
    ipu: ipu.Ipu,
    iop: iop.Iop,
    iio: iopio.IopIo,
    cdvd: cdvd.Cdvd,
    sio2: sio2.Sio2,
    spu2: spu2.Spu2,
    idle: idle.Idle,

    pub fn create(host: iso9660.Reader) *Machine {
        const m = gpa.create(Machine) catch @panic("out of memory");
        @memset(std.mem.asBytes(m), 0);
        const mem = gpa.create(Memories) catch @panic("out of memory");
        @memset(std.mem.asBytes(mem), 0);
        m.host = host;
        m.mem = mem;
        m.bios_mask = bus.bios_size - 1;
        restore(&m.from_host);
        restore(&m.fields);
        restore(&m.delivery);
        m.bus.ram = &mem.ram;
        m.bus.scratch = &mem.scratch;
        m.bus.bios = &mem.bios;
        m.iop.ram = &mem.iop_ram;
        m.vu[0].code = &mem.vu0_code;
        m.vu[0].data = &mem.vu0_data;
        m.vu[1].code = &mem.vu1_code;
        m.vu[1].data = &mem.vu1_data;
        m.vu[1].second = true;
        card.format(&mem.card);
        m.power();
        return m;
    }

    pub fn destroy(m: *Machine) void {
        m.fields.deinit();
        m.gsp.held.deinit(gpa);
        gpa.destroy(m.mem);
        gpa.destroy(m);
    }

    /// Clears the machine but for the memory of the EE and the BIOS, and powers it on.
    pub fn power(m: *Machine) void {
        gspriv.sync(m);
        m.gsp.held.deinit(gpa);
        inline for (.{ &m.ee, &m.bus, &m.intc, &m.tm, &m.dma, &m.sif, &m.sys, &m.gif, &m.gsp, &m.gs, &m.vif, &m.vu, &m.ipu, &m.iop, &m.iio, &m.cdvd, &m.sio2, &m.spu2, &m.idle }) |part| restore(part);
        @memset(&m.mem.scratch, 0);
        @memset(&m.mem.iop_ram, 0);
        for (&m.vu) |*v| {
            @memset(v.code, 0);
            @memset(v.data, 0);
        }
        m.last_device = 0;
        m.bus_rest = 0;
        m.iop_rest = 0;
        m.line = 0;
        m.iop_quiet = false;
        m.rendered = 0;
        m.fields.reset();
        m.gs.powerOn();
        for (&m.vu) |*v| v.reset();
        for (&m.vif) |*v| v.reset();
        m.gsp.reg[gspriv.p_imr] = 0xff00;
        m.ipu.buildTables();
        for (&m.sys.rdram) |*device| device.put(0x21, 0x1f);
        m.ee.reset();
        m.iop.reset();
        m.sio2.card = &m.mem.card;
        m.next_line = line_clocks;
        m.next_device = quantum;
        m.takeDisc();
        if (m.from_host.entry) |entry| m.ee.jump(entry);
    }

    // ---- what the parts ask for ----

    pub fn intcRaise(m: *Machine, line: u5) void {
        m.intc.raise(line);
    }

    /// CTC2 of the EE to a control register of VU0 or VU1.
    pub fn writeVuControl(m: *Machine, n: usize, r: u5, v: u32) void {
        vus.writeControl(m, n, r, v);
    }

    /// A macro mode instruction of the EE.
    pub fn vuMacro(m: *Machine, word: u32) void {
        vus.macro(m, word);
    }

    /// The vertical blank interrupt that the next scanline raises when it comes within a read of a register.
    pub fn upcomingVblank(m: *const Machine) u32 {
        if (m.next_line - m.ee.clocks > read_clocks) return 0;
        const next = m.line + 1;
        if (next == vblank_line) return 1 << dev.int_vblank_start;
        if (next == scanlines) return 1 << dev.int_vblank_end;
        return 0;
    }

    // ---- the clocks ----

    fn devicesBusy(m: *const Machine) bool {
        return dmac.needsService(m) or m.ipu.busy or
            (m.bios_loaded and (m.iio.dirty or iopio.runnable(m) or m.sif.f0.count > 0 or m.sif.f1.count > 0 or m.cdvd.active()));
    }

    fn nextQuantum(m: *const Machine) i64 {
        if (m.devicesBusy()) return quantum;
        var q = if (m.bios_loaded and !m.iop_quiet) iop_quantum else most_quantum;
        q = @min(q, m.tm.next() * 2);
        if (m.dma.gif_finishing) q = @min(q, m.dma.gif_left * 2);
        if (m.bios_loaded) q = @min(q, iopio.nextEvent(m) * 8);
        return @max(q, quantum);
    }

    pub fn syncDevices(m: *Machine) void {
        if (m.ee.clocks > m.last_device and m.next_device - m.last_device > quantum) m.advanceDevices();
    }

    pub fn shortenQuantum(m: *Machine) void {
        if (m.next_device > m.ee.clocks + quantum) m.next_device = @min(m.next_device, m.ee.clocks + m.nextQuantum());
    }

    fn advanceDevices(m: *Machine) void {
        const clocks = m.ee.clocks - m.last_device;
        // first, as the end of a transfer can lead to a write that asks for the devices again
        m.last_device = m.ee.clocks;
        const elapsed = clocks + m.bus_rest;
        m.bus_rest = elapsed & 1;
        dev.timersAdvance(m, elapsed >> 1);
        dmac.advance(m, elapsed >> 1);
        dmac.service(m);
        ipu.service(m);
        if (m.bios_loaded) m.advanceIop(clocks);
        m.next_device = m.ee.clocks + m.nextQuantum();
    }

    /// The IOP runs at 1/8 of the clock of the EE.
    fn advanceIop(m: *Machine, clocks: i64) void {
        m.iop_rest += clocks;
        var steps = m.iop_rest >> 3;
        m.iop_rest &= 7;
        if (steps <= 0) return;
        // an IOP that waits touches no register, so the slice passes at once
        if (iop.idle(m, @intCast(steps))) {
            m.iopDevices(steps);
            m.iop_quiet = !m.iio.asserted();
            return;
        }
        m.iop_quiet = false;
        while (steps > 0) {
            const slice = @min(steps, iop_quantum >> 3);
            var ran = slice;
            if (!iop.idle(m, @intCast(slice))) {
                iop.step(m);
                ran = 1;
            }
            steps -= ran;
            m.iopDevices(ran);
        }
    }

    fn iopDevices(m: *Machine, clocks: i64) void {
        iopio.advance(m, clocks);
        iopio.service(m);
        if (m.iio.dirty) {
            m.iio.dirty = false;
            m.iop.line = m.iio.asserted();
        }
    }

    fn endOfLine(m: *Machine) void {
        if (m.ee.clocks > m.last_device) m.advanceDevices();
        dev.timersHblank(m);
        if (m.bios_loaded) iopio.hblank(m);
        m.line += 1;
        if (m.line == vblank_line) {
            dev.timersVblank(m, true);
            m.intcRaise(dev.int_vblank_start);
            gspriv.vblank(m);
            iopio.raise(m, iopio.irq_vblank_start);
        } else if (m.line == scanlines) {
            m.line = 0;
            dev.timersVblank(m, false);
            m.intcRaise(dev.int_vblank_end);
            iopio.raise(m, iopio.irq_vblank_end);
        }
        if (m.iio.dirty) m.iop_quiet = false;
        gspriv.endLine(m);
        m.shortenQuantum();
    }

    fn updateLines(m: *Machine) void {
        m.intc.dirty = false;
        m.dma.dirty = false;
        m.ee.setLine(ee.ip_intc, m.intc.stat & m.intc.mask != 0);
        m.ee.setLine(ee.ip_dmac, m.dma.asserted());
    }

    inline fn linesChanged(m: *const Machine) bool {
        return m.intc.dirty or m.dma.dirty;
    }

    /// Runs until `lines` scanlines are finished, or an instruction is not implemented.
    fn runLines(m: *Machine, lines: u32) RunResult {
        while (m.rendered < lines) {
            const limit = @min(m.next_line, m.next_device);
            while (m.ee.clocks < limit) {
                if (idle.skip(m, limit, m.next_line - read_clocks) or idle.skipSpin(m, limit)) continue;
                const at = m.ee.pc;
                if (!ee.step(m)) return .stopped;
                idle.observe(m, at);
                if (m.linesChanged()) m.updateLines();
                if (m.next_device < limit) break;
            }
            if (m.ee.clocks >= m.next_line) {
                m.next_line += line_clocks;
                m.endOfLine();
                m.rendered += 1;
            }
            if (m.ee.clocks >= m.next_device) m.advanceDevices();
            if (m.linesChanged()) m.updateLines();
        }
        return .done;
    }

    pub fn run(m: *Machine, lines: u32) RunResult {
        m.lookUpDisc();
        m.takeInput();
        m.rendered = 0;
        m.spu2.audio_count = 0;
        m.sio2.card_dirty = false;
        return m.runLines(lines);
    }

    // ---- what the host passes in ----

    fn takeInput(m: *Machine) void {
        const from = &m.from_host;
        var held: u32 = 0xffff;
        for (button_bits, 0..) |bit, i| {
            if (bits.on(from.buttons, @intCast(i))) held &= ~(@as(u32, 1) << bit);
        }
        for (&m.sio2.stick, stick_axes) |*to, axis| to.* = @intCast(@as(i32, bits.low(i8, from.axes >> (axis * 8))) + 0x80);
        m.cdvd.host_clock = from.unix_seconds - unix_to_2000 + jst;
        m.sio2.buttons = held;
    }

    pub fn takeDisc(m: *Machine) void {
        const from = &m.from_host;
        m.cdvd.ready = from.disc_ready;
        m.cdvd.sectors = from.disc_sectors;
        m.cdvd.disc = from.disc;
    }

    pub fn lookUpDisc(m: *Machine) void {
        const from = &m.from_host;
        if (!from.disc_pending) return;
        from.disc = disc.look(m.host, from.disc_data, from.disc_sectors) catch return;
        from.disc_pending = false;
        m.takeDisc();
    }

    pub fn loadBios(m: *Machine, from: []const u8) void {
        const n = @min(from.len, bus.bios_size);
        @memset(&m.mem.bios, 0);
        @memcpy(m.mem.bios[0..n], from[0..n]);
        m.bios_loaded = true;
        m.power();
    }

    /// Loads a little-endian 32-bit MIPS executable.
    pub fn loadElf(m: *Machine, from: []const u8) error{NotExecutable}!void {
        const elf = from;
        if (elf.len < 52 or bits.load(u32, elf, 0) != 0x464c457f or bits.load(u16, elf, 4) != 0x0101 or bits.load(u32, elf, 16) != 0x00080002) return error.NotExecutable;
        const table: usize = bits.load(u32, elf, 28);
        const step: usize = bits.load(u16, elf, 42);
        const count = bits.load(u16, elf, 44);
        if (step < 32 or table + count * step > elf.len) return error.NotExecutable;
        // all segments are checked before the memory changes
        for (0..2) |pass| {
            for (0..count) |i| {
                const h = table + i * step;
                if (bits.load(u32, elf, h) != 1) continue;
                const offset: usize = bits.load(u32, elf, h + 4);
                const to: usize = bits.load(u32, elf, h + 8);
                const size: usize = bits.load(u32, elf, h + 16);
                const room: usize = bits.load(u32, elf, h + 20);
                if (pass == 0) {
                    if (offset + size > elf.len or size > room or to + room > bus.ee_ram) return error.NotExecutable;
                } else {
                    @memcpy(m.mem.ram[to..][0..size], elf[offset..][0..size]);
                }
            }
            if (pass == 0) @memset(&m.mem.ram, 0);
        }
        m.from_host.entry = bits.load(u32, elf, 24);
        m.power();
    }

    // ---- the saved states ----

    pub fn state(m: *Machine, s: *State) void {
        s.section("ps2");
        s.count(7);
        s.ints(.{ &m.next_line, &m.last_device, &m.next_device, &m.bus_rest, &m.iop_rest, &m.line });
        const entry = s.long(if (m.from_host.entry) |e| e else -1);
        m.from_host.entry = if (entry >= 0) @truncate(@as(u64, @intCast(entry))) else null;
        s.flag(&m.bios_loaded);
        s.array(&m.mem.ram);
        s.array(&m.mem.scratch);
        s.array(&m.mem.iop_ram);
        // the EE and its interrupts and timers
        s.array(&m.iop.scratch);
        m.ee.state(s);
        m.bus.state(s);
        s.section("ee io");
        s.count(2);
        s.ints(.{ &m.intc.stat, &m.intc.mask });
        m.tm.state(s);
        m.dma.state(s);
        m.stateGs(s);
        // the other devices and the IOP
        m.ipu.state(s);
        m.gif.state(s);
        m.sif.state(s);
        for (&m.vu) |*v| v.state(s);
        m.vif[0].state(s, "vif0");
        m.vif[1].state(s, "vif1");
        m.sys.vif_fifo.state(s);
        m.sys.regs.state(s);
        for (&m.sys.rdram) |*device| device.state(s);
        m.iop.state(s);
        iopio.state(m, s);
    }

    fn stateGs(m: *Machine, s: *State) void {
        s.section("gs");
        s.count(49);
        for (&m.gsp.reg) |*r| s.int(r);
        s.ints(.{ &m.gsp.field, &m.gsp.interrupts });
        m.gs.stateRegisters(s);
        m.gs.stateMemory(s);
        m.statePicture(s);
        m.gsp.state(s, m.gs.cur.q);
    }

    /// The woven or filtered picture of the fields, or nothing.
    fn statePicture(m: *Machine, s: *State) void {
        const f = &m.fields;
        const n = s.length(if (f.has_planes and !f.has_still) 4 else 0, 4);
        if (n == 0) {
            if (s.loading) f.reset();
            return;
        }
        var width: u32 = f.width;
        var height: u32 = f.rows * 2;
        var shown_width: u32 = f.display_width;
        var shown_height: u32 = f.display_height;
        for ([_]*u32{ &width, &height, &shown_width, &shown_height }) |v| s.int(v);
        if (!s.loading) return s.array(f.image());
        if (n != 4 or width == 0 or width > 4096 or height == 0 or height > 4096 or height & 1 != 0) {
            s.failed = true;
            return;
        }
        s.array(f.beginWoven(width, height / 2, shown_width, shown_height));
        f.split();
    }

    /// Restores what follows from a loaded state.
    pub fn stateLoaded(m: *Machine) void {
        m.idle.reset();
        m.iop_quiet = false;
        m.rendered = 0;
        m.gif.pathsFollow();
        gspriv.expect(m);
        m.updateLines();
        m.iop.line = m.iio.asserted();
        m.iio.dirty = false;
    }
};

/// Gives the fields that have a default value that value, in place, and keeps the others, which are the pointers to the memories. The parts are too large to assign as a whole through a temporary.
fn restore(p: anytype) void {
    const T = @TypeOf(p.*);
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.fields) |f| {
            const to = &@field(p, f.name);
            if (@sizeOf(f.type) <= 4096) {
                if (f.defaultValue()) |value| {
                    to.* = value;
                } else if (@typeInfo(f.type) == .@"struct" or @typeInfo(f.type) == .array) {
                    restore(to);
                }
            } else switch (@typeInfo(f.type)) {
                .@"struct" => restore(to),
                // the large arrays of numbers are all zero at first
                .array => |array| if (@typeInfo(array.child) == .@"struct") restore(to) else @memset(std.mem.asBytes(to), 0),
                else => @compileError("a large field of an unexpected type"),
            }
        },
        .array => |array| if (@typeInfo(array.child) == .@"struct") {
            for (p) |*item| restore(item);
        },
        else => {},
    }
}
