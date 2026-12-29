// The registers of the IOP address space: interrupts, DMA, timers and the SIF. Other addresses retain what was written.
package ps2

import "core:math/bits"

IRQ_VBLANK_START :: 0
IRQ_CDVD :: 2
@(private = "file")
IRQ_DMA :: 3
IRQ_SPU2 :: 9
IRQ_VBLANK_END :: 11
IRQ_SIO2 :: 17

@(private = "file")
CHCR_START :: 0x1000000

@(private = "file", rodata)
timer_irq := [6]u32{4, 5, 6, 14, 15, 16}
@(private = "file", rodata)
timer_div := [4]i64{1, 8, 16, 256}

// The DMA channels, 0 to 6 of the first controller and 7 to 13 of the second.
@(private = "file")
CH_CDVD :: 3
@(private = "file")
CH_SPU_CORE0 :: 4
@(private = "file")
CH_SPU_CORE1 :: 7
@(private = "file")
CH_SIF0 :: 9
@(private = "file")
CH_SIF1 :: 10
@(private = "file")
CH_SIO2_IN :: 11
@(private = "file")
CH_SIO2_OUT :: 12
@(private = "file")
CHANNEL_COUNT :: 14

@(private = "file")
Channel :: struct {
	madr, bcr, chcr, tadr: u32,
}

// the words of a transfer without a chain
@(private = "file")
words_of :: proc(c: Channel) -> u32 {
	size, count := c.bcr & 0xffff, c.bcr >> 16
	return c.chcr & 0x600 == 0x200 && count != 0 ? size * count : size
}

@(private = "file")
Timer :: struct {
	count:    i64,
	mode:     u32,
	target:   i64,
	fraction: i64,
}

Iop_Io :: struct {
	stat, mask, ctrl:       u32,
	ch:                     [CHANNEL_COUNT]Channel,
	// the channels that are started, a bit for each
	started:                u32,
	dpcr, dicr:             u32,
	dpcr2, dicr2:           u32,
	dmacen, dmacinten:      u32,
	t:                      [6]Timer,
	pending_clocks:         i64,
	quiet_clocks:           i64,
	kept:                   Kept,
	// the interrupt output may have changed
	dirty:                  bool,
	sif1_left:              u32,
	sif1_address:           u32,
	sif1_pad:               u32,
	sif1_end, sif1_irq:     bool,
	// bytes left in the transfer, or -1 when none started
	cdvd_left:              i64,
	// halfwords left in an AutoDMA transfer, or -1
	spu2_left:              [2]i64,
	ohci:                   [24]u32,
}

iopio_power_on :: proc(x: ^Iop_Io) {
	x.dpcr = 0x07777777
	x.dmacen, x.dmacinten = 1, 1
	x.cdvd_left = -1
	x.spu2_left = {-1, -1}
	ohci_reset(x)
}

iopio_asserted :: proc(x: ^Iop_Io) -> bool {
	return x.ctrl != 0 && x.stat & x.mask != 0
}

@(private = "file")
enabled :: proc(x: ^Iop_Io, ch: u32) -> bool {
	n := (ch % 7) * 4 + 3
	return x.dmacen & 1 != 0 && on(ch < 7 ? x.dpcr : x.dpcr2, n)
}

// DICR.31: the bus error flag, or the master enable with any channel flag. DMACINTEN bit 0 leaves only the bus error.
@(private = "file")
master :: proc(x: ^Iop_Io) -> bool {
	if on(x.dicr, 15) do return true
	if x.dmacinten & 1 == 0 || !on(x.dicr, 23) do return false
	return x.dicr >> 24 & 0x7f != 0 || x.dicr2 >> 24 & 0x3f != 0
}

// Follows the start bit of CHCR.
@(private = "file")
mark :: proc(x: ^Iop_Io, ch: u32) {
	bit := u32(1) << ch
	x.started = x.ch[ch].chcr & CHCR_START != 0 ? x.started | bit : x.started &~ bit
}

// whether timer `n` counts horizontal blanks instead of clocks
@(private = "file")
counts_lines :: proc(x: ^Iop_Io, n: int) -> bool {
	return (n == 1 || n == 3) && on(x.t[n].mode, 8)
}

// The ticks of timer `n` per IOP clock as a fraction. Timer 0 with bit 8 counts the 13.5 MHz pixel clock.
@(private = "file")
rate :: proc(x: ^Iop_Io, n: int) -> (num, den: i64) {
	mode := x.t[n].mode
	switch {
	case n == 0 && on(mode, 8): return 1125, 3072
	case n == 2 && on(mode, 9): return 1, 8
	case n >= 4: return 1, timer_div[mode >> 13 & 3]
	}
	return 1, 1
}

// The count at which timer `n` overflows.
@(private = "file")
wrap_of :: proc(n: int) -> i64 {
	return n >= 3 ? 0x100000000 : 0x10000
}

// the clocks before the first timer reaches its target or overflows
@(private = "file")
timers_quiet :: proc(x: ^Iop_Io) -> i64 {
	quiet := i64(1) << 40
	for t, n in x.t {
		if counts_lines(x, n) do continue
		num, den := rate(x, n)
		ticks := wrap_of(n) - t.count
		if t.count < t.target && t.target - t.count < ticks do ticks = t.target - t.count
		quiet = min(quiet, (ticks * den - t.fraction + num - 1) / num)
	}
	return quiet
}

iopio_raise :: proc(m: ^Machine, irq: u32) {
	m.iio.stat |= 1 << irq
	m.iio.dirty = true
}

iopio_state :: proc(m: ^Machine, s: ^State) {
	x := &m.iio
	st_section(s, "iop io")
	st_count(s, 17)
	st_ints(s, &x.stat, &x.mask, &x.ctrl, &x.dpcr, &x.dicr, &x.dpcr2, &x.dicr2, &x.sif1_left, &x.sif1_address, &x.sif1_pad)
	st_ints(s, &x.cdvd_left, &x.pending_clocks, &x.quiet_clocks, &x.spu2_left[0], &x.spu2_left[1])
	st_ints(s, &x.dmacen, &x.dmacinten)
	st_flags(s, &x.sif1_end, &x.sif1_irq)
	for &c, i in x.ch {
		st_count(s, 4)
		st_ints(s, &c.madr, &c.bcr, &c.chcr, &c.tadr)
		if s.loading do mark(x, u32(i))
	}
	st_count(s, 6)
	for &t in x.t do st_int(s, &t.count)
	st_count(s, 6)
	for &t in x.t do st_int(s, &t.mode)
	st_count(s, 6)
	for &t in x.t do st_int(s, &t.target)
	st_count(s, 6)
	for &t in x.t do st_int(s, &t.fraction)
	kept_state(&x.kept, s)
	cdvd_state(&m.cdvd, s)
	sio2_state(&m.sio2, s)
	spu2_state(&m.spu2, s)
	st_count(s, 24)
	for &v in x.ohci do st_int(s, &v)
	if s.loading do x.dirty = true
}

// ---- registers ----

// The channel of a DMA register.
@(private = "file")
channel_of :: proc(a: u32) -> (u32, bool) {
	switch a {
	case 0x1f801080 ..< 0x1f8010f0: return (a - 0x1f801080) >> 4, true
	case 0x1f801500 ..< 0x1f801560: return 7 + (a - 0x1f801500) >> 4, true
	}
	return 0, false
}

@(private = "file")
timer_of :: proc(a: u32) -> (int, bool) {
	switch a &~ 15 {
	case 0x1f801100: return 0, true
	case 0x1f801110: return 1, true
	case 0x1f801120: return 2, true
	case 0x1f801480: return 3, true
	case 0x1f801490: return 4, true
	case 0x1f8014a0: return 5, true
	}
	return 0, false
}

@(private = "file")
is_word_register :: proc(a: u32) -> bool {
	switch a {
	case 0x1f801070, 0x1f801074, 0x1f8010f0, 0x1f8010f4, 0x1f801570, 0x1f801574, 0x1f801578, 0x1f80157c: return true
	}
	_, ok := channel_of(a)
	return ok
}

iopio_read :: proc(m: ^Machine, a, size: u32) -> u32 {
	if a & 3 != 0 && size < 4 && is_word_register(a &~ 3) do return get(m, a &~ 3, 4) >> ((a & 3) * 8)
	return get(m, a, size)
}

@(private = "file")
get :: proc(m: ^Machine, a, size: u32) -> u32 {
	x := &m.iio
	switch a {
	case 0x1d000000 ..= 0x1d0000ff: return sif_iop_read(&m.sif, a & 0xff)
	case 0x1f402000 ..= 0x1f40203f: return cdvd_read(m, a)
	case 0x1f808200 ..= 0x1f8082ff: return sio2_read(m, a)
	case 0x1f900000 ..= 0x1f9007ff: return spu2_read(m, a, size)
	case 0x1f801600 ..= 0x1f80165f: return ohci_read(x, a)
	case 0x1f801070: return x.stat
	case 0x1f801074: return x.mask
	case 0x1f801078:
		// reading acknowledges the global enable
		v := x.ctrl
		x.ctrl = 0
		x.dirty = true
		return v
	case 0x1f8010f0: return x.dpcr
	case 0x1f8010f4: return x.dicr & 0x7fffffff | (master(x) ? 0x80000000 : 0)
	case 0x1f801570: return x.dpcr2
	case 0x1f801574: return x.dicr2
	case 0x1f801578: return x.dmacen
	case 0x1f80157c: return x.dmacinten
	}
	if ch, ok := channel_of(a); ok {
		c := &x.ch[ch]
		switch a & 15 {
		case 0: return c.madr
		case 4: return c.bcr
		case 8: return c.chcr
		case 12: return c.tadr
		}
		return 0
	}
	if t, ok := timer_of(a); ok do return timer_read(x, t, a & 15)
	v: u32
	for i in 0 ..< size do v |= u32(kept_get(&x.kept, a + i)) << (i * 8)
	return v
}

iopio_write :: proc(m: ^Machine, a, size, v: u32) {
	word := a &~ 3
	if size < 4 && is_word_register(word) {
		shift := (a & 3) * 8
		mask := u32(size == 1 ? 0xff : 0xffff) << shift
		// the bytes not written keep their value: ones for the acknowledge of I_STAT and zeros for the flags of DICR
		old: u32
		switch word {
		case 0x1f801070: old = 0xffffffff
		case 0x1f8010f4: old = m.iio.dicr & 0xffffff
		case 0x1f801574: old = m.iio.dicr2 & 0xffffff
		case: old = get(m, word, 4)
		}
		set(m, word, 4, old &~ mask | (v << shift) & mask)
		return
	}
	set(m, a, size, v)
}

@(private = "file")
set :: proc(m: ^Machine, a, size, v: u32) {
	switch a {
	case 0x1d000000 ..= 0x1d0000ff: sif_iop_write(m, a & 0xff, v)
	case 0x1f402000 ..= 0x1f40203f: cdvd_write(m, a, v & 0xff)
	case 0x1f808200 ..= 0x1f8082ff: sio2_write(m, a, v)
	case 0x1f900000 ..= 0x1f9007ff: spu2_write(m, a, size, v)
	case 0x1f801600 ..= 0x1f80165f: ohci_write(&m.iio, a, v)
	case: set_own(m, a, size, v)
	}
}

// The writes to the interrupt, DMA and timer registers.
@(private = "file")
set_own :: proc(m: ^Machine, a, size, v: u32) {
	x := &m.iio
	was := master(x)
	switch a {
	case 0x1f801070:
		x.stat &= v
		x.dirty = true
	case 0x1f801074:
		x.mask = v
		x.dirty = true
	case 0x1f801078:
		x.ctrl = v & 1
		x.dirty = true
	case 0x1f8010f0:
		x.dpcr = v
		iopio_service(m)
	case 0x1f8010f4:
		write_dicr(x, &x.dicr, v, 0x7f)
		master_rose(m, was)
	case 0x1f801570:
		x.dpcr2 = v
		iopio_service(m)
	case 0x1f801574:
		write_dicr(x, &x.dicr2, v, 0x3f)
		master_rose(m, was)
	case 0x1f801578:
		x.dmacen = v & 1
		iopio_service(m)
	case 0x1f80157c:
		x.dmacinten = v & 3
		master_rose(m, was)
	case:
		if ch, ok := channel_of(a); ok {
			set_channel(m, ch, a & 15, v)
		} else if t, ok := timer_of(a); ok {
			timer_write(x, t, a & 15, v)
		} else {
			for i in 0 ..< size do kept_put(&x.kept, a + i, u64(v >> (8 * i) & 0xff))
		}
	}
}

@(private = "file")
set_channel :: proc(m: ^Machine, ch, offset, v: u32) {
	x := &m.iio
	c := &x.ch[ch]
	switch offset {
	case 0: c.madr = v & 0xffffff
	case 4: c.bcr = v
	case 8:
		c.chcr = v
		mark(x, ch)
		if v & CHCR_START == 0 do return
		// a new CDVD transfer takes its size from the new BCR
		if ch == CH_CDVD do x.cdvd_left = -1
		run(m, ch)
	case 12: c.tadr = v & 0xffffff
	}
}

// ---- DMA ----

// Writes DICR or DICR2: a 1 clears a flag of `flags`.
@(private = "file")
write_dicr :: proc(x: ^Iop_Io, reg: ^u32, v, flags: u32) {
	left := reg^ >> 24 & flags &~ (v >> 24 & flags)
	x.dirty = true
	reg^ = v & 0xffffff | left << 24
}

// Raises IRQ 3 when a register write set the master flag.
@(private = "file")
master_rose :: proc(m: ^Machine, was: bool) {
	if !was && master(&m.iio) && m.iio.dmacinten & 2 == 0 do iopio_raise(m, IRQ_DMA)
}

@(private = "file")
flag :: proc(m: ^Machine, ch: u32) {
	x := &m.iio
	if ch < 7 {
		x.dicr |= 1 << (24 + ch)
	} else {
		x.dicr2 |= 1 << (17 + ch)
	}
	if master(x) && x.dmacinten & 2 == 0 do iopio_raise(m, IRQ_DMA)
}

@(private = "file")
tag_interrupt :: proc(m: ^Machine, ch: u32) {
	if on(m.iio.dicr2, ch) do flag(m, ch)
}

@(private = "file")
run :: proc(m: ^Machine, ch: u32) {
	x := &m.iio
	if !enabled(x, ch) do return
	done: bool
	switch ch {
	case CH_CDVD: done = move_cdvd(m)
	case CH_SPU_CORE0: done = move_spu2(m, 0, ch)
	case CH_SPU_CORE1: done = move_spu2(m, 1, ch)
	case CH_SIF0: done = move_sif0(m)
	case CH_SIF1: done = move_sif1(m)
	case CH_SIO2_IN: done = move_sio2_in(m)
	case CH_SIO2_OUT: done = move_sio2_out(m)
	case: done = true
	}
	if !done do return
	x.ch[ch].chcr &~= CHCR_START
	mark(x, ch)
	wanted := ch < 7 ? on(x.dicr, 16 + ch) : on(x.dicr2, 9 + ch)
	if wanted do flag(m, ch)
}

// The channel that takes the replies of the SIO2 runs when they come.
iopio_sio2_received :: proc(m: ^Machine) {
	if m.iio.ch[CH_SIO2_OUT].chcr & CHCR_START != 0 do run(m, CH_SIO2_OUT)
}

// Whether a channel can advance now, leaving out those that wait for an empty FIFO or a full AutoDMA buffer.
iopio_runnable :: proc(m: ^Machine) -> bool {
	x := &m.iio
	for left := x.started; left != 0; left &= left - 1 {
		ch := bits.count_trailing_zeros(left)
		if !enabled(x, ch) do continue
		waits: bool
		switch ch {
		case CH_SIF1: waits = m.sif.f1.count == 0
		case CH_CDVD: waits = x.cdvd_left > 0 && m.cdvd.data_pos >= m.cdvd.data_len
		case CH_SIO2_OUT: waits = !m.sio2.reply_ready
		case CH_SPU_CORE0: waits = x.spu2_left[0] >= 512 && m.spu2.core[0].adma_free <= 0
		case CH_SPU_CORE1: waits = x.spu2_left[1] >= 512 && m.spu2.core[1].adma_free <= 0
		}
		if !waits do return true
	}
	return false
}

// Retries the channels that are waiting, in order.
iopio_service :: proc(m: ^Machine) {
	for left := m.iio.started; left != 0; left &= left - 1 do run(m, bits.count_trailing_zeros(left))
}

// SIF1: EE to IOP. A packet starts with the IOP tag, address | flags and a word count, and its data is padded to quadwords.
@(private = "file")
move_sif1 :: proc(m: ^Machine) -> bool {
	x := &m.iio
	c := &x.ch[CH_SIF1]
	f := &m.sif.f1
	if c.chcr & 0x40000400 == 0 {
		left := words_of(c^)
		for ; left > 0 && f.count > 0; left -= 1 {
			iop_write(m, c.madr, ring_pop(f))
			c.madr += 4
		}
		c.bcr = c.bcr &~ 0xffff | left & 0xffff
		return left == 0
	}
	for {
		if x.sif1_left == 0 && !x.sif1_end {
			if f.count < 4 do return false
			w0 := ring_pop(f)
			w1 := ring_pop(f)
			ring_pop(f)
			ring_pop(f)
			x.sif1_address = w0 & 0xffffff
			x.sif1_end = on(w0, 31)
			x.sif1_irq = on(w0, 30)
			x.sif1_left = w1
			x.sif1_pad = (4 - (w1 & 3)) & 3
		}
		for x.sif1_left > 0 {
			if u64(f.count) < u64(x.sif1_left) + u64(x.sif1_pad) do return false
			iop_write(m, x.sif1_address, ring_pop(f))
			x.sif1_address += 4
			x.sif1_left -= 1
			if x.sif1_left == 0 {
				for _ in 0 ..< x.sif1_pad do ring_pop(f)
			}
		}
		if x.sif1_irq {
			x.sif1_irq = false
			tag_interrupt(m, CH_SIF1)
		}
		if x.sif1_end {
			x.sif1_end = false
			return true
		}
	}
}

// Puts `count` words into the FIFO to the EE, padded to quadwords.
@(private = "file")
push_sif0 :: proc(m: ^Machine, address, count: u32) {
	for i in 0 ..< count do ring_push(&m.sif.f0, iop_read(m, u32, address + i * 4))
	for _ in 0 ..< (4 - (count & 3)) & 3 do ring_push(&m.sif.f0, 0)
}

// SIF0: IOP to EE. The tags of a chain are four words at TADR: address | flags, a word count, and the EE tag.
@(private = "file")
move_sif0 :: proc(m: ^Machine) -> bool {
	c := &m.iio.ch[CH_SIF0]
	if c.chcr & 0x40000400 == 0 {
		push_sif0(m, c.madr, words_of(c^))
		return true
	}
	for _ in 0 ..< 0x10000 {
		at := c.tadr
		tag: [4]u32
		for &w, i in tag do w = iop_read(m, u32, at + u32(i) * 4)
		for w in ([4]u32{tag[2], tag[3], 0, 0}) do ring_push(&m.sif.f0, w)
		push_sif0(m, tag[0] & 0xffffff, tag[1])
		c.tadr += 16
		if on(tag[0], 30) do tag_interrupt(m, CH_SIF0)
		if on(tag[0], 31) do break
	}
	return true
}

// Channel 3 moves the sectors read by the drive to memory.
@(private = "file")
move_cdvd :: proc(m: ^Machine) -> bool {
	x := &m.iio
	c := &x.ch[CH_CDVD]
	d := &m.cdvd
	if x.cdvd_left < 0 do x.cdvd_left = i64(words_of(c^) * 4)
	for x.cdvd_left > 0 && d.data_pos < d.data_len {
		iop_write(m, c.madr, d.data[d.data_pos])
		d.data_pos += 1
		c.madr += 1
		x.cdvd_left -= 1
	}
	if x.cdvd_left > 0 do return false
	x.cdvd_left = -1
	return true
}

// Channel 11 sends the command bytes, a command in each block.
@(private = "file")
move_sio2_in :: proc(m: ^Machine) -> bool {
	c := &m.iio.ch[CH_SIO2_IN]
	size := (c.bcr & 0xffff) * 4
	count := max(c.bcr >> 16, 1)
	for b in 0 ..< count {
		for i in 0 ..< size do sio2_block_byte(&m.sio2, iop_read(m, u8, c.madr + b * size + i))
		sio2_block_end(&m.sio2, size)
	}
	return true
}

// Channel 12 receives the replies, each at the start of a block.
@(private = "file")
move_sio2_out :: proc(m: ^Machine) -> bool {
	x := &m.sio2
	if !x.reply_ready do return false
	c := &m.iio.ch[CH_SIO2_OUT]
	size := (c.bcr & 0xffff) * 4
	count := c.bcr >> 16
	if count > 1 && x.replies == count {
		for b in 0 ..< count {
			reply := x.reply[b * 512:][:min(x.reply_len[b], size)]
			for v, i in reply do iop_write(m, c.madr + b * size + u32(i), v)
		}
		x.replies, x.in_count = 0, 0
		x.reply_ready = false
		return true
	}
	x.reply_ready = false
	for i in 0 ..< words_of(c^) * 4 {
		v := sio2_receive(x)
		iop_write(m, c.madr + i, u8(v))
	}
	return true
}

// Channel 4 serves core 0 of the SPU2 and channel 7 core 1. With AutoDMA the blocks of 512 halfwords go to the input buffer as fast as the core plays them.
@(private = "file")
move_spu2 :: proc(m: ^Machine, core, ch: u32) -> bool {
	x := &m.iio
	c := &x.ch[ch]
	playing := &m.spu2.core[core]
	if c.chcr & 1 == 0 {
		for _ in 0 ..< words_of(c^) * 2 {
			iop_write(m, c.madr, u16(spu2_read_transfer(m, core)))
			c.madr += 2
		}
		return true
	}
	if !playing.adma_active {
		for _ in 0 ..< words_of(c^) * 2 {
			spu2_write_transfer(m, core, u32(iop_read(m, u16, c.madr)))
			c.madr += 2
		}
		return true
	}
	left := &x.spu2_left[core]
	if left^ < 0 do left^ = i64(words_of(c^) * 2)
	for left^ >= 512 && playing.adma_free > 0 {
		spu2_adma_block(m, core, c.madr)
		c.madr += 1024
		left^ -= 512
	}
	if left^ >= 512 do return false
	left^ = -1
	return true
}

// ---- timers ----

@(private = "file")
timer_read :: proc(x: ^Iop_Io, n: int, offset: u32) -> u32 {
	timers_flush(x)
	t := &x.t[n]
	switch offset {
	case 0: return u32(t.count)
	case 4:
		// reading clears the reached flags
		v := t.mode
		t.mode = v &~ 0x1800
		return v
	case 8: return u32(t.target)
	}
	return 0
}

@(private = "file")
timer_write :: proc(x: ^Iop_Io, n: int, offset, v: u32) {
	timers_flush(x)
	t := &x.t[n]
	wide: u32 = n >= 3 ? 0xffffffff : 0xffff
	switch offset {
	case 0: t.count = i64(v & wide)
	case 4:
		// a write enables the interrupt (bit 10) and resets the count
		t.mode = v & (n >= 4 ? 0x63ff : 0x3ff) | 0x400
		t.count, t.fraction = 0, 0
	case 8:
		t.target = i64(v & wide)
		if !on(t.mode, 7) do t.mode |= 0x400
	}
	x.quiet_clocks = timers_quiet(x)
}

// the IOP clocks before the next event of a timer or the SPU2
iopio_next_event :: proc(m: ^Machine) -> i64 {
	x := &m.iio
	timer := x.quiet_clocks > x.pending_clocks ? x.quiet_clocks - x.pending_clocks : 1
	return min(timer, spu2_next_event(&m.spu2))
}

// Advances the devices and the timers by `clocks` IOP clocks. The timers take them when one could reach its target or overflow, or at an access.
iopio_advance :: proc(m: ^Machine, clocks: i64) {
	cdvd_advance(m, clocks)
	spu2_advance(m, clocks)
	m.iio.pending_clocks += clocks
	if m.iio.pending_clocks >= m.iio.quiet_clocks do timers_flush(&m.iio)
}

@(private = "file")
timers_flush :: proc(x: ^Iop_Io) {
	clocks := x.pending_clocks
	x.pending_clocks = 0
	if clocks != 0 {
		for &t, n in x.t {
			if counts_lines(x, n) do continue
			num, den := rate(x, n)
			sum := t.fraction + clocks * num
			ticks := sum / den
			t.fraction = sum - ticks * den
			if ticks != 0 do tick(x, n, ticks)
		}
	}
	x.quiet_clocks = timers_quiet(x)
}

iopio_hblank :: proc(m: ^Machine) {
	x := &m.iio
	if counts_lines(x, 1) do tick(x, 1, 1)
	if counts_lines(x, 3) do tick(x, 3, 1)
}

@(private = "file")
tick :: proc(x: ^Iop_Io, n: int, ticks: i64) {
	t := &x.t[n]
	mode := t.mode
	limit := wrap_of(n)
	before := t.count
	count := before + ticks
	if before < t.target && count >= t.target {
		timer_event(x, n, 0x800, on(mode, 4))
		if on(mode, 3) do count -= t.target
	}
	if count >= limit {
		count %= limit
		timer_event(x, n, 0x1000, on(mode, 5))
	}
	t.count = count
}

// Sets the reached flag and interrupts when mode bit 10 allows it. Without repeat the interrupt clears bit 10; with repeat and LEVL every event toggles it.
@(private = "file")
timer_event :: proc(x: ^Iop_Io, n: int, reached: u32, wanted: bool) {
	t := &x.t[n]
	t.mode |= reached
	mode := t.mode
	if !wanted do return
	open := on(mode, 10)
	if mode & 0xc0 == 0xc0 {
		t.mode ~= 0x400
	} else if open && !on(mode, 6) {
		t.mode &~= 0x400
	}
	if open {
		x.stat |= 1 << timer_irq[n]
		x.dirty = true
	}
}

// ---- the USB host controller, with nothing connected ----

@(private = "file")
ohci_reset :: proc(x: ^Iop_Io) {
	x.ohci = {}
	x.ohci[0] = 0x10
	x.ohci[0x34 >> 2] = 0x2edf
	x.ohci[0x44 >> 2] = 0x628
	x.ohci[0x48 >> 2] = 2
}

@(private = "file")
ohci_read :: proc(x: ^Iop_Io, a: u32) -> u32 {
	o := (a - 0x1f801600) &~ 3
	switch o {
	case 0x14: return x.ohci[4]
	case 0x38, 0x3c, 0x50, 0x54, 0x58: return 0
	}
	return x.ohci[o >> 2]
}

@(private = "file")
ohci_write :: proc(x: ^Iop_Io, a, v: u32) {
	o := (a - 0x1f801600) &~ 3
	switch o {
	case 0x00, 0x38, 0x3c, 0x48, 0x50, 0x54, 0x58:
	case 0x08:
		if v & 1 != 0 do ohci_reset(x)
		x.ohci[2] |= v &~ 1
	case 0x0c: x.ohci[3] &~= v
	case 0x10: x.ohci[4] |= v
	case 0x14: x.ohci[4] &~= v
	case: x.ohci[o >> 2] = v
	}
}
