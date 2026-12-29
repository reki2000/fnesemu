//! The SPU2: two cores of 24 voices that share 2 MiB of sound memory. The sources of its behavior are named in spu2.dart.

const std = @import("std");
const bits = @import("bits.zig");
const iop = @import("iop.zig");
const iopio = @import("iopio.zig");
const gauss = @import("gauss.zig").table;
const Machine = @import("machine.zig").Machine;
const State = @import("state.zig").State;

const on = bits.on;

const sample_clocks: i64 = 768;
const sound_mask = 0xfffff;
pub const ram_words = sound_mask + 1;

const adpcm1 = [8]i32{ 0, 60, 115, 98, 122, 122, 122, 122 };
const adpcm2 = [8]i32{ 0, 0, -52, -55, -60, -60, -60, -60 };
const half_band = [10]i32{ -0x0001, 0x0002, -0x000a, 0x0023, -0x0067, 0x010a, -0x0268, 0x0534, -0x0b90, 0x2806 };

// the MMIX switches
const sin_er = 1;
const sin_el = 2;
const sin_r = 4;
const sin_l = 8;
const min_er = 16;
const min_el = 32;
const min_r = 64;
const min_l = 128;
const msnd_er = 256;
const msnd_el = 512;
const msnd_r = 1024;
const msnd_l = 2048;

fn clip16(v: i64) i32 {
    return @intCast(std.math.clamp(v, -0x8000, 0x7fff));
}

fn envCycles(shift: u32) i32 {
    return if (shift > 11) @as(i32, 1) << @intCast(shift - 11) else 1;
}

/// A halfword register as the signed number it holds.
fn signed(v: u32) i32 {
    return bits.low(i16, v);
}

fn unsigned(v: i32) u32 {
    return @bitCast(v);
}

/// A volume register with its level, which may sweep.
const Volume = struct {
    reg: u32 = 0,
    level: i32 = 0,
    cycles: i32 = 0,
    sweeping: bool = false,

    fn write(x: *Volume, v: u32) void {
        x.reg = v;
        x.cycles = 0;
        x.sweeping = on(v, 15);
        if (!x.sweeping) x.level = signed(v << 1);
    }

    fn stop(x: *Volume) void {
        x.sweeping = false;
        x.cycles = 0;
    }

    fn state(x: *Volume, s: *State) void {
        s.count(4);
        s.ints(.{ &x.reg, &x.level, &x.cycles, &x.sweeping });
    }

    /// One sweep step for a sample.
    fn clock(x: *Volume) void {
        const v = x.reg;
        const rate = v & 0x7f;
        const exponential = on(v, 14);
        const decrease = on(v, 13);
        const negative = on(v, 12);
        const shift = rate >> 2;
        var period = envCycles(shift);
        var l = x.level;
        if (exponential and !decrease and (l > 0x6000 or l < -0x6000)) period <<= 2;
        x.cycles += 1;
        if (x.cycles < period) return;
        x.cycles = 0;
        const up: u5 = @intCast(if (shift < 11) 11 - shift else 0);
        const low_rate: i32 = @intCast(rate & 3);
        var step: i32 = 0;
        if (exponential and decrease) {
            // the level decays toward 0
            step = (((-8 + low_rate) << up) *% l) >> 15;
            if (step == 0) step = -std.math.sign(l);
        } else {
            step = 7 - low_rate;
            if (decrease != negative) step = ~step;
            step <<= up;
        }
        const before = l;
        l = std.math.clamp(l +% step, -0x8000, 0x7fff);
        if (decrease and ((before >= 0 and l <= 0) or (before <= 0 and l >= 0))) {
            l = 0;
            x.sweeping = false;
        } else if (l == 0x7fff or l == -0x8000) {
            x.sweeping = false;
        }
        x.level = l;
    }
};

const Phase = struct {
    const off = 0;
    const attack = 1;
    const decay = 2;
    const sustain = 3;
    const release = 4;
};

const Voice = struct {
    left: Volume = .{},
    right: Volume = .{},
    pitch: u32 = 0,
    adsr1: u32 = 0,
    adsr2: u32 = 0,
    env: i32 = 0,
    ssa: u32 = 0,
    lsa: u32 = 0,
    nax: u32 = 0,
    lsa_set: bool = false,
    phase: u32 = 0,
    end_reached: bool = false,
    env_cycles: i32 = 0,
    /// the envelope is full and each step would leave it so
    env_full: bool = false,
    counter: u32 = 0,
    index: u32 = 0,
    hist1: i32 = 0,
    hist2: i32 = 0,
    flags: u32 = 0,
    pending_decode: bool = false,
    /// 4 samples of the block before, then the 28 of this block
    samples: [32]i32 = @splat(0),

    fn write(v: *Voice, r: u32, value: u32) void {
        v.env_full = false;
        switch (r) {
            0 => v.left.write(value),
            1 => v.right.write(value),
            2 => v.pitch = value,
            3 => v.adsr1 = value,
            4 => v.adsr2 = value,
            5 => v.env = @intCast(value & 0x7fff),
            6 => v.left.level = signed(value),
            else => v.right.level = signed(value),
        }
    }

    fn read(v: *const Voice, r: u32) u32 {
        return switch (r) {
            0 => v.left.reg,
            1 => v.right.reg,
            2 => v.pitch,
            3 => v.adsr1,
            4 => v.adsr2,
            5 => unsigned(v.env),
            6 => unsigned(v.left.level) & 0xffff,
            else => unsigned(v.right.level) & 0xffff,
        };
    }

    fn keyOn(v: *Voice) void {
        v.nax = v.ssa;
        v.lsa_set = false;
        v.counter = 0;
        v.index = 0;
        v.hist1 = 0;
        v.hist2 = 0;
        v.samples = @splat(0);
        v.env = 0;
        v.env_cycles = 0;
        v.phase = Phase.attack;
        v.env_full = false;
        v.end_reached = false;
        v.pending_decode = true;
    }

    fn state(v: *Voice, s: *State) void {
        s.count(18);
        s.ints(.{ &v.left.reg, &v.right.reg, &v.pitch, &v.adsr1, &v.adsr2, &v.env, &v.left.level, &v.right.level, &v.ssa, &v.lsa, &v.nax, &v.phase, &v.env_cycles, &v.counter, &v.index, &v.hist1, &v.hist2, &v.flags });
        s.flag(&v.lsa_set);
        s.flag(&v.end_reached);
        s.flag(&v.pending_decode);
        s.array(&v.samples);
        if (s.loading) v.env_full = false;
    }

    /// The end flag of a block takes effect after its samples: the voice goes on at the loop address, and without the repeat flag it goes silent.
    fn endBlock(v: *Voice) void {
        if (v.flags & 1 == 0) return;
        v.end_reached = true;
        v.nax = v.lsa;
        if (v.flags & 2 == 0) {
            v.phase = Phase.release;
            v.env = 0;
            v.env_full = false;
        }
    }

    fn envelope(v: *Voice) void {
        switch (v.phase) {
            Phase.attack => {
                v.envStep((v.adsr1 >> 8) & 0x7f, false, on(v.adsr1, 15));
                if (v.env >= 0x7fff) {
                    v.env = 0x7fff;
                    v.phase = Phase.decay;
                }
            },
            Phase.decay => {
                v.envStep(((v.adsr1 >> 4) & 15) << 2, true, true);
                if (v.env <= ((v.adsr1 & 15) + 1) << 11) v.phase = Phase.sustain;
            },
            Phase.sustain => {
                const rate = (v.adsr2 >> 6) & 0x7f;
                v.envStep(rate, on(v.adsr2, 14), on(v.adsr2, 15));
                // a linear increase with a step on every sample
                v.env_full = v.env == 0x7fff and v.adsr2 & 0xc000 == 0 and rate < 48;
            },
            Phase.release => {
                v.envStep((v.adsr2 & 31) << 2, true, on(v.adsr2, 5));
                if (v.env == 0) v.phase = Phase.off;
            },
            else => {},
        }
    }

    fn envStep(v: *Voice, rate: u32, decrease: bool, exponential: bool) void {
        const shift = rate >> 2;
        var period = envCycles(shift);
        if (exponential and !decrease and v.env > 0x6000) period <<= 2;
        v.env_cycles += 1;
        if (v.env_cycles < period) return;
        v.env_cycles = 0;
        const low_rate: i32 = @intCast(rate & 3);
        var step: i32 = if (decrease) -8 + low_rate else 7 - low_rate;
        if (shift < 11) step <<= @intCast(11 - shift);
        if (exponential and decrease) step = (step *% v.env) >> 15;
        v.env = std.math.clamp(v.env + step, 0, 0x7fff);
    }

    /// Decodes the block at `nax` into the samples.
    fn decode(v: *Voice, ram: *const [ram_words]u16) void {
        const nax = v.nax;
        const header: u32 = ram[nax];
        const flags = header >> 8;
        if (on(flags, 2) and !v.lsa_set) v.lsa = nax;
        var shift = header & 15;
        if (shift > 12) shift = 9;
        const f = (header >> 4) & 7;
        const c1 = adpcm1[f];
        const c2 = adpcm2[f];
        v.samples[0..4].* = v.samples[28..32].*;
        var h1 = v.hist1;
        var h2 = v.hist2;
        var at = nax;
        var out: usize = 4;
        for (0..7) |_| {
            at = (at + 1) & sound_mask;
            var word: u32 = ram[at];
            for (0..4) |_| {
                const nibble = signed(word << 12);
                word >>= 4;
                const x = std.math.clamp((nibble >> @intCast(shift)) + ((c1 * h1 + c2 * h2 + 32) >> 6), -0x8000, 0x7fff);
                v.samples[out] = x;
                out += 1;
                h2 = h1;
                h1 = x;
            }
        }
        v.hist1 = h1;
        v.hist2 = h2;
        v.nax = (nax + 8) & sound_mask;
        v.flags = flags;
    }

    fn interpolate(v: *const Voice) i32 {
        const i = v.index + 4;
        const g = (v.counter >> 4) & 0xff;
        return (gauss[0xff - g] * v.samples[i - 3] + gauss[0x1ff - g] * v.samples[i - 2] +
            gauss[0x100 + g] * v.samples[i - 1] + gauss[g] * v.samples[i]) >> 15;
    }
};

/// The 39-tap half-band filter of the reverb. It holds the samples twice in a row, so that a filter reads them without a wrap.
const Fir = struct {
    buf: [78]i32 = @splat(0),
    at: u32 = 0,

    fn push(x: *Fir, v: i32) void {
        x.buf[x.at] = v;
        x.buf[x.at + 39] = v;
        x.at = if (x.at == 38) 0 else x.at + 1;
    }

    /// The filter when every value at an even distance from the last one is 0.
    fn center(x: *const Fir) i32 {
        return @truncate(@divTrunc(0x4000 * @as(i64, x.buf[x.at + 19]), 0x8000));
    }

    fn apply(x: *const Fir) i32 {
        const window = x.buf[x.at..][0..39];
        var sum = 0x4000 * @as(i64, window[19]);
        for (half_band, 0..) |k, t| sum += k * @as(i64, window[2 * t] +% window[38 - 2 * t]);
        return @truncate(@divTrunc(sum, 0x8000));
    }

    fn state(x: *Fir, s: *State) void {
        s.count(39);
        for (0..39) |i| {
            s.int(&x.buf[i]);
            x.buf[i + 39] = x.buf[i];
        }
        x.at = @intCast(s.length(x.at, 38));
    }
};

const Reverb = struct {
    addr: [22]u32 = @splat(0),
    coef: [10]i32 = @splat(0),
    esa: u32 = 0,
    eea: u32 = 0,
    work: u32 = 0,
    render_l: bool = false,
    /// the filters of the left and the right input, then of the outputs
    fir: [4]Fir = @splat(.{}),
    out_l: i32 = 0,
    out_r: i32 = 0,
    /// the samples in a row that took and wrote only zeros
    silent: i64 = 0,

    fn ringAt(r: *const Reverb, offset: u32) u32 {
        const esa: i32 = @intCast(r.esa);
        const size = @as(i32, @intCast(r.eea)) - esa + 1;
        var at = @as(i32, @intCast(r.work)) +% @as(i32, @bitCast(offset)) -% esa;
        if (at >= size) at -= size;
        if (at < 0 or at >= size) at = @mod(at, size);
        return r.esa + @as(u32, @intCast(at));
    }

    fn length(r: *const Reverb) i64 {
        return @as(i64, r.eea) - r.esa + 1;
    }

    /// Whether `render` would give 0 for an input of 0 and change nothing but the buffer address. The other reverb may write to a common area.
    fn asleep(r: *const Reverb, other: *const Reverb) bool {
        return r.eea >= r.esa and r.silent > r.length() * 2 + 39 and
            (other.esa > r.eea or other.eea < r.esa or other.silent > other.length() * 2);
    }

    fn skip(r: *Reverb) void {
        if (!r.render_l and r.eea >= r.esa) r.work = r.ringAt(1);
        r.render_l = !r.render_l;
    }

    /// Notes a write to the halfwords from `from` to `to` of the sound memory.
    fn wakeFor(r: *Reverb, from: u32, to: u32) void {
        if (from <= r.eea and to > r.esa) r.silent = 0;
    }

    fn clearHistory(r: *Reverb) void {
        r.render_l = false;
        r.out_l = 0;
        r.out_r = 0;
        r.silent = 0;
        r.fir = @splat(.{});
    }

    fn get(r: *const Reverb, ram: *const [ram_words]u16, offset: u32) i32 {
        return @as(i16, @bitCast(ram[r.ringAt(offset) & sound_mask]));
    }

    fn put(r: *Reverb, ram: *[ram_words]u16, offset: u32, v: i32) void {
        if (v != 0) r.silent = 0;
        ram[r.ringAt(offset) & sound_mask] = @truncate(unsigned(clip16(v)));
    }

    fn render(r: *Reverb, ram: *[ram_words]u16, in_l: i32, in_r: i32) void {
        r.silent = if (in_l | in_r == 0) r.silent + 1 else 0;
        const left = r.render_l;
        r.fir[0].push(in_l);
        r.fir[1].push(in_r);
        var l: i32 = 0;
        var rr: i32 = 0;
        // a work area that ends before it starts holds no samples
        if (r.eea >= r.esa) {
            if (left) {
                l = r.side(ram, 0, r.fir[0].apply());
            } else {
                rr = r.side(ram, 1, r.fir[1].apply());
                r.work = r.ringAt(1);
            }
        }
        r.render_l = !left;
        r.fir[2].push(l);
        r.fir[3].push(rr);
        r.out_l = (if (left) r.fir[2].apply() else r.fir[2].center()) *% 2;
        r.out_r = (if (left) r.fir[3].center() else r.fir[3].apply()) *% 2;
    }

    /// The reverb of side `ch` for the filtered input.
    fn side(r: *Reverb, ram: *[ram_words]u16, ch: u32, value: i32) i32 {
        const input = (value *% r.coef[8 + ch]) >> 15;
        const iir = r.coef[0];
        const wall = r.coef[5];

        r.reflect(ram, r.addr[2 + ch], r.addr[8 + ch], input, wall, iir);
        r.reflect(ram, r.addr[10 + ch], r.addr[17 - ch], input, wall, iir);

        var out: i32 = 0;
        for ([_]u32{ 4, 6, 12, 14 }, 1..) |a, k| out +%= (r.get(ram, r.addr[a + ch]) *% r.coef[k]) >> 15;

        out = r.allPass(ram, r.addr[18 + ch], r.addr[0], r.coef[6], out);
        return r.allPass(ram, r.addr[20 + ch], r.addr[1], r.coef[7], out);
    }

    fn reflect(r: *Reverb, ram: *[ram_words]u16, to: u32, from: u32, input: i32, wall: i32, iir: i32) void {
        const before = r.get(ram, to -% 1);
        const x = input +% ((r.get(ram, from) *% wall) >> 15) -% before;
        const y: i32 = @truncate((@as(i64, x) * iir) >> 15);
        r.put(ram, to, y +% before);
    }

    fn allPass(r: *Reverb, ram: *[ram_words]u16, at: u32, delay: u32, volume: i32, in: i32) i32 {
        const past = r.get(ram, at -% delay);
        const out = in -% ((past *% volume) >> 15);
        r.put(ram, at, out);
        return @as(i32, @truncate((@as(i64, out) * volume) >> 15)) +% past;
    }

    /// Takes the core register at `reg` (0x2e0..0x33e).
    fn writeRegister(r: *Reverb, reg: u32, regs: *const [512]u16) void {
        const pair = (@as(u32, regs[(reg >> 1) & ~@as(u32, 1)] & 15) << 16) | regs[(reg >> 1) | 1];
        r.silent = 0;
        if (reg < 0x2e4) {
            // a write to ESA also sets the buffer address
            r.esa = pair;
            r.work = pair;
        } else if (reg < 0x33c) {
            r.addr[(reg - 0x2e4) >> 2] = pair;
        } else if (reg == 0x33c) {
            r.eea = (@as(u32, regs[reg >> 1] & 15) << 16) | 0xffff;
        }
    }

    fn state(r: *Reverb, s: *State) void {
        s.count(2);
        s.ints(.{ &r.work, &r.render_l });
        if (s.loading) r.silent = 0;
        for (&r.fir) |*f| f.state(s);
    }
};

const Core = struct {
    voice: [24]Voice = @splat(.{}),
    regs: [512]u16 = @splat(0),
    attr: u32 = 0,
    irqa: u32 = 0,
    tsa: u32 = 0,
    adma_ctrl: u32 = 0,
    endx: u32 = 0,
    pmon: u32 = 0,
    non: u32 = 0,
    vmixl: u32 = 0,
    vmixr: u32 = 0,
    vmixel: u32 = 0,
    vmixer: u32 = 0,
    evol_l: i32 = 0,
    evol_r: i32 = 0,
    avol_l: i32 = 0,
    avol_r: i32 = 0,
    mmix: u32 = 0,
    mvol_l: Volume = .{},
    mvol_r: Volume = .{},
    noise_level: u32 = 1,
    noise_timer: i32 = 0,
    /// the voices that are not off
    active: u32 = 0,
    adma_active: bool = false,
    adma_pos: u32 = 0,
    adma_play: u32 = 0,
    adma_write: u32 = 0,
    adma_free: i32 = 0,
    rev: Reverb = .{ .eea = 0xffff },

    fn setAdma(c: *Core, index: u5, v: u32) void {
        const active = on(v, index);
        if (active and !c.adma_active) {
            c.adma_pos = 0;
            c.adma_play = 0;
            c.adma_write = 0;
            c.adma_free = 2;
        }
        c.adma_ctrl = v;
        c.adma_active = active;
    }

    fn keyOff(c: *Core, mask: u32) void {
        for (&c.voice, 0..) |*v, i| {
            if (!on(mask, @intCast(i))) continue;
            if (v.phase != Phase.off) v.phase = Phase.release;
            v.env_full = false;
        }
    }

    fn keyOn(c: *Core, mask: u32) void {
        for (&c.voice, 0..) |*v, i| {
            if (!on(mask, @intCast(i))) continue;
            v.keyOn();
            const bit = @as(u32, 1) << @intCast(i);
            c.active |= bit;
            c.endx &= ~bit;
        }
    }

    fn state(c: *Core, s: *State) void {
        s.array(&c.regs);
        s.count(14);
        s.ints(.{ &c.attr, &c.irqa, &c.tsa, &c.adma_ctrl, &c.endx, &c.pmon, &c.vmixl, &c.vmixr, &c.mvol_l.level, &c.mvol_r.level, &c.adma_pos, &c.adma_play, &c.adma_write, &c.adma_free });
        s.flag(&c.adma_active);
        var mask: u32 = 0;
        for (&c.voice, 0..) |*v, i| {
            v.state(s);
            if (v.phase != Phase.off) mask |= @as(u32, 1) << @intCast(i);
        }
        if (s.loading) {
            c.active = mask;
            c.non = c.pair(0xc2);
            c.mmix = c.regs[0xcc];
            c.vmixel = c.pair(0xc6);
            c.vmixer = c.pair(0xca);
            for (0..48) |i| c.rev.writeRegister(@intCast(0x2e0 + i * 2), &c.regs);
        }
        if (s.old) {
            // a version 4 state has no noise, sweep or reverb state
            c.noise_level = 1;
            c.noise_timer = 0;
            c.mvol_l.stop();
            c.mvol_r.stop();
            for (&c.voice) |*v| {
                v.left.stop();
                v.right.stop();
            }
            c.rev.clearHistory();
            return;
        }
        s.count(2);
        s.ints(.{ &c.noise_level, &c.noise_timer });
        c.mvol_l.state(s);
        c.mvol_r.state(s);
        for (&c.voice) |*v| {
            v.left.state(s);
            v.right.state(s);
        }
        c.rev.state(s);
    }

    /// A voice mask that two registers hold.
    fn pair(c: *const Core, at: u32) u32 {
        return c.regs[at] | (@as(u32, c.regs[at + 1] & 0xff) << 16);
    }

    fn noiseClock(c: *Core) void {
        const shift: u5 = @intCast((c.attr >> 10) & 15);
        c.noise_timer -%= @intCast(((c.attr >> 8) & 3) + 4);
        if (c.noise_timer < 0) {
            const l = c.noise_level;
            const parity = ((l >> 15) ^ (l >> 12) ^ (l >> 11) ^ (l >> 10) ^ 1) & 1;
            c.noise_level = ((l << 1) | parity) & 0xffff;
            c.noise_timer +%= @as(i32, 0x20000) >> shift;
            if (c.noise_timer < 0) c.noise_timer +%= @as(i32, 0x20000) >> shift;
        }
    }
};

pub const Spu2 = struct {
    core: [2]Core = @splat(.{}),
    common: [80]u16 = @splat(0),
    output: [2048]f32 = @splat(0),
    output_at: u32 = 0,
    clocks: i64 = 0,
    irq_info: u32 = 0,
    ram: [ram_words]u16 = @splat(0),
    /// the samples for the host since it took them last
    audio: [65536]f32 = @splat(0),
    audio_count: u32 = 0,

    /// A write to the common area of core `i` at offset `r` other than MVOL.
    fn writeCommon(x: *Spu2, i: u32, r: u32, value: u32) void {
        const v = signed(value);
        const c = &x.core[i];
        switch (r) {
            0, 2 => {},
            4 => c.evol_l = v,
            6 => c.evol_r = v,
            8 => c.avol_l = v,
            10 => c.avol_r = v,
            else => if (r >= 0x14) {
                c.rev.coef[(r - 0x14) >> 1] = v;
            },
        }
    }

    /// The IOP clocks before the next AutoDMA request, or before the next sample when an SPU2 interrupt is enabled.
    pub fn nextEvent(x: *const Spu2) i64 {
        const irq = on(x.core[0].attr | x.core[1].attr, 6);
        const active = x.core[0].active | x.core[1].active != 0 or x.core[0].adma_active or x.core[1].adma_active;
        var soonest: i64 = 1 << 40;
        if (irq and active) soonest = sample_clocks - x.clocks;
        for (&x.core) |*c| {
            if (!c.adma_active) continue;
            if (c.adma_free > 0) return 1;
            soonest = @min(soonest, (256 - @as(i64, c.adma_pos)) * sample_clocks - x.clocks);
        }
        return @max(soonest, 1);
    }

    pub fn state(x: *Spu2, s: *State) void {
        s.section("spu2");
        s.array(&x.ram);
        s.array(&x.common);
        s.array(&x.output);
        s.count(3);
        s.ints(.{ &x.irq_info, &x.output_at, &x.clocks });
        for (&x.core, 0..) |*c, i| {
            c.state(s);
            if (s.loading) {
                for (0..20) |r| x.writeCommon(@intCast(i), @intCast(r * 2), x.common[i * 20 + r]);
            }
        }
    }
};

// ---- registers ----

pub fn read(m: *Machine, a: u32, size: u32) u32 {
    if (size == 4) {
        const low = read16(m, a);
        return low | (read16(m, a + 2) << 16);
    }
    return read16(m, a & ~@as(u32, 1));
}

pub fn write(m: *Machine, a: u32, size: u32, v: u32) void {
    if (size == 4) {
        write16(m, a, v & 0xffff);
        write16(m, a + 2, v >> 16);
    } else {
        write16(m, a & ~@as(u32, 1), v & 0xffff);
    }
}

fn read16(m: *Machine, a: u32) u32 {
    const x = &m.spu2;
    const o = (a -% 0x1f900000) & 0x7ff;
    if (o >= 0x760) {
        if (o == 0x7c2) return x.irq_info;
        if (o < 0x7b0) {
            const r = (o - 0x760) % 0x28;
            const c = &x.core[(o - 0x760) / 0x28];
            if (r == 0x10) return unsigned(c.mvol_l.level) & 0xffff;
            if (r == 0x12) return unsigned(c.mvol_r.level) & 0xffff;
        }
        return x.common[(o - 0x760) >> 1];
    }
    const i = o >> 10;
    const c = &x.core[i];
    const r = o & 0x3ff;
    if (r < 0x180) return c.voice[r >> 4].read((r >> 1) & 7);
    if (r >= 0x1c0 and r < 0x2e0) {
        const v = &c.voice[(r - 0x1c0) / 12];
        const addr = switch (((r - 0x1c0) % 12) >> 2) {
            0 => v.ssa,
            1 => v.lsa,
            else => v.nax,
        };
        return if (r & 2 == 0) addr >> 16 else addr & 0xffff;
    }
    return switch (r) {
        0x19a => c.attr,
        0x19c => c.irqa >> 16,
        0x19e => c.irqa & 0xffff,
        0x1a8 => c.tsa >> 16,
        0x1aa => c.tsa & 0xffff,
        0x1ac => readTransfer(m, i),
        0x1b0 => c.adma_ctrl,
        0x340 => c.endx & 0xffff,
        0x342 => c.endx >> 16,
        // STATX: bit 7 reports that the core takes data
        0x344 => 0x80,
        else => c.regs[r >> 1],
    };
}

/// Replaces the upper half of `old`, of the bits `mask`, or the lower half.
fn setHalf(old: *u32, v: u32, high: bool, mask: u32) void {
    old.* = if (high) ((v & mask) << 16) | (old.* & 0xffff) else (old.* & (mask << 16)) | v;
}

fn write16(m: *Machine, a: u32, v: u32) void {
    const x = &m.spu2;
    const o = (a -% 0x1f900000) & 0x7ff;
    if (o >= 0x760) {
        x.common[(o - 0x760) >> 1] = @truncate(v);
        if (o < 0x7b0) {
            const i = (o - 0x760) / 0x28;
            const r = (o - 0x760) % 0x28;
            if (r == 0) x.core[i].mvol_l.write(v);
            if (r == 2) x.core[i].mvol_r.write(v);
            x.writeCommon(i, r, v);
        }
        return;
    }
    const i = o >> 10;
    const c = &x.core[i];
    const r = o & 0x3ff;
    c.regs[r >> 1] = @truncate(v);
    if (r < 0x180) return c.voice[r >> 4].write((r >> 1) & 7, v);
    if (r >= 0x1c0 and r < 0x2e0) {
        const voice = &c.voice[(r - 0x1c0) / 12];
        const high = r & 2 == 0;
        switch (((r - 0x1c0) % 12) >> 2) {
            0 => setHalf(&voice.ssa, v, high, 15),
            1 => {
                setHalf(&voice.lsa, v, high, 15);
                voice.lsa_set = true;
            },
            else => setHalf(&voice.nax, v, high, 15),
        }
        return;
    }
    const high = r & 2 != 0;
    switch (r) {
        0x180, 0x182 => setHalf(&c.pmon, v, high, 0xff),
        0x184, 0x186 => setHalf(&c.non, v, high, 0xff),
        0x188, 0x18a => setHalf(&c.vmixl, v, high, 0xff),
        0x18c, 0x18e => setHalf(&c.vmixel, v, high, 0xff),
        0x190, 0x192 => setHalf(&c.vmixr, v, high, 0xff),
        0x194, 0x196 => setHalf(&c.vmixer, v, high, 0xff),
        0x198 => c.mmix = v,
        0x19a => {
            c.attr = v;
            // clearing the interrupt enable acknowledges the interrupt
            if (!on(v, 6)) x.irq_info &= ~(@as(u32, 4) << @intCast(i));
        },
        0x19c => setHalf(&c.irqa, v, true, 15),
        0x19e => setHalf(&c.irqa, v, false, 15),
        0x1a0 => c.keyOn(v),
        0x1a2 => c.keyOn((v & 0xff) << 16),
        0x1a4 => c.keyOff(v),
        0x1a6 => c.keyOff((v & 0xff) << 16),
        0x1a8 => setHalf(&c.tsa, v, true, 15),
        0x1aa => setHalf(&c.tsa, v, false, 15),
        0x1ac => writeTransfer(m, i, v),
        0x1b0 => c.setAdma(@intCast(i), v),
        0x340, 0x342 => c.endx = 0,
        else => if (r >= 0x2e0 and r < 0x340) {
            c.rev.writeRegister(r, &c.regs);
            x.core[i ^ 1].rev.silent = 0;
        },
    }
}

// ---- transfers ----

fn wake(x: *Spu2, from: u32, to: u32) void {
    for (&x.core) |*c| c.rev.wakeFor(from, to);
}

/// Stores an AutoDMA block of 256 left and 256 right samples.
pub fn admaBlock(m: *Machine, i: u32, from: u32) void {
    const x = &m.spu2;
    const c = &x.core[i];
    const at = 0x2000 + i * 0x400 + c.adma_write * 0x100;
    for (0..256) |k| {
        const o: u32 = @intCast(k * 2);
        x.ram[at + k] = iop.read(m, u16, from +% o);
        x.ram[at + 0x200 + k] = iop.read(m, u16, from +% 512 +% o);
    }
    wake(x, at, at + 0x300);
    c.adma_write ^= 1;
    c.adma_free -= 1;
}

pub fn writeTransfer(m: *Machine, i: u32, v: u32) void {
    const x = &m.spu2;
    const at = x.core[i].tsa;
    checkIrq(m, at, 1);
    x.ram[at & sound_mask] = @truncate(v);
    if (v != 0) wake(x, at, at + 1);
    x.core[i].tsa = (at + 1) & sound_mask;
}

pub fn readTransfer(m: *Machine, i: u32) u32 {
    const x = &m.spu2;
    const at = x.core[i].tsa;
    checkIrq(m, at, 1);
    x.core[i].tsa = (at + 1) & sound_mask;
    return x.ram[at & sound_mask];
}

/// Raises the interrupt of a core whose address is in the range.
inline fn checkIrq(m: *Machine, at: u32, length: u32) void {
    const x = &m.spu2;
    if (!on(x.core[0].attr | x.core[1].attr, 6)) return;
    for (&x.core, 0..) |*c, i| {
        const bit = @as(u32, 4) << @intCast(i);
        if (on(c.attr, 6) and c.irqa >= at and c.irqa < at + length and x.irq_info & bit == 0) {
            x.irq_info |= bit;
            iopio.raise(m, iopio.irq_spu2);
        }
    }
}

// ---- output ----

pub fn advance(m: *Machine, clocks: i64) void {
    const x = &m.spu2;
    x.clocks += clocks;
    while (x.clocks >= sample_clocks) {
        x.clocks -= sample_clocks;
        sample(m);
    }
}

fn decode(m: *Machine, v: *Voice) void {
    checkIrq(m, v.nax, 8);
    v.decode(&m.spu2.ram);
}

/// The next sample of a voice before the volume. With `noise` it plays the noise in place of its samples, which still advance. A `silent` voice advances and gives 0.
fn voiceClock(m: *Machine, v: *Voice, modulation: ?i32, noise: ?i32, silent: bool) i32 {
    if (v.pending_decode) {
        v.pending_decode = false;
        decode(m, v);
    }
    var step = v.pitch;
    if (modulation) |previous| step = unsigned(@truncate((@as(i64, signed(step)) * (previous + 0x8000)) >> 15)) & 0xffff;
    v.counter += @min(step, 0x3fff);
    v.index += v.counter >> 12;
    v.counter &= 0xfff;
    while (v.index >= 28) {
        v.index -= 28;
        v.endBlock();
        decode(m, v);
    }
    if (!v.env_full) v.envelope();
    if (silent or v.env == 0) return 0;
    if (noise) |level| return (level * v.env) >> 15;
    return (v.interpolate() *% v.env) >> 15;
}

/// A left and a right level.
const Pair = @Vector(2, i64);

fn scale(x: Pair, l: i32, r: i32) Pair {
    return (x * Pair{ l, r }) >> @splat(15);
}

fn gate(x: Pair, mmix: u32, l: u32, r: u32) Pair {
    return .{ if (mmix & l != 0) x[0] else 0, if (mmix & r != 0) x[1] else 0 };
}

fn sample(m: *Machine) void {
    const x = &m.spu2;
    var sum: Pair = .{ 0, 0 };
    for (&x.core, 0..) |*c, ci| {
        // the core input: core 1 takes the output of core 0
        const in = scale(sum, c.avol_l, c.avol_r);
        const mmix = c.mmix;
        var dry = gate(in, mmix, sin_l, sin_r);
        if (c.mvol_l.sweeping) c.mvol_l.clock();
        if (c.mvol_r.sweeping) c.mvol_r.clock();
        const effect = on(c.attr, 7);
        if (c.active == 0 and !c.adma_active and !effect) {
            sum = scale(dry, c.mvol_l.level, c.mvol_r.level);
            continue;
        }
        var wet: Pair = if (effect) gate(in, mmix, sin_el, sin_er) else .{ 0, 0 };
        if (c.active != 0) voices(m, c, &dry, &wet);
        if (c.adma_active) {
            const at = 0x2000 + ci * 0x400 + c.adma_play * 0x100 + c.adma_pos;
            const data = Pair{ @as(i16, @bitCast(x.ram[at])), @as(i16, @bitCast(x.ram[at + 0x200])) };
            dry += gate(data, mmix, min_l, min_r);
            if (effect) wet += gate(data, mmix, min_el, min_er);
            c.adma_pos += 1;
            if (c.adma_pos == 0x100) {
                c.adma_pos = 0;
                c.adma_play ^= 1;
                if (c.adma_free < 2) c.adma_free += 1;
            }
        }
        sum = scale(dry, c.mvol_l.level, c.mvol_r.level);
        if (effect) {
            if (wet[0] | wet[1] == 0 and c.rev.asleep(&x.core[ci ^ 1].rev)) {
                c.rev.skip();
            } else {
                c.rev.render(&x.ram, clip16(wet[0]), clip16(wet[1]));
                sum += (Pair{ c.rev.out_l, c.rev.out_r } * Pair{ c.evol_l, c.evol_r }) >> @splat(15);
            }
        }
    }
    const at = x.output_at;
    for (0..2) |k| x.output[at + k] = @as(f32, @floatFromInt(clip16(sum[k]))) / 32768.0;
    x.output_at = at + 2;
    if (x.output_at == x.output.len) {
        x.output_at = 0;
        if (x.audio_count <= x.audio.len - x.output.len) {
            x.audio[x.audio_count..][0..x.output.len].* = x.output;
            x.audio_count += x.output.len;
        }
    }
}

/// Adds the voices of a core to its dry and wet levels.
fn voices(m: *Machine, c: *Core, dry: *Pair, wet: *Pair) void {
    const mmix = c.mmix;
    const effect = on(c.attr, 7);
    var left = c.active;
    const pmon = c.pmon;
    const non = c.non;
    // the noise runs while the core has voices playing
    c.noiseClock();
    const noise = signed(c.noise_level);
    const vl = if (mmix & msnd_l != 0) c.vmixl else 0;
    const vr = if (mmix & msnd_r != 0) c.vmixr else 0;
    const vel = if (effect and mmix & msnd_el != 0) c.vmixel else 0;
    const ver = if (effect and mmix & msnd_er != 0) c.vmixer else 0;
    var previous: i32 = 0;
    for (&c.voice, 0..) |*v, i| {
        if (left == 0) break;
        const bit = @as(u32, 1) << @intCast(i);
        if (left & bit == 0) {
            previous = 0;
            continue;
        }
        left &= ~bit;
        // the next voice may take the sample for its pitch
        const silent = v.left.level == 0 and v.right.level == 0 and pmon & (bit << 1) == 0;
        const s = voiceClock(m, v, if (pmon & bit != 0 and i > 0) previous else null, if (non & bit != 0) noise else null, silent);
        if (v.phase == Phase.off) c.active &= ~bit;
        if (v.end_reached) {
            v.end_reached = false;
            c.endx |= bit;
        }
        previous = s;
        const out = Pair{ (s *% v.left.level) >> 15, (s *% v.right.level) >> 15 };
        if (vl & bit != 0) dry[0] += out[0];
        if (vr & bit != 0) dry[1] += out[1];
        if (vel & bit != 0) wet[0] += out[0];
        if (ver & bit != 0) wet[1] += out[1];
        if (v.left.sweeping) v.left.clock();
        if (v.right.sweeping) v.right.clock();
    }
}
