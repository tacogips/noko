package runstore

import "core:crypto/sha2"
import rs "../runstate"

WATCH_VERSION_NORMAL :: 6
WATCH_VERSION_WINDOW :: 7
WATCH_EVIDENCE_AT :: FRAME_BYTES - size_of(Digest)
WATCH_FRAME_HASH_AT :: WATCH_EVIDENCE_AT + size_of(Digest)
WATCH_FRAME_BYTES :: WATCH_FRAME_HASH_AT + size_of(Digest)

@(private)
watch_wire_version :: proc "contextless" (mode: rs.Watch_Mode) -> u64 {
	switch mode {
	case .Normal: return WATCH_VERSION_NORMAL
	case .Window: return WATCH_VERSION_WINDOW
	case .Off: return 0
	}
	return 0
}

// Versions 6 and 7 have longer frames and cannot pass a legacy reader.
encode_watch_header :: proc(h: rs.Header) -> ([HEADER_BYTES]u8, bool) {
	version := watch_wire_version(h.watch)
	if version == 0 {return {}, false}
	return encode_header_wire(h, header_magic(.V1), version, WATCH_FRAME_BYTES)
}

decode_watch_header :: proc(bytes: []u8) -> (rs.Header, bool) {
	if len(bytes) != HEADER_BYTES || string(bytes[:8]) != header_magic(.V1) ||
	   get_le(bytes[10:12]) != WATCH_FRAME_BYTES {
		return {}, false
	}
	h: rs.Header
	switch get_le(bytes[8:10]) {
	case WATCH_VERSION_NORMAL: h.watch = .Normal
	case WATCH_VERSION_WINDOW: h.watch = .Window
	case: return {}, false
	}
	digest := hash_bytes(bytes[:112])
	if string(digest[:]) != string(bytes[112:]) {return {}, false}
	h.monitored = true
	read_header_body(bytes, &h)
	if !rs.header_valid(h) {return {}, false}
	return h, true
}

// The seal format is shared under V1, but the selected physical size must be
// computed from this header's frame size and bound.
watch_image_size :: proc "contextless" (revision: u64) -> (u64, bool) {
	if revision == 0 || revision > rs.MAX_REVISION {return 0, false}
	return HEADER_BYTES + SEAL_BYTES + (revision - 1) * WATCH_FRAME_BYTES, true
}

@(private)
watch_frame_digest :: proc(bytes: []u8, previous: Digest) -> (out: Digest) {
	prior := previous
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, prior[:])
	sha2.update(&ctx, bytes[:WATCH_FRAME_HASH_AT])
	sha2.final(&ctx, out[:])
	return
}

// Maps a validated scheduler record and its selected evidence commitment to
// a wire frame. The attachment is outside the canonical scheduler body, but
// shares the frame hash and the selected journal chain.
@(private)
encode_watch_frame :: proc(r: rs.Record, evidence, previous: Digest, mode: rs.Watch_Mode) -> (frame: [WATCH_FRAME_BYTES]u8, digest: Digest, ok: bool) {
	version := watch_wire_version(mode)
	if version == 0 || evidence == {} {return {}, {}, false}
	body := write_record_body(r)
	copy(frame[:8], frame_magic(.V1))
	put_le(frame[8:10], version)
	put_le(frame[10:12], u64(WATCH_FRAME_HASH_AT - 14))
	copy(frame[14:WATCH_EVIDENCE_AT], body[:])
	for b, i in evidence {frame[WATCH_EVIDENCE_AT+i] = b}
	digest = watch_frame_digest(frame[:], previous)
	copy(frame[WATCH_FRAME_HASH_AT:], digest[:])
	return frame, digest, true
}

@(private)
verify_watch_frame :: proc(frame: []u8, previous: Digest, mode: rs.Watch_Mode) -> (digest, evidence: Digest, ok: bool) {
	version := watch_wire_version(mode)
	if version == 0 || len(frame) != WATCH_FRAME_BYTES ||
	   string(frame[:8]) != frame_magic(.V1) ||
	   get_le(frame[8:10]) != version || get_le(frame[10:12]) != WATCH_FRAME_HASH_AT - 14 ||
	   get_le(frame[12:14]) != 0 {
		return {}, {}, false
	}
	digest = watch_frame_digest(frame, previous)
	if string(digest[:]) != string(frame[WATCH_FRAME_HASH_AT:]) {return {}, {}, false}
	copy(evidence[:], frame[WATCH_EVIDENCE_AT:WATCH_FRAME_HASH_AT])
	if evidence == {} {return {}, {}, false}
	return digest, evidence, true
}

// The envelope commits evidence, while the decoded record is held to the
// same slot and pin checks used by replay. The caller must still validate
// the selected delta and apply the production transition before publishing.
@(private)
scan_watch_frame :: proc(frame: []u8, previous: Digest, h: rs.Header, revision: u64, pin: ^Window_Pin) -> (Digest, Digest, rs.Record, bool) {
	if pin == nil || pin.window != (h.watch == .Window) || !rs.header_valid(h) ||
	   revision < 2 || revision > rs.MAX_REVISION {
		return {}, {}, {}, false
	}
	digest, evidence, verified := verify_watch_frame(frame, previous, h.watch)
	if !verified {return {}, {}, {}, false}
	record, decoded := read_record_body(frame[14:WATCH_EVIDENCE_AT], .V1, true)
	if !decoded || record.identity != h.identity || record.expected != revision - 1 || record.revision != revision {
		return {}, {}, {}, false
	}
	if record.event.op == .Park || record.event.op == .Answer_True || record.event.op == .Answer_False {
		return {}, {}, {}, false
	}
	moved, advanced := window_pin_advance(pin^, record)
	if !advanced || !canonical_record_slots(record, h, revision, moved) ||
	   (record.terminal.cause != .None && !canonical_terminal(record.terminal, h, revision, moved)) {
		return {}, {}, {}, false
	}
	pin^ = moved
	return digest, evidence, record, true
}

decode_watch_seal :: proc(bytes: []u8, physical_size: u64) -> (u64, Digest, bool) {
	if len(bytes) != SEAL_BYTES {return 0, {}, false}
	revision := get_le(bytes[8:16])
	expected, bounded := watch_image_size(revision)
	if !bounded || physical_size != expected {return 0, {}, false}
	return decode_seal_body(bytes, .V1)
}

// The consumer must validate and replay each attachment into provisional
// state. Only a successful whole-image fold permits exposing that state.
Watch_Image_Visit :: proc(ctx: rawptr, previous, next, evidence: Digest, record: rs.Record) -> bool

fold_watch_image :: proc(data: []u8, expected: rs.Header, visit: Watch_Image_Visit, ctx: rawptr) -> (Stamp, bool) {
	max_bytes, _ := watch_image_size(rs.MAX_REVISION)
	if len(data) < HEADER_BYTES + SEAL_BYTES || u64(len(data)) > max_bytes || visit == nil {
		return {}, false
	}
	h, ok := decode_watch_header(data[:HEADER_BYTES])
	if !ok || h != expected {return {}, false}
	tail := len(data) - SEAL_BYTES
	revision, sealed, valid := decode_watch_seal(data[tail:], u64(len(data)))
	if !valid {return {}, false}
	digest: Digest
	copy(digest[:], data[HEADER_BYTES - size_of(Digest):HEADER_BYTES])
	pin := Window_Pin{window = h.watch == .Window}
	terminal := false
	for rev in u64(2) ..= revision {
		if terminal {return {}, false}
		offset := HEADER_BYTES + int(rev - 2) * WATCH_FRAME_BYTES
		next, evidence, record, accepted := scan_watch_frame(data[offset:][:WATCH_FRAME_BYTES], digest, h, rev, &pin)
		if !accepted || !visit(ctx, digest, next, evidence, record) {return {}, false}
		digest = next
		terminal = record.terminal.cause != .None
	}
	if digest != sealed || (revision == rs.MAX_REVISION && !terminal) {return {}, false}
	return {identity = h.identity, revision = revision, digest = digest}, true
}
