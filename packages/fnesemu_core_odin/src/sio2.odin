// The SIO2 with the controller on port 0 and a memory card on port 2. The layouts are described in sio2.dart, pad.dart and memory_card.dart.
package ps2

@(private = "file")
FIFO_SIZE :: 8192
@(private = "file")
BLOCK_ROOM :: 262144

// the bit in the button word of each pressure byte
@(private = "file", rodata)
pressure_bit := [12]u32{5, 7, 4, 6, 12, 13, 14, 15, 10, 11, 8, 9}

// The bytes from `at` to `count` wait to be taken.
@(private = "file")
Byte_Queue :: struct {
	data:      [FIFO_SIZE]u8,
	at, count: u32,
}

Sio2 :: struct {
	send3:         [16]u32,
	send1, send2:  [4]u32,
	// the bytes that the CPU sends
	out:           Byte_Queue,
	// the bytes of the last transfer that wait to be received
	input:         [FIFO_SIZE]u8,
	in_at:         u32,
	in_count:      u32,
	// the command blocks of DMA channel 11
	blocks:        u32,
	block_len:     [256]u32,
	block_data:    [BLOCK_ROOM]u8,
	block_bytes:   u32,
	// the replies of the last transfer, 512 bytes apart
	replies:       u32,
	reply_len:     [16]u32,
	reply:         [16 * 512]u8,
	control:       u32,
	stat6c:        u32,
	reply_ready:   bool,
	kept:          Kept,
	sent:          [512]u8,
	sent_len:      u32,

	// the controller
	analog:        bool,
	config:        bool,
	response_mask: u32,
	rumble:        [6]u32,
	// the button word, 0 = pressed, and the bytes of the right and the left stick, set by the host
	buttons:       u32,
	stick:         [4]u32,

	// the memory card
	card:          ^Card,
	card_dirty:    bool,
	terminator:    u32,
	page, offset:  u32,
}

sio2_power_on :: proc(x: ^Sio2) {
	x.response_mask = 0x3f
	x.rumble = 0xff
	x.buttons = 0xffff
	x.stick = 0x80
	x.terminator = 0x55
}

@(private = "file")
queue_state :: proc(s: ^State, data: ^[FIFO_SIZE]u8, at, count: ^u32) {
	n := u32(st_length(s, int(count^ - at^), FIFO_SIZE))
	if s.loading do at^, count^ = 0, n
	for &v in data[at^:][:n] do st_int(s, &v)
}

sio2_state :: proc(x: ^Sio2, s: ^State) {
	st_section(s, "sio2")
	st_count(s, 16)
	for &v in x.send3 do st_int(s, &v)
	st_count(s, 4)
	for &v in x.send1 do st_int(s, &v)
	st_count(s, 4)
	for &v in x.send2 do st_int(s, &v)
	queue_state(s, &x.out.data, &x.out.at, &x.out.count)
	queue_state(s, &x.input, &x.in_at, &x.in_count)
	x.blocks = u32(st_length(s, int(x.blocks), len(x.block_len)))
	at: u32
	for &length in x.block_len[:x.blocks] {
		length = u32(st_length(s, int(length), int(BLOCK_ROOM - at)))
		for &v in x.block_data[at:][:length] do st_int(s, &v)
		at += length
	}
	x.block_bytes = at
	x.replies = u32(st_length(s, int(x.replies), len(x.reply_len)))
	for &length, b in x.reply_len[:x.replies] {
		length = u32(st_length(s, int(length), 512))
		for &v in x.reply[b * 512:][:length] do st_int(s, &v)
	}
	st_count(s, 2)
	st_ints(s, &x.control, &x.stat6c)
	st_flag(s, &x.reply_ready)
	kept_state(&x.kept, s)
	st_flag(s, &x.analog)
	st_flag(s, &x.config)
	st_count(s, 7)
	st_int(s, &x.response_mask)
	for &v in x.rumble do st_int(s, &v)
	had := x.card != nil
	st_flag(s, &had)
	if s.loading && had != (x.card != nil) do s.failed = true
	if x.card == nil do return
	st_count(s, 3)
	st_ints(s, &x.terminator, &x.page, &x.offset)
	st_array(s, x.card[:])
	if s.loading do x.card_dirty = true
}

sio2_block_byte :: proc(x: ^Sio2, v: u8) {
	if x.block_bytes < BLOCK_ROOM {
		x.block_data[x.block_bytes] = v
		x.block_bytes += 1
	}
}

sio2_block_end :: proc(x: ^Sio2, size: u32) {
	if x.blocks < len(x.block_len) {
		x.block_len[x.blocks] = size
		x.blocks += 1
	}
}

sio2_receive :: proc(x: ^Sio2) -> u32 {
	if x.in_at == x.in_count do return 0xff
	v := x.input[x.in_at]
	x.in_at += 1
	if x.in_at == x.in_count do x.reply_ready = false
	return u32(v)
}

@(private = "file")
queue :: proc(x: ^Sio2, v: u8) {
	if x.out.count < FIFO_SIZE {
		x.out.data[x.out.count] = v
		x.out.count += 1
	}
}

@(private = "file")
sent_at :: proc(x: ^Sio2, i: u32) -> u32 {
	return i < x.sent_len ? u32(x.sent[i]) : 0
}

// ---- the controller ----

@(private = "file")
pressure :: proc(x: ^Sio2) -> bool {
	return x.analog && x.response_mask & 0x3ffc0 != 0
}

// Puts the reply to a command into `reply`. Bytes past the data read as 0, and a command that is not accepted reads as 0xff.
@(private = "file")
pad_transfer :: proc(x: ^Sio2, reply: []u8) {
	command := sent_at(x, 1)
	arg := sent_at(x, 3)
	mode: u8 = x.config ? 0xf3 : !x.analog ? 0x41 : pressure(x) ? 0x79 : 0x73
	data: [18]u32
	known := true
	if command == 0x42 || (command == 0x43 && !x.config) {
		data[0] = x.buttons & 0xff
		data[1] = x.buttons >> 8
		if x.analog || x.config {
			copy(data[2:6], x.stick[:])
			if command == 0x42 && pressure(x) {
				for bit, i in pressure_bit do data[6 + i] = on(x.buttons, bit) ? 0 : 0xff
			}
		}
	} else if command != 0x43 && !x.config {
		known = false
	}
	if command == 0x43 {
		x.config = arg == 1
	} else if x.config && command != 0x42 {
		mask := x.response_mask
		switch command {
		case 0x40: data[2], data[5] = 2, 0x5a
		case 0x41:
			if x.analog {
				data[0], data[1], data[2] = mask & 0xff, mask >> 8 & 0xff, mask >> 16 & 0xff
				data[5] = 0x5a
			}
		case 0x44: x.analog = arg == 1
		case 0x45: data[0], data[1], data[2], data[3], data[4] = 3, 2, u32(x.analog), 2, 1
		case 0x46:
			data[2] = 1
			data[3] = arg == 0 ? 2 : 1
			data[4] = u32(arg != 0)
			data[5] = arg == 0 ? 0x0a : 0x14
		case 0x47: data[2], data[4] = 2, 1
		case 0x4c: data[3] = arg == 0 ? 4 : 7
		case 0x4d:
			for &motor, i in x.rumble {
				data[i] = motor
				motor = sent_at(x, u32(3 + i))
			}
		case 0x4f:
			x.response_mask = arg | sent_at(x, 4) << 8 | (sent_at(x, 5) & 3) << 16
			data[5] = 0x5a
		case: known = false
		}
	}
	if !known do return
	for &to, i in reply {
		switch i {
		case 0: to = 0xff
		case 1: to = mode
		case 2: to = 0x5a
		case: to = i < 21 ? u8(data[i - 3]) : 0
		}
	}
}

// ---- the memory card ----

@(private = "file")
card_put :: proc(x: ^Sio2, at, length, v: u32) {
	if at < length do x.reply[x.replies * 512 + at] = u8(v)
}

@(private = "file")
card_ack :: proc(x: ^Sio2, index, length: u32) {
	if index + 1 < length {
		card_put(x, index, length, 0x2b)
		card_put(x, index + 1, length, x.terminator)
	}
}

@(private = "file")
card_byte :: proc(x: ^Sio2) -> ^u8 {
	return &x.card[x.page * CARD_PAGE_SIZE + x.offset]
}

@(private = "file")
card_advance :: proc(x: ^Sio2) {
	x.offset += 1
	if x.offset == CARD_PAGE_SIZE {
		x.offset = 0
		x.page = (x.page + 1) % CARD_PAGES
	}
}

// Puts the reply into `reply`. Returns false when the card does not take the command.
@(private = "file")
card_transfer :: proc(x: ^Sio2, length: u32) -> bool {
	last := length - 2
	end := length - 1
	switch sent_at(x, 1) {
	case 0x11, 0x12, 0x81, 0xbf, 0xf3, 0xf7: card_ack(x, last, length)
	case 0x21, 0x22, 0x23:
		page := sent_at(x, 2) | sent_at(x, 3) << 8 | sent_at(x, 4) << 16 | sent_at(x, 5) << 24
		x.page = page % CARD_PAGES
		x.offset = 0
		card_ack(x, last, length)
	case 0x26:
		// page size, block size, page count and a checksum
		card_put(x, 2, length, 0x2b)
		for v, i in ([8]u32{0, 2, 16, 0, 0, 0x40, 0, 0}) do card_put(x, u32(3 + i), length, v)
		if length > 12 {
			card_put(x, 11, length, 0x52)
			card_put(x, 12, length, x.terminator)
		}
	case 0x27:
		x.terminator = sent_at(x, 2)
		card_ack(x, last, length)
	case 0x28:
		if length >= 5 {
			card_put(x, 2, length, 0x2b)
			card_put(x, 3, length, x.terminator)
			card_put(x, 4, length, 0x55)
		}
	case 0x42:
		for i: u32 = 0; i < sent_at(x, 2) && 3 + i < length; i += 1 {
			card_byte(x)^ = u8(sent_at(x, 3 + i))
			card_advance(x)
		}
		x.card_dirty = true
		card_ack(x, 2, length)
		card_put(x, end, length, x.terminator)
	case 0x43:
		n := sent_at(x, 2)
		sum: u32
		for i: u32 = 0; i < n && 4 + i < length; i += 1 {
			v := u32(card_byte(x)^)
			card_advance(x)
			card_put(x, 4 + i, length, v)
			sum ~= v
		}
		card_ack(x, 2, length)
		card_put(x, 4 + n, length, sum)
		card_put(x, end, length, x.terminator)
	case 0x82:
		first := (x.page &~ 15) * CARD_PAGE_SIZE
		for &v in x.card[first:][:16 * CARD_PAGE_SIZE] do v = 0xff
		x.card_dirty = true
		card_ack(x, last, length)
	case 0xf0:
		switch {
		case length < 14: card_ack(x, last, length)
		case sent_at(x, 2) == 6 || sent_at(x, 2) == 7 || sent_at(x, 2) == 11: card_ack(x, 12, length)
		case:
			card_put(x, 3, length, 0x2b)
			for i in u32(4) ..< 13 do card_put(x, i, length, 0)
			card_put(x, 13, length, x.terminator)
		}
	case: return false
	}
	return true
}

sio2_read :: proc(m: ^Machine, a: u32) -> u32 {
	x := &m.sio2
	o := a - 0x1f808200
	switch o {
	case 0x00 ..= 0x3f: return x.send3[o >> 2]
	case 0x40 ..= 0x4f: return x.send1[(o - 0x40) >> 2]
	case 0x50 ..= 0x5f: return x.send2[(o - 0x50) >> 2]
	case 0x64: return sio2_receive(x)
	case 0x68: return x.control
	case 0x6c: return x.stat6c
	case 0x70: return 0xf
	case 0x74: return 0
	}
	return u32(kept_get(&x.kept, a))
}

sio2_write :: proc(m: ^Machine, a, v: u32) {
	x := &m.sio2
	o := a - 0x1f808200
	switch o {
	case 0x00 ..= 0x3f: x.send3[o >> 2] = v
	case 0x40 ..= 0x4f: x.send1[(o - 0x40) >> 2] = v
	case 0x50 ..= 0x5f: x.send2[(o - 0x50) >> 2] = v
	case 0x60: queue(x, u8(v))
	case 0x68:
		x.control = v &~ 1
		if v & 1 != 0 do transfer(m)
	case: kept_put(&x.kept, a, u64(v))
	}
}

@(private = "file")
transfer :: proc(m: ^Machine) {
	x := &m.sio2
	x.in_at, x.in_count, x.replies = 0, 0, 0
	commands: u32
	for commands < 16 && x.send3[commands] != 0 do commands += 1
	// the DMA blocks hold one command each; otherwise they feed the queue
	per_block := x.blocks == commands
	if !per_block {
		for v in x.block_data[:x.block_bytes] do queue(x, v)
	}
	answered := false
	at: u32
	for k in 0 ..< commands {
		word := x.send3[k]
		length := word >> 18 & 0x1ff
		port := word & 3
		n: u32
		if per_block {
			n = min(length, x.block_len[k])
			for &to, i in x.sent[:n] do to = x.block_data[min(int(at) + i, BLOCK_ROOM - 1)]
			at = u32(min(u64(at) + u64(x.block_len[k]), u64(max(u32))))
		} else {
			for ; n < length && x.out.at < x.out.count; n += 1 {
				x.sent[n] = x.out.data[x.out.at]
				x.out.at += 1
			}
		}
		x.sent_len = n
		reply := x.reply[k * 512:][:length]
		for &v in reply do v = 0xff
		x.reply_len[k] = length
		// a pad is selected by the address byte 0x01 and a card by 0x81
		if port == 0 && n > 0 && x.sent[0] == 1 {
			pad_transfer(x, reply)
			answered = true
		} else if port == 2 && n > 0 && x.sent[0] == 0x81 {
			if x.card != nil && card_transfer(x, length) do answered = true
		}
		copy(x.input[x.in_count:][:length], reply)
		x.in_count += length
		x.replies += 1
	}
	x.blocks, x.block_bytes = 0, 0
	x.out.at, x.out.count = 0, 0
	x.stat6c = answered ? 0x1100 : 0x1d100
	x.reply_ready = x.in_count > 0
	// the receive DMA that waits for the replies ends before the interrupt
	iopio_sio2_received(m)
	iopio_raise(m, IRQ_SIO2)
}
