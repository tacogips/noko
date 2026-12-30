#+build darwin
package mediatool

@(private)
APPLE_WIRE_BODY :: 297

@(private)
APPLE_SENTINEL :: "noko-media-apple-1\n"

@(private)
Apple_Operation :: enum u8 {
	Invalid, Probe, Gray, Frame, Silence, Cut, Measure,
	Ffmpeg_Version, Ffprobe_Version, Filters, Encoders, Demuxers, Protocols,
}

@(private)
Apple_Request :: struct {
	nonce: [16]u8,
	hashes: [6][32]u8, // CLI, helper, kernel, init, root, input
	input_size: int,
	resources: Resources,
	milliseconds: u32,
	operation: Apple_Operation,
	call: Call,
}

@(private)
apple_wire_number :: proc(dst: []u8, value: u64) {
	for &byte, i in dst {byte = u8(value >> (8 * (uint(len(dst) - 1) - uint(i))))}
}

@(private)
apple_wire_read :: proc(bytes: []u8) -> u64 {
	result: u64
	for byte in bytes {result = result << 8 | u64(byte)}
	return result
}

@(private)
apple_request :: proc(req: ^Apple_Request, bytes: ^[APPLE_WIRE_BODY + 4]u8) -> bool {
	if req == nil || bytes == nil || req.nonce == {} ||
	   req.input_size < 1 || req.input_size > 64 * 1024 * 1024 ||
	   !valid_resources(req.resources) || req.milliseconds == 0 ||
	   req.milliseconds > req.resources.timeout_seconds * 1000 {return false}
	for hash in req.hashes {
		if hash == {} {return false}
	}
	out_cap, err_cap := 0, 0
	options: Options
	switch req.operation {
	case .Invalid: return false
	case .Probe, .Gray, .Frame, .Silence, .Cut:
		if u8(req.operation) != u8(req.call.op) || !closed_call(&req.call) {return false}
		out_cap, err_cap = req.call.stdout_cap, req.call.stderr_cap
		options = req.call.operands
	case .Measure:
		if req.call != {} || req.input_size != len(APPLE_SENTINEL) {return false}
		out_cap = 44
	case .Ffmpeg_Version, .Ffprobe_Version, .Filters, .Encoders, .Demuxers, .Protocols:
		if req.call != {} || req.input_size != len(APPLE_SENTINEL) {return false}
		out_cap, err_cap = 256 * 1024, HEAD_CAP
	}
	apple_wire_number(bytes[:4], APPLE_WIRE_BODY)
	copy(bytes[4:8], "NMA1")
	copy(bytes[8:24], req.nonce[:])
	for &hash, i in req.hashes {copy(bytes[24 + i * 32:][:32], hash[:])}
	apple_wire_number(bytes[216:224], u64(req.input_size))
	for value, i in ([5]u32{
		req.resources.memory_mib, req.resources.cpus, req.resources.pids, req.resources.timeout_seconds, req.milliseconds,
	}) {apple_wire_number(bytes[224 + i * 4:][:4], u64(value))}
	bytes[244] = u8(req.operation)
	apple_wire_number(bytes[245:249], u64(out_cap))
	apple_wire_number(bytes[249:253], u64(err_cap))
	for value, i in ([5]f64{options.at, options.duration, options.interval, options.noise_db, options.silence_min}) {
		apple_wire_number(bytes[253 + i * 8:][:8], transmute(u64)value)
	}
	apple_wire_number(bytes[293:297], u64(options.width))
	apple_wire_number(bytes[297:301], u64(options.samples))
	return true
}

@(private)
apple_guest_measurement :: proc(bytes: []u8, resources: Resources) -> bool {
	if !valid_resources(resources) || len(bytes) != 44 || string(bytes[:4]) != "NMM1" {return false}
	memory := apple_wire_read(bytes[4:12])
	quota := apple_wire_read(bytes[12:20])
	period := apple_wire_read(bytes[20:28])
	soft := apple_wire_read(bytes[28:36])
	hard := apple_wire_read(bytes[36:44])
	return memory == u64(resources.memory_mib) * 1048576 &&
	       period >= 1 && period <= 1000000 && quota == period * u64(resources.cpus) &&
	       soft == u64(resources.pids) && hard == u64(resources.pids)
}

@(private)
APPLE_PREPARED_SIZE :: 247
@(private)
APPLE_EXIT_SIZE :: 25
@(private)
APPLE_STOPPED_SIZE :: 21
@(private)
APPLE_EVIDENCE_SIZE :: APPLE_PREPARED_SIZE + APPLE_EXIT_SIZE + APPLE_STOPPED_SIZE

@(private)
apple_prepared :: proc(req: ^Apple_Request, bytes: []u8) -> bool {
	if len(bytes) < APPLE_PREPARED_SIZE || apple_wire_read(bytes[:4]) != APPLE_PREPARED_SIZE - 4 ||
	   bytes[4] != 1 || string(bytes[5:21]) != string(req.nonce[:]) {return false}
	offset := 21
	for &hash in req.hashes {
		if string(bytes[offset:][:32]) != string(hash[:]) {return false}
		offset += 32
	}
	container_memory := apple_wire_read(bytes[213:221])
	vm_memory := apple_wire_read(bytes[227:235])
	overhead := apple_wire_read(bytes[237:245])
	return container_memory == u64(req.resources.memory_mib) * 1048576 &&
	       apple_wire_read(bytes[221:223]) == u64(req.resources.cpus) &&
	       apple_wire_read(bytes[223:225]) == u64(req.resources.pids) &&
	       bytes[225] == 0x7f && bytes[226] == u8(req.operation) &&
	       apple_wire_read(bytes[235:237]) == u64(req.resources.cpus) &&
	       overhead >= 1 && overhead <= 2 * 1024 * 1024 * 1024 && vm_memory == container_memory + overhead &&
	       apple_wire_read(bytes[245:247]) == u64(req.resources.pids)
}

@(private)
apple_terminal :: proc(req: ^Apple_Request, bytes: []u8) -> (bool, bool) {
	if len(bytes) != APPLE_EVIDENCE_SIZE || !apple_prepared(req, bytes) {return false, false}
	exit := bytes[APPLE_PREPARED_SIZE:][:APPLE_EXIT_SIZE]
	stopped := bytes[APPLE_PREPARED_SIZE + APPLE_EXIT_SIZE:]
	if apple_wire_read(exit[:4]) != APPLE_EXIT_SIZE - 4 || exit[4] != 2 || string(exit[5:21]) != string(req.nonce[:]) ||
	   apple_wire_read(stopped[:4]) != APPLE_STOPPED_SIZE - 4 || stopped[4] != 3 || string(stopped[5:21]) != string(req.nonce[:]) {
		return false, false
	}
	return true, apple_wire_read(exit[21:]) == 0
}
