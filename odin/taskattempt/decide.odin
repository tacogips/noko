package taskattempt

// The comparisons proved in proofs/TaskAttempt.lean. Check order is part of the
// contract. Every reason other than None means no write.

Reason :: enum u8 {
	None,
	Stale_Version,
	Stale_Revision,
	Not_Waiting,
	Bad_Source,
	Consumed,
	Foreign_Binding,
	Not_Live,
	Bad_Credential,
	Not_Running,
	Expired,
	Bad_Evidence,
	Bad_Receipt,
	Overflow,
}

Claim_Facts :: struct {
	version:           u64,
	expected_version:  u64,
	revision:          u64,
	expected_revision: u64,
	waiting:           bool,
	source_ok:         bool,
	consumed:          bool,
	generation:        u64,
	fence:             u64,
	now:               u64,
}

Claim :: struct {
	reason:     Reason,
	generation: u64,
	fence:      u64,
	hops:       u64,
	expiry:     u64,
}

claim_decide :: proc(f: Claim_Facts) -> (c: Claim) {
	top := max(u64)
	switch {
	case f.version != f.expected_version: c.reason = .Stale_Version
	case f.revision != f.expected_revision: c.reason = .Stale_Revision
	case !f.waiting: c.reason = .Not_Waiting
	case !f.source_ok: c.reason = .Bad_Source
	case f.consumed: c.reason = .Consumed
	case f.version >= top || f.revision >= top || f.generation >= top || f.fence >= top || f.now > top - TTL_MS:
		c.reason = .Overflow
	case:
		c.generation = f.generation + 1
		c.fence = f.fence + 1
		c.hops = 1
		c.expiry = f.now + TTL_MS
	}
	return
}

// Facts of a fresh heartbeat or report.
Live_Facts :: struct {
	version:           u64,
	expected_version:  u64,
	revision:          u64,
	expected_revision: u64,
	bound:             bool,
	leased:            bool,
	credential:        bool,
	running:           bool,
	now:               u64,
	expiry:            u64,
}

live_decide :: proc(f: Live_Facts) -> Reason {
	switch {
	case f.version != f.expected_version: return .Stale_Version
	case f.revision != f.expected_revision: return .Stale_Revision
	case !f.bound: return .Foreign_Binding
	case !f.leased: return .Not_Live
	case !f.credential: return .Bad_Credential
	case !f.running: return .Not_Running
	case f.now >= f.expiry: return .Expired
	}
	return .None
}

Beat :: struct {
	reason:  Reason,
	expiry:  u64,
	changed: bool,
}

// Renewal never shortens. An unchanged expiry needs no write.
beat_decide :: proc(f: Live_Facts) -> (b: Beat) {
	b.reason = live_decide(f)
	if b.reason != .None {return}
	top := max(u64)
	if f.now > top - TTL_MS {
		b.reason = .Overflow
		return
	}
	b.expiry = max(f.expiry, f.now + TTL_MS)
	b.changed = b.expiry != f.expiry
	if b.changed && f.version >= top {b.reason = .Overflow}
	return
}

Settle :: struct {
	reason: Reason,
	fence:  u64,
}

settle_decide :: proc(f: Live_Facts, evidence: bool, fence: u64) -> (s: Settle) {
	s.reason = live_decide(f)
	if s.reason != .None {return}
	top := max(u64)
	switch {
	case !evidence: s.reason = .Bad_Evidence
	case f.version >= top || f.revision >= top || fence >= top: s.reason = .Overflow
	case: s.fence = fence + 1
	}
	return
}

// Facts of an exact read-only retry.
Retry_Facts :: struct {
	version:           u64,
	expected_version:  u64,
	revision:          u64,
	expected_revision: u64,
	complete:          bool,
	bound:             bool,
	credential:        bool,
	payload:           bool,
	now:               u64,
	expiry:            u64,
}

retry_decide :: proc(f: Retry_Facts) -> Reason {
	switch {
	case f.version != f.expected_version: return .Stale_Version
	case f.revision != f.expected_revision: return .Stale_Revision
	case !f.complete: return .Bad_Receipt
	case !f.bound: return .Foreign_Binding
	case !f.credential: return .Bad_Credential
	case !f.payload: return .Bad_Receipt
	case f.now >= f.expiry: return .Expired
	}
	return .None
}
