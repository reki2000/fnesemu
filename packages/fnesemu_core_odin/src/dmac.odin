// The DMA controller of the EE. What it models and what is not verified is described in dmac.dart.
package ps2

import "core:slice"

Dma_Id :: enum u32 {
	Vif0,
	Vif1,
	Gif,
	From_Ipu,
	To_Ipu,
	Sif0,
	Sif1,
	Sif2,
	From_Spr,
	To_Spr,
}

// Dn_CHCR. The high half is that of the last tag.
@(private = "file")
Chcr :: bit_field u32 {
	from_memory: bool       | 1,
	_:           u32        | 1,
	mode:        Chain_Mode | 2,
	asp:         u32        | 2,
	tte:         bool       | 1,
	tie:         bool       | 1,
	str:         bool       | 1,
	_:           u32        | 19,
	id:          Tag_Id     | 3,
	irq:         bool       | 1,
}

@(private = "file")
Chain_Mode :: enum u32 {
	Normal,
	Chain,
	Interleave,
	Undefined,
}

@(private = "file")
Tag_Id :: enum u32 {
	Refe,
	Cnt,
	Next,
	Ref,
	Refs,
	Call,
	Ret,
	End,
}

@(private = "file")
STR :: 0x100

@(private = "file")
D_STALL :: 0x2000
@(private = "file")
D_MFIFO_EMPTY :: 0x4000

@(private = "file")
Channel :: struct {
	chcr, madr, qwc, tadr:  u32,
	asr:                    [2]u32,
	sadr:                   u32,
	// a chain in the middle of a packet moves the rest before the next tag
	in_packet, packet_ends: bool,
}

@(private = "file")
channel_of :: proc(a: u32) -> (Dma_Id, bool) {
	switch a & 0xfc00 {
	case 0x8000: return .Vif0, true
	case 0x9000: return .Vif1, true
	case 0xa000: return .Gif, true
	case 0xb000: return .From_Ipu, true
	case 0xb400: return .To_Ipu, true
	case 0xc000: return .Sif0, true
	case 0xc400: return .Sif1, true
	case 0xc800: return .Sif2, true
	case 0xd000: return .From_Spr, true
	case 0xd400: return .To_Spr, true
	}
	return .Vif0, false
}

Dmac :: struct {
	ch:                [Dma_Id]Channel,
	ctrl, stat, pcr:   u32,
	sqwc, rbsr, rbor:  u32,
	stadr, enabler:    u32,
	// the quadwords of the GIF transfer that runs now
	moved:             i64,
	// the bus clocks until the GIF channel finishes
	gif_left:          i64,
	gif_finishing:     bool,
	sif0_end:          bool,
	sif0_irq:          bool,
	dirty:             bool,
	quad:              [2]u64,
}

dmac_state :: proc(d: ^Dmac, s: ^State) {
	st_section(s, "dmac")
	for &c in d.ch {
		st_count(s, 7)
		st_ints(s, &c.chcr, &c.madr, &c.qwc, &c.tadr, &c.asr[0], &c.asr[1], &c.sadr)
		st_flag(s, &c.in_packet)
		st_flag(s, &c.packet_ends)
	}
	st_count(s, 10)
	st_ints(s, &d.ctrl, &d.stat, &d.pcr, &d.sqwc, &d.rbsr, &d.rbor, &d.stadr, &d.enabler)
	st_int(s, &d.moved)
	st_int(s, &d.gif_left)
	st_array(s, d.quad[:])
	st_flag(s, &d.sif0_end)
	st_flag(s, &d.sif0_irq)
	st_flag(s, &d.gif_finishing)
	d.dirty = true
}

// The COP0 condition: every channel selected in D_PCR has its D_STAT bit.
dma_condition :: proc(d: ^Dmac) -> bool {
	return (~d.pcr | d.stat) & 0x3ff == 0x3ff
}

dmac_asserted :: proc(d: ^Dmac) -> bool {
	return d.stat & (d.stat >> 16) & (0x3ff | D_STALL | D_MFIFO_EMPTY) != 0
}

@(private = "file")
active :: #force_inline proc(d: ^Dmac, i: Dma_Id) -> bool {
	return d.ch[i].chcr & STR != 0 && d.ctrl & 1 != 0
}

@(private = "file")
stall_source :: proc(d: ^Dmac) -> Maybe(Dma_Id) {
	switch d.ctrl >> 4 & 3 {
	case 1: return .Sif0
	case 2: return .From_Spr
	case 3: return .From_Ipu
	}
	return nil
}

@(private = "file")
stall_drain :: proc(d: ^Dmac) -> Maybe(Dma_Id) {
	switch d.ctrl >> 6 & 3 {
	case 1: return .Vif1
	case 2: return .Gif
	case 3: return .Sif1
	}
	return nil
}

// The drain channel of the MFIFO.
@(private = "file")
mfifo_drain :: proc(d: ^Dmac) -> Maybe(Dma_Id) {
	switch d.ctrl >> 2 & 3 {
	case 2: return .Vif1
	case 3: return .Gif
	}
	return nil
}

// Whether a channel is in a REFS packet that may not read at D_STADR yet.
@(private = "file")
stalled :: proc(d: ^Dmac, i: Dma_Id) -> bool {
	c := &d.ch[i]
	chcr := Chcr(c.chcr)
	return stall_drain(d) == i && chcr.mode == .Chain && chcr.id == .Refs && c.madr >= d.stadr
}

@(private = "file")
ring :: proc(d: ^Dmac, a: u32) -> u32 {
	return d.rbor | a & d.rbsr
}

@(private = "file")
in_ring :: proc(d: ^Dmac, i: Dma_Id) -> bool {
	return i == .From_Spr ? mfifo_drain(d) != nil : mfifo_drain(d) == i
}

dmac_read :: proc(d: ^Dmac, a: u32) -> u32 {
	if a == 0x1000f520 do return d.enabler
	if a >= 0x1000e000 {
		switch a & 0xff {
		case 0x00: return d.ctrl
		case 0x10: return d.stat
		case 0x20: return d.pcr
		case 0x30: return d.sqwc
		case 0x40: return d.rbsr
		case 0x50: return d.rbor
		case 0x60: return d.stadr
		}
		return 0
	}
	i, ok := channel_of(a)
	if !ok do return 0
	c := &d.ch[i]
	switch a & 0xf0 {
	case 0x00: return c.chcr
	case 0x10: return c.madr
	case 0x20: return c.qwc
	case 0x30: return c.tadr
	case 0x40: return c.asr[0]
	case 0x50: return c.asr[1]
	case 0x80: return c.sadr
	}
	return 0
}

@(private = "file")
set_stadr :: proc(m: ^Machine, a: u32) {
	m.dma.stadr = a
	if d, ok := stall_drain(&m.dma).?; ok && active(&m.dma, d) do run(m, d)
}

dmac_write :: proc(m: ^Machine, a, v: u32) {
	d := &m.dma
	if a == 0x1000f590 {
		d.enabler = v
		return
	}
	if a >= 0x1000e000 {
		switch a & 0xff {
		case 0x00: d.ctrl = v
		case 0x10:
			// the low half clears and the high half toggles
			d.stat = d.stat & 0xffff &~ v | (d.stat ~ v) & 0xffff0000
			d.dirty = true
		case 0x20: d.pcr = v
		case 0x30: d.sqwc = v
		case 0x40: d.rbsr = v
		case 0x50: d.rbor = v
		case 0x60: set_stadr(m, v)
		}
		return
	}
	i, ok := channel_of(a)
	if !ok do return
	c := &d.ch[i]
	switch a & 0xf0 {
	case 0x00:
		// while a channel runs, only STR can be written
		if c.chcr & STR != 0 {
			if v & STR == 0 do c.chcr &~= STR
			return
		}
		c.chcr = v
		if i == .Sif0 do d.sif0_end, d.sif0_irq = false, false
		if v & STR != 0 do restart(c)
		if active(d, i) do run(m, i)
	case 0x10: c.madr = v
	case 0x20: c.qwc = v & 0xffff
	case 0x30: c.tadr = v
	case 0x40: c.asr[0] = v
	case 0x50: c.asr[1] = v
	case 0x80: c.sadr = v
	}
}

// A source chain that starts with a nonzero QWC takes the TAG field of CHCR as the last tag read.
@(private = "file")
restart :: proc(c: ^Channel) {
	chcr := Chcr(c.chcr)
	if chcr.mode != .Chain || c.qwc == 0 {
		c.in_packet = false
		return
	}
	c.in_packet = true
	c.packet_ends = chcr.id == .Refe || chcr.id == .End || (chcr.irq && chcr.tie)
}

// The physical address of a DMA address, whose bit 31 selects the scratchpad.
@(private = "file")
place :: #force_inline proc "contextless" (a: u32) -> u32 {
	return on(a, 31) ? SCRATCH_BASE + a & 0x3ff0 : a & 0x7ffffff0
}

@(private = "file")
load_quad :: proc(m: ^Machine, a: u32) {
	p := place(a)
	m.dma.quad = {dev_phys_read64(m, p), dev_phys_read64(m, p + 8)}
}

@(private = "file")
store_quad :: proc(m: ^Machine, a: u32) {
	p := place(a)
	dev_phys_write64(m, p, m.dma.quad[0])
	dev_phys_write64(m, p + 8, m.dma.quad[1])
}

// Resumes the channels that wait for the IOP and the IPU.
dmac_service :: proc(m: ^Machine) {
	if active(&m.dma, .Sif0) do run(m, .Sif0)
	dmac_service_ipu(m)
}

dmac_service_ipu :: proc(m: ^Machine) {
	if active(&m.dma, .To_Ipu) do run(m, .To_Ipu)
	if active(&m.dma, .From_Ipu) do run(m, .From_Ipu)
}

// Whether `dmac_service` would move data.
dmac_needs_service :: proc(m: ^Machine) -> bool {
	d := &m.dma
	return(
		(active(d, .Sif0) && m.sif.f0.count >= 4) ||
		(active(d, .To_Ipu) && ipu_can_put(&m.ipu)) ||
		(active(d, .From_Ipu) && m.ipu.out_count > 0) \
	)
}

dmac_advance :: proc(m: ^Machine, clocks: i64) {
	d := &m.dma
	if !d.gif_finishing do return
	d.gif_left -= clocks
	if d.gif_left > 0 do return
	d.gif_finishing = false
	finish(m, .Gif)
	vif_resume_flush(m, 1)
	dmac_service_channel(m, .Vif1)
}

dmac_service_channel :: proc(m: ^Machine, i: Dma_Id) {
	// the GIF chain has ended when only its completion is pending
	if i == .Gif && m.dma.gif_finishing do return
	if active(&m.dma, i) do run(m, i)
}

@(private = "file")
run :: proc(m: ^Machine, i: Dma_Id) {
	d := &m.dma
	c := &d.ch[i]
	if i == .Gif do d.moved = 0
	if i == .From_Spr && mfifo_drain(d) != nil do c.madr = ring(d, c.madr)
	switch Chcr(c.chcr).mode {
	case .Normal: if !normal(m, i) do return
	case .Chain:
		done := i == .Sif0 ? dest_chain(m, i) : source_chain(m, i)
		if !done do return
	case .Interleave: interleave(m, i)
	case .Undefined:
	}
	if i == .From_Spr {
		if to, ok := mfifo_drain(d).?; ok {
			finish(m, i)
			if d.ch[to].chcr & STR != 0 do run(m, to)
			return
		}
	}
	if i == .Gif && d.moved > 0 {
		d.gif_left = d.moved
		d.gif_finishing = true
		return
	}
	finish(m, i)
}

@(private = "file")
finish :: proc(m: ^Machine, i: Dma_Id) {
	m.dma.ch[i].chcr &~= STR
	m.dma.stat |= 1 << u32(i)
	m.dma.dirty = true
}

// Whether the channel reads memory; VIF1 can also read from the GS.
@(private = "file")
from_memory :: proc(m: ^Machine, i: Dma_Id) -> bool {
	if i == .Vif1 do return Chcr(m.dma.ch[i].chcr).from_memory
	return i == .Vif0 || i == .Gif || i == .To_Ipu || i == .Sif1
}

// ---- the devices at the other end ----

@(private = "file")
put :: proc(m: ^Machine, i: Dma_Id) {
	q := m.dma.quad
	#partial switch i {
	case .Vif0, .Vif1: vif_put(m, int(i), q)
	case .Gif: gif_path3_put(m, q)
	case .To_Ipu: ipu_put(&m.ipu, q)
	case .Sif1:
		for w in transmute([4]u32)q do ring_push(&m.sif.f1, w)
	}
}

@(private = "file")
get :: proc(m: ^Machine, i: Dma_Id) {
	q := &m.dma.quad
	q^ = {}
	#partial switch i {
	case .Vif1:
		if m.vif[1].fdr {
			gspriv_sync(m)
			for &w in (^[4]u32)(q) do w = gs_read_word(&m.gs)
		}
	case .From_Ipu:
		if m.ipu.out_count >= 2 {
			for &half in q do half = ipu_pop(&m.ipu)
		}
	case .Sif0:
		if m.sif.f0.count >= 4 {
			for &w in (^[4]u32)(q) do w = ring_pop(&m.sif.f0)
		}
	}
}

// Whether the device can take or give a quadword now.
@(private = "file")
ready :: proc(m: ^Machine, i: Dma_Id) -> bool {
	#partial switch i {
	case .Vif0, .Vif1: return vif_can_put(&m.vif[int(i)])
	case .Gif: return gif_path3_can_put(&m.gif)
	case .From_Ipu: return m.ipu.out_count > 0
	case .To_Ipu: return ipu_can_put(&m.ipu)
	case .Sif0: return m.sif.f0.count >= 4
	}
	return true
}

// Moves one quadword in the direction of the channel.
@(private = "file")
move :: proc(m: ^Machine, i: Dma_Id, a: u32) {
	c := &m.dma.ch[i]
	switch {
	case i == .To_Spr:
		load_quad(m, a)
		store_quad(m, 0x80000000 | c.sadr)
		c.sadr = (c.sadr + 16) & 0x3ff0
	case i == .From_Spr:
		load_quad(m, 0x80000000 | c.sadr)
		store_quad(m, a)
		c.sadr = (c.sadr + 16) & 0x3ff0
	case from_memory(m, i):
		load_quad(m, a)
		put(m, i)
	case:
		get(m, i)
		store_quad(m, a)
	}
}

// ---- the transfers; false when they wait for a device ----

@(private = "file")
normal :: proc(m: ^Machine, i: Dma_Id) -> bool {
	source := stall_source(&m.dma) == i
	start := m.dma.ch[i].madr
	done := move_all(m, i)
	if source && m.dma.ch[i].madr != start do set_stadr(m, m.dma.ch[i].madr)
	return done
}

// Gives quadwords of the main memory to the VIF or the GIF at once. Returns how many; 0 when the next must go through `move`.
@(private = "file")
bulk :: proc(m: ^Machine, i: Dma_Id) -> u32 {
	c := &m.dma.ch[i]
	if !from_memory(m, i) || on(c.madr, 31) || in_ring(&m.dma, i) || stall_drain(&m.dma) == i do return 0
	a := c.madr & 0x7ffffff0
	if a >= EE_RAM || a + c.qwc * 16 > EE_RAM do return 0
	src := slice.reinterpret([]u32, m.bus.ram[a:][:c.qwc * 16])
	return i == .Gif ? gif_path3_quads(m, src) : vif_quads(m, int(i), src)
}

@(private = "file")
move_all :: proc(m: ^Machine, i: Dma_Id) -> bool {
	d := &m.dma
	c := &d.ch[i]
	for c.qwc > 0 {
		if !ready(m, i) do return false
		if stalled(d, i) {
			d.stat |= D_STALL
			d.dirty = true
			return false
		}
		if i == .Vif0 || i == .Vif1 || (i == .Gif && c.qwc > 1) {
			if k := bulk(m, i); k > 0 {
				if i == .Gif do d.moved += i64(k)
				c.madr += k * 16
				c.qwc -= k
				continue
			}
		}
		move(m, i, c.madr)
		if i == .Gif do d.moved += 1
		c.madr += 16
		// the end of the ring; a REF packet elsewhere does not reach it
		if c.madr == d.rbor + d.rbsr + 16 && in_ring(d, i) do c.madr = d.rbor
		c.qwc -= 1
	}
	return true
}

// SIF0: every packet starts with a tag from the source.
@(private = "file")
dest_chain :: proc(m: ^Machine, i: Dma_Id) -> bool {
	d := &m.dma
	c := &d.ch[i]
	for {
		if c.qwc == 0 && !d.sif0_end {
			if !ready(m, i) do return false
			get(m, i)
			tag := d.quad[0]
			t := Chcr(u32(tag))
			c.chcr = c.chcr & 0xffff | u32(tag) & 0xffff0000
			c.qwc = u32(tag) & 0xffff
			c.madr = u32(tag >> 32) & 0x7ffffff0
			d.sif0_end = t.id == .End
			d.sif0_irq = t.irq
		}
		if !normal(m, i) do return false
		done := d.sif0_end || (d.sif0_irq && Chcr(c.chcr).tie)
		d.sif0_irq = false
		if done {
			d.sif0_end = false
			return true
		}
	}
}

@(private = "file")
interleave :: proc(m: ^Machine, i: Dma_Id) {
	c := &m.dma.ch[i]
	skip := m.dma.sqwc & 0xff
	size := m.dma.sqwc >> 16 & 0xff
	if size == 0 do return
	for c.qwc > 0 {
		n := min(c.qwc, size)
		for _ in 0 ..< n {
			move(m, i, c.madr)
			c.madr += 16
		}
		c.qwc -= n
		c.madr += skip * 16
	}
}

@(private = "file")
source_chain :: proc(m: ^Machine, i: Dma_Id) -> bool {
	if !from_memory(m, i) && i != .From_Spr && i != .To_Spr do return true
	d := &m.dma
	c := &d.ch[i]
	for _ in 0 ..< 0x100000 {
		if c.in_packet {
			if !normal(m, i) do return false
			c.in_packet = false
			if c.packet_ends do return true
			continue
		}
		if mfifo_drain(d) == i {
			c.tadr = ring(d, c.tadr)
			if c.tadr == d.ch[.From_Spr].madr {
				d.stat |= D_MFIFO_EMPTY
				d.dirty = true
				return false
			}
		}
		at := c.tadr
		load_quad(m, at)
		tag := d.quad[0]
		if Chcr(c.chcr).tte {
			#partial switch i {
			case .To_Spr:
				// the scratchpad takes the whole tag quadword
				store_quad(m, 0x80000000 | c.sadr)
				c.sadr = (c.sadr + 16) & 0x3ff0
			case .Vif0, .Vif1: vif_put_tag(m, int(i), d.quad[1])
			case .Gif, .From_Spr:
			case: put(m, i)
			}
		}
		t := u32(tag)
		qwc := t & 0xffff
		target := u32(tag >> 32)
		chcr := Chcr(c.chcr & 0xffff | t & 0xffff0000)
		c.chcr = u32(chcr)
		c.qwc = qwc
		madr, next := at + 16, at + 16
		end := false
		switch chcr.id {
		case .Refe:
			madr = target
			end = true
		case .Cnt: next = madr + qwc * 16
		case .Next: next = target
		case .Ref, .Refs: madr = target
		case .Call:
			c.madr = madr
			if chcr.asp >= 2 do return true
			c.asr[chcr.asp] = madr + qwc * 16
			chcr.asp += 1
			next = target
		case .Ret:
			if chcr.asp == 0 {
				end = true
			} else {
				next = c.asr[chcr.asp == 1 ? 0 : 1]
				chcr.asp -= 1
			}
		case .End: end = true
		}
		// the data after the tag is in the ring too
		if mfifo_drain(d) == i && chcr.id != .Refe && chcr.id != .Ref && chcr.id != .Refs do madr = ring(d, madr)
		c.chcr = u32(chcr)
		c.madr = madr
		c.tadr = next
		stops := end || (chcr.irq && chcr.tie)
		if !normal(m, i) {
			c.in_packet = true
			c.packet_ends = stops
			return false
		}
		if stops do return true
	}
	return true
}
