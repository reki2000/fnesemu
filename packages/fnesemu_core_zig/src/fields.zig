//! The output of a picture: a progressive one, or the fields of an interlaced one with the missing rows woven, averaged, or chosen by the motion.

const std = @import("std");

const gpa = std.heap.c_allocator;

pub const Mode = enum(u32) { weave = 0, bob = 1, adaptive = 2, _ };

/// a pixel moves when its luma changes by more than this against the field of its parity before
const move_threshold = 4;
const plane_count = 8;

/// The planes of a parity: the latest completed field, the latest one of any kind, and the completed one before.
const Parity = struct {
    cur: u32 = 0,
    raw: u32 = 0,
    prev: ?u32 = null,
    /// `cur` is a part of the history of the filter, and so is `prev`
    has_latest: bool = false,
    prev_valid: bool = false,
};

pub const Size = struct {
    width: u32 = 0,
    height: u32 = 0,
    display_width: u32 = 0,
    display_height: u32 = 0,
};

pub const Fields = struct {
    mode: Mode = .weave,
    /// `plane_count` planes of `width` * `rows` pixels, the woven or filtered picture, and a byte of motion for each pixel of the two parities
    px: []u32 = &.{},
    out: []u32 = &.{},
    motion: []u8 = &.{},
    width: u32 = 0,
    rows: u32 = 0,
    display_width: u32 = 0,
    display_height: u32 = 0,
    has_planes: bool = false,
    side: [2]Parity = .{ .{}, .{} },
    stage: u32 = 0,
    last_parity: ?u1 = null,
    /// a field has completed since the filter was cleared
    shown: bool = false,
    /// `out` is up to date
    made: bool = false,

    /// the progressive picture, which is shown when it is there
    still: []u32 = &.{},
    still_size: Size = .{},
    has_still: bool = false,

    pub fn deinit(f: *Fields) void {
        gpa.free(f.px);
        gpa.free(f.out);
        gpa.free(f.motion);
        gpa.free(f.still);
    }

    pub fn setMode(f: *Fields, mode: Mode) void {
        if (mode == f.mode) return;
        f.mode = mode;
        f.clearFilter();
    }

    fn clearFilter(f: *Fields) void {
        f.shown = false;
        f.made = false;
        f.last_parity = null;
        f.forgetHistory();
    }

    fn forgetHistory(f: *Fields) void {
        for (&f.side) |*side| {
            side.has_latest = false;
            side.prev_valid = false;
        }
    }

    /// Forgets the fields and keeps the progressive picture.
    pub fn dropFields(f: *Fields) void {
        f.has_planes = false;
        f.clearFilter();
    }

    pub fn reset(f: *Fields) void {
        f.has_still = false;
        f.dropFields();
    }

    fn plane(f: *Fields, n: u32) []u32 {
        const n_px = @as(usize, f.width) * f.rows;
        return f.px[n * n_px ..][0..n_px];
    }

    fn freePlane(f: *const Fields) u32 {
        var n: u32 = 0;
        while (n < plane_count) : (n += 1) {
            for (f.side) |s| {
                if (s.cur == n or s.raw == n or s.prev == n) break;
            } else return n;
        }
        unreachable; // two parities use at most six planes
    }

    /// Gives the plane of the next field, which the caller fills before it commits or publishes it.
    pub fn beginField(f: *Fields, width: u32, rows: u32, display_width: u32, display_height: u32) []u32 {
        const same = width == f.width and rows == f.rows;
        if (!f.has_planes or !same or display_width != f.display_width or display_height != f.display_height) {
            if (!same) {
                const n_px = @as(usize, width) * rows;
                gpa.free(f.px);
                gpa.free(f.out);
                gpa.free(f.motion);
                f.px = zeroed(u32, n_px * plane_count);
                f.out = zeroed(u32, n_px * 2);
                f.motion = zeroed(u8, n_px * 2);
            }
            f.width = width;
            f.rows = rows;
            f.display_width = display_width;
            f.display_height = display_height;
            f.clearFilter();
            for (&f.side, 0..) |*side, i| {
                side.cur = @intCast(i);
                side.raw = @intCast(i);
                side.prev = null;
                // black until its field comes
                @memset(f.plane(@intCast(i)), 0xff000000);
            }
            f.has_planes = true;
        }
        f.stage = f.freePlane();
        return f.plane(f.stage);
    }

    /// The plane is the field of `parity` that the scanout has finished.
    pub fn commitField(f: *Fields, parity: u1) void {
        f.has_still = false;
        // twice the same parity is a gap
        if (f.last_parity == parity) f.forgetHistory();
        const side = &f.side[parity];
        side.prev = side.cur;
        side.cur = f.stage;
        side.raw = f.stage;
        side.prev_valid = side.has_latest;
        side.has_latest = true;
        f.last_parity = parity;
        f.shown = true;
        f.made = false;
        if (f.mode == .adaptive and side.prev_valid) f.findMotion(parity);
    }

    /// The plane answers a read before a field has completed.
    pub fn publishField(f: *Fields, parity: u1) void {
        f.has_still = false;
        f.side[parity].raw = f.stage;
        f.made = false;
    }

    /// Gives the surface of a progressive picture, which is shown from now on.
    pub fn picture(f: *Fields, of: Size) []u32 {
        f.dropFields();
        const n = @as(usize, of.width) * of.height;
        if (n > f.still.len) {
            gpa.free(f.still);
            f.still = zeroed(u32, n);
        }
        f.still_size = of;
        f.has_still = true;
        return f.still[0..n];
    }

    /// The size of the picture that `image` gives.
    pub fn size(f: *const Fields) Size {
        if (f.has_still) return f.still_size;
        return .{
            .width = if (f.has_planes) f.width else 0,
            .height = if (f.has_planes) f.rows * 2 else 0,
            .display_width = f.display_width,
            .display_height = f.display_height,
        };
    }

    pub fn image(f: *Fields) []u32 {
        const shown = f.size();
        const n = @as(usize, shown.width) * shown.height;
        if (f.has_still) return f.still[0..n];
        if (f.has_planes and !f.made) {
            if (f.mode == .weave or !f.shown) f.weave() else f.filter();
            f.made = true;
        }
        return f.out[0..n];
    }

    fn row(px: []u32, w: usize, k: usize) []u32 {
        return px[k * w ..][0..w];
    }

    fn weave(f: *Fields) void {
        const w: usize = f.width;
        for (f.side, 0..) |side, parity| {
            const from = f.plane(side.raw);
            for (0..f.rows) |k| @memcpy(row(f.out, w, k * 2 + parity), row(from, w, k));
        }
    }

    fn findMotion(f: *Fields, parity: u1) void {
        const n_px = @as(usize, f.width) * f.rows;
        const now = f.plane(f.side[parity].cur);
        const before = f.plane(f.side[parity].prev.?);
        for (f.motion[parity * n_px ..][0..n_px], now, before) |*to, a, b| {
            to.* = @intFromBool(@abs(luma(a) - luma(b)) > move_threshold);
        }
    }

    /// Keeps the rows of the last field, and puts the average of the rows around it into a missing one, or where nothing moves the other field.
    fn filter(f: *Fields) void {
        const parity: u1 = f.last_parity.?;
        const other: u1 = ~parity;
        const w: usize = f.width;
        const rows: usize = f.rows;
        const fresh = f.plane(f.side[parity].cur);
        const theirs = f.plane(f.side[other].raw);
        const adaptive = f.mode == .adaptive and f.side[parity].prev_valid;
        const both = adaptive and f.side[other].prev_valid;
        for (0..rows) |k| {
            const above = if (parity == 0) k else k -| 1;
            const below = if (parity == 1 or k + 1 == rows) k else k + 1;
            @memcpy(row(f.out, w, k * 2 + parity), row(fresh, w, k));
            const to = row(f.out, w, k * 2 + other);
            const p = row(fresh, w, above);
            const q = row(fresh, w, below);
            if (!adaptive) {
                for (to, p, q) |*t, a, b| t.* = average(a, b);
                continue;
            }
            const still = row(theirs, w, k);
            const a = f.motion[(parity * rows + above) * w ..][0..w];
            const b = f.motion[(parity * rows + below) * w ..][0..w];
            const c = f.motion[(other * rows + k) * w ..][0..w];
            // a pixel moves when one beside it does
            var left: u8 = 0;
            var mid = a[0] | b[0] | (if (both) c[0] else 0);
            for (0..w) |x| {
                const right = if (x + 1 < w) a[x + 1] | b[x + 1] | (if (both) c[x + 1] else 0) else 0;
                to[x] = if (left | mid | right != 0) average(p[x], q[x]) else still[x];
                left = mid;
                mid = right;
            }
        }
    }

    /// Takes a woven picture as the rows of both parities, with no history. The caller fills the picture that this returns, then calls `split`.
    pub fn beginWoven(f: *Fields, width: u32, rows: u32, display_width: u32, display_height: u32) []u32 {
        f.has_still = false;
        f.has_planes = false;
        _ = f.beginField(width, rows, display_width, display_height);
        return f.out[0 .. @as(usize, width) * rows * 2];
    }

    pub fn split(f: *Fields) void {
        const w: usize = f.width;
        for (f.side, 0..) |side, parity| {
            const to = f.plane(side.raw);
            for (0..f.rows) |k| @memcpy(row(to, w, k), row(f.out, w, k * 2 + parity));
        }
        f.made = false;
    }
};

fn zeroed(comptime T: type, n: usize) []T {
    const p = gpa.alloc(T, n) catch @panic("out of memory");
    @memset(p, 0);
    return p;
}

fn luma(c: u32) i32 {
    return @intCast((((c >> 16) & 0xff) + ((c >> 7) & 0x1fe) + (c & 0xff)) >> 2);
}

/// The average of two pixels, by channel.
fn average(p: u32, q: u32) u32 {
    return (p | q) - (((p ^ q) & 0xfefefefe) >> 1);
}
