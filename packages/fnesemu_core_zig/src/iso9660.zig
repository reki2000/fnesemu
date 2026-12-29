//! What the core reads of a disc before it runs. A sector may not have been read yet; a lookup is then done again from the start.

const std = @import("std");
const bits = @import("bits.zig");

/// Reads a raw sector. Returns its bytes, or -1 while the drive reads it. The host of the core is the function that does it.
pub const Reader = *const fn (lba: u32, to: [*]u8) callconv(.c) i32;

pub const Error = error{ Wait, NotFound };

pub const File = struct { lba: u32, size: u32 };

/// Reads the 2048 bytes of user data of the sector `lba` of the data track at `first`.
pub fn userData(read: Reader, first: u32, lba: u32, to: *[2048]u8) Error!void {
    var raw: [2352]u8 = undefined;
    const n = read(first + lba, &raw);
    if (n < 0) return error.Wait;
    if (n < raw.len) return error.NotFound;
    const at: usize = if (raw[15] == 2) 24 else 16;
    to.* = raw[at..][0..2048].*;
}

/// Looks for the file `name` in the root directory of the ISO 9660 volume.
pub fn find(read: Reader, first: u32, name: []const u8) Error!File {
    var sector: [2048]u8 = undefined;
    try userData(read, first, 16, &sector);
    if (!std.mem.startsWith(u8, sector[1..], "CD001")) return error.NotFound;
    const blocks = bits.load(u32, &sector, 80);
    const root = bits.load(u32, &sector, 158);
    const sectors = std.math.divCeil(u64, bits.load(u32, &sector, 166), 2048) catch unreachable;
    // a root outside the volume is of another session
    if (sector[181] & 2 == 0 or root + sectors > blocks) return error.NotFound;
    var k: u32 = 0;
    while (k < sectors) : (k += 1) {
        try userData(read, first, root + k, &sector);
        var at: usize = 0;
        while (at + 34 <= sector.len) {
            const length: usize = sector[at];
            if (length == 0) break;
            const chars: usize = sector[at + 32];
            if (length < 34 or at + length > sector.len or 33 + chars > length) return error.NotFound;
            const id = sector[at + 33 ..][0..chars];
            const ends = chars == name.len or (chars > name.len and id[name.len] == ';');
            if (ends and sector[at + 25] & 2 == 0 and std.mem.startsWith(u8, id, name)) {
                return .{ .lba = bits.load(u32, &sector, at + 2), .size = bits.load(u32, &sector, at + 10) };
            }
            at += length;
        }
    }
    return error.NotFound;
}
