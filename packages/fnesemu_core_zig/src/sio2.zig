//! The SIO2 with the controller on port 0 and a memory card on port 2. The layouts are described in sio2.dart, pad.dart and memory_card.dart.

const std = @import("std");
const bits = @import("bits.zig");
const card_ = @import("card.zig");
const iopio = @import("iopio.zig");
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;
const Kept = @import("state.zig").Kept;

const fifo_size = 8192;
const block_room = 262144;

/// the bit in the button word of each pressure byte
const pressure_bit = [12]u5{ 5, 7, 4, 6, 12, 13, 14, 15, 10, 11, 8, 9 };

pub const Sio2 = struct {
    send3: [16]u32 = @splat(0),
    send1: [4]u32 = @splat(0),
    send2: [4]u32 = @splat(0),
    /// the bytes that the CPU sends
    out: [fifo_size]u8 = @splat(0),
    out_at: u32 = 0,
    out_count: u32 = 0,
    /// the bytes of the last transfer that wait to be received
    input: [fifo_size]u8 = @splat(0),
    in_at: u32 = 0,
    in_count: u32 = 0,
    /// the command blocks of DMA channel 11
    blocks: u32 = 0,
    block_len: [256]u32 = @splat(0),
    block_data: [block_room]u8 = @splat(0),
    block_bytes: u32 = 0,
    /// the replies of the last transfer, 512 bytes apart
    replies: u32 = 0,
    reply_len: [16]u32 = @splat(0),
    reply: [16 * 512]u8 = @splat(0),
    control: u32 = 0,
    stat6c: u32 = 0,
    reply_ready: bool = false,
    kept: Kept = .{},
    sent: [512]u8 = @splat(0),
    sent_len: u32 = 0,

    // the controller
    analog: bool = false,
    config: bool = false,
    response_mask: u32 = 0x3f,
    rumble: [6]u32 = @splat(0xff),
    /// the button word, 0 = pressed, and the bytes of the right and the left stick, set by the host
    buttons: u32 = 0xffff,
    stick: [4]u32 = @splat(0x80),

    // the memory card
    card: ?*card_.Card = null,
    card_dirty: bool = false,
    terminator: u32 = 0x55,
    page: u32 = 0,
    offset: u32 = 0,

    pub fn state(x: *Sio2, s: *State) void {
        s.section("sio2");
        s.count(16);
        for (&x.send3) |*v| s.int(v);
        s.count(4);
        for (&x.send1) |*v| s.int(v);
        s.count(4);
        for (&x.send2) |*v| s.int(v);
        queueState(s, &x.out, &x.out_at, &x.out_count);
        queueState(s, &x.input, &x.in_at, &x.in_count);
        x.blocks = @intCast(s.length(x.blocks, x.block_len.len));
        var at: u32 = 0;
        for (x.block_len[0..x.blocks]) |*len| {
            len.* = @intCast(s.length(len.*, block_room - at));
            for (x.block_data[at..][0..len.*]) |*v| s.int(v);
            at += len.*;
        }
        x.block_bytes = at;
        x.replies = @intCast(s.length(x.replies, x.reply_len.len));
        for (x.reply_len[0..x.replies], 0..) |*len, b| {
            len.* = @intCast(s.length(len.*, 512));
            for (x.reply[b * 512 ..][0..len.*]) |*v| s.int(v);
        }
        s.count(2);
        s.ints(.{ &x.control, &x.stat6c });
        s.flag(&x.reply_ready);
        x.kept.state(s);
        s.flag(&x.analog);
        s.flag(&x.config);
        s.count(7);
        s.int(&x.response_mask);
        for (&x.rumble) |*v| s.int(v);
        var had = x.card != null;
        s.flag(&had);
        if (s.loading and had != (x.card != null)) s.failed = true;
        const card = x.card orelse return;
        s.count(3);
        s.ints(.{ &x.terminator, &x.page, &x.offset });
        s.array(card);
        if (s.loading) x.card_dirty = true;
    }

    fn queueState(s: *State, data: *[fifo_size]u8, at: *u32, count: *u32) void {
        const n: u32 = @intCast(s.length(count.* - at.*, fifo_size));
        if (s.loading) {
            at.* = 0;
            count.* = n;
        }
        for (data[at.*..][0..n]) |*v| s.int(v);
    }

    pub fn blockByte(x: *Sio2, v: u8) void {
        if (x.block_bytes < block_room) {
            x.block_data[x.block_bytes] = v;
            x.block_bytes += 1;
        }
    }

    pub fn blockEnd(x: *Sio2, size: u32) void {
        if (x.blocks < x.block_len.len) {
            x.block_len[x.blocks] = size;
            x.blocks += 1;
        }
    }

    pub fn receive(x: *Sio2) u32 {
        if (x.in_at == x.in_count) return 0xff;
        const v = x.input[x.in_at];
        x.in_at += 1;
        if (x.in_at == x.in_count) x.reply_ready = false;
        return v;
    }

    pub fn queue(x: *Sio2, v: u8) void {
        if (x.out_count < fifo_size) {
            x.out[x.out_count] = v;
            x.out_count += 1;
        }
    }

    fn sentAt(x: *const Sio2, i: u32) u32 {
        return if (i < x.sent_len) x.sent[i] else 0;
    }

    // ---- the controller ----

    fn pressure(x: *const Sio2) bool {
        return x.analog and x.response_mask & 0x3ffc0 != 0;
    }

    /// Puts the reply to a command into `reply`. Bytes past the data read as 0, and a command that is not accepted reads as 0xff.
    fn padTransfer(x: *Sio2, reply: []u8) void {
        const command = x.sentAt(1);
        const arg = x.sentAt(3);
        const mode: u8 = if (x.config) 0xf3 else if (!x.analog) 0x41 else if (x.pressure()) 0x79 else 0x73;
        var data: [18]u32 = @splat(0);
        var known = true;
        if (command == 0x42 or (command == 0x43 and !x.config)) {
            data[0] = x.buttons & 0xff;
            data[1] = x.buttons >> 8;
            if (x.analog or x.config) {
                data[2..6].* = x.stick;
                if (command == 0x42 and x.pressure()) {
                    for (data[6..], pressure_bit) |*v, bit| v.* = if (bits.on(x.buttons, bit)) 0 else 0xff;
                }
            }
        } else if (command != 0x43 and !x.config) {
            known = false;
        }
        if (command == 0x43) {
            x.config = arg == 1;
        } else if (x.config and command != 0x42) {
            const mask = x.response_mask;
            switch (command) {
                0x40 => {
                    data[2] = 2;
                    data[5] = 0x5a;
                },
                0x41 => if (x.analog) {
                    data[0..3].* = .{ mask & 0xff, (mask >> 8) & 0xff, (mask >> 16) & 0xff };
                    data[5] = 0x5a;
                },
                0x44 => x.analog = arg == 1,
                0x45 => data[0..5].* = .{ 3, 2, @intFromBool(x.analog), 2, 1 },
                0x46 => {
                    data[2] = 1;
                    data[3] = if (arg == 0) 2 else 1;
                    data[4] = @intFromBool(arg != 0);
                    data[5] = if (arg == 0) 0x0a else 0x14;
                },
                0x47 => {
                    data[2] = 2;
                    data[4] = 1;
                },
                0x4c => data[3] = if (arg == 0) 4 else 7,
                0x4d => for (&x.rumble, 0..) |*motor, i| {
                    data[i] = motor.*;
                    motor.* = x.sentAt(@intCast(3 + i));
                },
                0x4f => {
                    x.response_mask = arg | (x.sentAt(4) << 8) | ((x.sentAt(5) & 3) << 16);
                    data[5] = 0x5a;
                },
                else => known = false,
            }
        }
        if (!known) return;
        for (reply, 0..) |*to, i| {
            to.* = switch (i) {
                0 => 0xff,
                1 => mode,
                2 => 0x5a,
                else => if (i < 21) @truncate(data[i - 3]) else 0,
            };
        }
    }

    // ---- the memory card ----

    fn cardPut(x: *Sio2, at: u32, length: u32, v: u32) void {
        if (at < length) x.reply[x.replies * 512 + at] = @truncate(v);
    }

    fn cardAck(x: *Sio2, index: u32, length: u32) void {
        if (index +% 1 < length) {
            x.cardPut(index, length, 0x2b);
            x.cardPut(index +% 1, length, x.terminator);
        }
    }

    fn cardByte(x: *Sio2, card: *card_.Card) *u8 {
        return &card[x.page * card_.page_size + x.offset];
    }

    fn cardAdvance(x: *Sio2) void {
        x.offset += 1;
        if (x.offset == card_.page_size) {
            x.offset = 0;
            x.page = (x.page + 1) % card_.pages;
        }
    }

    /// Puts the reply into `reply`. Returns false when the card does not take the command.
    fn cardTransfer(x: *Sio2, card: *card_.Card, length: u32) bool {
        const last = length -% 2;
        const end = length -% 1;
        switch (x.sentAt(1)) {
            0x11, 0x12, 0x81, 0xbf, 0xf3, 0xf7 => x.cardAck(last, length),
            0x21, 0x22, 0x23 => {
                const page = x.sentAt(2) | (x.sentAt(3) << 8) | (x.sentAt(4) << 16) | (x.sentAt(5) << 24);
                x.page = page % card_.pages;
                x.offset = 0;
                x.cardAck(last, length);
            },
            0x26 => {
                // page size, block size, page count and a checksum
                x.cardPut(2, length, 0x2b);
                for ([_]u8{ 0, 2, 16, 0, 0, 0x40, 0, 0 }, 0..) |v, i| x.cardPut(@intCast(3 + i), length, v);
                if (length > 12) {
                    x.cardPut(11, length, 0x52);
                    x.cardPut(12, length, x.terminator);
                }
            },
            0x27 => {
                x.terminator = x.sentAt(2);
                x.cardAck(last, length);
            },
            0x28 => if (length >= 5) {
                x.cardPut(2, length, 0x2b);
                x.cardPut(3, length, x.terminator);
                x.cardPut(4, length, 0x55);
            },
            0x42 => {
                var i: u32 = 0;
                while (i < x.sentAt(2) and 3 + i < length) : (i += 1) {
                    x.cardByte(card).* = @truncate(x.sentAt(3 + i));
                    x.cardAdvance();
                }
                x.card_dirty = true;
                x.cardAck(2, length);
                x.cardPut(end, length, x.terminator);
            },
            0x43 => {
                const n = x.sentAt(2);
                var sum: u32 = 0;
                var i: u32 = 0;
                while (i < n and 4 + i < length) : (i += 1) {
                    const v = x.cardByte(card).*;
                    x.cardAdvance();
                    x.cardPut(4 + i, length, v);
                    sum ^= v;
                }
                x.cardAck(2, length);
                x.cardPut(4 + n, length, sum);
                x.cardPut(end, length, x.terminator);
            },
            0x82 => {
                const first = (x.page & ~@as(u32, 15)) * card_.page_size;
                @memset(card[first..][0 .. 16 * card_.page_size], 0xff);
                x.card_dirty = true;
                x.cardAck(last, length);
            },
            0xf0 => {
                if (length < 14) {
                    x.cardAck(last, length);
                } else if (x.sentAt(2) == 6 or x.sentAt(2) == 7 or x.sentAt(2) == 11) {
                    x.cardAck(12, length);
                } else {
                    x.cardPut(3, length, 0x2b);
                    for (4..13) |i| x.cardPut(@intCast(i), length, 0);
                    x.cardPut(13, length, x.terminator);
                }
            },
            else => return false,
        }
        return true;
    }
};

pub fn read(m: *Machine, a: u32) u32 {
    const x = &m.sio2;
    const o = a - 0x1f808200;
    return switch (o) {
        0x00...0x3f => x.send3[o >> 2],
        0x40...0x4f => x.send1[(o - 0x40) >> 2],
        0x50...0x5f => x.send2[(o - 0x50) >> 2],
        0x64 => x.receive(),
        0x68 => x.control,
        0x6c => x.stat6c,
        0x70 => 0xf,
        0x74 => 0,
        else => @truncate(x.kept.get(a)),
    };
}

pub fn write(m: *Machine, a: u32, v: u32) void {
    const x = &m.sio2;
    const o = a - 0x1f808200;
    switch (o) {
        0x00...0x3f => x.send3[o >> 2] = v,
        0x40...0x4f => x.send1[(o - 0x40) >> 2] = v,
        0x50...0x5f => x.send2[(o - 0x50) >> 2] = v,
        0x60 => x.queue(@truncate(v)),
        0x68 => {
            x.control = v & ~@as(u32, 1);
            if (v & 1 != 0) transfer(m);
        },
        else => x.kept.put(a, v),
    }
}

fn transfer(m: *Machine) void {
    const x = &m.sio2;
    x.in_at = 0;
    x.in_count = 0;
    x.replies = 0;
    var commands: u32 = 0;
    while (commands < 16 and x.send3[commands] != 0) commands += 1;
    // the DMA blocks hold one command each; otherwise they feed the queue
    const per_block = x.blocks == commands;
    if (!per_block) {
        for (x.block_data[0..x.block_bytes]) |v| x.queue(v);
    }
    var answered = false;
    var at: u32 = 0;
    for (0..commands) |k| {
        const word = x.send3[k];
        const length = (word >> 18) & 0x1ff;
        const port = word & 3;
        var n: u32 = 0;
        if (per_block) {
            n = @min(length, x.block_len[k]);
            for (x.sent[0..n], 0..) |*to, i| to.* = x.block_data[@min(at + i, block_room - 1)];
            at +|= x.block_len[k];
        } else {
            while (n < length and x.out_at < x.out_count) : (n += 1) {
                x.sent[n] = x.out[x.out_at];
                x.out_at += 1;
            }
        }
        x.sent_len = n;
        const reply = x.reply[k * 512 ..][0..length];
        @memset(reply, 0xff);
        x.reply_len[k] = length;
        // a pad is selected by the address byte 0x01 and a card by 0x81
        if (port == 0 and n > 0 and x.sent[0] == 1) {
            x.padTransfer(reply);
            answered = true;
        } else if (port == 2 and n > 0 and x.sent[0] == 0x81) {
            if (x.card) |card| {
                if (x.cardTransfer(card, length)) answered = true;
            }
        }
        @memcpy(x.input[x.in_count..][0..length], reply);
        x.in_count += length;
        x.replies += 1;
    }
    x.blocks = 0;
    x.block_bytes = 0;
    x.out_at = 0;
    x.out_count = 0;
    x.stat6c = if (answered) 0x1100 else 0x1d100;
    x.reply_ready = x.in_count > 0;
    // the receive DMA that waits for the replies ends before the interrupt
    iopio.sio2Received(m);
    iopio.raise(m, iopio.irq_sio2);
}
