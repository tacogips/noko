package eventstore_policy

// Pure decisions for RC4 single-shot ownership transfer. No file, SQLite,
// process, clock or environment access. The store reloads every fact under its
// exclusive lock and applies one verdict. Production and replay share this file.
// See docs/migration/noko-claim-ownership-transfer.md.

Claim_Route :: enum u8 {
	Local,
	Remote_Only,
}

Candidate_State :: enum u8 {
	Queued,
	Won,
	Superseded,
	Skipped,
}

Claim_Verdict :: enum u8 {
	Accept,
	Superseded,
	Skipped_Expired,
	Skipped_Won,
	Unknown_Binding,
	Not_Authorized,
	Remote_Only,
	Privilege_Expansion,
	Reused_Identity,
	Exhausted,
	Invalid,
}

Claim_Replay :: enum u8 {
	Fresh,
	Replay,
	Conflict,
}

// A recorded request ID returns its history only for identical arguments.
claim_replay_decide :: proc "contextless" (found, same: bool) -> Claim_Replay {
	if !found {
		return .Fresh
	}
	return .Replay if same else .Conflict
}

// A lease has expired at its deadline, not one unit after it.
claim_expired :: proc "contextless" (now, deadline: i64) -> bool {
	return now >= deadline
}

claim_next_generation :: proc "contextless" (current: i64) -> (next: i64, ok: bool) {
	if current < 1 || current == max(i64) {
		return current, false
	}
	return current + 1, true
}

// The effect key has no revision, attempt, owner or generation.
claim_same_key :: proc "contextless" (routine, occurrence, other_routine, other_occurrence: string) -> bool {
	return routine == other_routine && occurrence == other_occurrence
}

// known means the expected binding equals the stored binding of its generation.
Enqueue_Facts :: struct {
	known:      bool,
	generation: i64,
	current:    i64,
	won:        bool,
	now:        i64,
	deadline:   i64,
}

enqueue_decide :: proc "contextless" (f: Enqueue_Facts) -> Claim_Verdict {
	if !f.known {
		return .Unknown_Binding
	}
	if f.now < 0 || f.deadline <= 0 {
		return .Invalid
	}
	if f.generation < f.current {
		return .Superseded
	}
	if f.generation != f.current {
		return .Unknown_Binding
	}
	if f.won {
		return .Skipped_Won
	}
	if claim_expired(f.now, f.deadline) {
		return .Skipped_Expired
	}
	return .Accept
}

Transfer_Facts :: struct {
	authorized:     bool,
	known:          bool,
	generation:     i64,
	current:        i64,
	route:          Claim_Route,
	next_route:     Claim_Route,
	same_owner:     bool,
	execution_used: bool,
	now:            i64,
	next_deadline:  i64,
}

// Transfer needs the exact current predecessor. Expiry is not required and
// never performs a transfer by itself.
transfer_decide :: proc "contextless" (f: Transfer_Facts) -> Claim_Verdict {
	if !f.authorized {
		return .Not_Authorized
	}
	if !f.known {
		return .Unknown_Binding
	}
	if f.now < 0 || f.next_deadline <= 0 {
		return .Invalid
	}
	if f.generation < f.current {
		return .Superseded
	}
	if f.generation != f.current {
		return .Unknown_Binding
	}
	if f.same_owner || f.execution_used {
		return .Reused_Identity
	}
	if f.route == .Remote_Only && f.next_route == .Local {
		return .Privilege_Expansion
	}
	if claim_expired(f.now, f.next_deadline) {
		return .Invalid
	}
	if _, ok := claim_next_generation(f.current); !ok {
		return .Exhausted
	}
	return .Accept
}

// known means the candidate ID, its key and the expected binding all match.
Dispatch_Facts :: struct {
	known:       bool,
	local_grant: bool,
	route:       Claim_Route,
	generation:  i64,
	current:     i64,
	state:       Candidate_State,
	won:         bool,
	now:         i64,
	deadline:    i64,
}

dispatch_decide :: proc "contextless" (f: Dispatch_Facts) -> Claim_Verdict {
	if !f.known {
		return .Unknown_Binding
	}
	if !f.local_grant {
		return .Not_Authorized
	}
	if f.route == .Remote_Only {
		return .Remote_Only
	}
	if f.now < 0 || f.deadline <= 0 {
		return .Invalid
	}
	if f.generation < f.current {
		return .Superseded
	}
	if f.generation != f.current {
		return .Unknown_Binding
	}
	if f.won || f.state == .Won {
		return .Skipped_Won
	}
	if f.state == .Superseded {
		return .Superseded
	}
	if f.state == .Skipped || claim_expired(f.now, f.deadline) {
		return .Skipped_Expired
	}
	return .Accept
}
