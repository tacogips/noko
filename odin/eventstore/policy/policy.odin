package eventstore_policy

// Pure decisions for R5 local event delivery. No file, SQLite, process, clock,
// network, environment or CLI access. The store package turns each verdict
// into one checked effect. Run completion is never an input here, so it cannot
// influence receipt or cursor decisions.

// Delivery phase of one stored event. Confirmed is the only phase that has a
// receipt and the only phase counted in the committed cursor prefix.
Phase :: enum u8 {
	Pending,
	Issued,
	Uncertain,
	Confirmed,
}

// Facts the store reloads under the exclusive lock before a receive.
// key_found means a row with the same source and event ID exists. key_same
// means that row also has this position, payload bytes and sink binding.
// position_held means another event ID owns this position. unsettled means
// the source already has a row that is not confirmed.
Receive_Facts :: struct {
	cursor:        i64,
	key_found:     bool,
	key_same:      bool,
	position_held: bool,
	unsettled:     bool,
}

Receive_Verdict :: enum u8 {
	Accept,
	Duplicate,
	Conflict,
	Overlap,
	Gap,
	Exhausted,
	Invalid,
}

// Existing keys are compared first, even behind the cursor. Exhaustion is
// checked before any addition to the cursor.
receive_decide :: proc "contextless" (position: i64, f: Receive_Facts) -> Receive_Verdict {
	if position <= 0 || f.cursor < 0 {
		return .Invalid
	}
	if f.key_found {
		return .Duplicate if f.key_same else .Conflict
	}
	if f.position_held {
		return .Conflict
	}
	if f.unsettled {
		return .Overlap
	}
	if f.cursor == max(i64) {
		return .Exhausted
	}
	if position != f.cursor + 1 {
		return .Gap
	}
	return .Accept
}

// authorized means instance, source, event, position and token all matched the
// stored row. cancelled is the caller cancellation flag read just before the
// effect.
Deliver_Facts :: struct {
	phase:      Phase,
	published:  bool,
	authorized: bool,
	cancelled:  bool,
}

Deliver_Verdict :: enum u8 {
	Refuse,
	Cancel,
	Issue,
	Awaiting_Ack,
	Mark_Uncertain,
	Blocked,
	Confirmed,
}

// Only a pending row may be issued. An issued row without a durable success
// marker belongs to a lost owner and becomes uncertain. Nothing here permits
// a second publication.
deliver_decide :: proc "contextless" (f: Deliver_Facts) -> Deliver_Verdict {
	if !f.authorized {
		return .Refuse
	}
	switch f.phase {
	case .Confirmed:
		return .Confirmed
	case .Pending:
		return .Cancel if f.cancelled else .Issue
	case .Issued:
		return .Awaiting_Ack if f.published else .Mark_Uncertain
	case .Uncertain:
		return .Blocked
	}
	return .Refuse
}

// Result of the one publication attempt of an issued row.
Attempt :: enum u8 {
	Published,
	Failed,
	Interrupted,
}

Settle :: enum u8 {
	Keep_Issued_Published,
	Mark_Uncertain,
}

// After issue any failure, interruption or ambiguity is uncertain. Absence of
// an error is not evidence, only a synced publication is.
settle_attempt :: proc "contextless" (a: Attempt) -> Settle {
	return .Keep_Issued_Published if a == .Published else .Mark_Uncertain
}

// Result of reopening the exact final sink file and comparing the whole frame.
Evidence :: enum u8 {
	Missing,
	Mismatch,
	Verified,
}

Ack_Facts :: struct {
	phase:      Phase,
	authorized: bool,
	evidence:   Evidence,
	cursor:     i64,
	position:   i64,
	cancelled:  bool,
}

Ack_Verdict :: enum u8 {
	Refuse,
	Not_Pending,
	Missing,
	Mismatch,
	Cancel,
	Conflict,
	Confirm,
	Already,
}

// A mismatched retry is refused even after confirmation. Pending cannot be
// acknowledged. Missing or mismatched evidence leaves the cursor unchanged.
ack_decide :: proc "contextless" (f: Ack_Facts) -> Ack_Verdict {
	if !f.authorized {
		return .Refuse
	}
	switch f.phase {
	case .Confirmed:
		return .Already
	case .Pending:
		return .Not_Pending
	case .Issued, .Uncertain:
	}
	switch f.evidence {
	case .Missing:
		return .Missing
	case .Mismatch:
		return .Mismatch
	case .Verified:
	}
	if f.cancelled {
		return .Cancel
	}
	if _, ok := next_cursor(f.cursor, f.position); !ok {
		return .Conflict
	}
	return .Confirm
}

// The cursor moves only from its expected predecessor, never wraps and never
// decreases.
next_cursor :: proc "contextless" (cursor, position: i64) -> (next: i64, ok: bool) {
	if cursor < 0 || cursor == max(i64) || position != cursor + 1 {
		return cursor, false
	}
	return position, true
}
