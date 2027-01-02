package workflowcall

// The reservation of one try of one call, written before the child directory.

Record :: struct {
	parent:                       Call_Name,
	run_id:                       u64,
	serial, item, depth, callee:  u32,
	step:                         [MAX_ID]u8,
	step_n:                       u32,
}

RECORD_BYTES :: 212

@(private)
RECORD_MAGIC :: "NOKOCAL1"
@(private)
RECORD_BODY :: RECORD_BYTES - 32

#assert(RECORD_BODY == 8 + 16 + 8 + 4 * 5 + MAX_ID)

// The checksum covers the name, so a record copied to another entry is refused.
record_encode :: proc(name: Call_Name, r: Record) -> [RECORD_BYTES]u8 {
	out: [RECORD_BYTES]u8
	r := r
	name := name
	copy(out[0:8], RECORD_MAGIC)
	copy(out[8:24], r.parent[:])
	put_u64(out[24:32], r.run_id)
	put_u32(out[32:36], r.serial)
	put_u32(out[36:40], r.item)
	put_u32(out[40:44], r.depth)
	put_u32(out[44:48], r.callee)
	put_u32(out[48:52], r.step_n)
	copy(out[52:52 + int(min(r.step_n, MAX_ID))], r.step[:])
	sum := digest(name[:], out[:RECORD_BODY])
	copy(out[RECORD_BODY:], sum[:])
	return out
}

record_decode :: proc(name: Call_Name, data: []u8) -> (Record, bool) {
	name := name
	if len(data) != RECORD_BYTES || string(data[:8]) != RECORD_MAGIC {return {}, false}
	sum := digest(name[:], data[:RECORD_BODY])
	if string(sum[:]) != string(data[RECORD_BODY:]) {return {}, false}
	r: Record
	copy(r.parent[:], data[8:24])
	r.run_id = get_u64(data[24:32])
	r.serial = get_u32(data[32:36])
	r.item = get_u32(data[36:40])
	r.depth = get_u32(data[40:44])
	r.callee = get_u32(data[44:48])
	r.step_n = get_u32(data[48:52])
	if r.run_id == 0 || r.serial == 0 || r.depth < 1 || r.depth > MAX_DEPTH || r.callee >= MAX_CALLEES ||
	   r.step_n < 1 || r.step_n > MAX_ID {
		return {}, false
	}
	for b in data[52 + int(r.step_n):RECORD_BODY] {
		if b != 0 {return {}, false}
	}
	copy(r.step[:], data[52:52 + int(r.step_n)])
	return r, true
}
