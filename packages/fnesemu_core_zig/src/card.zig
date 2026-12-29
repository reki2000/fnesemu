//! An empty memory card in the file system layout of the ps2mcfs notes: the superblock in cluster 0, the indirect FAT in cluster 8, the FAT in clusters 9 to 40 and the root directory in the first allocatable cluster. The last two blocks are the erase backup blocks.

const std = @import("std");
const bits = @import("bits.zig");

pub const pages = 16384;
pub const page_size = 528;
pub const size = pages * page_size;
pub const Card = [size]u8;

const clusters = 8192;
const ifc_cluster = 8;
const fat_cluster = 9;
const fat_clusters = 32;
const alloc_cluster = 41;

const ecc_masks = [7]u8{ 0x55, 0x33, 0x0f, 0x00, 0xaa, 0xcc, 0xf0 };

fn odd(v: u8) u8 {
    return @popCount(v) & 1;
}

/// The 3-byte Hamming code of a 128-byte chunk: the column parity of 7 bit masks, then the line parity of the inverted and plain indices of the bytes with odd parity.
fn ecc(chunk: *const [128]u8, to: *[3]u8) void {
    var column: u8 = 0x77;
    var line0: u8 = 0x7f;
    var line1: u8 = 0x7f;
    for (chunk, 0..) |v, i| {
        for (ecc_masks, 0..) |mask, b| column ^= odd(v & mask) << @intCast(b);
        if (odd(v) != 0) {
            line0 ^= ~@as(u8, @intCast(i));
            line1 ^= @intCast(i);
        }
    }
    to.* = .{ column, line0 & 0x7f, line1 };
}

/// Stores the two pages of a cluster with their ECC, and clears `from`.
fn cluster(card: *Card, index: usize, from: *[1024]u8) void {
    for (0..2) |p| {
        const page = card[(index * 2 + p) * page_size ..][0..page_size];
        const data = from[p * 512 ..][0..512];
        page[0..512].* = data.*;
        @memset(page[512..], 0);
        for (0..4) |c| ecc(data[c * 128 ..][0..128], page[512 + c * 3 ..][0..3]);
    }
    @memset(from, 0);
}

pub fn format(card: *Card) void {
    var p: [1024]u8 = @splat(0);
    @memset(card, 0xff);
    const name = "Sony PS2 Memory Card Format 1.2.0.0";
    @memcpy(p[0..name.len], name);
    bits.store(u16, &p, 0x28, 512);
    bits.store(u16, &p, 0x2a, 2);
    bits.store(u16, &p, 0x2c, 16);
    bits.store(u16, &p, 0x2e, 0xff00);
    bits.store(u32, &p, 0x30, clusters);
    bits.store(u32, &p, 0x34, alloc_cluster);
    bits.store(u32, &p, 0x38, clusters - alloc_cluster - 16);
    bits.store(u32, &p, 0x40, 1023);
    bits.store(u32, &p, 0x44, 1022);
    bits.store(u32, &p, 0x50, ifc_cluster);
    @memset(p[0xd0..0x150], 0xff);
    p[0x150] = 2;
    p[0x151] = 0x2b;
    cluster(card, 0, &p);
    for (0..fat_clusters) |i| bits.store(u32, &p, i * 4, @as(u32, @intCast(fat_cluster + i)));
    cluster(card, ifc_cluster, &p);
    // a free entry is 0x7fffffff; the root directory is one cluster in use
    for (0..fat_clusters) |i| {
        for (0..256) |e| bits.store(u32, &p, e * 4, @as(u32, if (i + e == 0) 0xffffffff else 0x7fffffff));
        cluster(card, fat_cluster + i, &p);
    }
    // the root directory: "." and ".."
    bits.store(u16, &p, 0, 0x8427);
    bits.store(u32, &p, 4, 2);
    bits.store(u16, &p, 0x200, 0xa426);
    p[0x40] = '.';
    p[0x240] = '.';
    p[0x241] = '.';
    cluster(card, alloc_cluster, &p);
}
