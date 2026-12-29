// The CDVD controller. N commands complete asynchronously through I_STAT and the CDVD interrupt; S commands return data through a FIFO. See cdvd.dart for the sources of the timing.
package ps2

import "core:slice"

import "core:math/bits"

@(private = "file")
IOP_CLOCK :: 36864000

@(private = "file")
SPIN_UP :: 12275712
@(private = "file")
FAST_SEEK :: 1105920
@(private = "file")
FULL_SEEK :: 3686400
@(private = "file")
STOP_TIME :: 6119424

Cdvd :: struct {
	istat:        u32,
	key:          [15]u8,
	key_valid:    u32,
	n_params:     [256]u32,
	n_count:      u32,
	s_params:     [256]u32,
	s_count:      u32,
	results:      [64]u32,
	r_at:         u32,
	r_count:      u32,
	last_command: u32,
	// seconds from the clock of the host
	rtc:          i64,
	// the sector under the head
	pos:          u32,
	spinning:     bool,
	drive:        u32,
	sticky:       u32,
	err:          u32,
	busy:         i64,
	reading:      bool,
	lba, left:    u32,
	block:        u32,
	wait:         i64,
	data:         [2400]u8,
	data_pos:     u32,
	data_len:     u32,
	raw:          [2400]u8,
	first:        [2400]u8,

	// the disc, set by the host
	ready:        bool,
	disc:         Disc_Info,
	sectors:      u32,
	// the clock of the host in seconds from 2000, JST
	host_clock:   i64,
}

cdvd_state :: proc(c: ^Cdvd, s: ^State) {
	st_section(s, "cdvd")
	st_count(s, 14)
	st_ints(s, &c.istat, &c.key_valid, &c.last_command)
	st_int(s, &c.rtc)
	st_ints(s, &c.drive, &c.sticky, &c.err)
	st_int(s, &c.busy)
	st_ints(s, &c.lba, &c.left, &c.block)
	st_int(s, &c.wait)
	st_ints(s, &c.data_pos, &c.pos)
	st_flags(s, &c.reading, &c.spinning)
	st_array(s, c.key[:])
	c.n_count = u32(st_length(s, int(c.n_count), len(c.n_params)))
	for &v in c.n_params[:c.n_count] do st_int(s, &v)
	c.s_count = u32(st_length(s, int(c.s_count), len(c.s_params)))
	for &v in c.s_params[:c.s_count] do st_int(s, &v)
	n := u32(st_length(s, int(c.r_count - c.r_at), len(c.results)))
	if s.loading do c.r_at, c.r_count = 0, n
	for &v in c.results[c.r_at:][:n] do st_int(s, &v)
	c.data_len = u32(st_length(s, int(c.data_len), len(c.data)))
	st_bytes(s, c.data[:c.data_len])
}

cdvd_active :: proc(c: ^Cdvd) -> bool {
	return c.busy > 0 || c.reading
}

@(private = "file")
drive_status :: proc(c: ^Cdvd) -> u32 {
	switch {
	case !c.ready: return c.drive
	case !c.spinning: return 0
	case c.busy > 0: return 0x12
	}
	return c.reading ? 0x06 : 0x0a
}

// the IOP clocks to read one block
@(private = "file")
block_cycles :: proc(c: ^Cdvd, size: u32) -> i64 {
	rate: i64 = c.disc.dvd ? 5529600 : 3686400
	return IOP_CLOCK * i64(size) / rate
}

// The IOP clocks to move the head, at least 1. A stopped drive spins up first, and a short way is read through.
@(private = "file")
seek :: proc(c: ^Cdvd, to, size: u32) -> i64 {
	delta := abs(i64(to) - i64(c.pos))
	c.pos = to
	if !c.spinning {
		c.spinning = true
		return SPIN_UP
	}
	through := delta * block_cycles(c, size)
	if through < FAST_SEEK do return max(through, 1)
	near: i64 = c.disc.dvd ? 14764 : 4371
	return delta < near ? FAST_SEEK : FULL_SEEK
}

// The first four bytes of the N command parameters from `at`.
@(private = "file")
param :: proc(c: ^Cdvd, at: u32) -> (v: u32) {
	for i in u32(0) ..< 4 {
		if at + i < c.n_count do v |= c.n_params[at + i] << (i * 8)
	}
	return
}

// Makes a disc key of the disc ID that the BIOS browser accepts: four 7-bit letters and a 17-bit number.
@(private = "file")
read_key :: proc(c: ^Cdvd) {
	c.key = {}
	c.key_valid = 0
	id, ok := c.disc.id.?
	if !ok do return
	// the disc key has the letters from the last one on, packed across the bytes
	l := [4]u32{u32(id.letters[0]), u32(id.letters[1]), u32(id.letters[2]), u32(id.letters[3])}
	n := id.number
	mix := [5]u32{
		(l[3] & 1) << 7 | (n >> 10) & 0x7f,
		(l[2] & 3) << 6 | (l[3] >> 1) & 0x3f,
		(l[1] & 7) << 5 | (l[2] >> 2) & 0x1f,
		(l[0] & 15) << 4 | (l[1] >> 3) & 15,
		(n & 31) << 3 | (l[0] >> 4) & 7,
	}
	for v, i in mix do c.key[i] = u8(v)
	c.key[14] = u8((n >> 5 & 31) << 3)
	c.key_valid = 7
}

// The boot logo of sectors 0 to 11 is stored XORed with `key` and rotated right by 3; the drive returns it plain.
@(private = "file")
decrypt :: proc(c: ^Cdvd, key: u8) {
	start: int
	switch c.block {
	case 2064: start = 12
	case 2048: start = 0
	case: return
	}
	for &v in c.data[start:][:2048] do v = bits.rotate_left8(v ~ key, 3)
}

@(private = "file")
take_raw :: proc(c: ^Cdvd, to, from, n: int) {
	copy(c.data[to:][:n], c.raw[from:][:n])
}

@(private = "file")
put_be32 :: proc(c: ^Cdvd, at: int, v: u32) {
	store(c.data[:], at, u32be(v))
}

// Makes the block of a read from the raw sector. A block of ReadDvd has the layer plus 0x20 and the physical sector number in front, where each layer starts at 0x30000.
@(private = "file")
user_bytes :: proc(c: ^Cdvd, lba: u32) {
	mode2 := c.raw[15] == 2 ? 24 : 16
	c.data_len = c.block
	switch c.block {
	case 2064:
		slice.zero(c.data[:2064])
		second := c.disc.layer0 > 0 && lba >= c.disc.layer0
		sector := (second ? lba - c.disc.layer0 : lba) + 0x30000
		put_be32(c, 0, (second ? 0x21000000 : 0x20000000) | sector)
		take_raw(c, 12, mode2, 2048)
	case 2352: take_raw(c, 0, 0, 2352)
	case 2328: take_raw(c, 0, 24, 2328)
	case 2340: take_raw(c, 0, 12, 2340)
	case: take_raw(c, 0, mode2, int(c.block))
	}
}

// The GetToc block: for a DVD the physical format information from byte 12, for a CD zeros.
@(private = "file")
toc :: proc(c: ^Cdvd) {
	for &v in c.data[:2064] do v = 0
	c.data_len = c.disc.dvd ? 2064 : 1024
	if !c.disc.dvd do return
	layer0 := c.disc.layer0 > 0 && c.disc.layer0 < c.sectors ? c.disc.layer0 : c.sectors
	last := 0x30000 + (layer0 > 0 ? layer0 - 1 : 0)
	c.data[12] = 1
	c.data[13] = 2
	c.data[14] = layer0 < c.sectors ? 0x21 : 0x01
	put_be32(c, 16, 0x30000)
	put_be32(c, 20, last)
	put_be32(c, 24, last)
}

@(private = "file")
result :: proc(c: ^Cdvd, v: u32) {
	c.results[c.r_count] = v
	c.r_count += 1
}

@(private = "file")
s_param :: proc(c: ^Cdvd, i: u32) -> i64 {
	return i < c.s_count ? from_bcd(c.s_params[i]) : 0
}

@(private = "file")
s_command :: proc(c: ^Cdvd, code: u32) {
	c.last_command = code
	version := c.s_count > 0 && c.s_params[0] == 0
	c.r_at, c.r_count = 0, 0
	// the commands without another answer give a zero status byte
	if code == 3 && version {
		for v in ([3]u32{3, 6, 2}) do result(c, v)
	}
	result(c, 0)
	switch code {
	case 0x05: c.sticky = drive_status(c)
	case 0x84, 0x85: for _ in 0 ..< 12 do result(c, 0)
	case 0x41: for _ in 0 ..< 15 do result(c, 0)
	case 0x08: read_clock(c)
	case 0x09:
		days := days_of(2000 + s_param(c, 7), s_param(c, 6), s_param(c, 5))
		t := days * 86400 + s_param(c, 3) * 3600 + s_param(c, 2) * 60 + s_param(c, 1)
		c.rtc = t - c.host_clock
	}
	c.s_count = 0
}

@(private = "file")
read_clock :: proc(c: ^Cdvd) {
	t := c.host_clock + c.rtc
	// `%%` is the floored remainder
	rest := t %% 86400
	days := (t - rest) / 86400
	y := 2000 + days / 366
	for days_of(y + 1, 1, 1) <= days do y += 1
	month: i64 = 1
	for month < 12 && days_of(y, month + 1, 1) <= days do month += 1
	for v in ([3]i64{rest % 60, rest / 60 % 60, rest / 3600}) do result(c, bcd(v))
	result(c, 0)
	result(c, bcd(days - days_of(y, month, 1) + 1))
	result(c, bcd(month))
	result(c, bcd(y % 100))
}

// The days from 2000-01-01 to a date, where the month may be out of range.
@(private = "file")
days_of :: proc(y, m, d: i64) -> i64 {
	ym := y * 12 + (m - 1)
	year := ym / 12
	month := ym % 12 + 1
	y1 := month <= 2 ? year - 1 : year
	era := y1 / 400
	yoe := y1 - era * 400
	doy := (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + d - 1
	return era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 730425
}

@(private = "file")
bcd :: proc(v: i64) -> u32 {
	return u32(v / 10 * 16 + v % 10)
}

@(private = "file")
from_bcd :: proc(v: u32) -> i64 {
	return i64((v >> 4) * 10 + v & 15)
}

// ---- the registers and the drive, which need the machine ----

cdvd_read :: proc(m: ^Machine, a: u32) -> u32 {
	c := &m.cdvd
	switch a {
	case 0x1f402005: return cdvd_active(c) ? 0xce : 0x4e
	case 0x1f402006: return c.err
	case 0x1f402008: return c.istat
	case 0x1f40200a: return drive_status(c)
	case 0x1f40200b:
		c.sticky |= drive_status(c)
		return c.sticky
	case 0x1f40200f: return !c.ready ? 0 : c.disc.dvd ? 0x14 : 0x12
	case 0x1f402017: return c.r_at == c.r_count ? 0x40 : 0
	case 0x1f402018:
		if c.r_at == c.r_count do return 0
		c.r_at += 1
		return c.results[c.r_at - 1]
	case 0x1f402016: return c.last_command
	case 0x1f402038: return c.key_valid
	// three groups of five bytes
	case 0x1f402020 ..= 0x1f402037:
		o := a - 0x1f402020
		return o & 7 < 5 ? u32(c.key[(o >> 3) * 5 + o & 7]) : 0
	}
	return 0
}

cdvd_write :: proc(m: ^Machine, a, v: u32) {
	c := &m.cdvd
	switch a {
	case 0x1f402005:
		if c.n_count < len(c.n_params) {
			c.n_params[c.n_count] = v
			c.n_count += 1
		}
	case 0x1f402004: command(m, v)
	case 0x1f402007:
		c.reading = false
		c.busy = 0
	case 0x1f402008: c.istat &~= v
	case 0x1f402017:
		if c.s_count < len(c.s_params) {
			c.s_params[c.s_count] = v
			c.s_count += 1
		}
	case 0x1f402016: s_command(c, v)
	}
}

@(private = "file")
command :: proc(m: ^Machine, code: u32) {
	c := &m.cdvd
	lba := param(c, 0)
	count := param(c, 4)
	selector := c.n_count > 10 ? c.n_params[10] : 0
	c.n_count = 0
	c.reading = false
	c.err = 0
	whole: u32 = c.disc.dvd ? 2064 : 2048
	switch code {
	case 0x06, 0x07, 0x08:
		if !c.ready {
			c.err = 1
			complete(m)
			return
		}
		c.lba, c.left = lba, count
		switch {
		case code == 7: c.block = 2352
		case code == 8: c.block = 2064
		case: c.block = selector == 1 ? 2328 : selector == 2 ? 2340 : 2048
		}
		c.data_pos, c.data_len = 0, 0
		c.busy = seek(c, lba, c.block)
		c.reading = true
		c.wait = 0
	case 0x09:
		toc(c)
		c.data_pos = 0
		c.busy = seek(c, 0, 2064)
	case 0x05:
		c.lba = lba
		c.busy = seek(c, lba, whole)
	case 0x02: c.busy = seek(c, 0, whole)
	case 0x03:
		c.pos = 0
		c.spinning = false
		c.busy = STOP_TIME
	case 0x0c:
		read_key(c)
		c.busy = FAST_SEEK
	case: c.busy = 1000
	}
}

@(private = "file")
complete :: proc(m: ^Machine) {
	m.cdvd.istat |= 2
	iopio_raise(m, IRQ_CDVD)
}

// Advances the drive by IOP clocks.
cdvd_advance :: proc(m: ^Machine, cycles: i64) {
	c := &m.cdvd
	c.sticky |= drive_status(c)
	if c.busy > 0 {
		c.busy -= cycles
		if c.busy > 0 do return
		c.busy = 0
		if !c.reading do complete(m)
		return
	}
	if !c.reading || c.data_pos < c.data_len do return
	if c.left == 0 {
		c.reading = false
		c.istat |= 1
		complete(m)
		return
	}
	c.wait += cycles
	if c.wait < block_cycles(c, c.block) do return
	lba := c.lba
	// -1: the drive has not read it yet
	n := m.host(lba, raw_data(c.raw[:]))
	if n < 0 do return
	n0: i32
	if lba < 12 {
		n0 = m.host(0, raw_data(c.first[:]))
		if n0 < 0 do return
	}
	c.wait = 0
	if n < 2352 {
		c.reading = false
		c.err = 1
		complete(m)
		return
	}
	user_bytes(c, lba)
	if n0 >= 2352 do decrypt(c, c.first[c.first[15] == 2 ? 24 : 16])
	c.data_pos = 0
	c.lba += 1
	c.pos = c.lba
	c.left -= 1
}
