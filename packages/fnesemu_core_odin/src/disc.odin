// What the CDVD tells of the disc: the kind of the medium, the end of its first layer and the ID of the game.
package ps2

import "core:strings"

// the sectors of the longest CD (99 minutes); a larger disc is a DVD
@(private = "file")
CD_SECTORS :: 445500

Disc_Id :: struct {
	letters: [4]u8,
	number:  u32,
}

Disc_Info :: struct {
	dvd:    bool,
	layer0: u32,
	id:     Maybe(Disc_Id),
}

// Looks up everything. The result is .Wait or .None.
disc_look :: proc(read: Reader, first, sectors: u32) -> (info: Disc_Info, err: Disc_Error) {
	dvd, dvd_err := is_dvd(read, first, sectors)
	if dvd_err == .Wait do return info, .Wait
	info.dvd = dvd
	if info.dvd {
		n, layer_err := first_layer(read, first, sectors)
		if layer_err == .Wait do return info, .Wait
		info.layer0 = n
	}
	file, find_err := iso_find(read, first, "SYSTEM.CNF")
	if find_err != .None do return info, find_err == .Wait ? .Wait : .None
	s: [2048]u8
	data_err := iso_user_data(read, first, file.lba, &s)
	if data_err == .Wait do return info, .Wait
	if data_err == .None do info.id = boot_id(&s, min(file.size, len(s)))
	return info, .None
}

// PS2 DVDs are mastered as UDF bridge discs and PS2 CDs as plain ISO 9660 ones, so the volume recognition sequence of UDF tells a DVD.
@(private = "file")
is_dvd :: proc(read: Reader, first, sectors: u32) -> (bool, Disc_Error) {
	if sectors > CD_SECTORS do return true, .None
	s: [2048]u8
	for lba in u32(16) ..< 32 {
		if err := iso_user_data(read, first, lba, &s); err != .None do return false, err
		if is_at(&s, "BEA01") || is_at(&s, "NSR02") || is_at(&s, "NSR03") do return true, .None
		if !is_at(&s, "CD001") && !is_at(&s, "BOOT2") && !is_at(&s, "CDW02") do break
	}
	return false, .None
}

// An image holds no layer information, but each layer of a DVD has its own ISO 9660 volume: the size of the first one leads to the second.
@(private = "file")
first_layer :: proc(read: Reader, first, sectors: u32) -> (u32, Disc_Error) {
	s: [2048]u8
	if err := iso_user_data(read, first, 16, &s); err != .None do return 0, err
	if !is_at(&s, "CD001") do return 0, .Not_Found
	n := load(s[:], 80, u32)
	if n <= 16 || n >= sectors - first do return 0, .Not_Found
	if err := iso_user_data(read, first, n, &s); err != .None do return 0, err
	if s[0] != 1 || !is_at(&s, "CD001") do return 0, .Not_Found
	return n, .None
}

// the identifier of a volume descriptor, at byte 1
@(private = "file")
is_at :: proc(s: ^[2048]u8, text: string) -> bool {
	return strings.has_prefix(string(s[1:]), text)
}

@(private = "file")
is_blank :: proc(c: u8) -> bool {
	switch c {
	case ' ', 9 ..= 13: return true
	}
	return false
}

// Takes the ID, such as `ABCD_123.45`, from the BOOT2 line of SYSTEM.CNF.
@(private = "file")
boot_id :: proc(s: ^[2048]u8, size: u32) -> Maybe(Disc_Id) {
	n := int(size)
	at := 0
	skip_blanks :: proc(s: ^[2048]u8, at, n: int) -> int {
		i := at
		for i < n && is_blank(s[i]) do i += 1
		return i
	}
	for at < n {
		at = skip_blanks(s, at, n)
		if strings.has_prefix(string(s[min(at, len(s)):]), "BOOT2") {
			at = skip_blanks(s, at + 5, n)
			if at < n && s[at] == '=' {
				at = skip_blanks(s, at + 1, n)
				// the name after the last separator of the path
				name := at
				for ; at < n && !is_blank(s[at]); at += 1 {
					if s[at] == ':' || s[at] == '\\' || s[at] == '/' do name = at + 1
				}
				if name + 11 > at || s[name + 4] != '_' || s[name + 8] != '.' do return nil
				id: Disc_Id
				copy(id.letters[:], s[name:])
				for c in id.letters {
					if c < 'A' || c > 'Z' do return nil
				}
				for i in 5 ..< 11 {
					if i == 8 do continue
					c := s[name + i]
					if c < '0' || c > '9' do return nil
					id.number = id.number * 10 + u32(c - '0')
				}
				return id
			}
		}
		for at < n && s[at] != '\n' do at += 1
	}
	return nil
}
