package runstore

import rs "../runstate"
import fc "../flowcore"

// Validate the bounded envelope and revision chain of an immutable image.
// This is deliberately private: record semantics and result blobs must still
// be validated by runstate replay before any caller can use the image.
@(private)
validate_image_envelope :: proc(data: []u8, checkpoint_revision: u64, checkpoint: Digest) -> (header: rs.Header, summary: Summary, ok: bool) {
	if len(data) < HEADER_BYTES+SEAL_BYTES || len(data) > MAX_IMAGE_BYTES {return {}, {}, false}
	h, contract, mode, valid := decode_header_row(data[:HEADER_BYTES])
	if !valid {return {}, {}, false}
	revision, sealed, seal_valid := decode_seal(data[len(data)-SEAL_BYTES:], u64(len(data)), contract)
	if !seal_valid || checkpoint_revision > revision {return {}, {}, false}
	digest: Digest
	terminal := false
	terminal_metadata: rs.Terminal
	pin := window_pin_start(mode)
	copy(digest[:], data[112:144])
	if checkpoint_revision == 1 && digest != checkpoint {return {}, {}, false}
	for rev in u64(2)..=revision {
		offset := HEADER_BYTES + int(rev-2)*FRAME_BYTES
		frame := data[offset:offset+FRAME_BYTES]
		next, record, good := scan_frame(frame, digest, h, rev, contract, mode, &pin)
		if !good || terminal {return {}, {}, false}
		if record.terminal.cause != .None {
			terminal = true
			terminal_metadata = record.terminal
		}
		digest = next
		if checkpoint_revision == rev && digest != checkpoint {return {}, {}, false}
	}
	if digest != sealed {return {}, {}, false}
	if revision == rs.MAX_REVISION && !terminal {return {}, {}, false}
	return h, {identity = h.identity, revision = revision, digest = digest, terminal = terminal_metadata, mode = mode, contract = contract}, true
}

@(private)
canonical_key :: proc "contextless" (key: rs.Key, header: rs.Header, revision: u64, pin: Window_Pin = {}) -> bool {
	t := key.ticket
	common := key.identity == header.identity && t.run_id == header.identity.run_id &&
	          t.serial > 0 && t.serial <= header.limit && t.step < fc.MAX_STEPS &&
	          key.attempt > 0 && key.attempt <= 2*(revision-1)
	if pin.window {return common && window_key_ok(key, pin)}
	return common && ((t.wave == 0 && t.item == 0) || (t.wave > 0 && t.wave < t.serial && t.item < rs.item_limit(header)))
}

@(private)
canonical_terminal :: proc "contextless" (terminal: rs.Terminal, header: rs.Header, revision: u64, pin: Window_Pin = {}) -> bool {
	if terminal.identity != header.identity || terminal.revision != revision ||
	   terminal.used > header.limit || terminal.highest_attempt > 2*(revision-1) {return false}
	if terminal.sink.size > fc.MAX_JOINED_BYTES ||
	   (terminal.sink.size == 0 && terminal.sink.hash != ([32]u8{})) {return false}
	if terminal.cause != .Succeeded && terminal.sink != (rs.Ref{}) {return false}
	if terminal.cause == .Succeeded && (terminal.sink.size == 0 || terminal.sink.hash == ([32]u8{})) {return false}
	if terminal.cause == .Succeeded && (terminal.decisive == (rs.Key{}) || terminal.uncertain_count != 0) {return false}
	if terminal.decisive != (rs.Key{}) &&
	   (!canonical_key(terminal.decisive, header, revision, pin) ||
	    terminal.decisive.attempt > terminal.highest_attempt || terminal.decisive.ticket.serial > terminal.used) {return false}
	for i in 0..<int(terminal.uncertain_count) {
		key := terminal.uncertain[i]
		if !canonical_key(key, header, revision, pin) || key.attempt > terminal.highest_attempt || key.ticket.serial > terminal.used {return false}
	}
	return true
}

// A failed receipt of a command run may hold the report: only for the key that
// completed Failed, and only as the sole closure of that key.
@(private)
command_evidence :: proc "contextless" (record: rs.Record, header: rs.Header, at: int) -> bool {
	e := record.event
	r := record.closed[at]
	if !header.commands || e.op != .Complete || e.outcome != .Failed || r.ticket != e.key.ticket ||
	   r.attempt != e.key.attempt || r.output.size == 0 || r.output.hash == ([32]u8{}) {return false}
	for i in 0 ..< int(record.closed_count) {
		if i != at && record.closed[i].ticket == r.ticket && record.closed[i].attempt == r.attempt {return false}
	}
	return true
}

// These checks are necessary for every canonical record, independently of the
// plan. Full admission still requires runstate replay of the selected image.
@(private)
canonical_record_slots :: proc "contextless" (record: rs.Record, header: rs.Header, revision: u64, pin: Window_Pin = {}, contract := Contract.V1) -> bool {
	if record.issued_count > 2 || record.closed_count > 2 || record.terminal.uncertain_count > 2 {return false}
	for i in 0..<int(record.issued_count) {
		if !canonical_key(record.issued[i], header, revision, pin) {return false}
	}
	for i in 0..<int(record.closed_count) {
		r := record.closed[i]
		key := rs.Key{identity = header.identity, ticket = r.ticket, attempt = r.attempt}
		if !canonical_key(key, header, revision, pin) || r.revision != revision || r.disposition == .Absent {return false}
		if r.output.size > fc.MAX_JOINED_BYTES || (r.output.size == 0 && r.output.hash != ([32]u8{})) {return false}
		if r.disposition == .Success {
			if r.output.size == 0 || r.output.hash == ([32]u8{}) {return false}
		} else if r.output != (rs.Ref{}) {
			// The two exceptions are the evidence of a window overflow and the
			// report of a failed command.
			if r.disposition != .Failure {return false}
			if !command_evidence(record, header, i) {
				if at, overflow := window_overflow_closure(record, header, revision, pin); !overflow || at != i {return false}
			}
		}
		if r.disposition == .Failure {
			if r.failure != .Failed && r.failure != .Internal && r.failure != .Out_Of_Memory && r.failure != .Timeout && r.failure != .Cancelled {return false}
		} else if r.failure != .None {return false}
	}
	e := record.event
	// Reconcile carries a Failed outcome without being a Complete. It exists
	// only in version two histories and never carries a stop reason.
	// Loss carries the Lost outcome without being a Complete. It exists only in
	// version two histories, names one dispatch and never carries a stop reason.
	if e.op == .Reconcile {
		if contract != .V2 || e.outcome != .Failed || e.reason != .None {return false}
	} else if e.op == .Loss {
		if contract != .V2 || e.outcome != .Lost || e.reason != .None {return false}
	} else if (e.op == .Stop) != (e.reason != .None) || (e.op == .Complete) != (e.outcome != .None) {return false}
	if e.reason == .Exhausted && revision != rs.MAX_REVISION {return false}
	switch e.op {
	case .Reserve, .Stop, .Poll, .Recover:
		if e.key != (rs.Key{}) {return false}
	case .Replace_Reserve:
		// Only a monitored version one header admits it. One old key and one
		// fresh successor of the same logical ticket with a higher attempt.
		if contract != .V1 || !header.monitored || !canonical_key(e.key, header, revision, pin) || record.issued_count != 1 ||
		   record.issued[0].ticket != e.key.ticket || record.issued[0].attempt <= e.key.attempt {return false}
	case .Prompt_Reject, .Prompt_Retry:
		return false // only the prompt history admits these, through its own check
	case .Watch_Meta:
		if contract != .V1 || header.watch == .Off || !canonical_key(e.key, header, revision, pin) ||
		   record.issued_count != 0 || record.closed_count != 0 || record.terminal != {} {
			return false
		}
	case .Dispatch, .Progress, .Complete, .Park, .Answer_True, .Answer_False, .Reconcile, .Loss:
		if !canonical_key(e.key, header, revision, pin) {return false}
	case: return false
	}
	if record.has_route {
		if e.op != .Complete || e.outcome != .Success {return false}
		r := record.route
		switch r.kind {
		case .Sink:
			if r.next != 0 || r.worker != 0 || r.join != 0 || r.n != 0 || r.c != 0 {return false}
		case .Local:
			if r.next >= fc.MAX_STEPS || r.worker != 0 || r.join != 0 || r.n != 0 || r.c != 0 {return false}
		case .Fanout:
			if pin.window {
				if !pin.pinned || !window_route_ok(r) {return false}
			} else if r.next != 0 || r.worker >= fc.MAX_STEPS || r.join >= fc.MAX_STEPS || r.n > rs.item_limit(header) || r.c == 0 || r.c > fc.MAX_CONCURRENCY ||
			          // A static wave has at least one item and no more workers than
			          // items. A dynamic wave may be empty.
			          !header.dynamic_items && (r.n == 0 || r.c > r.n) {return false}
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
