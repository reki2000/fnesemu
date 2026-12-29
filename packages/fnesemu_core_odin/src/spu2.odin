// The SPU2: two cores of 24 voices that share 2 MiB of sound memory. The sources of its behavior are named in spu2.dart.
package ps2

@(private = "file")
SAMPLE_CLOCKS :: i64(768)
@(private = "file")
SOUND_MASK :: 0xfffff
SPU_RAM_WORDS :: SOUND_MASK + 1

@(private = "file")
Sound_Ram :: [SPU_RAM_WORDS]u16

@(private = "file", rodata)
adpcm1 := [8]i32{0, 60, 115, 98, 122, 122, 122, 122}
@(private = "file", rodata)
adpcm2 := [8]i32{0, 0, -52, -55, -60, -60, -60, -60}
@(private = "file", rodata)
half_band := [10]i64{-0x0001, 0x0002, -0x000a, 0x0023, -0x0067, 0x010a, -0x0268, 0x0534, -0x0b90, 0x2806}

// The switches of MMIX.
@(private = "file")
Mix :: enum u32 {
	Sin_Er,
	Sin_El,
	Sin_R,
	Sin_L,
	Min_Er,
	Min_El,
	Min_R,
	Min_L,
	Msnd_Er,
	Msnd_El,
	Msnd_R,
	Msnd_L,
}

@(private = "file")
Mmix :: bit_set[Mix;u32]

@(private = "file")
clip16 :: proc "contextless" (v: i64) -> i32 {
	return i32(clamp(v, -0x8000, 0x7fff))
}

@(private = "file")
env_cycles_of :: proc "contextless" (shift: u32) -> i32 {
	return shift > 11 ? 1 << (shift - 11) : 1
}

// A halfword register as the signed number it holds.
@(private = "file")
signed :: #force_inline proc "contextless" (v: u32) -> i32 {
	return i32(i16(v))
}

// A volume register with its level, which may sweep.
@(private = "file")
Volume :: struct {
	reg:           u32,
	level, cycles: i32,
	sweeping:      bool,
}

@(private = "file")
volume_write :: proc(x: ^Volume, v: u32) {
	x.reg = v
	x.cycles = 0
	x.sweeping = on(v, 15)
	if !x.sweeping do x.level = signed(v << 1)
}

@(private = "file")
volume_stop :: proc(x: ^Volume) {
	x.sweeping = false
	x.cycles = 0
}

@(private = "file")
volume_state :: proc(x: ^Volume, s: ^State) {
	st_count(s, 4)
	st_int(s, &x.reg)
	st_ints(s, &x.level, &x.cycles)
	st_int(s, &x.sweeping)
}

// One sweep step for a sample.
@(private = "file")
volume_clock :: proc(x: ^Volume) {
	v := x.reg
	rate := v & 0x7f
	exponential, decrease, negative := on(v, 14), on(v, 13), on(v, 12)
	shift := rate >> 2
	period := env_cycles_of(shift)
	l := x.level
	if exponential && !decrease && (l > 0x6000 || l < -0x6000) do period <<= 2
	x.cycles += 1
	if x.cycles < period do return
	x.cycles = 0
	up := shift < 11 ? 11 - shift : 0
	low_rate := i32(rate & 3)
	step: i32
	if exponential && decrease {
		// the level decays toward 0
		step = (((-8 + low_rate) << up) * l) >> 15
		if step == 0 do step = l > 0 ? -1 : l < 0 ? 1 : 0
	} else {
		step = 7 - low_rate
		if decrease != negative do step = ~step
		step <<= up
	}
	before := l
	l = clamp(l + step, -0x8000, 0x7fff)
	if decrease && ((before >= 0 && l <= 0) || (before <= 0 && l >= 0)) {
		l = 0
		x.sweeping = false
	} else if l == 0x7fff || l == -0x8000 {
		x.sweeping = false
	}
	x.level = l
}

@(private = "file")
Phase :: enum u32 {
	Off,
	Attack,
	Decay,
	Sustain,
	Release,
}

@(private = "file")
Voice :: struct {
	left, right:    Volume,
	pitch:          u32,
	adsr1, adsr2:   u32,
	env:            i32,
	ssa, lsa, nax:  u32,
	lsa_set:        bool,
	phase:          Phase,
	end_reached:    bool,
	env_cycles:     i32,
	// the envelope is full and each step would leave it so
	env_full:       bool,
	counter, index: u32,
	hist1, hist2:   i32,
	flags:          u32,
	pending_decode: bool,
	// 4 samples of the block before, then the 28 of this block
	samples:        [32]i32,
}

@(private = "file")
voice_write :: proc(v: ^Voice, r, value: u32) {
	v.env_full = false
	switch r {
	case 0: volume_write(&v.left, value)
	case 1: volume_write(&v.right, value)
	case 2: v.pitch = value
	case 3: v.adsr1 = value
	case 4: v.adsr2 = value
	case 5: v.env = i32(value & 0x7fff)
	case 6: v.left.level = signed(value)
	case: v.right.level = signed(value)
	}
}

@(private = "file")
voice_read :: proc(v: ^Voice, r: u32) -> u32 {
	switch r {
	case 0: return v.left.reg
	case 1: return v.right.reg
	case 2: return v.pitch
	case 3: return v.adsr1
	case 4: return v.adsr2
	case 5: return u32(v.env)
	case 6: return u32(v.left.level) & 0xffff
	}
	return u32(v.right.level) & 0xffff
}

@(private = "file")
voice_key_on :: proc(v: ^Voice) {
	v.nax = v.ssa
	v.lsa_set, v.env_full, v.end_reached = false, false, false
	v.counter, v.index = 0, 0
	v.hist1, v.hist2 = 0, 0
	v.samples = {}
	v.env, v.env_cycles = 0, 0
	v.phase = .Attack
	v.pending_decode = true
}

@(private = "file")
voice_state :: proc(v: ^Voice, s: ^State) {
	st_count(s, 18)
	st_ints(s, &v.left.reg, &v.right.reg, &v.pitch, &v.adsr1, &v.adsr2)
	st_ints(s, &v.env, &v.left.level, &v.right.level)
	st_ints(s, &v.ssa, &v.lsa, &v.nax)
	st_int(s, &v.phase)
	st_int(s, &v.env_cycles)
	st_ints(s, &v.counter, &v.index)
	st_ints(s, &v.hist1, &v.hist2)
	st_int(s, &v.flags)
	st_flags(s, &v.lsa_set, &v.end_reached, &v.pending_decode)
	st_array(s, v.samples[:])
	if s.loading do v.env_full = false
}

// The end flag of a block takes effect after its samples: the voice goes on at the loop address, and without the repeat flag it goes silent.
@(private = "file")
end_block :: proc(v: ^Voice) {
	if v.flags & 1 == 0 do return
	v.end_reached = true
	v.nax = v.lsa
	if v.flags & 2 == 0 {
		v.phase = .Release
		v.env = 0
		v.env_full = false
	}
}

@(private = "file")
envelope :: proc(v: ^Voice) {
	switch v.phase {
	case .Attack:
		env_step(v, v.adsr1 >> 8 & 0x7f, false, on(v.adsr1, 15))
		if v.env >= 0x7fff {
			v.env = 0x7fff
			v.phase = .Decay
		}
	case .Decay:
		env_step(v, (v.adsr1 >> 4 & 15) << 2, true, true)
		if v.env <= i32((v.adsr1 & 15) + 1) << 11 do v.phase = .Sustain
	case .Sustain:
		rate := v.adsr2 >> 6 & 0x7f
		env_step(v, rate, on(v.adsr2, 14), on(v.adsr2, 15))
		// a linear increase with a step on every sample
		v.env_full = v.env == 0x7fff && v.adsr2 & 0xc000 == 0 && rate < 48
	case .Release:
		env_step(v, (v.adsr2 & 31) << 2, true, on(v.adsr2, 5))
		if v.env == 0 do v.phase = .Off
	case .Off:
	}
}

@(private = "file")
env_step :: proc(v: ^Voice, rate: u32, decrease, exponential: bool) {
	shift := rate >> 2
	period := env_cycles_of(shift)
	if exponential && !decrease && v.env > 0x6000 do period <<= 2
	v.env_cycles += 1
	if v.env_cycles < period do return
	v.env_cycles = 0
	low_rate := i32(rate & 3)
	step := decrease ? -8 + low_rate : 7 - low_rate
	if shift < 11 do step <<= 11 - shift
	if exponential && decrease do step = (step * v.env) >> 15
	v.env = clamp(v.env + step, 0, 0x7fff)
}

// Decodes the block at `nax` into the samples.
@(private = "file")
decode_block :: proc(v: ^Voice, ram: ^Sound_Ram) {
	nax := v.nax
	header := u32(ram[nax])
	flags := header >> 8
	if on(flags, 2) && !v.lsa_set do v.lsa = nax
	shift := header & 15
	if shift > 12 do shift = 9
	f := header >> 4 & 7
	c1, c2 := adpcm1[f], adpcm2[f]
	copy(v.samples[0:4], v.samples[28:32])
	h1, h2 := v.hist1, v.hist2
	at := nax
	out := 4
	for _ in 0 ..< 7 {
		at = (at + 1) & SOUND_MASK
		word := u32(ram[at])
		for _ in 0 ..< 4 {
			nibble := signed(word << 12)
			word >>= 4
			x := clamp(nibble >> shift + (c1 * h1 + c2 * h2 + 32) >> 6, -0x8000, 0x7fff)
			v.samples[out] = x
			out += 1
			h2, h1 = h1, x
		}
	}
	v.hist1, v.hist2 = h1, h2
	v.nax = (nax + 8) & SOUND_MASK
	v.flags = flags
}

@(private = "file")
interpolate :: proc(v: ^Voice) -> i32 {
	i := v.index + 4
	g := v.counter >> 4 & 0xff
	return (gauss_table[0xff - g] * v.samples[i - 3] + gauss_table[0x1ff - g] * v.samples[i - 2] + gauss_table[0x100 + g] * v.samples[i - 1] + gauss_table[g] * v.samples[i]) >> 15
}

// The 39-tap half-band filter of the reverb. It holds the samples twice in a row, so that a filter reads them without a wrap.
@(private = "file")
Fir :: struct {
	buf: [78]i32,
	at:  u32,
}

@(private = "file")
fir_push :: proc(x: ^Fir, v: i32) {
	x.buf[x.at] = v
	x.buf[x.at + 39] = v
	x.at = x.at == 38 ? 0 : x.at + 1
}

// The filter when every value at an even distance from the last one is 0.
@(private = "file")
fir_center :: proc(x: ^Fir) -> i32 {
	return i32(0x4000 * i64(x.buf[x.at + 19]) / 0x8000)
}

@(private = "file")
fir_apply :: proc(x: ^Fir) -> i32 {
	window := x.buf[x.at:][:39]
	sum := 0x4000 * i64(window[19])
	for k, t in half_band do sum += k * i64(window[2 * t] + window[38 - 2 * t])
	return i32(sum / 0x8000)
}

@(private = "file")
fir_state :: proc(x: ^Fir, s: ^State) {
	st_count(s, 39)
	for i in 0 ..< 39 {
		st_int(s, &x.buf[i])
		x.buf[i + 39] = x.buf[i]
	}
	x.at = u32(st_length(s, int(x.at), 38))
}

@(private = "file")
Reverb :: struct {
	addr:         [22]u32,
	coef:         [10]i32,
	esa, eea:     u32,
	work:         u32,
	render_l:     bool,
	// the filters of the left and the right input, then of the outputs
	fir:          [4]Fir,
	out_l, out_r: i32,
	// the samples in a row that took and wrote only zeros
	silent:       i64,
}

@(private = "file")
ring_at :: proc(r: ^Reverb, offset: u32) -> u32 {
	esa := i32(r.esa)
	size := i32(r.eea) - esa + 1
	at := i32(r.work) + i32(offset) - esa
	if at >= size do at -= size
	if at < 0 || at >= size do at %%= size
	return r.esa + u32(at)
}

@(private = "file")
area_length :: proc(r: ^Reverb) -> i64 {
	return i64(r.eea) - i64(r.esa) + 1
}

// Whether `render` would give 0 for an input of 0 and change nothing but the buffer address. The other reverb may write to a common area.
@(private = "file")
asleep :: proc(r, other: ^Reverb) -> bool {
	return r.eea >= r.esa && r.silent > area_length(r) * 2 + 39 && (other.esa > r.eea || other.eea < r.esa || other.silent > area_length(other) * 2)
}

@(private = "file")
skip_render :: proc(r: ^Reverb) {
	if !r.render_l && r.eea >= r.esa do r.work = ring_at(r, 1)
	r.render_l = !r.render_l
}

@(private = "file")
reverb_get :: proc(r: ^Reverb, ram: ^Sound_Ram, offset: u32) -> i32 {
	return i32(i16(ram[ring_at(r, offset) & SOUND_MASK]))
}

@(private = "file")
reverb_put :: proc(r: ^Reverb, ram: ^Sound_Ram, offset: u32, v: i32) {
	if v != 0 do r.silent = 0
	ram[ring_at(r, offset) & SOUND_MASK] = u16(clip16(i64(v)))
}

@(private = "file")
render :: proc(r: ^Reverb, ram: ^Sound_Ram, in_l, in_r: i32) {
	r.silent = in_l | in_r == 0 ? r.silent + 1 : 0
	left := r.render_l
	fir_push(&r.fir[0], in_l)
	fir_push(&r.fir[1], in_r)
	out: [2]i32
	// a work area that ends before it starts holds no samples
	if r.eea >= r.esa {
		if left {
			out.x = reverb_side(r, ram, 0, fir_apply(&r.fir[0]))
		} else {
			out.y = reverb_side(r, ram, 1, fir_apply(&r.fir[1]))
			r.work = ring_at(r, 1)
		}
	}
	r.render_l = !left
	fir_push(&r.fir[2], out.x)
	fir_push(&r.fir[3], out.y)
	r.out_l = (left ? fir_apply(&r.fir[2]) : fir_center(&r.fir[2])) * 2
	r.out_r = (left ? fir_center(&r.fir[3]) : fir_apply(&r.fir[3])) * 2
}

// The reverb of side `ch` for the filtered input.
@(private = "file")
reverb_side :: proc(r: ^Reverb, ram: ^Sound_Ram, ch: u32, value: i32) -> i32 {
	input := (value * r.coef[8 + ch]) >> 15
	iir, wall := r.coef[0], r.coef[5]

	reflect(r, ram, r.addr[2 + ch], r.addr[8 + ch], input, wall, iir)
	reflect(r, ram, r.addr[10 + ch], r.addr[17 - ch], input, wall, iir)

	out: i32
	for a, k in ([4]u32{4, 6, 12, 14}) do out += (reverb_get(r, ram, r.addr[a + ch]) * r.coef[k + 1]) >> 15

	out = all_pass(r, ram, r.addr[18 + ch], r.addr[0], r.coef[6], out)
	return all_pass(r, ram, r.addr[20 + ch], r.addr[1], r.coef[7], out)
}

@(private = "file")
reflect :: proc(r: ^Reverb, ram: ^Sound_Ram, to, from: u32, input, wall, iir: i32) {
	before := reverb_get(r, ram, to - 1)
	x := input + (reverb_get(r, ram, from) * wall) >> 15 - before
	y := i32((i64(x) * i64(iir)) >> 15)
	reverb_put(r, ram, to, y + before)
}

@(private = "file")
all_pass :: proc(r: ^Reverb, ram: ^Sound_Ram, at, delay: u32, volume, input: i32) -> i32 {
	past := reverb_get(r, ram, at - delay)
	out := input - (past * volume) >> 15
	reverb_put(r, ram, at, out)
	return i32((i64(out) * i64(volume)) >> 15) + past
}

// Takes the core register at `reg` (0x2e0..0x33e).
@(private = "file")
reverb_write :: proc(r: ^Reverb, reg: u32, regs: ^[512]u16) {
	pair := u32(regs[(reg >> 1) &~ 1] & 15) << 16 | u32(regs[(reg >> 1) | 1])
	r.silent = 0
	switch {
	case reg < 0x2e4:
		// a write to ESA also sets the buffer address
		r.esa, r.work = pair, pair
	case reg < 0x33c: r.addr[(reg - 0x2e4) >> 2] = pair
	case reg == 0x33c: r.eea = u32(regs[reg >> 1] & 15) << 16 | 0xffff
	}
}

@(private = "file")
reverb_state :: proc(r: ^Reverb, s: ^State) {
	st_count(s, 2)
	st_int(s, &r.work)
	st_int(s, &r.render_l)
	if s.loading do r.silent = 0
	for &f in r.fir do fir_state(&f, s)
}

@(private = "file")
Core :: struct {
	voice:                        [24]Voice,
	regs:                         [512]u16,
	attr, irqa, tsa:              u32,
	adma_ctrl, endx:              u32,
	pmon, non:                    u32,
	vmixl, vmixr, vmixel, vmixer: u32,
	evol_l, evol_r:               i32,
	avol_l, avol_r:               i32,
	mmix:                         u32,
	mvol_l, mvol_r:               Volume,
	noise_level:                  u32,
	noise_timer:                  i32,
	// the voices that are not off
	active:                       u32,
	adma_active:                  bool,
	adma_pos:                     u32,
	adma_play:                    u32,
	adma_write:                   u32,
	adma_free:                    i32,
	rev:                          Reverb,
}

@(private = "file")
set_adma :: proc(c: ^Core, index, v: u32) {
	active := on(v, index)
	if active && !c.adma_active {
		c.adma_pos, c.adma_play, c.adma_write = 0, 0, 0
		c.adma_free = 2
	}
	c.adma_ctrl = v
	c.adma_active = active
}

@(private = "file")
key_off :: proc(c: ^Core, mask: u32) {
	for &v, i in c.voice {
		if !on(mask, u32(i)) do continue
		if v.phase != .Off do v.phase = .Release
		v.env_full = false
	}
}

@(private = "file")
key_on :: proc(c: ^Core, mask: u32) {
	for &v, i in c.voice {
		if !on(mask, u32(i)) do continue
		voice_key_on(&v)
		bit := u32(1) << u32(i)
		c.active |= bit
		c.endx &~= bit
	}
}

// A voice mask that two registers hold.
@(private = "file")
voice_mask :: proc(c: ^Core, at: u32) -> u32 {
	return u32(c.regs[at]) | u32(c.regs[at + 1] & 0xff) << 16
}

@(private = "file")
core_state :: proc(c: ^Core, s: ^State) {
	st_array(s, c.regs[:])
	st_count(s, 14)
	st_ints(s, &c.attr, &c.irqa, &c.tsa, &c.adma_ctrl, &c.endx, &c.pmon, &c.vmixl, &c.vmixr)
	st_ints(s, &c.mvol_l.level, &c.mvol_r.level)
	st_ints(s, &c.adma_pos, &c.adma_play, &c.adma_write)
	st_int(s, &c.adma_free)
	st_flag(s, &c.adma_active)
	mask: u32
	for &v, i in c.voice {
		voice_state(&v, s)
		if v.phase != .Off do mask |= 1 << u32(i)
	}
	if s.loading {
		c.active = mask
		c.non = voice_mask(c, 0xc2)
		c.mmix = u32(c.regs[0xcc])
		c.vmixel = voice_mask(c, 0xc6)
		c.vmixer = voice_mask(c, 0xca)
		for i in u32(0) ..< 48 do reverb_write(&c.rev, 0x2e0 + i * 2, &c.regs)
	}
	if s.old {
		// a version 4 state has no noise, sweep or reverb state
		c.noise_level, c.noise_timer = 1, 0
		volume_stop(&c.mvol_l)
		volume_stop(&c.mvol_r)
		for &v in c.voice {
			volume_stop(&v.left)
			volume_stop(&v.right)
		}
		r := &c.rev
		r.render_l, r.out_l, r.out_r, r.silent, r.fir = false, 0, 0, 0, {}
		return
	}
	st_count(s, 2)
	st_int(s, &c.noise_level)
	st_int(s, &c.noise_timer)
	volume_state(&c.mvol_l, s)
	volume_state(&c.mvol_r, s)
	for &v in c.voice {
		volume_state(&v.left, s)
		volume_state(&v.right, s)
	}
	reverb_state(&c.rev, s)
}

@(private = "file")
noise_clock :: proc(c: ^Core) {
	shift := c.attr >> 10 & 15
	c.noise_timer -= i32((c.attr >> 8 & 3) + 4)
	if c.noise_timer < 0 {
		l := c.noise_level
		parity := (l >> 15 ~ l >> 12 ~ l >> 11 ~ l >> 10 ~ 1) & 1
		c.noise_level = (l << 1 | parity) & 0xffff
		c.noise_timer += 0x20000 >> shift
		if c.noise_timer < 0 do c.noise_timer += 0x20000 >> shift
	}
}

Spu2 :: struct {
	core:        [2]Core,
	common:      [80]u16,
	output:      [2048]f32,
	output_at:   u32,
	clocks:      i64,
	irq_info:    u32,
	ram:         Sound_Ram,
	// the samples for the host since it took them last
	audio:       [65536]f32,
	audio_count: u32,
}

spu2_power_on :: proc(x: ^Spu2) {
	for &c in x.core {
		c.noise_level = 1
		c.rev.eea = 0xffff
	}
}

// A write to the common area of core `i` at offset `r` other than MVOL.
@(private = "file")
write_common :: proc(x: ^Spu2, i, r, value: u32) {
	v := signed(value)
	c := &x.core[i]
	switch r {
	case 0, 2:
	case 4: c.evol_l = v
	case 6: c.evol_r = v
	case 8: c.avol_l = v
	case 10: c.avol_r = v
	case: if r >= 0x14 do c.rev.coef[(r - 0x14) >> 1] = v
	}
}

// The IOP clocks before the next AutoDMA request, or before the next sample when an SPU2 interrupt is enabled.
spu2_next_event :: proc(x: ^Spu2) -> i64 {
	irq := on(x.core[0].attr | x.core[1].attr, 6)
	active := x.core[0].active | x.core[1].active != 0 || x.core[0].adma_active || x.core[1].adma_active
	soonest := i64(1) << 40
	if irq && active do soonest = SAMPLE_CLOCKS - x.clocks
	for &c in x.core {
		if !c.adma_active do continue
		if c.adma_free > 0 do return 1
		soonest = min(soonest, (256 - i64(c.adma_pos)) * SAMPLE_CLOCKS - x.clocks)
	}
	return max(soonest, 1)
}

spu2_state :: proc(x: ^Spu2, s: ^State) {
	st_section(s, "spu2")
	st_array(s, x.ram[:])
	st_array(s, x.common[:])
	st_array(s, x.output[:])
	st_count(s, 3)
	st_int(s, &x.irq_info)
	st_int(s, &x.output_at)
	st_int(s, &x.clocks)
	for &c, i in x.core {
		core_state(&c, s)
		if s.loading {
			for r in 0 ..< 20 do write_common(x, u32(i), u32(r * 2), u32(x.common[i * 20 + r]))
		}
	}
}

// ---- registers ----

spu2_read :: proc(m: ^Machine, a, size: u32) -> u32 {
	if size == 4 do return read16(m, a) | read16(m, a + 2) << 16
	return read16(m, a &~ 1)
}

spu2_write :: proc(m: ^Machine, a, size, v: u32) {
	if size == 4 {
		write16(m, a, v & 0xffff)
		write16(m, a + 2, v >> 16)
	} else {
		write16(m, a &~ 1, v & 0xffff)
	}
}

@(private = "file")
read16 :: proc(m: ^Machine, a: u32) -> u32 {
	x := &m.spu2
	o := (a - 0x1f900000) & 0x7ff
	if o >= 0x760 {
		if o == 0x7c2 do return x.irq_info
		if o < 0x7b0 {
			r := (o - 0x760) % 0x28
			c := &x.core[(o - 0x760) / 0x28]
			if r == 0x10 do return u32(c.mvol_l.level) & 0xffff
			if r == 0x12 do return u32(c.mvol_r.level) & 0xffff
		}
		return u32(x.common[(o - 0x760) >> 1])
	}
	i := o >> 10
	c := &x.core[i]
	r := o & 0x3ff
	if r < 0x180 do return voice_read(&c.voice[r >> 4], r >> 1 & 7)
	if r >= 0x1c0 && r < 0x2e0 {
		v := &c.voice[(r - 0x1c0) / 12]
		addr: u32
		switch (r - 0x1c0) % 12 >> 2 {
		case 0: addr = v.ssa
		case 1: addr = v.lsa
		case: addr = v.nax
		}
		return r & 2 == 0 ? addr >> 16 : addr & 0xffff
	}
	switch r {
	case 0x19a: return c.attr
	case 0x19c: return c.irqa >> 16
	case 0x19e: return c.irqa & 0xffff
	case 0x1a8: return c.tsa >> 16
	case 0x1aa: return c.tsa & 0xffff
	case 0x1ac: return spu2_read_transfer(m, i)
	case 0x1b0: return c.adma_ctrl
	case 0x340: return c.endx & 0xffff
	case 0x342: return c.endx >> 16
	// STATX: bit 7 reports that the core takes data
	case 0x344: return 0x80
	}
	return u32(c.regs[r >> 1])
}

// Replaces the upper half of `old`, of the bits `mask`, or the lower half.
@(private = "file")
set_half :: proc(old: ^u32, v: u32, high: bool, mask: u32) {
	old^ = high ? (v & mask) << 16 | old^ & 0xffff : old^ & (mask << 16) | v
}

@(private = "file")
write16 :: proc(m: ^Machine, a, v: u32) {
	x := &m.spu2
	o := (a - 0x1f900000) & 0x7ff
	if o >= 0x760 {
		x.common[(o - 0x760) >> 1] = u16(v)
		if o < 0x7b0 {
			i := (o - 0x760) / 0x28
			r := (o - 0x760) % 0x28
			if r == 0 do volume_write(&x.core[i].mvol_l, v)
			if r == 2 do volume_write(&x.core[i].mvol_r, v)
			write_common(x, i, r, v)
		}
		return
	}
	i := o >> 10
	c := &x.core[i]
	r := o & 0x3ff
	c.regs[r >> 1] = u16(v)
	if r < 0x180 {
		voice_write(&c.voice[r >> 4], r >> 1 & 7, v)
		return
	}
	if r >= 0x1c0 && r < 0x2e0 {
		voice := &c.voice[(r - 0x1c0) / 12]
		high := r & 2 == 0
		switch (r - 0x1c0) % 12 >> 2 {
		case 0: set_half(&voice.ssa, v, high, 15)
		case 1:
			set_half(&voice.lsa, v, high, 15)
			voice.lsa_set = true
		case: set_half(&voice.nax, v, high, 15)
		}
		return
	}
	high := r & 2 != 0
	switch r {
	case 0x180, 0x182: set_half(&c.pmon, v, high, 0xff)
	case 0x184, 0x186: set_half(&c.non, v, high, 0xff)
	case 0x188, 0x18a: set_half(&c.vmixl, v, high, 0xff)
	case 0x18c, 0x18e: set_half(&c.vmixel, v, high, 0xff)
	case 0x190, 0x192: set_half(&c.vmixr, v, high, 0xff)
	case 0x194, 0x196: set_half(&c.vmixer, v, high, 0xff)
	case 0x198: c.mmix = v
	case 0x19a:
		c.attr = v
		// clearing the interrupt enable acknowledges the interrupt
		if !on(v, 6) do x.irq_info &~= 4 << i
	case 0x19c: set_half(&c.irqa, v, true, 15)
	case 0x19e: set_half(&c.irqa, v, false, 15)
	case 0x1a0: key_on(c, v)
	case 0x1a2: key_on(c, (v & 0xff) << 16)
	case 0x1a4: key_off(c, v)
	case 0x1a6: key_off(c, (v & 0xff) << 16)
	case 0x1a8: set_half(&c.tsa, v, true, 15)
	case 0x1aa: set_half(&c.tsa, v, false, 15)
	case 0x1ac: spu2_write_transfer(m, i, v)
	case 0x1b0: set_adma(c, i, v)
	case 0x340, 0x342: c.endx = 0
	case 0x2e0 ..< 0x340:
		reverb_write(&c.rev, r, &c.regs)
		x.core[i ~ 1].rev.silent = 0
	}
}

// ---- transfers ----

// Notes a write to the halfwords from `from` to `to` of the sound memory.
@(private = "file")
wake :: proc(x: ^Spu2, from, to: u32) {
	for &c in x.core {
		if from <= c.rev.eea && to > c.rev.esa do c.rev.silent = 0
	}
}

// Stores an AutoDMA block of 256 left and 256 right samples.
spu2_adma_block :: proc(m: ^Machine, i, from: u32) {
	x := &m.spu2
	c := &x.core[i]
	at := 0x2000 + i * 0x400 + c.adma_write * 0x100
	for k in u32(0) ..< 256 {
		x.ram[at + k] = iop_read(m, u16, from + k * 2)
		x.ram[at + 0x200 + k] = iop_read(m, u16, from + 512 + k * 2)
	}
	wake(x, at, at + 0x300)
	c.adma_write ~= 1
	c.adma_free -= 1
}

spu2_write_transfer :: proc(m: ^Machine, i, v: u32) {
	x := &m.spu2
	at := x.core[i].tsa
	check_irq(m, at, 1)
	x.ram[at & SOUND_MASK] = u16(v)
	if v != 0 do wake(x, at, at + 1)
	x.core[i].tsa = (at + 1) & SOUND_MASK
}

spu2_read_transfer :: proc(m: ^Machine, i: u32) -> u32 {
	x := &m.spu2
	at := x.core[i].tsa
	check_irq(m, at, 1)
	x.core[i].tsa = (at + 1) & SOUND_MASK
	return u32(x.ram[at & SOUND_MASK])
}

// Raises the interrupt of a core whose address is in the range.
@(private = "file")
check_irq :: #force_inline proc(m: ^Machine, at, length: u32) {
	x := &m.spu2
	if !on(x.core[0].attr | x.core[1].attr, 6) do return
	for &c, i in x.core {
		bit := u32(4) << u32(i)
		if on(c.attr, 6) && c.irqa >= at && c.irqa < at + length && x.irq_info & bit == 0 {
			x.irq_info |= bit
			iopio_raise(m, IRQ_SPU2)
		}
	}
}

// ---- output ----

spu2_advance :: proc(m: ^Machine, clocks: i64) {
	x := &m.spu2
	x.clocks += clocks
	for x.clocks >= SAMPLE_CLOCKS {
		x.clocks -= SAMPLE_CLOCKS
		sample(m)
	}
}

@(private = "file")
decode :: proc(m: ^Machine, v: ^Voice) {
	check_irq(m, v.nax, 8)
	decode_block(v, &m.spu2.ram)
}

// The next sample of a voice before the volume. With `noise` it plays the noise in place of its samples, which still advance. A `silent` voice advances and gives 0.
@(private = "file")
voice_clock :: proc(m: ^Machine, v: ^Voice, modulation, noise: Maybe(i32), silent: bool) -> i32 {
	if v.pending_decode {
		v.pending_decode = false
		decode(m, v)
	}
	step := v.pitch
	if previous, ok := modulation.?; ok do step = u32((i64(signed(step)) * i64(previous + 0x8000)) >> 15) & 0xffff
	v.counter += min(step, 0x3fff)
	v.index += v.counter >> 12
	v.counter &= 0xfff
	for v.index >= 28 {
		v.index -= 28
		end_block(v)
		decode(m, v)
	}
	if !v.env_full do envelope(v)
	if silent || v.env == 0 do return 0
	if level, ok := noise.?; ok do return (level * v.env) >> 15
	return (interpolate(v) * v.env) >> 15
}

// A left and a right level.
@(private = "file")
Pair :: [2]i64

// the shifts are not among the operations on arrays
@(private = "file")
shr15 :: #force_inline proc "contextless" (p: Pair) -> Pair {
	return {p.x >> 15, p.y >> 15}
}

@(private = "file")
scale :: #force_inline proc "contextless" (x: Pair, l, r: i32) -> Pair {
	return shr15(x * Pair{i64(l), i64(r)})
}

@(private = "file")
gate :: #force_inline proc "contextless" (x: Pair, mmix: Mmix, l, r: Mix) -> Pair {
	return {l in mmix ? x.x : 0, r in mmix ? x.y : 0}
}

@(private = "file")
sample :: proc(m: ^Machine) {
	x := &m.spu2
	sum: Pair
	for &c, ci in x.core {
		// the core input: core 1 takes the output of core 0
		input := scale(sum, c.avol_l, c.avol_r)
		mmix := transmute(Mmix)c.mmix
		dry := gate(input, mmix, .Sin_L, .Sin_R)
		if c.mvol_l.sweeping do volume_clock(&c.mvol_l)
		if c.mvol_r.sweeping do volume_clock(&c.mvol_r)
		effect := on(c.attr, 7)
		if c.active == 0 && !c.adma_active && !effect {
			sum = scale(dry, c.mvol_l.level, c.mvol_r.level)
			continue
		}
		wet: Pair
		if effect do wet = gate(input, mmix, .Sin_El, .Sin_Er)
		if c.active != 0 do voices(m, &c, &dry, &wet)
		if c.adma_active {
			at := 0x2000 + u32(ci) * 0x400 + c.adma_play * 0x100 + c.adma_pos
			data := Pair{i64(i16(x.ram[at])), i64(i16(x.ram[at + 0x200]))}
			dry += gate(data, mmix, .Min_L, .Min_R)
			if effect do wet += gate(data, mmix, .Min_El, .Min_Er)
			c.adma_pos += 1
			if c.adma_pos == 0x100 {
				c.adma_pos = 0
				c.adma_play ~= 1
				if c.adma_free < 2 do c.adma_free += 1
			}
		}
		sum = scale(dry, c.mvol_l.level, c.mvol_r.level)
		if effect {
			if wet.x | wet.y == 0 && asleep(&c.rev, &x.core[ci ~ 1].rev) {
				skip_render(&c.rev)
			} else {
				render(&c.rev, &x.ram, clip16(wet.x), clip16(wet.y))
				sum += shr15(Pair{i64(c.rev.out_l), i64(c.rev.out_r)} * Pair{i64(c.evol_l), i64(c.evol_r)})
			}
		}
	}
	at := x.output_at
	x.output[at] = f32(clip16(sum.x)) / 32768
	x.output[at + 1] = f32(clip16(sum.y)) / 32768
	x.output_at = at + 2
	if x.output_at == len(x.output) {
		x.output_at = 0
		if x.audio_count <= len(x.audio) - len(x.output) {
			copy(x.audio[x.audio_count:], x.output[:])
			x.audio_count += len(x.output)
		}
	}
}

// Adds the voices of a core to its dry and wet levels.
@(private = "file")
voices :: proc(m: ^Machine, c: ^Core, dry, wet: ^Pair) {
	mmix := transmute(Mmix)c.mmix
	effect := on(c.attr, 7)
	left := c.active
	pmon, non := c.pmon, c.non
	// the noise runs while the core has voices playing
	noise_clock(c)
	noise := signed(c.noise_level)
	vl := .Msnd_L in mmix ? c.vmixl : 0
	vr := .Msnd_R in mmix ? c.vmixr : 0
	vel := effect && .Msnd_El in mmix ? c.vmixel : 0
	ver := effect && .Msnd_Er in mmix ? c.vmixer : 0
	previous: i32
	for &v, i in c.voice {
		if left == 0 do break
		bit := u32(1) << u32(i)
		if left & bit == 0 {
			previous = 0
			continue
		}
		left &~= bit
		// the next voice may take the sample for its pitch
		silent := v.left.level == 0 && v.right.level == 0 && pmon & (bit << 1) == 0
		modulation: Maybe(i32)
		if pmon & bit != 0 && i > 0 do modulation = previous
		replaced: Maybe(i32)
		if non & bit != 0 do replaced = noise
		s := voice_clock(m, &v, modulation, replaced, silent)
		if v.phase == .Off do c.active &~= bit
		if v.end_reached {
			v.end_reached = false
			c.endx |= bit
		}
		previous = s
		out := Pair{i64((s * v.left.level) >> 15), i64((s * v.right.level) >> 15)}
		if vl & bit != 0 do dry.x += out.x
		if vr & bit != 0 do dry.y += out.y
		if vel & bit != 0 do wet.x += out.x
		if ver & bit != 0 do wet.y += out.y
		if v.left.sweeping do volume_clock(&v.left)
		if v.right.sweeping do volume_clock(&v.right)
	}
}
