package hookintake_policy

// Pure admission decisions for verified local hook intake. No file, SQLite,
// socket, clock, process, environment or CLI access. Authentication and
// framing are checked before these facts exist. The store turns each verdict
// into one atomic effect under its writer lock.

// Fixed bounds from the design.
MAX_SKEW_SECONDS :: 300
MAX_BODY_LIMIT :: 32768
MAX_HEADER_BYTES :: 8192
MAX_JSON_DEPTH :: 32
MAX_EXCHANGE_SECONDS :: 10

// Freshness of the signed timestamp. Widens before subtraction so integer
// extremes cannot wrap. Endpoints are inclusive.
Fresh_Verdict :: enum u8 {
	Fresh,
	Stale,
	Invalid,
}

fresh_decide :: proc "contextless" (now, stamp: i64, skew: i64, time_ok: bool) -> Fresh_Verdict {
	if !time_ok || skew < 0 || skew > MAX_SKEW_SECONDS || stamp < 0 {
		return .Invalid
	}
	d := i128(now) - i128(stamp)
	if d < 0 {
		d = -d
	}
	return .Fresh if d <= i128(skew) else .Stale
}

// How the delivery identity was derived. Svix keeps the delivery ID. The
// timestamp-body profile uses the digest of the signed encoding.
Profile :: enum u8 {
	Svix_V1,
	Timestamp_Body_V1,
}

// Header facts after framing checks. id_present and id_valid describe the
// Hook-Id header.
Header_Verdict :: enum u8 {
	Ok,
	Missing_Id,
	Forbidden_Id,
	Bad_Id,
}

header_decide :: proc "contextless" (p: Profile, id_present, id_valid: bool) -> Header_Verdict {
	switch p {
	case .Svix_V1:
		if !id_present {
			return .Missing_Id
		}
		return .Ok if id_valid else .Bad_Id
	case .Timestamp_Body_V1:
		return .Forbidden_Id if id_present else .Ok
	}
	return .Bad_Id
}

// Facts about the decoded and authenticated request. These come from the
// hook package after signature verification.
Request_Facts :: struct {
	authenticated:  bool,
	instance_ok:    bool,
	source_ok:      bool,
	scope_ok:       bool,
	kind_supported: bool,
	fetched:        bool,
	fresh:          bool,
	cancelled:      bool,
}

Gate_Verdict :: enum u8 {
	Proceed,
	Unauthorized,
	Forbidden,
	Stale,
	Cancel,
	Drop_Fetched,
}

// Order matters. Authentication first, then scope, freshness, cancellation
// and only then drops. A fetched record never reaches storage.
gate_decide :: proc "contextless" (f: Request_Facts) -> Gate_Verdict {
	if !f.authenticated {
		return .Unauthorized
	}
	if !f.instance_ok || !f.source_ok || !f.scope_ok {
		return .Forbidden
	}
	if !f.fresh {
		return .Stale
	}
	if f.cancelled {
		return .Cancel
	}
	if f.fetched {
		return .Drop_Fetched
	}
	return .Proceed
}

// Facts the store reloads under the exclusive lock. Replay key is the scoped
// delivery identity. Relay key is the normalized event ID. The same_* flags
// compare immutable kind, time and canonical digest with the stored row.
Admit_Facts :: struct {
	replay_found:   bool,
	replay_same:    bool,
	replay_dead:    bool,
	relay_found:    bool,
	relay_same:     bool,
	relay_dead:     bool,
	keys:           i64,
	key_quota:      i64,
	outcomes:       i64,
	outcome_quota:  i64,
	cursor:         i64,
	next_position:  i64,
	unsettled:      bool,
	intake_seq:     i64,
	kind_supported: bool,
	cancelled:      bool,
}

Admit_Verdict :: enum u8 {
	Accept,           // new pending event with receipt and keys
	Dead_Letter,      // new terminal dead letter
	Duplicate,        // exact replay, same receipt
	Duplicate_Dead,   // exact replay of a dead letter
	Alias,            // new replay key for an existing relay outcome
	Alias_Dead,       // new replay key for an existing dead letter
	Conflict,
	Pressure,         // quota or unsettled row blocks a new allocation
	Exhausted,
	Cancel,
	Invalid,
}

// Replay key first, then relay ID, then capacity. Existing exact retries
// resolve even at capacity. Cancellation is checked before any new effect
// but never hides an existing outcome.
admit_decide :: proc "contextless" (f: Admit_Facts) -> Admit_Verdict {
	if f.cursor < 0 || f.intake_seq < 0 || f.keys < 0 || f.outcomes < 0 || f.key_quota <= 0 || f.outcome_quota <= 0 {
		return .Invalid
	}
	if f.replay_found {
		if !f.replay_same {
			return .Conflict
		}
		return .Duplicate_Dead if f.replay_dead else .Duplicate
	}
	if f.relay_found {
		if !f.relay_same {
			return .Conflict
		}
		// A new replay key needs one key slot and never a new outcome.
		if f.keys >= f.key_quota {
			return .Pressure
		}
		if f.cancelled {
			return .Cancel
		}
		return .Alias_Dead if f.relay_dead else .Alias
	}
	if f.cancelled {
		return .Cancel
	}
	if f.keys >= f.key_quota || f.outcomes >= f.outcome_quota {
		return .Pressure
	}
	if f.intake_seq == max(i64) {
		return .Exhausted
	}
	if !f.kind_supported {
		return .Dead_Letter
	}
	if f.unsettled {
		return .Pressure
	}
	if f.cursor == max(i64) || f.next_position != f.cursor + 1 {
		return .Exhausted
	}
	return .Accept
}

// Effect of a verdict. The store applies exactly these counts or nothing.
Effects :: struct {
	new_keys:     i64,
	new_outcomes: i64,
	new_pending:  i64,
	new_dead:     i64,
	cursor_moves: i64, // always zero. Intake never advances the R5 cursor.
}

admit_effects :: proc "contextless" (v: Admit_Verdict) -> Effects {
	switch v {
	case .Accept:
		return {new_keys = 1, new_outcomes = 1, new_pending = 1}
	case .Dead_Letter:
		return {new_keys = 1, new_outcomes = 1, new_dead = 1}
	case .Alias, .Alias_Dead:
		return {new_keys = 1}
	case .Duplicate, .Duplicate_Dead, .Conflict, .Pressure, .Exhausted, .Cancel, .Invalid:
		return {}
	}
	return {}
}

Status :: enum u16 {
	Accepted       = 202,
	Duplicate      = 200,
	Dropped        = 204,
	Bad_Request    = 400,
	Unauthorized   = 401,
	Forbidden      = 403,
	Timeout        = 408,
	Conflict       = 409,
	Too_Large      = 413,
	Dead_Lettered  = 422,
	Pressure       = 429,
	Unavailable    = 503,
}

admit_status :: proc "contextless" (v: Admit_Verdict) -> Status {
	switch v {
	case .Accept:
		return .Accepted
	case .Alias:
		return .Duplicate
	case .Dead_Letter, .Duplicate_Dead, .Alias_Dead:
		return .Dead_Lettered
	case .Duplicate:
		return .Duplicate
	case .Conflict:
		return .Conflict
	case .Pressure:
		return .Pressure
	case .Exhausted, .Cancel, .Invalid:
		return .Unavailable
	}
	return .Unavailable
}

// Hook checkpoint relation for opens. Lagging is repaired only by writable
// authorized opens. Ahead or a hole is refused.
Checkpoint :: enum u8 {
	Equal,
	Lagging,
	Ahead,
	Hole,
}

checkpoint_decide :: proc "contextless" (stored, contiguous, highest: i64) -> Checkpoint {
	if highest != contiguous {
		return .Hole
	}
	if stored > contiguous {
		return .Ahead
	}
	return .Equal if stored == contiguous else .Lagging
}
