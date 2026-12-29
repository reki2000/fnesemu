// The functions of the core for the host: the table of `CoreApi` in host.c of the Silica package, with the same numbers.
package ps2

import "base:runtime"

// The most bytes of a state; the memories and the picture are the bulk of it.
@(private = "file")
STATE_ROOM :: 0x4000000

@(private = "file")
Get :: enum u32 {
	Clocks,
	Lines,
	Image_Width,
	Image_Height,
	Display_Width,
	Display_Height,
	Audio,
	Sram_Size,
	Sram_From,
	Sram_To,
	Disc_Pending,
}

@(private = "file")
Set :: enum u32 {
	Buttons,
	Axes,
	Unix_Seconds,
	Deinterlace,
	Disc_Data,
	Disc_Sectors,
	Disc_Ready,
	State_Version,
	No_Gpu,
}

@(private = "file")
Data :: enum u32 {
	Image,
	Audio,
	Sram,
	Error,
}

@(private = "file")
Load :: enum u32 {
	Bios,
	Rom,
	State,
	Gpu,
}

@(private = "file")
Core :: struct {
	m:      ^Machine,
	// what the host passes in and takes out
	buffer: []u8,
}

@(private = "file")
reserve :: proc(c: ^Core, size: int) -> []u8 {
	if size > len(c.buffer) {
		delete(c.buffer)
		c.buffer = make([]u8, size)
	}
	return c.buffer
}

@(private = "file")
create :: proc "c" (host: rawptr) -> ^Core {
	context = runtime.default_context()
	c := new(Core)
	c.m = machine_create(cast(Reader)host)
	return c
}

@(private = "file")
destroy :: proc "c" (c: ^Core) {
	context = runtime.default_context()
	machine_destroy(c.m)
	delete(c.buffer)
	free(c)
}

@(private = "file")
reset :: proc "c" (c: ^Core) {
	context = runtime.default_context()
	machine_power(c.m)
}

// Runs `lines` scanlines and returns a `Run_Result`.
@(private = "file")
run :: proc "c" (c: ^Core, lines: u32) -> Run_Result {
	context = runtime.default_context()
	return machine_run(c.m, lines)
}

// Gives a buffer of `size` bytes, which is the one of the next load.
@(private = "file")
buffer :: proc "c" (c: ^Core, size: u64) -> [^]u8 {
	context = runtime.default_context()
	return raw_data(reserve(c, int(size)))
}

// Loads `size` bytes of the buffer. Returns 0, or 1 when they do not fit the core.
@(private = "file")
load_data :: proc "c" (c: ^Core, what: Load, size: u64) -> i32 {
	context = runtime.default_context()
	m := c.m
	from := c.buffer[:min(int(size), len(c.buffer))]
	gspriv_sync(m)
	switch what {
	case .Bios: machine_load_bios(m, from)
	case .Rom: return machine_load_elf(m, from) ? 0 : 1
	case .State:
		s := State{buf = from, loading = true, old = m.from_host.state_version == 4}
		machine_state(m, &s)
		machine_state_loaded(m)
		gspriv_apply_held(m)
		return s.failed || s.at != len(from) ? 1 : 0
	// there is no GPU
	case .Gpu: return 1
	case: return 1
	}
	return 0
}

// Writes a state into the buffer and returns its bytes.
@(private = "file")
save :: proc "c" (c: ^Core) -> u64 {
	context = runtime.default_context()
	gspriv_sync(c.m)
	s := State{buf = reserve(c, STATE_ROOM)}
	machine_state(c.m, &s)
	return s.failed ? 0 : u64(s.at)
}

@(private = "file")
get :: proc "c" (c: ^Core, what: Get) -> i64 {
	context = runtime.default_context()
	m := c.m
	switch what {
	case .Clocks: return m.ee.clocks
	case .Lines: return i64(m.rendered)
	case .Image_Width:
		// the first number that the host asks for makes the picture
		display_show(m)
		return i64(fields_size(&m.fields).width)
	case .Image_Height: return i64(fields_size(&m.fields).height)
	case .Display_Width: return i64(fields_size(&m.fields).display_width)
	case .Display_Height: return i64(fields_size(&m.fields).display_height)
	case .Audio: return i64(m.spu2.audio_count)
	case .Sram_Size: return CARD_SIZE
	case .Sram_From: return 0
	case .Sram_To: return m.sio2.card_dirty ? CARD_SIZE : 0
	case .Disc_Pending:
		machine_look_up_disc(m)
		return i64(m.from_host.disc_pending)
	}
	return 0
}

@(private = "file")
set :: proc "c" (c: ^Core, what: Set, v: i64) {
	context = runtime.default_context()
	m := c.m
	from := &m.from_host
	word := u32(v)
	#partial switch what {
	case .Buttons: from.buttons = word
	case .Axes: from.axes = word
	case .Unix_Seconds: from.unix_seconds = v
	case .Deinterlace: fields_set_mode(&m.fields, Deinterlace(word))
	case .Disc_Data: from.disc_data = word
	case .Disc_Sectors: from.disc_sectors = word
	case .Disc_Ready: machine_set_disc(m, v != 0)
	case .State_Version: from.state_version = word
	}
}

@(private = "file")
data :: proc "c" (c: ^Core, what: Data) -> rawptr {
	context = runtime.default_context()
	m := c.m
	#partial switch what {
	case .Image: return raw_data(fields_image(&m.fields))
	case .Audio: return &m.spu2.audio
	case .Sram: return machine_card(m)
	}
	return nil
}

@(private = "file")
Core_Api :: struct {
	create:  proc "c" (host: rawptr) -> ^Core,
	destroy: proc "c" (c: ^Core),
	reset:   proc "c" (c: ^Core),
	run:     proc "c" (c: ^Core, lines: u32) -> Run_Result,
	buffer:  proc "c" (c: ^Core, size: u64) -> [^]u8,
	load:    proc "c" (c: ^Core, what: Load, size: u64) -> i32,
	save:    proc "c" (c: ^Core) -> u64,
	get:     proc "c" (c: ^Core, what: Get) -> i64,
	set:     proc "c" (c: ^Core, what: Set, v: i64),
	data:    proc "c" (c: ^Core, what: Data) -> rawptr,
}

@(private = "file")
ps2_api := Core_Api{create, destroy, reset, run, buffer, load_data, save, get, set, data}

// The core `n`, in the order of SilicaCoreId of the Dart bindings.
@(export)
fsc_core :: proc "c" (n: u32) -> ^Core_Api {
	return n == 0 ? &ps2_api : nil
}
