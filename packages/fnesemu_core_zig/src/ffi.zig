//! The functions of the core for the host: the table of `CoreApi` in host.c of the Silica package, with the same numbers.

const std = @import("std");
const bus = @import("bus.zig");
const card = @import("card.zig");
const display = @import("display.zig");
const gspriv = @import("gspriv.zig");
const iso9660 = @import("iso9660.zig");
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;

const gpa = std.heap.c_allocator;

/// The most bytes of a state; the memories and the picture are the bulk of it.
const state_room = 0x4000000;

const Get = enum(u32) { clocks, lines, image_width, image_height, display_width, display_height, audio, sram_size, sram_from, sram_to, disc_pending, _ };
const Set = enum(u32) { buttons, axes, unix_seconds, deinterlace, disc_data, disc_sectors, disc_ready, state_version, no_gpu, _ };
const Data = enum(u32) { image, audio, sram, err, _ };
const Load = enum(u32) { bios, rom, state, gpu, _ };

const Core = struct {
    m: *Machine,
    /// what the host passes in and takes out
    buffer: []u8 = &.{},

    fn reserve(c: *Core, size: usize) []u8 {
        if (size > c.buffer.len) {
            gpa.free(c.buffer);
            c.buffer = gpa.alloc(u8, size) catch @panic("out of memory");
            @memset(c.buffer, 0);
        }
        return c.buffer;
    }
};

fn create(host: *anyopaque) callconv(.c) *Core {
    const c = gpa.create(Core) catch @panic("out of memory");
    c.* = .{ .m = Machine.create(@ptrCast(@alignCast(host))) };
    return c;
}

fn destroy(c: *Core) callconv(.c) void {
    c.m.destroy();
    gpa.free(c.buffer);
    gpa.destroy(c);
}

fn reset(c: *Core) callconv(.c) void {
    c.m.power();
}

/// Runs `lines` scanlines and returns a `RunResult`.
fn run(c: *Core, lines: u32) callconv(.c) i32 {
    return @intFromEnum(c.m.run(lines));
}

/// Gives a buffer of `size` bytes, which is the one of the next load.
fn buffer(c: *Core, size: u64) callconv(.c) [*]u8 {
    return c.reserve(@intCast(size)).ptr;
}

/// Loads `size` bytes of the buffer. Returns 0, or 1 when they do not fit the core.
fn load(c: *Core, what: Load, size: u64) callconv(.c) i32 {
    const m = c.m;
    const from = c.buffer[0..@min(size, c.buffer.len)];
    gspriv.sync(m);
    switch (what) {
        .bios => m.loadBios(from),
        .rom => m.loadElf(from) catch return 1,
        .state => {
            var s: State = .{ .buf = from, .loading = true, .old = m.from_host.state_version == 4 };
            m.state(&s);
            m.stateLoaded();
            gspriv.applyHeld(m);
            return @intFromBool(s.failed or s.at != from.len);
        },
        // there is no GPU
        else => return 1,
    }
    return 0;
}

/// Writes a state into the buffer and returns its bytes.
fn save(c: *Core) callconv(.c) u64 {
    gspriv.sync(c.m);
    var s: State = .{ .buf = c.reserve(state_room), .loading = false };
    c.m.state(&s);
    return if (s.failed) 0 else s.at;
}

fn get(c: *Core, what: Get) callconv(.c) i64 {
    const m = c.m;
    return switch (what) {
        .clocks => m.ee.clocks,
        .lines => m.rendered,
        .image_width => blk: {
            // the first number that the host asks for makes the picture
            display.show(m);
            break :blk m.fields.size().width;
        },
        .image_height => m.fields.size().height,
        .display_width => m.fields.size().display_width,
        .display_height => m.fields.size().display_height,
        .audio => m.spu2.audio_count,
        .sram_size => card.size,
        .sram_from => 0,
        .sram_to => if (m.sio2.card_dirty) card.size else 0,
        .disc_pending => blk: {
            m.lookUpDisc();
            break :blk @intFromBool(m.from_host.disc_pending);
        },
        _ => 0,
    };
}

fn set(c: *Core, what: Set, v: i64) callconv(.c) void {
    const m = c.m;
    const from = &m.from_host;
    const word: u32 = @truncate(@as(u64, @bitCast(v)));
    switch (what) {
        .buttons => from.buttons = word,
        .axes => from.axes = word,
        .unix_seconds => from.unix_seconds = v,
        .deinterlace => m.fields.setMode(@enumFromInt(word)),
        .disc_data => from.disc_data = word,
        .disc_sectors => from.disc_sectors = word,
        .disc_ready => {
            from.disc = .{};
            from.disc_ready = v != 0;
            from.disc_pending = v != 0;
            m.takeDisc();
        },
        .state_version => from.state_version = word,
        else => {},
    }
}

fn data(c: *Core, what: Data) callconv(.c) ?*anyopaque {
    const m = c.m;
    return switch (what) {
        .image => @ptrCast(m.fields.image().ptr),
        .audio => @ptrCast(&m.spu2.audio),
        .sram => @ptrCast(&m.mem.card),
        else => null,
    };
}

const CoreApi = extern struct {
    create: *const @TypeOf(create) = create,
    destroy: *const @TypeOf(destroy) = destroy,
    reset: *const @TypeOf(reset) = reset,
    run: *const @TypeOf(run) = run,
    buffer: *const @TypeOf(buffer) = buffer,
    load: *const @TypeOf(load) = load,
    save: *const @TypeOf(save) = save,
    get: *const @TypeOf(get) = get,
    set: *const @TypeOf(set) = set,
    data: *const @TypeOf(data) = data,
};

const ps2: CoreApi = .{};

/// The core `n`, in the order of SilicaCoreId of the Dart bindings.
export fn fsc_core(n: u32) ?*const CoreApi {
    return if (n == 0) &ps2 else null;
}
