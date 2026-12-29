//! GS local memory: the page layouts and the access to a pixel of each format.

const std = @import("std");

pub const ct32 = 0x00;
pub const ct24 = 0x01;
pub const ct16 = 0x02;
pub const ct16s = 0x0a;
pub const t8 = 0x13;
pub const t4 = 0x14;
pub const t8h = 0x1b;
pub const t4hl = 0x24;
pub const t4hh = 0x2c;
pub const z32 = 0x30;
pub const z24 = 0x31;
pub const z16 = 0x32;
pub const z16s = 0x3a;

const col32 = [16]u32{ 0, 1, 4, 5, 8, 9, 12, 13, 2, 3, 6, 7, 10, 11, 14, 15 };
const blk32 = [32]u32{
    0, 1, 4,  5,  16, 17, 20, 21, 2,  3,  6,  7,  18, 19, 22, 23,
    8, 9, 12, 13, 24, 25, 28, 29, 10, 11, 14, 15, 26, 27, 30, 31,
};
const col16 = [32]u32{
    0, 2, 8,  10, 16, 18, 24, 26, 1, 3, 9,  11, 17, 19, 25, 27,
    4, 6, 12, 14, 20, 22, 28, 30, 5, 7, 13, 15, 21, 23, 29, 31,
};
const blk16 = [32]u32{
    0,  2,  4,  6,  1,  3,  5,  7,  8,  10, 12, 14, 9,  11, 13, 15,
    16, 18, 20, 22, 17, 19, 21, 23, 24, 26, 28, 30, 25, 27, 29, 31,
};
const blk16s = [32]u32{
    0, 2, 16, 18, 1, 3, 17, 19, 8,  10, 24, 26, 9,  11, 25, 27,
    4, 6, 20, 22, 5, 7, 21, 23, 12, 14, 28, 30, 13, 15, 29, 31,
};
const col8 = [64]u32{
    0,  4,  16, 20, 32, 36, 48, 52, 2,  6,  18, 22, 34, 38, 50, 54,
    8,  12, 24, 28, 40, 44, 56, 60, 10, 14, 26, 30, 42, 46, 58, 62,
    33, 37, 49, 53, 1,  5,  17, 21, 35, 39, 51, 55, 3,  7,  19, 23,
    41, 45, 57, 61, 9,  13, 25, 29, 43, 47, 59, 63, 11, 15, 27, 31,
};

/// The page layout of a group of formats: where its table starts, log2 of the page size in pixels, and log2 of the storage units in a word.
pub const Layout = struct {
    table: u32 = 0,
    x_bits: u5 = 0,
    y_bits: u5 = 0,
    unit_shift: u5 = 0,

    /// The pages in a row of a buffer `bw` units of 64 pixels wide.
    pub fn pagesInRow(l: Layout, bw: u32) u32 {
        return if (l.x_bits == 7) (bw + 1) >> 1 else bw;
    }
};

/// The unit of pixel (x, y) in its page.
fn pageUnit(psm: u32, x: u32, y: u32) u32 {
    if (psm == ct16 or psm == ct16s or psm == z16 or psm == z16s) {
        const bx = (x >> 4) & 3;
        const cx = x & 15;
        const by = (y >> 3) & 7;
        const pair = (y >> 1) & 3;
        const cy = y & 1;
        const at = by * 4 + bx;
        var block = if (psm == ct16s or psm == z16s) blk16s[at] else blk16[at];
        if (psm >= z32) block ^= 24;
        return block * 128 + pair * 32 + col16[cy * 16 + cx];
    }
    if (psm == t8) {
        const bx = (x >> 4) & 7;
        const cx = x & 15;
        const by = (y >> 4) & 3;
        const column = (y >> 2) & 3;
        const cy = y & 3;
        // the odd columns have the halves of 8 pixels swapped
        const at = if (column & 1 != 0) cx ^ 4 else cx;
        return blk32[by * 8 + bx] * 256 + column * 64 + col8[cy * 16 + at];
    }
    if (psm == t4) {
        // a block of 32x16 pixels takes the 8x8 block of the 32-bit page with its x and y swapped, and a pixel takes a nibble of a 32-bit pixel
        const swap: u32 = if ((y + 2) & 4 == 0) 0 else 4;
        const cx = ((y & 0x70) >> 1) | ((x + swap) & 7);
        const cy = ((x & 0x60) >> 2) | ((((y & 0x7c) >> 1) + (y & 1)) & 7);
        return (pageUnit(ct32, cx, cy) * 4 + ((x >> 3) & 3)) * 2 + ((y >> 1) & 1);
    }
    const bx = (x >> 3) & 7;
    const cx = x & 7;
    const by = (y >> 3) & 3;
    const pair = (y >> 1) & 3;
    const cy = y & 1;
    var block = blk32[by * 8 + bx];
    if (psm >= z32) block ^= 24;
    return block * 64 + pair * 16 + col32[cy * 8 + cx];
}

/// The layouts by format and the page tables, which are built by the compiler. The invalid formats use the 32-bit layout.
const Pages = struct {
    layouts: [64]Layout,
    table: [45056]u16,

    fn add(p: *Pages, psm: u32, at: u32, x_bits: u5, y_bits: u5, unit_shift: u5) u32 {
        p.layouts[psm] = .{ .table = at, .x_bits = x_bits, .y_bits = y_bits, .unit_shift = unit_shift };
        for (0..1 << y_bits) |y| {
            for (0..1 << x_bits) |x| p.table[at + ((y << x_bits) | x)] = @intCast(pageUnit(psm, x, y));
        }
        return at + (@as(u32, 1) << (x_bits + y_bits));
    }

    fn build() Pages {
        @setEvalBranchQuota(1_000_000);
        var p: Pages = undefined;
        var at = p.add(ct32, 0, 6, 5, 0);
        for (1..64) |i| p.layouts[i] = p.layouts[0];
        at = p.add(z32, at, 6, 5, 0);
        p.layouts[z24] = p.layouts[z32];
        for ([_]u32{ ct16, ct16s, z16, z16s }) |psm| at = p.add(psm, at, 6, 6, 1);
        at = p.add(t8, at, 7, 6, 2);
        _ = p.add(t4, at, 7, 7, 3);
        return p;
    }
};

const pages_of = Pages.build();
pub const table = &pages_of.table;

pub fn layout(psm: u32) Layout {
    return pages_of.layouts[psm & 63];
}

/// Bits carried by one pixel of the format.
pub fn pixelBits(psm: u32) u6 {
    return switch (psm) {
        ct32, z32 => 32,
        ct24, z24 => 24,
        ct16, ct16s, z16, z16s => 16,
        t8, t8h => 8,
        else => 4,
    };
}

/// Bits that one pixel of the format takes in the memory.
pub fn storageBits(psm: u32) u6 {
    return switch (psm) {
        ct32, ct24, z32, z24, t8h, t4hl, t4hh => 32,
        ct16, ct16s, z16, z16s => 16,
        t8 => 8,
        else => 4,
    };
}

pub fn colorFormat(psm: u32) u32 {
    return if (psm >= z32) psm & 15 else psm;
}

pub fn isIndexed(psm: u32) bool {
    return psm == t8 or psm == t8h or psm == t4 or psm == t4hl or psm == t4hh;
}

/// The units of the pixels of a row: the base of its pages and the row of the page table.
pub const RowUnits = struct { base: u32 = 0, table: u32 = 0 };

/// The storage unit of pixel (x, y) of the buffer at block `bp` with `pages` pages in a row.
pub inline fn unit(l: Layout, bp: u32, pages: u32, x: u32, y: u32) u32 {
    const base = (bp * 64 + ((y >> l.y_bits) * pages + (x >> l.x_bits)) * 2048) << l.unit_shift;
    const in_y = y & ((@as(u32, 1) << l.y_bits) - 1);
    const in_x = x & ((@as(u32, 1) << l.x_bits) - 1);
    return base + table[l.table + ((in_y << l.x_bits) | in_x)];
}

/// The part of a unit that depends on the row `y` only.
pub inline fn row(l: Layout, bp: u32, pages: u32, y: u32) RowUnits {
    return .{
        .base = (bp * 64 + (y >> l.y_bits) * pages * 2048) << l.unit_shift,
        .table = l.table + ((y & ((@as(u32, 1) << l.y_bits) - 1)) << l.x_bits),
    };
}

/// The unit of the pixel `x` of the row `r`.
pub inline fn unitIn(l: Layout, r: RowUnits, x: u32) u32 {
    return r.base + ((x >> l.x_bits) << (11 + l.unit_shift)) + table[r.table + (x & ((@as(u32, 1) << l.x_bits) - 1))];
}

/// `unitIn` for the 32-bit formats.
pub inline fn unit32(r: RowUnits, x: u32) u32 {
    return r.base + ((x >> 6) << 11) + table[r.table + (x & 63)];
}

pub const words = 1048576;

pub const Vram = struct {
    mem: [words]u32 = @splat(0),

    pub inline fn word(m: *const Vram, i: u32) u32 {
        return m.mem[i & (words - 1)];
    }

    pub inline fn setWord(m: *Vram, i: u32, v: u32) void {
        m.mem[i & (words - 1)] = v;
    }

    /// Replaces the bits of `mask` in the word of unit `i`.
    pub inline fn merge(m: *Vram, i: u32, mask: u32, v: u32) void {
        const at = &m.mem[i & (words - 1)];
        at.* = (at.* & ~mask) | (v & mask);
    }

    /// The value of unit `i` of `size` bits, of which a word has `1 << shift`.
    inline fn part(m: *const Vram, i: u32, comptime shift: u5, comptime size: u5) u32 {
        const at: u5 = @intCast((i & ((1 << shift) - 1)) * size);
        return (m.word(i >> shift) >> at) & ((1 << size) - 1);
    }

    inline fn setPart(m: *Vram, i: u32, comptime shift: u5, comptime size: u5, v: u32) void {
        const at: u5 = @intCast((i & ((1 << shift) - 1)) * size);
        m.merge(i >> shift, @as(u32, (1 << size) - 1) << at, v << at);
    }

    /// The raw pixel value of format `psm` at unit `i`.
    pub inline fn read(m: *const Vram, psm: u32, i: u32) u32 {
        return switch (psm) {
            ct32, z32 => m.word(i),
            ct24, z24 => m.word(i) & 0xffffff,
            t8h => m.word(i) >> 24,
            t4hl => (m.word(i) >> 24) & 15,
            t4hh => m.word(i) >> 28,
            t8 => m.part(i, 2, 8),
            t4 => m.part(i, 3, 4),
            else => m.part(i, 1, 16),
        };
    }

    /// Writes the pixel at unit `i`.
    pub inline fn write(m: *Vram, psm: u32, i: u32, v: u32) void {
        switch (psm) {
            ct32, z32 => m.setWord(i, v),
            ct24, z24 => m.merge(i, 0xffffff, v),
            t8h => m.merge(i, 0xff000000, v << 24),
            t4hl => m.merge(i, 0x0f000000, v << 24),
            t4hh => m.merge(i, 0xf0000000, v << 28),
            t8 => m.setPart(i, 2, 8, v),
            t4 => m.setPart(i, 3, 4, v),
            else => m.setPart(i, 1, 16, v),
        }
    }
};
