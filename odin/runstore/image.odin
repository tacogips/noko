package runstore

import rs "../runstate"

// Validate the bounded envelope and revision chain of an immutable image.
// This is deliberately private: record semantics and result blobs must still
// be validated by runstate replay before any caller can use the image.
@(private)
validate_image_envelope :: proc(data: []u8, checkpoint_revision: u64, checkpoint: Digest) -> (header: rs.Header, summary: Summary, ok: bool) {
	if len(data) < HEADER_BYTES+SEAL_BYTES || len(data) > MAX_IMAGE_BYTES {return {}, {}, false}
	h, valid := decode_header(data[:HEADER_BYTES])
	if !valid {return {}, {}, false}
	revision, sealed, seal_valid := decode_seal(data[len(data)-SEAL_BYTES:], u64(len(data)))
	if !seal_valid || checkpoint_revision > revision {return {}, {}, false}
	digest: Digest
	terminal := false
	terminal_metadata: rs.Terminal
	copy(digest[:], data[112:144])
	if checkpoint_revision == 1 && digest != checkpoint {return {}, {}, false}
	for rev in u64(2)..=revision {
		offset := HEADER_BYTES + int(rev-2)*FRAME_BYTES
		frame := data[offset:offset+FRAME_BYTES]
		next, good := verify_frame_envelope(frame, digest)
		if !good {return {}, {}, false}
		record, decoded := read_record_body(frame[14:1056])
		if !decoded || record.identity != h.identity || record.expected != rev-1 || record.revision != rev {return {}, {}, false}
		if terminal || !canonical_record_slots(record) {return {}, {}, false}
		if record.terminal.cause != .None {
			if record.terminal.identity != h.identity || record.terminal.revision != rev {return {}, {}, false}
			terminal = true
			terminal_metadata = record.terminal
		}
		digest = next
		if checkpoint_revision == rev && digest != checkpoint {return {}, {}, false}
	}
	if digest != sealed {return {}, {}, false}
	if revision == rs.MAX_REVISION && !terminal {return {}, {}, false}
	return h, {identity = h.identity, revision = revision, digest = digest, terminal = terminal_metadata}, true
}

// These checks are necessary for every canonical record, independently of the
// plan. Full admission still requires runstate replay of the selected image.
@(private)
canonical_record_slots :: proc "contextless" (record: rs.Record) -> bool {
	if record.issued_count > 2 || record.closed_count > 2 || record.terminal.uncertain_count > 2 {return false}
	for i in int(record.issued_count)..<2 {
		if record.issued[i] != (rs.Key{}) {return false}
	}
	for i in int(record.closed_count)..<2 {
		if record.closed[i] != (rs.Receipt{}) {return false}
	}
	if !record.has_route && record.route != {} {return false}
	if record.terminal.cause == .None {return record.terminal == (rs.Terminal{})}
	for i in int(record.terminal.uncertain_count)..<2 {
		if record.terminal.uncertain[i] != (rs.Key{}) {return false}
	}
	return true
}
