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

Watch_Image_Read :: #type proc(ctx: rawptr, offset: u64, dst: []u8) -> Reason

// Read a pinned image through bounded transfers. A caller using a descriptor
// must revalidate its name, inode and exact size before using the result.
fold_watch_image_from :: proc(size: u64, expected: rs.Header, read: Watch_Image_Read, read_ctx: rawptr,
                              visit: Watch_Image_Visit, visit_ctx: rawptr, cancel: Cancel_Check = nil,
                              cancel_ctx: rawptr = nil) -> (Stamp, Reason) {
	max_bytes, _ := watch_image_size(rs.MAX_REVISION)
	if read == nil || visit == nil || size < HEADER_BYTES + SEAL_BYTES || size > max_bytes {
		return {}, .Invalid
	}
	if cancel != nil && cancel(cancel_ctx) {return {}, .Cancelled}
	header: [HEADER_BYTES]u8
	if reason := read(read_ctx, 0, header[:]); reason != .None {return {}, reason}
	h, ok := decode_watch_header(header[:])
	if !ok {return {}, .Corrupt}
	if h != expected {return {}, .Identity_Mismatch}
	seal: [SEAL_BYTES]u8
	if reason := read(read_ctx, size - SEAL_BYTES, seal[:]); reason != .None {return {}, reason}
	revision, sealed, valid := decode_watch_seal(seal[:], size)
	if !valid {return {}, .Corrupt}
	digest: Digest
	copy(digest[:], header[HEADER_BYTES - size_of(Digest):])
	pin := Window_Pin{window = h.watch == .Window}
	terminal := false
	frame: [WATCH_FRAME_BYTES]u8
	for rev in u64(2) ..= revision {
		if terminal {return {}, .Corrupt}
		if cancel != nil && cancel(cancel_ctx) {return {}, .Cancelled}
		offset := HEADER_BYTES + (rev - 2) * WATCH_FRAME_BYTES
		if reason := read(read_ctx, offset, frame[:]); reason != .None {return {}, reason}
		next, evidence, record, accepted := scan_watch_frame(frame[:], digest, h, rev, &pin)
		if !accepted || !visit(visit_ctx, digest, next, evidence, record) {return {}, .Corrupt}
		digest = next
		terminal = record.terminal.cause != .None
	}
	if cancel != nil && cancel(cancel_ctx) {return {}, .Cancelled}
	if digest != sealed || (revision == rs.MAX_REVISION && !terminal) {return {}, .Corrupt}
	return {identity = h.identity, revision = revision, digest = digest}, .None
}

@(private)
watch_read_memory :: proc(ctx: rawptr, offset: u64, dst: []u8) -> Reason {
	data := (^[]u8)(ctx)^
	if offset > u64(len(data)) || u64(len(dst)) > u64(len(data)) - offset {return .Corrupt}
	copy(dst, data[int(offset):][:len(dst)])
	return .None
}

fold_watch_image :: proc(data: []u8, expected: rs.Header, visit: Watch_Image_Visit, ctx: rawptr) -> (Stamp, bool) {
	image := data
	stamp, reason := fold_watch_image_from(u64(len(image)), expected, watch_read_memory, &image, visit, ctx)
	return stamp, reason == .None
}
