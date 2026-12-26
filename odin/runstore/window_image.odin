package runstore

import rs "../runstate"
import fc "../flowcore"

// Committed window image (docs/migration/noko-window-durable.md).
// A window image has its own header and frame version. It reuses the fixed
// record body, the event tags, the chain digest and the seal of a normal image.
// Only this version allows a fanout of 0 through 254 items with capacity 1 or 2
// and worker indices up to 253. A normal image keeps every old bound and byte.
// The version is covered by the header digest and by every frame digest, so
// mixing versions inside one image never verifies.

IMAGE_VERSION_NORMAL :: u16(1)
// Header version 2 of NOKORUN1 belongs to monitored runs. It is a normal image
// with version-one frames and is never a window image.
IMAGE_VERSION_WINDOW :: u16(3)

Image_Mode :: enum u8 {Normal, Window}

image_version :: proc "contextless" (mode: Image_Mode) -> u16 {
	return IMAGE_VERSION_WINDOW if mode == .Window else IMAGE_VERSION_NORMAL
}

// Header bytes of a window image. The metadata is the ordinary validated header.
encode_window_header :: proc (h: rs.Header) -> (out: [HEADER_BYTES]u8, ok: bool) {
	return encode_header_version(h, IMAGE_VERSION_WINDOW)
}

// Decode a version one header of any known version and report its mode. The
// legacy decode_header accepts the normal and monitored versions only. Neither
// accepts a command run, which only the journal readers open.
decode_image_header :: proc (bytes: []u8) -> (h: rs.Header, mode: Image_Mode, ok: bool) {
	header, contract, found, valid := decode_header_row(bytes)
	if !valid || contract != .V1 || header.commands {return {}, .Normal, false}
	return header, found, true
}

// What a window image has pinned so far. The pin is the fold of the selected
// prefix. It is never stored. A normal image keeps the zero value.
Window_Pin :: struct {
	window: bool,
	pinned: bool,
	wave:   u32, // serial of the source step
	source: u32, // step of the source
	worker: u32,
	join:   u32,
	n:      u32,
	c:      u32,
}

window_pin_start :: proc "contextless" (mode: Image_Mode) -> Window_Pin {
	return {window = mode == .Window}
}

// Structural form of the fanout route of a window image. The capacity is
// independent of the item count. Replay checks every index against the pinned
// count, so the join is told apart from worker zero by its step.
@(private)
window_route_ok :: proc "contextless" (r: fc.Route) -> bool {
	return r.kind == .Fanout && r.next == 0 && r.worker < fc.MAX_STEPS && r.join < fc.MAX_STEPS &&
	       r.worker != r.join && r.n <= fc.WINDOW_MAX_ITEMS && r.c >= 1 && r.c <= fc.MAX_CONCURRENCY
}

// The pin that applies to this record. The source record that carries the
// fanout route pins worker, join, count and capacity, and its source serial
// becomes the wave. A second fanout route never verifies.
@(private)
window_pin_advance :: proc "contextless" (pin: Window_Pin, record: rs.Record) -> (Window_Pin, bool) {
	if !pin.window {return pin, true}
	if !record.has_route || record.route.kind != .Fanout {return pin, true}
	t := record.event.key.ticket
	r := record.route
	if pin.pinned || !window_route_ok(r) || t.wave != 0 || t.item != 0 || t.serial == 0 ||
	   r.worker == t.step || r.join == t.step {return pin, false}
	next := pin
	next.pinned, next.wave, next.source = true, t.serial, t.step
	next.worker, next.join, next.n, next.c = r.worker, r.join, r.n, r.c
	return next, true
}

// Key rule of a window image. Before the route is pinned only top level keys
// exist. Afterwards a wave key is a worker below the pinned count, or the join
// with item zero, and never any other step.
@(private)
window_key_ok :: proc "contextless" (key: rs.Key, pin: Window_Pin) -> bool {
	t := key.ticket
	if t.wave == 0 {
		if t.item != 0 {return false}
		return !(pin.pinned && (t.step == pin.worker || t.step == pin.join))
	}
	if !pin.pinned || t.wave != pin.wave || t.wave >= t.serial {return false}
	if t.step == pin.worker {return t.item < pin.n && t.item < fc.WINDOW_MAX_ITEMS}
	return t.step == pin.join && t.item == 0
}

// Verify one frame of an image of the given format and apply the structural
// record rules. The caller keeps its own terminal ordering check. The pin only
// advances when the whole frame is accepted.
@(private)
scan_frame :: proc(frame: []u8, previous: Digest, header: rs.Header, revision: u64, contract: Contract, mode: Image_Mode, pin: ^Window_Pin) -> (next: Digest, record: rs.Record, ok: bool) {
	if !format_valid(contract, mode, header.monitored, header.commands) {return {}, {}, false}
	digest, good := verify_mode_frame(frame, previous, contract, mode)
	if !good {return {}, {}, false}
	body, accepted := scan_body(frame, header, revision, contract, pin)
	if !accepted {return {}, {}, false}
	return digest, body, true
}

// The record rules of a frame whose envelope and chain the caller has already
// verified. The pin only advances when the record is accepted.
@(private)
scan_body :: proc(frame: []u8, header: rs.Header, revision: u64, contract: Contract, pin: ^Window_Pin) -> (record: rs.Record, ok: bool) {
	if len(frame) != FRAME_BYTES {return {}, false}
	body, decoded := read_record_body(frame[14:1056], contract)
	if !decoded || body.identity != header.identity || body.expected != revision-1 || body.revision != revision {return {}, false}
	moved, advanced := window_pin_advance(pin^, body)
	if !advanced || !canonical_record_slots(body, header, revision, moved, contract) {return {}, false}
	if body.terminal.cause != .None && !canonical_terminal(body.terminal, header, revision, moved) {return {}, false}
	pin^ = moved
	return body, true
}

// The envelope and chain digest of one frame of an image of this mode.
@(private)
verify_mode_frame :: proc(frame: []u8, previous: Digest, contract: Contract, mode: Image_Mode, chained: []u8 = nil) -> (digest: Digest, ok: bool) {
	if mode == .Window {return verify_frame_wire(frame, previous, frame_magic(.V1), u64(IMAGE_VERSION_WINDOW), chained)}
	if !contract_known(contract) {return {}, false}
	return verify_frame_wire(frame, previous, frame_magic(contract), wire_version(contract), chained)
}

// The decisive closure of a canonical window overflow, or false. A successful
// agent reply whose escaped length passes the sink ceiling fails the wave. The
// event stays Complete/Success and the decisive Failure receipt keeps the ref of
// the reply as input evidence, never as a consumable result. One or two closures
// in serial order: the decisive one and at most one worker sibling of the wave.
// Only fields are inspected. Agent kind, sibling phase and the excess itself are
// proven by the runstate window fold. Normal images never reach this check.
window_overflow_closure :: proc "contextless" (record: rs.Record, header: rs.Header, revision: u64, pin: Window_Pin) -> (index: int, ok: bool) {
	e := record.event
	end := record.terminal
	if !pin.window || !pin.pinned || e.op != .Complete || e.outcome != .Success || record.has_route || record.route != {} ||
	   record.issued_count != 0 || record.closed_count < 1 || record.closed_count > 2 {return 0, false}
	t := e.key.ticket
	if t.wave != pin.wave || t.step != pin.worker || t.item >= pin.n ||
	   end.cause != .Failed || end.sink != (rs.Ref{}) || end.decisive != e.key {return 0, false}
	found := 0
	for i in 0..<int(record.closed_count) {
		r := record.closed[i]
		if r.ticket != t || r.attempt != e.key.attempt {continue}
		if r.revision != revision || r.disposition != .Failure || r.failure != .Failed ||
		   r.output.size == 0 || r.output.size > fc.MAX_TEXT_BYTES || r.output.hash == ([32]u8{}) {return 0, false}
		index = i
		found += 1
	}
	if found != 1 {return 0, false}
	if record.closed_count == 1 {return index, end.uncertain_count == 0}
	other := record.closed[1 - index]
	sibling := rs.Key{identity = header.identity, ticket = other.ticket, attempt = other.attempt}
	if pin.c != 2 || other.ticket.wave != pin.wave || other.ticket.step != pin.worker || other.ticket.item >= pin.n ||
	   other.ticket == t || other.revision != revision || other.output != (rs.Ref{}) || other.failure != .None {return 0, false}
	switch other.disposition {
	case .Unlaunched: return index, end.uncertain_count == 0
	case .Uncertain: return index, end.uncertain_count == 1 && end.uncertain[0] == sibling
	case .Absent, .Success, .Failure: return 0, false
	}
	return 0, false
}

// Structural check of a record that is about to be appended after a prefix
// whose pin is known. Semantic checks belong to the runstate window fold.
window_record_canonical :: proc "contextless" (record: rs.Record, header: rs.Header, revision: u64, pin: Window_Pin) -> bool {
	moved, advanced := window_pin_advance(pin, record)
	if !advanced || !canonical_record_slots(record, header, revision, moved) {return false}
	return record.terminal.cause == .None || canonical_terminal(record.terminal, header, revision, moved)
}
