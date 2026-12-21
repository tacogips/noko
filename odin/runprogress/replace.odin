package runprogress

// Facts for one proposed successor. The host fills them from committed state.
Stop_Facts :: struct {
	stop_confirmed: bool, // committed Stop_Confirmed digest for the old key
	effects_safe: bool, // None_Outstanding or Reconciled
	cancelled, expired, latched: bool,
	next_eligible: bool,
	old_attempt, attempt_bound: u32,
	allowance_used, max_replacements: u32,
	root_used, root_limit: u32,
}

Deny :: enum u8 {
	None, Cancelled, Expired, Latched, Not_Confirmed, Unsafe_Effects, Not_Eligible,
	Attempt_Bound, Allowance, Root_Limit,
}

// Production replacement predicate. Cancel and deadline dominate, then the
// latch, stop evidence and uncertainty, then the independent bounds. A
// successor is allowed only when each post-charge count stays within its limit.
replacement_allowed :: proc(f: Stop_Facts) -> Deny {
	if f.cancelled {return .Cancelled}
	if f.expired {return .Expired}
	if f.latched {return .Latched}
	if !f.stop_confirmed {return .Not_Confirmed}
	if !f.effects_safe {return .Unsafe_Effects}
	if !f.next_eligible {return .Not_Eligible}
	if f.old_attempt >= f.attempt_bound {return .Attempt_Bound}
	if f.allowance_used >= f.max_replacements {return .Allowance}
	if f.root_used >= f.root_limit {return .Root_Limit}
	return .None
}
