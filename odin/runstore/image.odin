package runstore

import rs "../runstate"
import fr "../flowrun"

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
		if terminal || !canonical_record_slots(record, h, rev) {return {}, {}, false}
		if record.terminal.cause != .None {
			if !canonical_terminal(record.terminal, h, rev) {return {}, {}, false}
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

@(private)
canonical_key :: proc "contextless" (key: rs.Key, header: rs.Header, revision: u64) -> bool {
	t := key.ticket
	return key.identity == header.identity && t.run_id == header.identity.run_id &&
	       t.serial > 0 && t.serial <= header.limit && t.step < fr.MAX_STEPS &&
	       ((t.wave == 0 && t.item == 0) || (t.wave > 0 && t.wave < t.serial && t.item < 8)) &&
	       key.attempt > 0 && key.attempt <= 2*(revision-1)
}

@(private)
canonical_terminal :: proc "contextless" (terminal: rs.Terminal, header: rs.Header, revision: u64) -> bool {
	if terminal.identity != header.identity || terminal.revision != revision ||
	   terminal.used > header.limit || terminal.highest_attempt > 2*(revision-1) {return false}
	if terminal.sink.size > fr.MAX_JOINED_BYTES ||
	   (terminal.sink.size == 0 && terminal.sink.hash != ([32]u8{})) {return false}
	if terminal.cause != .Succeeded && terminal.sink != (rs.Ref{}) {return false}
	if terminal.cause == .Succeeded && (terminal.sink.size == 0 || terminal.sink.hash == ([32]u8{})) {return false}
	if terminal.cause == .Succeeded && (terminal.decisive == (rs.Key{}) || terminal.uncertain_count != 0) {return false}
	if terminal.decisive != (rs.Key{}) &&
	   (!canonical_key(terminal.decisive, header, revision) ||
	    terminal.decisive.attempt > terminal.highest_attempt || terminal.decisive.ticket.serial > terminal.used) {return false}
	for i in 0..<int(terminal.uncertain_count) {
		key := terminal.uncertain[i]
		if !canonical_key(key, header, revision) || key.attempt > terminal.highest_attempt || key.ticket.serial > terminal.used {return false}
	}
	return true
}

// These checks are necessary for every canonical record, independently of the
// plan. Full admission still requires runstate replay of the selected image.
@(private)
canonical_record_slots :: proc "contextless" (record: rs.Record, header: rs.Header, revision: u64) -> bool {
	if record.issued_count > 2 || record.closed_count > 2 || record.terminal.uncertain_count > 2 {return false}
	for i in 0..<int(record.issued_count) {
		if !canonical_key(record.issued[i], header, revision) {return false}
	}
	for i in 0..<int(record.closed_count) {
		r := record.closed[i]
		key := rs.Key{identity = header.identity, ticket = r.ticket, attempt = r.attempt}
		if !canonical_key(key, header, revision) || r.revision != revision || r.disposition == .Absent {return false}
		if r.output.size > fr.MAX_JOINED_BYTES || (r.output.size == 0 && r.output.hash != ([32]u8{})) {return false}
		if r.disposition == .Success {
			if r.output.size == 0 || r.output.hash == ([32]u8{}) {return false}
		} else if r.output != (rs.Ref{}) {return false}
		if r.disposition == .Failure {
			if r.failure != .Failed && r.failure != .Internal && r.failure != .Out_Of_Memory && r.failure != .Timeout && r.failure != .Cancelled {return false}
		} else if r.failure != .None {return false}
	}
	e := record.event
	if (e.op == .Stop) != (e.reason != .None) || (e.op == .Complete) != (e.outcome != .None) {return false}
	if e.reason == .Exhausted && revision != rs.MAX_REVISION {return false}
	switch e.op {
	case .Reserve, .Stop, .Poll, .Recover:
		if e.key != (rs.Key{}) {return false}
	case .Replace_Reserve:
		// Only a monitored header admits it. One old key and one fresh
		// successor of the same logical ticket with a higher attempt.
		if !header.monitored || !canonical_key(e.key, header, revision) || record.issued_count != 1 ||
		   record.issued[0].ticket != e.key.ticket || record.issued[0].attempt <= e.key.attempt {return false}
	case .Dispatch, .Progress, .Complete, .Park, .Answer_True, .Answer_False:
		if !canonical_key(e.key, header, revision) {return false}
	case: return false
	}
	if record.has_route {
		if e.op != .Complete || e.outcome != .Success {return false}
		r := record.route
		switch r.kind {
		case .Sink:
			if r.next != 0 || r.worker != 0 || r.join != 0 || r.n != 0 || r.c != 0 {return false}
		case .Local:
			if r.next >= fr.MAX_STEPS || r.worker != 0 || r.join != 0 || r.n != 0 || r.c != 0 {return false}
		case .Fanout:
			if r.next != 0 || r.worker >= fr.MAX_STEPS || r.join >= fr.MAX_STEPS || r.n == 0 || r.n > fr.MAX_ITEMS || r.c == 0 || r.c > fr.MAX_CONCURRENCY || r.c > r.n {return false}
		case: return false
		}
	}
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
