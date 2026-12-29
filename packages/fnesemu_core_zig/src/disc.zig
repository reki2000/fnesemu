//! What the CDVD tells of the disc: the kind of the medium, the end of its first layer and the ID of the game.

const std = @import("std");
const bits = @import("bits.zig");
const iso9660 = @import("iso9660.zig");

/// the sectors of the longest CD (99 minutes); a larger disc is a DVD
const cd_sectors = 445500;

pub const Id = struct { letters: [4]u8, number: u32 };

pub const Info = struct {
    dvd: bool = false,
    layer0: u32 = 0,
    id: ?Id = null,
};

/// Looks up everything.
pub fn look(read: iso9660.Reader, first: u32, sectors: u32) error{Wait}!Info {
    var info: Info = .{};
    info.dvd = try found(bool, isDvd(read, first, sectors)) orelse false;
    if (info.dvd) info.layer0 = try found(u32, layer0(read, first, sectors)) orelse 0;
    const file = try found(iso9660.File, iso9660.find(read, first, "SYSTEM.CNF")) orelse return info;
    var s: [2048]u8 = undefined;
    const got = try found(void, iso9660.userData(read, first, file.lba, &s));
    if (got != null) info.id = bootId(&s, @min(file.size, s.len));
    return info;
}

/// Turns "not found" into null and keeps "not read yet" an error.
fn found(comptime T: type, result: iso9660.Error!T) error{Wait}!?T {
    return result catch |e| switch (e) {
        error.Wait => error.Wait,
        error.NotFound => null,
    };
}

/// PS2 DVDs are mastered as UDF bridge discs and PS2 CDs as plain ISO 9660 ones, so the volume recognition sequence of UDF tells a DVD.
fn isDvd(read: iso9660.Reader, first: u32, sectors: u32) iso9660.Error!bool {
    if (sectors > cd_sectors) return true;
    var s: [2048]u8 = undefined;
    for (16..32) |lba| {
        try iso9660.userData(read, first, @intCast(lba), &s);
        if (isAt(&s, 1, "BEA01") or isAt(&s, 1, "NSR02") or isAt(&s, 1, "NSR03")) return true;
        if (!isAt(&s, 1, "CD001") and !isAt(&s, 1, "BOOT2") and !isAt(&s, 1, "CDW02")) return false;
    }
    return false;
}

/// An image holds no layer information, but each layer of a DVD has its own ISO 9660 volume: the size of the first one leads to the second.
fn layer0(read: iso9660.Reader, first: u32, sectors: u32) iso9660.Error!u32 {
    var s: [2048]u8 = undefined;
    try iso9660.userData(read, first, 16, &s);
    if (!isAt(&s, 1, "CD001")) return error.NotFound;
    const n = bits.load(u32, &s, 80);
    if (n <= 16 or n >= sectors - first) return error.NotFound;
    try iso9660.userData(read, first, n, &s);
    if (s[0] != 1 or !isAt(&s, 1, "CD001")) return error.NotFound;
    return n;
}

fn isAt(s: []const u8, at: usize, text: []const u8) bool {
    return at <= s.len and std.mem.startsWith(u8, s[at..], text);
}

fn isBlank(c: u8) bool {
    return c == ' ' or (c >= 9 and c <= 13);
}

/// Takes the ID, such as `ABCD_123.45`, from the BOOT2 line of SYSTEM.CNF.
fn bootId(s: *const [2048]u8, size: u32) ?Id {
    var at: usize = 0;
    while (at < size) {
        while (at < size and isBlank(s[at])) at += 1;
        if (isAt(s, at, "BOOT2")) {
            at += 5;
            while (at < size and isBlank(s[at])) at += 1;
            if (at < size and s[at] == '=') {
                at += 1;
                while (at < size and isBlank(s[at])) at += 1;
                // the name after the last separator of the path
                var name = at;
                while (at < size and !isBlank(s[at])) : (at += 1) {
                    if (s[at] == ':' or s[at] == '\\' or s[at] == '/') name = at + 1;
                }
                if (name + 11 > at or s[name + 4] != '_' or s[name + 8] != '.') return null;
                var id: Id = .{ .letters = s[name..][0..4].*, .number = 0 };
                for (id.letters) |c| {
                    if (!std.ascii.isUpper(c)) return null;
                }
                for (5..11) |i| {
                    if (i == 8) continue;
                    const c = s[name + i];
                    if (!std.ascii.isDigit(c)) return null;
                    id.number = id.number * 10 + (c - '0');
                }
                return id;
            }
        }
        while (at < size and s[at] != 10) at += 1;
    }
    return null;
}
