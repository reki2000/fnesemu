// An empty memory card in the file system layout of the ps2mcfs notes: the superblock in cluster 0, the indirect FAT in cluster 8, the FAT in clusters 9 to 40 and the root directory in the first allocatable cluster. The last two blocks are the erase backup blocks.
package ps2

import "core:math/bits"

CARD_PAGES :: 16384
CARD_PAGE_SIZE :: 528
CARD_SIZE :: CARD_PAGES * CARD_PAGE_SIZE
Card :: [CARD_SIZE]u8

@(private = "file")
CLUSTERS :: 8192
@(private = "file")
IFC_CLUSTER :: 8
@(private = "file")
FAT_CLUSTER :: 9
@(private = "file")
FAT_CLUSTERS :: 32
@(private = "file")
ALLOC_CLUSTER :: 41

@(private = "file", rodata)
ecc_masks := [7]u8{0x55, 0x33, 0x0f, 0x00, 0xaa, 0xcc, 0xf0}

// The 3-byte Hamming code of a 128-byte chunk: the column parity of 7 bit masks, then the line parity of the inverted and plain indices of the bytes with odd parity.
@(private = "file")
ecc :: proc(chunk, to: []u8) {
	odd :: proc(v: u8) -> u8 {
		return u8(bits.count_ones(v)) & 1
	}
	column: u8 = 0x77
	line0: u8 = 0x7f
	line1: u8 = 0x7f
	for v, i in chunk[:128] {
		for mask, b in ecc_masks do column ~= odd(v & mask) << uint(b)
		if odd(v) != 0 {
			line0 ~= ~u8(i)
			line1 ~= u8(i)
		}
	}
	to[0], to[1], to[2] = column, line0 & 0x7f, line1
}

// Stores the two pages of a cluster with their ECC, and clears `from`.
@(private = "file")
put_cluster :: proc(card: ^Card, index: int, from: ^[1024]u8) {
	for p in 0 ..< 2 {
		page := card[(index * 2 + p) * CARD_PAGE_SIZE:][:CARD_PAGE_SIZE]
		data := from[p * 512:][:512]
		copy(page, data)
		for &v in page[512:] do v = 0
		for c in 0 ..< 4 do ecc(data[c * 128:], page[512 + c * 3:])
	}
	from^ = {}
}

card_format :: proc(card: ^Card) {
	p: [1024]u8
	for &v in card do v = 0xff
	copy(p[:], "Sony PS2 Memory Card Format 1.2.0.0")
	store(p[:], 0x28, u16(512))
	store(p[:], 0x2a, u16(2))
	store(p[:], 0x2c, u16(16))
	store(p[:], 0x2e, u16(0xff00))
	store(p[:], 0x30, u32(CLUSTERS))
	store(p[:], 0x34, u32(ALLOC_CLUSTER))
	store(p[:], 0x38, u32(CLUSTERS - ALLOC_CLUSTER - 16))
	store(p[:], 0x40, u32(1023))
	store(p[:], 0x44, u32(1022))
	store(p[:], 0x50, u32(IFC_CLUSTER))
	for &v in p[0xd0:0x150] do v = 0xff
	p[0x150] = 2
	p[0x151] = 0x2b
	put_cluster(card, 0, &p)
	for i in 0 ..< FAT_CLUSTERS do store(p[:], i * 4, u32(FAT_CLUSTER + i))
	put_cluster(card, IFC_CLUSTER, &p)
	// a free entry is 0x7fffffff; the root directory is one cluster in use
	for i in 0 ..< FAT_CLUSTERS {
		for e in 0 ..< 256 do store(p[:], e * 4, u32(i + e == 0 ? 0xffffffff : 0x7fffffff))
		put_cluster(card, FAT_CLUSTER + i, &p)
	}
	// the root directory: "." and ".."
	store(p[:], 0, u16(0x8427))
	store(p[:], 4, u32(2))
	store(p[:], 0x200, u16(0xa426))
	p[0x40] = '.'
	p[0x240] = '.'
	p[0x241] = '.'
	put_cluster(card, ALLOC_CLUSTER, &p)
}
