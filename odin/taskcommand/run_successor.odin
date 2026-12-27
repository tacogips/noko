package taskcommand

// The store establishes the historical and reservation facts under its writer
// lock. The current embedding owner establishes grant validity independently.
Successor_Facts :: struct {
	scheduled, consistent: bool,
	predecessor_verified, answer_verified, host_matches: bool,
	source_unspent, nonce_unspent, grant_verified: bool,
	busy, cancel_pending: bool,
	dependencies_met, local_placement, guard_supported: bool,
	version, expected_version, fence, expected_fence: i64,
	prefix_visits, suffix_visits: int,
}

Successor_Refusal :: enum u8 {
	Unverified,
	None,
	Grant,
	Spent,
	Host,
	Answer,
	Version,
	Counter,
	Busy,
	Cancelled,
	Policy,
	Budget,
}

Successor_Advance :: struct {
	refusal: Successor_Refusal,
	version, fence: i64,
}

decide_successor :: proc(f: Successor_Facts) -> Successor_Advance {
	refusal := Successor_Refusal.None
	switch {
	case !f.scheduled || !f.consistent || !f.predecessor_verified: refusal = .Unverified
	case !f.host_matches: refusal = .Host
	case !f.answer_verified: refusal = .Answer
	case !f.source_unspent || !f.nonce_unspent: refusal = .Spent
	case !f.grant_verified: refusal = .Grant
	case f.version != f.expected_version || f.fence != f.expected_fence: refusal = .Version
	case f.version < 0 || f.fence < 0 ||
	     f.version > MAX_COUNTER - RUN_COUNTER_HEADROOM ||
	     f.fence > MAX_COUNTER - RUN_COUNTER_HEADROOM: refusal = .Counter
	case f.busy: refusal = .Busy
	case f.cancel_pending: refusal = .Cancelled
	case !f.dependencies_met || !f.local_placement || !f.guard_supported: refusal = .Policy
	case f.prefix_visits < 2 || f.prefix_visits >= MAX_STEP_VISITS || f.suffix_visits < 1 ||
	     f.suffix_visits > MAX_STEP_VISITS - f.prefix_visits: refusal = .Budget
	}
	if refusal != .None {return {refusal, f.version, f.fence}}
	return {.None, f.version + 1, f.fence + 1}
}

// Evidence from an ordinary answer or a request without an exact affirmative
// owner response cannot install a capability in the host slot.
successor_explicit_approval :: proc(approved, exact: bool) -> bool {
	return approved && exact
}

successor_entry_allowed :: proc(expected, presented: string, compose: bool) -> bool {
	return expected != "" && expected == presented && compose
}

successor_may_reissue :: proc(spent, uncertain: bool) -> bool {
	return !spent && !uncertain
}

// Both values are digests computed by the store. A missing historical pin
// cannot be supplied by the request.
successor_host_matches :: proc(pinned, current: string) -> bool {
	return pinned != "" && pinned == current
}
