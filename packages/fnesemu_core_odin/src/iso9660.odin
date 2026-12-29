// What the core reads of a disc before it runs. A sector may not have been read yet; a lookup is then done again from the start.
package ps2

import "core:strings"

// Reads a raw sector. Returns its bytes, or -1 while the drive reads it. The host of the core is the procedure that does it.
Reader :: #type proc "c" (lba: u32, to: [^]u8) -> i32

Disc_Error :: enum {
	None,
	Wait,
	Not_Found,
}

Disc_File :: struct {
	lba, size: u32,
}

// Reads the 2048 bytes of user data of the sector `lba` of the data track at `first`.
iso_user_data :: proc(read: Reader, first, lba: u32, to: ^[2048]u8) -> Disc_Error {
	raw: [2352]u8 = ---
	n := read(first + lba, raw_data(raw[:]))
	if n < 0 do return .Wait
	if n < len(raw) do return .Not_Found
	at := raw[15] == 2 ? 24 : 16
	copy(to[:], raw[at:])
	return .None
}

// Looks for the file `name` in the root directory of the ISO 9660 volume.
iso_find :: proc(read: Reader, first: u32, name: string) -> (file: Disc_File, err: Disc_Error) {
	sector: [2048]u8
	if err = iso_user_data(read, first, 16, &sector); err != .None do return
	if !strings.has_prefix(string(sector[1:]), "CD001") do return {}, .Not_Found
	blocks := load(sector[:], 80, u32)
	root := load(sector[:], 158, u32)
	sectors := (u64(load(sector[:], 166, u32)) + 2047) / 2048
	// a root outside the volume is of another session
	if sector[181] & 2 == 0 || u64(root) + sectors > u64(blocks) do return {}, .Not_Found
	for k in 0 ..< u32(sectors) {
		if err = iso_user_data(read, first, root + k, &sector); err != .None do return
		for at := 0; at + 34 <= len(sector); {
			length := int(sector[at])
			if length == 0 do break
			chars := int(sector[at + 32])
			if length < 34 || at + length > len(sector) || 33 + chars > length do return {}, .Not_Found
			id := string(sector[at + 33:][:chars])
			ends := chars == len(name) || (chars > len(name) && id[len(name)] == ';')
			if ends && sector[at + 25] & 2 == 0 && strings.has_prefix(id, name) {
				return {load(sector[:], at + 2, u32), load(sector[:], at + 10, u32)}, .None
			}
			at += length
		}
	}
	return {}, .Not_Found
}
