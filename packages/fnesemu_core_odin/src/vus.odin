// How the machine runs the VUs: the micro programs, their XGKICKs, and the COP2 instructions of the EE.
package ps2

// a start at the present PC
VU_CONTINUE :: u32(0xffffffff)

// Starts the micro program at pair `address` and runs it to its end.
vus_start :: proc(m: ^Machine, n: int, address, top, itop: u32) {
	vu := &m.vu[n]
	vu.top, vu.itop = top, itop
	pairs := u32(len(vu.code) / 2)
	vu.pc = (address == VU_CONTINUE ? vu.pc : address) & (pairs - 1)
	vu.running, vu.micro = true, true
	vu.ending = false
	vu.pending = nil
	for steps := 0; vu.running && steps < 1048576; steps += 1 {
		if quad, ok := vu_step(vu).?; ok do kick(m, n, quad)
	}
	vu.running = false
	last := vu.kick
	vu.kick = nil
	if quad, ok := last.?; ok do kick(m, n, quad)
	vu_settle(vu)
}

// Sends the packet at a quadword of the data memory of VU1 to the GIF.
@(private = "file")
kick :: proc(m: ^Machine, n: int, quad: u32) {
	if n != 1 do return
	gif_path_reset(&m.gif, 0)
	gif_kick(m, m.vu[1].data, quad)
}

// Starts VU1 at a pair, with the TOP and ITOP of VIF1.
vus_start_second :: proc(m: ^Machine, address: u32) {
	delivery_work(&m.delivery)
	vus_start(m, 1, address, m.vif[1].top, m.vif[1].itop)
}

// Runs the instruction word of a COP2 macro instruction on VU0.
vus_macro :: proc(m: ^Machine, word: u32) {
	switch word & 63 {
	case 0x38: vus_start(m, 0, word >> 6 & 0x7fff, m.vif[0].top, m.vif[0].itop) // VCALLMS
	case 0x39: vus_start(m, 0, m.vu[0].cmsar0, m.vif[0].top, m.vif[0].itop) // VCALLMSR
	case: vu_macro(&m.vu[0], word)
	}
}

// CTC2: the writes of FBRST and CMSAR1 act on the other VU.
vus_write_control :: proc(m: ^Machine, n: int, r, v: u32) {
	switch r {
	case 28: if v & 2 != 0 do vu_reset(&m.vu[n])
	case 31: vus_start_second(m, v & 0xffff)
	case: vu_write_control(&m.vu[n], r, v)
	}
}
