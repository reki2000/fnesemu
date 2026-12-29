//! The memory map and the TLB of the EE. An access that is not possible returns an error of `Fault` and takes no effect.

const std = @import("std");
const State = @import("state.zig").State;

pub const ee_ram = 0x2000000;
pub const scratch_base = 0x70000000;
pub const scratch_size = 0x4000;
pub const bios_size = 0x400000;
pub const tlb_count = 48;

pub const Fault = error{ TlbModified, TlbLoad, TlbStore, TlbLoadRefill, TlbStoreRefill, AddressLoad, AddressStore };

const TlbEntry = struct {
    mask: u32 = 0,
    vpn2: u32 = 0,
    asid: u32 = 0,
    lo0: u32 = 0,
    lo1: u32 = 0,
    global: bool = false,

    fn matches(e: TlbEntry, a: u32, asid: u32) bool {
        return a & ~(e.mask | 0x1fff) == e.vpn2 and (e.global or e.asid == asid);
    }
};

const Cached = struct { tag: u64 = std.math.maxInt(u64), phys: u32 = 0, dirty: bool = false };

/// Where an address of the EE leads.
pub const Place = union(enum) {
    memory: [*]u8,
    device: u32,
    /// nothing answers; reads give 0
    open,
};

pub const Bus = struct {
    ram: *align(16) [ee_ram]u8,
    scratch: *align(16) [scratch_size]u8,
    bios: *align(16) [bios_size]u8,

    tlb: [tlb_count]TlbEntry = @splat(.{}),
    active: bool = false,
    asid: u32 = 0,
    /// the entries map the user addresses below 0x30000000 to the address without its top three bits
    user_identity: bool = true,
    cache: [4096]Cached = @splat(.{}),
    /// the address that the last fault was for
    fault_address: u32 = 0,

    pub fn clear(b: *Bus) void {
        b.tlb = @splat(.{});
        b.active = false;
        b.asid = 0;
        b.user_identity = true;
        b.flush();
    }

    fn flush(b: *Bus) void {
        b.cache = @splat(.{});
    }

    pub fn state(b: *Bus, s: *State) void {
        for (&b.tlb) |*e| {
            s.count(5);
            s.ints(.{ &e.mask, &e.vpn2, &e.asid, &e.lo0, &e.lo1 });
            s.flag(&e.global);
        }
        s.flag(&b.active);
        s.int(&b.asid);
        if (s.loading) {
            b.updateIdentity();
            b.flush();
        }
    }

    fn updateIdentity(b: *Bus) void {
        b.user_identity = for (b.tlb) |e| {
            const size = (e.mask >> 1) + 0x1000;
            const identity = for ([_]u32{ e.lo0, e.lo1 }, [_]u32{ 0, size }) |lo, half| {
                if (lo & 2 != 0 and e.vpn2 < 0x30000000 and (lo >> 6) << 12 != (e.vpn2 +% half) & 0x1fffffff) break false;
            } else true;
            if (!identity) break false;
        } else true;
    }

    pub fn setAsid(b: *Bus, v: u32) void {
        b.asid = v & 0xff;
    }

    pub fn write_entry(b: *Bus, i: u32, mask: u32, hi: u32, lo0: u32, lo1: u32) void {
        const m = mask & 0x1ffe000;
        b.tlb[i] = .{ .mask = m, .vpn2 = hi & ~(m | 0x1fff), .asid = hi & 0xff, .lo0 = lo0, .lo1 = lo1, .global = lo0 & lo1 & 1 != 0 };
        b.active = true;
        b.updateIdentity();
        b.flush();
    }

    pub fn entry(b: *const Bus, i: u32) TlbEntry {
        return b.tlb[i % tlb_count];
    }

    pub fn probe(b: *const Bus, hi: u32) ?u32 {
        for (b.tlb, 0..) |e, i| {
            if (e.matches(hi & 0xffffe000, hi & 0xff)) return @intCast(i);
        }
        return null;
    }

    fn translate(b: *Bus, a: u32, write: bool) Fault!u32 {
        const vpn = a >> 12;
        const slot = &b.cache[vpn & 0xfff];
        const tag = (@as(u64, vpn) << 8) | b.asid;
        if (slot.tag == tag) {
            if (write and !slot.dirty) return error.TlbModified;
            return slot.phys | (a & 0xfff);
        }
        for (b.tlb) |e| {
            if (!e.matches(a, b.asid)) continue;
            const size = (e.mask >> 1) + 0x1000;
            const lo = if (a & size != 0) e.lo1 else e.lo0;
            if (lo & 2 == 0) return if (write) error.TlbStore else error.TlbLoad;
            const phys = (((lo >> 6) << 12) & ~(size - 1)) | (a & (size - 1));
            if (write and lo & 4 == 0) return error.TlbModified;
            slot.* = .{ .tag = tag, .phys = phys & ~@as(u32, 0xfff), .dirty = lo & 4 != 0 };
            return phys;
        }
        return if (write) error.TlbStoreRefill else error.TlbLoadRefill;
    }

    fn physical(b: *Bus, a: u32, write: bool) Fault!u32 {
        if (a >= 0x80000000 and a < 0xc0000000) return a & 0x1fffffff;
        if (!b.active) return a;
        return b.translate(a, write) catch |err| {
            b.fault_address = a;
            return err;
        };
    }

    /// The memory or the device at a virtual address.
    pub fn place(b: *Bus, a: u32, write: bool) Fault!Place {
        if (a >= scratch_base and a < scratch_base + scratch_size) return .{ .memory = b.scratch[a - scratch_base ..].ptr };
        const phys = try b.physical(a, write);
        if (phys < ee_ram) return .{ .memory = b.ram[phys..].ptr };
        if (!write and phys >= 0x1fc00000 and phys < 0x20000000) return .{ .memory = b.bios[phys - 0x1fc00000 ..].ptr };
        if (phys >= 0x10000000 and phys < 0x20000000) return .{ .device = phys };
        return .open;
    }

    /// The register that a read of a virtual address reaches.
    pub fn deviceAddress(b: *Bus, a: u32) ?u32 {
        if (a >= scratch_base and a < scratch_base + scratch_size) return null;
        const phys = b.physical(a, false) catch return null;
        return if (phys >= 0x10000000 and phys < 0x20000000) phys else null;
    }
};
