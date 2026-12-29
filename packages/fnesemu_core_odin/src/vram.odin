// GS local memory: the page layouts and the access to a pixel of each format.
package ps2

// The pixel storage formats. A register can also hold a value without a name, which uses the 32-bit layout.
Psm :: enum u32 {
	CT32  = 0x00,
	CT24  = 0x01,
	CT16  = 0x02,
	CT16S = 0x0a,
	T8    = 0x13,
	T4    = 0x14,
	T8H   = 0x1b,
	T4HL  = 0x24,
	T4HH  = 0x2c,
	Z32   = 0x30,
	Z24   = 0x31,
	Z16   = 0x32,
	Z16S  = 0x3a,
}

@(private = "file", rodata)
col32 := [16]u32{0, 1, 4, 5, 8, 9, 12, 13, 2, 3, 6, 7, 10, 11, 14, 15}
@(private = "file", rodata)
blk32 := [32]u32{
	0, 1, 4, 5, 16, 17, 20, 21, 2, 3, 6, 7, 18, 19, 22, 23,
	8, 9, 12, 13, 24, 25, 28, 29, 10, 11, 14, 15, 26, 27, 30, 31,
}
@(private = "file", rodata)
col16 := [32]u32{
	0, 2, 8, 10, 16, 18, 24, 26, 1, 3, 9, 11, 17, 19, 25, 27,
	4, 6, 12, 14, 20, 22, 28, 30, 5, 7, 13, 15, 21, 23, 29, 31,
}
@(private = "file", rodata)
blk16 := [32]u32{
	0, 2, 4, 6, 1, 3, 5, 7, 8, 10, 12, 14, 9, 11, 13, 15,
	16, 18, 20, 22, 17, 19, 21, 23, 24, 26, 28, 30, 25, 27, 29, 31,
}
@(private = "file", rodata)
blk16s := [32]u32{
	0, 2, 16, 18, 1, 3, 17, 19, 8, 10, 24, 26, 9, 11, 25, 27,
	4, 6, 20, 22, 5, 7, 21, 23, 12, 14, 28, 30, 13, 15, 29, 31,
}
@(private = "file", rodata)
col8 := [64]u32{
	0, 4, 16, 20, 32, 36, 48, 52, 2, 6, 18, 22, 34, 38, 50, 54,
	8, 12, 24, 28, 40, 44, 56, 60, 10, 14, 26, 30, 42, 46, 58, 62,
	33, 37, 49, 53, 1, 5, 17, 21, 35, 39, 51, 55, 3, 7, 19, 23,
	41, 45, 57, 61, 9, 13, 25, 29, 43, 47, 59, 63, 11, 15, 27, 31,
}

// The page layout of a group of formats: where its table starts, log2 of the page size in pixels, and log2 of the storage units in a word.
Layout :: struct {
	table:      u32,
	x_bits:     u32,
	y_bits:     u32,
	unit_shift: u32,
}

// The pages in a row of a buffer `bw` units of 64 pixels wide.
pages_in_row :: #force_inline proc "contextless" (l: Layout, bw: u32) -> u32 {
	return l.x_bits == 7 ? (bw + 1) >> 1 : bw
}

// The unit of pixel (x, y) in its page.
@(private = "file")
page_unit :: proc "contextless" (psm: Psm, x, y: u32) -> u32 {
	#partial switch psm {
	case .CT16, .CT16S, .Z16, .Z16S:
		at := (y >> 3 & 7) * 4 + (x >> 4 & 3)
		block := psm == .CT16S || psm == .Z16S ? blk16s[at] : blk16[at]
		if psm >= .Z32 do block ~= 24
		return block * 128 + (y >> 1 & 3) * 32 + col16[(y & 1) * 16 + x & 15]
	case .T8:
		cx := x & 15
		column := y >> 2 & 3
		// the odd columns have the halves of 8 pixels swapped
		at := column & 1 != 0 ? cx ~ 4 : cx
		return blk32[(y >> 4 & 3) * 8 + (x >> 4 & 7)] * 256 + column * 64 + col8[(y & 3) * 16 + at]
	case .T4:
		// a block of 32x16 pixels takes the 8x8 block of the 32-bit page with its x and y swapped, and a pixel takes a nibble of a 32-bit pixel
		swap: u32 = (y + 2) & 4 == 0 ? 0 : 4
		cx := (y & 0x70) >> 1 | (x + swap) & 7
		cy := (x & 0x60) >> 2 | ((y & 0x7c) >> 1 + y & 1) & 7
		return (page_unit_word(.CT32, cx, cy) * 4 + x >> 3 & 3) * 2 + y >> 1 & 1
	}
	return page_unit_word(psm, x, y)
}

// the same for the 32-bit formats
@(private = "file")
page_unit_word :: proc "contextless" (psm: Psm, x, y: u32) -> u32 {
	block := blk32[(y >> 3 & 3) * 8 + (x >> 3 & 7)]
	if psm >= .Z32 do block ~= 24
	return block * 64 + (y >> 1 & 3) * 16 + col32[(y & 1) * 8 + x & 7]
}

// The layouts by format and the page tables, built before the library is used.
@(private = "file")
layouts: [64]Layout
page_table: [45056]u16

@(private = "file")
add_layout :: proc "contextless" (psm: Psm, at, x_bits, y_bits, unit_shift: u32) -> u32 {
	layouts[psm_index(psm)] = {at, x_bits, y_bits, unit_shift}
	for y in 0 ..< u32(1) << y_bits {
		for x in 0 ..< u32(1) << x_bits do page_table[at + (y << x_bits | x)] = u16(page_unit(psm, x, y))
	}
	return at + 1 << (x_bits + y_bits)
}

@(private = "file")
psm_index :: #force_inline proc "contextless" (psm: Psm) -> u32 {
	return u32(psm) & 63
}

@(init, private = "file")
build_layouts :: proc "contextless" () {
	at := add_layout(.CT32, 0, 6, 5, 0)
	for &l in layouts[1:] do l = layouts[0]
	at = add_layout(.Z32, at, 6, 5, 0)
	layouts[psm_index(.Z24)] = layouts[psm_index(.Z32)]
	for psm in ([4]Psm{.CT16, .CT16S, .Z16, .Z16S}) do at = add_layout(psm, at, 6, 6, 1)
	at = add_layout(.T8, at, 7, 6, 2)
	add_layout(.T4, at, 7, 7, 3)
}

layout_of :: #force_inline proc "contextless" (psm: Psm) -> Layout {
	return layouts[psm_index(psm)]
}

// Bits carried by one pixel of the format.
pixel_bits :: proc "contextless" (psm: Psm) -> u32 {
	#partial switch psm {
	case .CT32, .Z32: return 32
	case .CT24, .Z24: return 24
	case .CT16, .CT16S, .Z16, .Z16S: return 16
	case .T8, .T8H: return 8
	}
	return 4
}

// Bits that one pixel of the format takes in the memory.
storage_bits :: proc "contextless" (psm: Psm) -> u32 {
	#partial switch psm {
	case .CT32, .CT24, .Z32, .Z24, .T8H, .T4HL, .T4HH: return 32
	case .CT16, .CT16S, .Z16, .Z16S: return 16
	case .T8: return 8
	}
	return 4
}

color_format :: #force_inline proc "contextless" (psm: Psm) -> Psm {
	return psm >= .Z32 ? Psm(u32(psm) & 15) : psm
}

is_indexed :: proc "contextless" (psm: Psm) -> bool {
	#partial switch psm {
	case .T8, .T8H, .T4, .T4HL, .T4HH: return true
	}
	return false
}

// The units of the pixels of a row: the base of its pages and the row of the page table.
Row_Units :: struct {
	base, table: u32,
}

// The storage unit of pixel (x, y) of the buffer at block `bp` with `pages` pages in a row.
vram_unit :: #force_inline proc "contextless" (l: Layout, bp, pages, x, y: u32) -> u32 {
	base := (bp * 64 + ((y >> l.y_bits) * pages + x >> l.x_bits) * 2048) << l.unit_shift
	in_y := y & (1 << l.y_bits - 1)
	in_x := x & (1 << l.x_bits - 1)
	return base + u32(page_table[l.table + (in_y << l.x_bits | in_x)])
}

// The part of a unit that depends on the row `y` only.
vram_row :: #force_inline proc "contextless" (l: Layout, bp, pages, y: u32) -> Row_Units {
	return {(bp * 64 + (y >> l.y_bits) * pages * 2048) << l.unit_shift, l.table + (y & (1 << l.y_bits - 1)) << l.x_bits}
}

// The unit of the pixel `x` of the row `r`.
vram_unit_in :: #force_inline proc "contextless" (l: Layout, r: Row_Units, x: u32) -> u32 {
	return r.base + (x >> l.x_bits) << (11 + l.unit_shift) + u32(page_table[r.table + x & (1 << l.x_bits - 1)])
}

// `vram_unit_in` for the 32-bit formats.
vram_unit32 :: #force_inline proc "contextless" (r: Row_Units, x: u32) -> u32 {
	return r.base + (x >> 6) << 11 + u32(page_table[r.table + x & 63])
}

VRAM_WORDS :: 1048576
Vram :: [VRAM_WORDS]u32

vram_word :: #force_inline proc "contextless" (m: ^Vram, i: u32) -> u32 {
	return m[i & (VRAM_WORDS - 1)]
}

vram_set_word :: #force_inline proc "contextless" (m: ^Vram, i, v: u32) {
	m[i & (VRAM_WORDS - 1)] = v
}

// Replaces the bits of `mask` in the word of unit `i`.
vram_merge :: #force_inline proc "contextless" (m: ^Vram, i, mask, v: u32) {
	at := &m[i & (VRAM_WORDS - 1)]
	at^ = at^ &~ mask | v & mask
}

// The value of unit `i` of `size` bits, of which a word has `1 << shift`.
@(private = "file")
part :: #force_inline proc "contextless" (m: ^Vram, i, shift, size: u32) -> u32 {
	at := (i & (1 << shift - 1)) * size
	return vram_word(m, i >> shift) >> at & (1 << size - 1)
}

@(private = "file")
set_part :: #force_inline proc "contextless" (m: ^Vram, i, shift, size, v: u32) {
	at := (i & (1 << shift - 1)) * size
	vram_merge(m, i >> shift, (1 << size - 1) << at, v << at)
}

// The raw pixel value of format `psm` at unit `i`.
vram_read :: #force_inline proc "contextless" (m: ^Vram, psm: Psm, i: u32) -> u32 {
	#partial switch psm {
	case .CT32, .Z32: return vram_word(m, i)
	case .CT24, .Z24: return vram_word(m, i) & 0xffffff
	case .T8H: return vram_word(m, i) >> 24
	case .T4HL: return vram_word(m, i) >> 24 & 15
	case .T4HH: return vram_word(m, i) >> 28
	case .T8: return part(m, i, 2, 8)
	case .T4: return part(m, i, 3, 4)
	}
	return part(m, i, 1, 16)
}

// Writes the pixel at unit `i`.
vram_write :: #force_inline proc "contextless" (m: ^Vram, psm: Psm, i, v: u32) {
	#partial switch psm {
	case .CT32, .Z32: vram_set_word(m, i, v)
	case .CT24, .Z24: vram_merge(m, i, 0xffffff, v)
	case .T8H: vram_merge(m, i, 0xff000000, v << 24)
	case .T4HL: vram_merge(m, i, 0x0f000000, v << 24)
	case .T4HH: vram_merge(m, i, 0xf0000000, v << 28)
	case .T8: set_part(m, i, 2, 8, v)
	case .T4: set_part(m, i, 3, 4, v)
	case: set_part(m, i, 1, 16, v)
	}
}
