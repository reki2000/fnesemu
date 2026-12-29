// The privileged registers of the GS, the events that wait for the CPU, and the scanlines at which they arrive.
//
// The Silica core draws on its own thread and lets the EE run a number of scanlines ahead. SIGNAL and FINISH reach the CPU that many scanlines after the line in which they were sent. This core has one thread and does the drawing at once, but delivers the events at the same scanlines.
package ps2

@(private = "file")
P_PMODE :: 0
P_SMODE2 :: 2
@(private = "file")
P_CSR :: 15
P_IMR :: 16
@(private = "file")
P_SIGLBLID :: 18

@(private = "file")
CSR_SIGNAL :: 1
@(private = "file")
CSR_VSINT :: 8

@(private = "file")
Held_Kind :: enum u64 {
	Register,
	Q,
	Quad,
}

// the scanline of an event that the CPU did not clear yet for sure
@(private = "file")
NO_LINE :: 0xffffffff

// The scanlines that the EE may be ahead: while interrupts of the drawing come, while they are enabled but none came for long, and while they are masked. A program that draws the next part after each interrupt loses that time once for each part, so the first lead shrinks by what a frame has lost, down to LEAD_LEAST.
@(private = "file")
LEAD_INTERRUPT :: 64
@(private = "file")
LEAD_LEAST :: 16
@(private = "file")
LEAD_QUIET :: 131
@(private = "file")
LEAD_FREE :: 262
// How long interrupts are expected after one came, and after a start: 10 seconds and 8 frames.
@(private = "file")
EXPECT_LINES :: 157200
@(private = "file")
START_LINES :: 2096
@(private = "file")
LEAD_ROOM :: 512

// The room for events that the EE did not take yet. Those of LEAD_FREE scanlines fit; later ones would replace them.
@(private = "file")
EVENT_ROOM :: 16384

// The end of the work before a scanline or a synchronization.
@(private = "file")
Answer :: struct {
	line:   u32,
	sync:   bool,
	// the number of events up to here
	events: u32,
}

// A write to SIGNAL, FINISH or LABEL.
@(private = "file")
Event :: struct {
	v: u64,
	r: u32,
}

@(private = "file")
Queue :: struct($T: typeid, $N: u32) {
	items:     [N]T,
	at, count: u32,
}

@(private = "file")
push :: proc(q: ^Queue($T, $N), v: T) {
	q.items[(q.at + q.count) % N] = v
	q.count += 1
}

@(private = "file")
drop :: proc(q: ^Queue($T, $N)) {
	q.at = (q.at + 1) % N
	q.count -= 1
}

// What both ends keep about the drawing. It stays when the machine is reset.
Delivery :: struct {
	// no work since the last synchronization
	clean:       bool,
	// the scanlines that have ended, and those whose answers were taken
	line:        u32,
	reached:     u32,
	// the scanline of the latest work
	work_line:   u32,
	// the last scanline whose flags the CPU has cleared before it saw them
	cleared:     [2]u32,
	// the scanline up to which interrupts are expected
	expect_line: u32,
	// the scanline at which the CPU saw the last event, and the scanlines that this frame has lost with events sent after the one before was seen
	seen_line:   u32,
	lost:        u32,
	// the answers that were not taken, and those that the CPU does not see yet
	pending:     Queue(Answer, 1024),
	early:       Queue(Answer, LEAD_ROOM),
	// the events that the EE has taken
	event_at:    u32,
	events:      [EVENT_ROOM]Event,
	event_count: u32,
}

@(private = "file")
delivery_event :: proc(d: ^Delivery, r: u32, v: u64) {
	d.events[d.event_count % EVENT_ROOM] = {v, r}
	d.event_count += 1
}

// Notes that work was done in the present scanline.
delivery_work :: proc(d: ^Delivery) {
	d.clean = false
	d.work_line = d.line
}

@(private = "file")
working :: proc(d: ^Delivery) -> bool {
	return !d.clean && d.reached <= d.work_line
}

@(private = "file")
answer :: proc(d: ^Delivery, synchronizing: bool) {
	push(&d.pending, Answer{d.line, synchronizing, d.event_count})
}

// Takes the next answer. Returns whether it was that to a synchronization.
@(private = "file")
take :: proc(d: ^Delivery) -> bool {
	if d.pending.count == 0 do return true
	r := d.pending.items[d.pending.at]
	drop(&d.pending)
	d.reached = r.line
	push(&d.early, r)
	return r.sync
}

// A write that waits for the CPU to clear SIGNAL.
@(private = "file")
Held :: struct {
	kind, a, b: u64,
}

Priv :: struct {
	// the registers in the order of their addresses
	reg:        [19]u64,
	field:      u32,
	interrupts: u32,
	// The events that wait for the CPU to clear SIGNAL, by the kind, the register with its scanline, and the data. A state may also hold writes of the drawing, which `gspriv_apply_held` takes out.
	held:       [dynamic]Held,
	held_at:    int,
}

priv_destroy :: proc(p: ^Priv) {
	delete(p.held)
}

// The events in the layout of the Silica core: the number of words plus one, the Q of the drawing, and three words for each event without the scanline of its register.
priv_state :: proc(p: ^Priv, s: ^State, q: u32) {
	words := st_length(s, (len(p.held) - p.held_at) * 3 + 1, 0x4000000)
	st_long(s, i64(q))
	if s.loading {
		resize(&p.held, max(words - 1, 0) / 3)
		p.held_at = 0
	}
	for &h in p.held[p.held_at:] {
		st_int(s, &h.kind)
		a := s.loading ? h.a : h.a & 0xff
		st_int(s, &a)
		if s.loading do h.a = a
		st_int(s, &h.b)
	}
}

@(private = "file")
priv_index :: proc(a: u32) -> (int, bool) {
	r := a & 0x1fff
	if r & 15 != 0 do return 0, false
	if r <= 0xe0 do return int(r >> 4), true
	switch r {
	case 0x1000: return 15, true
	case 0x1010: return 16, true
	case 0x1040: return 17, true
	case 0x1080: return 18, true
	}
	return 0, false
}

gspriv_read :: proc(m: ^Machine, a: u32) -> u64 {
	i, ok := priv_index(a)
	if !ok do return 0
	if i == P_CSR || i == P_SIGLBLID do flags(m)
	v := m.gsp.reg[i]
	if i != P_CSR do return v
	// a read that ends after the vertical blank starts sees the next field
	early := machine_upcoming_vblank(m) == 1 << INT_VBLANK_START
	return v | u64(m.gsp.field ~ u32(early)) << 13 | 0x551b0000
}

gspriv_write :: proc(m: ^Machine, a: u32, v: u64) {
	i, ok := priv_index(a)
	if !ok do return
	reg := &m.gsp.reg
	switch i {
	case P_SMODE2:
		if (reg[P_SMODE2] ~ v) & 3 != 0 {
			gspriv_sync(m)
			fields_drop(&m.fields)
		}
		reg[P_SMODE2] = v
	case P_CSR:
		if v & 0x200 != 0 do gspriv_reset(m)
		// an event that waits behind a SIGNAL did not come yet
		if reg[P_CSR] & CSR_SIGNAL == 0 {
			for &c, b in m.delivery.cleared {
				if on(u32(v), u32(b)) do c = m.delivery.line
			}
		}
		reg[P_CSR] &~= v & 31
		m.gsp.interrupts &~= u32(v & 31)
	case P_IMR:
		if ~v & reg[P_IMR] & 0x300 != 0 do gspriv_expect(m)
		reg[P_IMR] = v
		interrupt(m)
	case P_SIGLBLID:
		gspriv_sync(m)
		reg[P_SIGLBLID] = v
	case:
		reg[i] = v
	}
}

gspriv_reset :: proc(m: ^Machine) {
	gspriv_sync(m)
	p := &m.gsp
	p.field = 0
	fields_reset(&m.fields)
	p.reg[P_CSR] = 0
	p.reg[P_IMR] = 0xff00
	p.interrupts = 0
	clear(&p.held)
	p.held_at = 0
	m.gs.count = 0
	m.gs.trx_left = 0
	m.gs.reg[R_TRXDIR] = 3
}

@(private = "file")
interrupt :: proc(m: ^Machine) {
	p := &m.gsp
	active := u32(p.reg[P_CSR] & 31 &~ (p.reg[P_IMR] >> 8 & 31))
	if active &~ p.interrupts != 0 do intc_raise(&m.intc, INT_GS)
	p.interrupts = active
}

gspriv_vblank :: proc(m: ^Machine) {
	m.delivery.lost = 0
	if m.gsp.reg[P_SMODE2] & 1 != 0 {
		gspriv_sync(m)
		display_read_picture(m, true)
	}
	m.gsp.field ~= 1
	m.gsp.reg[P_CSR] |= CSR_VSINT
	interrupt(m)
}

// Takes a write of a path to one of the registers 0x00 to 0x62.
gspriv_write_gs :: proc(m: ^Machine, r: u32, v: u64) {
	switch {
	case r < 0x60: gs_write_register(&m.gs, r, v)
	case r <= 0x62: delivery_event(&m.delivery, r, v)
	}
}

// ---- the scanlines ----

// Takes the events that were sent up to `line`, and shows them to the CPU.
@(private = "file")
deliver :: proc(m: ^Machine, line: u32) {
	d := &m.delivery
	for d.early.count > 0 {
		r := d.early.items[d.early.at]
		if r.line > line do break
		drop(&d.early)
		for d.event_at != r.events {
			e := d.events[d.event_at % EVENT_ROOM]
			d.event_at += 1
			sent: u64 = r.sync ? NO_LINE : u64(r.line)
			append(&m.gsp.held, Held{u64(Held_Kind.Register), u64(e.r) | sent << 32, e.v})
		}
	}
	next_event(m)
}

// Shows the CPU the events up to the next one that waits for it to clear SIGNAL.
@(private = "file")
next_event :: proc(m: ^Machine) {
	p := &m.gsp
	d := &m.delivery
	for p.held_at < len(p.held) {
		h := p.held[p.held_at]
		r := u32(h.a & 0xff)
		if r == 0x60 && p.reg[P_CSR] & CSR_SIGNAL != 0 do return
		p.held_at += 1
		mask := h.b >> 32
		old := p.reg[P_SIGLBLID]
		if r == 0x62 {
			label := (old >> 32) &~ mask | h.b & mask
			p.reg[P_SIGLBLID] = old & 0xffffffff | label << 32
			continue
		}
		if r == 0x60 do p.reg[P_SIGLBLID] = old &~ mask | h.b & mask
		b := r & 1
		d.expect_line = d.line + EXPECT_LINES
		sent := u32(h.a >> 32)
		if sent != NO_LINE && sent > d.seen_line do d.lost += d.line - sent
		d.seen_line = d.line
		if sent <= d.cleared[b] {
			// The CPU cleared the flag before it saw it, but the interrupt came.
			if r == 0x60 do d.cleared[0] = 0
			if !on(u32(p.reg[P_IMR]), 8 + b) do intc_raise(&m.intc, INT_GS)
			continue
		}
		p.reg[P_CSR] |= u64(1) << b
		interrupt(m)
	}
	clear(&p.held)
	p.held_at = 0
}

// Takes over what the drawing has done.
gspriv_sync :: proc(m: ^Machine) {
	d := &m.delivery
	if d.clean do return
	answer(d, true)
	for !take(d) {}
	deliver(m, d.line)
	d.clean = true
}

// Expects interrupts for some frames.
gspriv_expect :: proc(m: ^Machine) {
	d := &m.delivery
	d.expect_line = max(d.expect_line, d.line + START_LINES)
}

// Ends a scanline, and shows the CPU what it may see now.
gspriv_end_line :: proc(m: ^Machine) {
	d := &m.delivery
	d.line += 1
	if !working(d) {
		d.reached = d.line
	} else {
		answer(d, false)
	}
	lead: u32
	switch {
	case m.gsp.reg[P_IMR] >> 8 & 3 == 3: lead = LEAD_FREE
	case d.line >= d.expect_line: lead = LEAD_QUIET
	case d.lost + LEAD_LEAST >= LEAD_INTERRUPT: lead = LEAD_LEAST
	case: lead = LEAD_INTERRUPT - d.lost
	}
	catch_up(m, lead)
}

// Brings the flags up to date for a read of the CPU. A program that uses SIGNAL sees them at once: it often waits for each one, and late ones would add up to more than a frame.
@(private = "file")
flags :: proc(m: ^Machine) {
	if m.delivery.line < m.delivery.expect_line {
		gspriv_sync(m)
	} else {
		catch_up(m, LEAD_LEAST)
	}
	next_event(m)
}

// Shows the CPU what was sent up to `lead` scanlines before this one.
@(private = "file")
catch_up :: proc(m: ^Machine, lead: u32) {
	d := &m.delivery
	if d.line <= lead do return
	due := d.line - lead
	if d.reached < due && !working(d) do d.reached = due
	for d.reached < due && d.pending.count > 0 do take(d)
	deliver(m, due)
}

// Applies the writes of the drawing that a state holds. The events stay.
gspriv_apply_held :: proc(m: ^Machine) {
	p := &m.gsp
	to := p.held_at
	for h in p.held[p.held_at:] {
		switch {
		case h.kind == u64(Held_Kind.Q): m.gs.cur.q = u32(h.b)
		case h.kind == u64(Held_Kind.Quad):
			words := transmute([4]u32)[2]u64{h.a, h.b}
			gs_words_in(&m.gs, words[:])
		case h.a & 0xff < 0x60: gspriv_write_gs(m, u32(h.a & 0xff), h.b)
		case:
			p.held[to] = {h.kind, h.a & 0xff | u64(NO_LINE) << 32, h.b}
			to += 1
		}
	}
	resize(&p.held, to)
}
