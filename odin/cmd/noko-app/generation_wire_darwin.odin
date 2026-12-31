#+build darwin
package main

import px "core:sys/posix"
import dd "../../desktopdelivery"
import jobs "../../desktopjobs"
import wh "../../workerhost"

GENERATION_MAGIC :: "NOKOLCH1"
GENERATION_HEADER :: 11
GENERATION_MAX :: 604
GENERATION_START_NS :: u64(5_000_000_000)
GENERATION_STOP_NS :: u64(3_000_000_000)

Generation_Message :: enum u8 {Invalid, Launch, Challenge, Ack, Stop, Joined, Attached}
Generation_Record :: struct {
	bytes: [GENERATION_MAX]u8,
	used: int,
}
Generation_Launch_Frame :: struct {
	owner: jobs.Generation_Owner,
	child: jobs.Generation_Process,
	deadline: u64,
	nonce, transaction: dd.ID,
	roots: jobs.Generation_Roots,
	state: dd.State,
	tree: [3]wh.Desktop_File,
	files: [2]jobs.Generation_File,
	digests: [2]dd.Digest,
}

generation_payload_size :: proc(header: []u8, kind: Generation_Message) -> int {
	if len(header) != GENERATION_HEADER || string(header[:8]) != GENERATION_MAGIC ||
	   header[8] != u8(kind) do return 0
	size := int(header[9]) * 256 + int(header[10])
	switch kind {
	case .Launch: if size == 545 || size == 593 do return size
	case .Challenge, .Stop, .Joined, .Attached: if size == 80 do return size
	case .Ack: if size == 112 do return size
	case .Invalid:
	}
	return 0
}

generation_pack_record :: proc(kind: Generation_Message, payload, output: []u8) -> bool {
	if len(output) != GENERATION_HEADER + len(payload) || len(output) > GENERATION_MAX do return false
	copy(output[:8], GENERATION_MAGIC)
	output[8], output[9], output[10] = u8(kind), u8(len(payload) >> 8), u8(len(payload))
	if generation_payload_size(output[:GENERATION_HEADER], kind) == 0 do return false
	copy(output[GENERATION_HEADER:], payload)
	return true
}

generation_frame_digest :: proc(record: ^Generation_Record) -> dd.Digest {
	return dd.digest_bytes(record.bytes[:record.used])
}

generation_all_zero :: proc(bytes: []u8) -> bool {
	for b in bytes {if b != 0 do return false}
	return true
}

// Caller has already fixed the complete length and the canonical state
// length. These helpers consume only fields within that checked layout.
generation_uint :: proc(input: ^[]u8, n: int) -> u64 {
	value: u64
	for b in input^[:n] {value = value << 8 | u64(b)}
	input^ = input^[n:]
	return value
}

generation_take :: proc(input: ^[]u8, output: []u8) {
	copy(output, input^[:len(output)])
	input^ = input^[len(output):]
}

generation_wire_id :: proc(input: ^[]u8) -> wh.Desktop_File {
	return {generation_uint(input, 8), generation_uint(input, 8)}
}

generation_wire_file :: proc(input: ^[]u8) -> (jobs.Generation_File, bool) {
	f: jobs.Generation_File
	f.id = generation_wire_id(input)
	size := generation_uint(input, 8)
	mode := generation_uint(input, 4)
	if size == 0 || size > dd.MAX_IMAGE_BYTES || mode != 0o100755 do return {}, false
	m := &f.metadata
	m.size, m.mode = i64(size), u16(mode)
	m.uid = u32(generation_uint(input, 4))
	m.gid = u32(generation_uint(input, 4))
	m.links = u32(generation_uint(input, 4))
	m.flags = u32(generation_uint(input, 4))
	m.generation = u32(generation_uint(input, 4))
	m.modified_sec = transmute(i64)generation_uint(input, 8)
	m.modified_nsec = i64(generation_uint(input, 4))
	m.changed_sec = transmute(i64)generation_uint(input, 8)
	m.changed_nsec = i64(generation_uint(input, 4))
	m.born_sec = transmute(i64)generation_uint(input, 8)
	m.born_nsec = i64(generation_uint(input, 4))
	return f, m.links == 1 && m.flags == 0 && m.modified_nsec < 1_000_000_000 &&
		m.changed_nsec < 1_000_000_000 && m.born_nsec < 1_000_000_000
}

generation_decode_launch :: proc(record: ^Generation_Record) -> (Generation_Launch_Frame, bool) {
	n := generation_payload_size(record.bytes[:GENERATION_HEADER], .Launch)
	if n == 0 || record.used != GENERATION_HEADER + n do return {}, false
	input := record.bytes[GENERATION_HEADER:record.used]
	f: Generation_Launch_Frame
	generation_take(&input, f.owner.caller[:])
	generation_take(&input, f.owner.run_id[:])
	generation_take(&input, f.nonce[:])
	generation_take(&input, f.transaction[:])
	f.roots = {generation_wire_id(&input), generation_wire_id(&input), generation_wire_id(&input), generation_wire_id(&input)}
	f.owner.uid = u32(generation_uint(&input, 4))
	parent := generation_uint(&input, 4)
	child := generation_uint(&input, 4)
	if parent <= 1 || parent > u64(max(i32)) || child <= 1 || child > u64(max(i32)) || child == parent do return {}, false
	f.owner.parent = {i32(parent), generation_uint(&input, 8)}
	f.child = {i32(child), generation_uint(&input, 8)}
	f.deadline = generation_uint(&input, 8)
	state_size := int(generation_uint(&input, 2))
	if state_size != n - 446 do return {}, false
	state, err := dd.decode_state(input[:state_size])
	if err != .None || state.current == {} || state.root != generation_delivery_id(f.roots.install) ||
	   state.sequence == 0 || (state.previous != {}) != (state_size == 147) do return {}, false
	f.state = state
	input = input[state_size:]
	for &id in f.tree {id = generation_wire_id(&input)}
	for &file, i in f.files {
		held, ok := generation_wire_file(&input)
		if !ok || held.metadata.uid != f.owner.uid do return {}, false
		file = held
		generation_take(&input, f.digests[i][:])
		if f.digests[i] == {} do return {}, false
	}
	device := f.roots.run.device
	if device == 0 || device > u64(max(u32)) do return {}, false
	for id in [?]wh.Desktop_File{f.roots.run, f.roots.workspace, f.roots.install, f.roots.home,
		f.tree[0], f.tree[1], f.tree[2], f.files[0].id, f.files[1].id} {
		if id.device != device || id.inode == 0 do return {}, false
	}
	if f.files[0].id == f.files[1].id || f.owner.caller == {} || f.owner.run_id == {} ||
	   f.nonce == {} || f.transaction == {} || f.owner.parent.birth == 0 || f.child.birth == 0 ||
	   f.deadline == 0 || len(input) != 0 do return {}, false
	return f, true
}

generation_now :: proc(h: ^Generation_Host) -> u64 {
	now := generation_clock(4) // CLOCK_MONOTONIC_RAW
	if now == 0 || now < h.last_now || now > max(u64) - GENERATION_START_NS do return 0
	h.last_now = now
	return now
}

generation_transfer :: proc(h: ^Generation_Host, fd: px.FD, bytes: []u8, deadline: u64, writing: bool) -> bool {
	for at := 0; at < len(bytes); {
		now := generation_now(h)
		if now == 0 || now >= deadline do return false
		ms := (min(deadline - now, u64(100_000_000)) + 999_999) / 1_000_000
		event := px.pollfd{fd = fd, events = {.OUT} if writing else {.IN}}
		ready := px.poll(&event, 1, i32(ms))
		if ready < 0 && px.errno() == .EINTR do continue
		if ready < 0 || event.revents & {.ERR, .NVAL, .HUP} != {} do return false
		if ready == 0 do continue
		now = generation_now(h)
		if now == 0 || now >= deadline do return false
		remaining := bytes[at:]
		count: int
		if writing {
			count = int(px.write(fd, raw_data(remaining), uint(len(remaining))))
		} else {
			count = int(px.read(fd, raw_data(remaining), uint(len(remaining))))
		}
		if count < 0 && (px.errno() == .EINTR || px.errno() == .EAGAIN) do continue
		if count <= 0 || count > len(remaining) do return false
		at += count
	}
	now := generation_now(h)
	return now != 0 && now < deadline
}

generation_read_record :: proc(h: ^Generation_Host, kind: Generation_Message,
	record: ^Generation_Record, deadline: u64, fd := GENERATION_CHANNEL) -> bool {
	record.used = 0
	header := record.bytes[:GENERATION_HEADER]
	if !generation_transfer(h, fd, header, deadline, false) do return false
	size := generation_payload_size(header, kind)
	if size == 0 || !generation_transfer(h, fd, record.bytes[GENERATION_HEADER:GENERATION_HEADER+size], deadline, false) do return false
	record.used = GENERATION_HEADER + size
	return true
}

generation_send_record :: proc(h: ^Generation_Host, kind: Generation_Message, payload: []u8, deadline: u64) -> bool {
	if len(payload) > GENERATION_MAX - GENERATION_HEADER do return false
	record: [GENERATION_MAX]u8
	bytes := record[:GENERATION_HEADER+len(payload)]
	return generation_pack_record(kind, payload, bytes) &&
		generation_transfer(h, GENERATION_CHANNEL, bytes, deadline, true)
}

generation_channel_idle :: proc(fd := GENERATION_CHANNEL) -> bool {
	byte: u8
	for {
		n := generation_recv(i32(fd), &byte, 1, 2) // MSG_PEEK
		if n >= 0 do return false
		if px.errno() != .EINTR do return px.errno() == .EAGAIN
	}
}

// Advance only the single legal post-Ack inbound record. First observed bytes
// revoke admission even if the record is partial. EOF and all tails fence.
generation_receive_control :: proc(h: ^Generation_Host, fd := GENERATION_CHANNEL) -> bool {
	now := generation_now(h)
	if now == 0 || (h.stop_deadline != 0 && now >= h.stop_deadline) do return false
	if h.stop_received do return generation_channel_idle(fd)
	for h.stop_at < len(h.stop_frame) {
		rest := h.stop_frame[h.stop_at:]
		n := int(px.read(fd, raw_data(rest), uint(len(rest))))
		if n < 0 && px.errno() == .EINTR {
			now = generation_now(h)
			if now == 0 || (h.stop_deadline != 0 && now >= h.stop_deadline) do return false
			continue
		}
		if n < 0 && px.errno() == .EAGAIN do return true
		if n <= 0 || n > len(rest) do return false
		if h.stop_at == 0 {
			h.control = .Stop
			limit := now + GENERATION_STOP_NS
			h.stop_deadline = min(limit, h.stop_deadline) if h.stop_deadline != 0 else limit
			_ = jobs.generation_drain(&h.guard, jobs.generation_view(&h.guard).session)
		}
		h.stop_at += n
		if h.stop_at >= GENERATION_HEADER &&
		   generation_payload_size(h.stop_frame[:GENERATION_HEADER], .Stop) != len(h.binding) do return false
	}
	h.stop_received = string(h.stop_frame[GENERATION_HEADER:]) == string(h.binding[:])
	return h.stop_received && generation_channel_idle(fd)
}


// When terminal shutdown encounters a partial Stop, finish decoding it
// within the same grace. No additional time is granted for a short read.
generation_complete_stop :: proc(h: ^Generation_Host) -> bool {
	for {
		if !generation_receive_control(h) do return false
		if h.control != .Stop || h.stop_received do return true
		now := generation_now(h)
		if now == 0 || now >= h.stop_deadline do return false
		ms := (min(h.stop_deadline - now, u64(100_000_000)) + 999_999) / 1_000_000
		event := px.pollfd{fd = GENERATION_CHANNEL, events = {.IN}}
		ready := px.poll(&event, 1, i32(ms))
		if ready < 0 && px.errno() == .EINTR do continue
		if ready < 0 || event.revents & {.ERR, .NVAL, .HUP} != {} do return false
	}
}
