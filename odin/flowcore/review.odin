package flowcore

// Review_Gate is an opt-in serial decision state. Evidence belongs to one
// revision and is invalidated before repair; callers must join before settling.
Review_Role :: enum u8 { Verify, Review, Repair, Accept }
Review_Verdict :: enum u8 { Invalid, Passed, Rejected, Repaired, Accepted }
Review_Gate :: struct {
	pending: Review_Role,
	bound: bool,
	steps: [4]u32,
	revision: u64,
	verified, approved, accepted: bool,
	live: bool,
	ticket: Ticket,
	retry_eligible: bool,
}

// Bind each role to a distinct compiled step before any ticket is issued.
review_bind :: proc "contextless" (g: ^Review_Gate, steps: [4]u32) -> bool {
	// A newly bound gate must not inherit evidence or a cursor supplied by
	// the caller. Retry constructs a fresh gate and explicitly restores only
	// the pending repair and revision after admission.
	if g == nil || g.bound || g.live || g.accepted || g.verified || g.approved || g.pending != .Verify || g.revision != 0 { return false }
	for step, i in steps {
		for prior in 0..<i {
			if step == steps[prior] { return false }
		}
	}
	g.steps = steps
	g.bound = true
	return true
}

review_issue :: proc "contextless" (g: ^Review_Gate, s: ^Sched, role: Review_Role) -> (Ticket, bool) {
	if g == nil || s == nil || int(role) >= len(g.steps) || !g.bound || g.live || g.accepted || role != g.pending || s.has_wave || s.live_n != 0 || !s.has_ready || s.ready != g.steps[int(role)] {
		return {}, false
	}
	if role == .Accept && (!g.verified || !g.approved) {
		return {}, false
	}
	if role == .Repair {
		g.verified = false
		g.approved = false
	}
	t, ok := sched_issue(s)
	if ok {
		g.live = true
		g.ticket = t
	}
	return t, ok
}

// The host must authenticate work identity and transport before calling this.
review_settle :: proc "contextless" (g: ^Review_Gate, s: ^Sched, t: Ticket, role: Review_Role, revision: u64, verdict: Review_Verdict) -> bool {
	if g == nil || s == nil || int(role) >= len(g.steps) || !g.live || g.ticket != t || role != g.pending || revision != g.revision || !sched_is_live(s, t) {
		return false
	}
	next := role
	switch role {
	case .Verify:
		if verdict != .Passed { return false }
		next = .Review
	case .Review:
		if !g.verified { return false }
		if verdict == .Passed { next = .Accept } else if verdict == .Rejected { next = .Repair } else { return false }
	case .Repair:
		if verdict != .Repaired || g.revision == max(u64) { return false }
		next = .Verify
	case .Accept:
		if verdict != .Accepted || !g.verified || !g.approved { return false }
	}
	route := Route{kind = .Local, next = g.steps[int(next)]}
	if role == .Accept { route = Route{kind = .Sink} }
	if !sched_settle_success(s, t, route) { return false }
	g.live = false
	switch role {
	case .Verify: g.verified = true
	case .Review:
		g.approved = verdict == .Passed
		// Invalidating on rejection also covers an unfunded repair.
		if !g.approved { g.verified = false }
	case .Repair: g.revision += 1
	case .Accept: g.accepted = true
	}
	g.pending = next
	return true
}

// joined_failure is a host attestation that a started worker joined with the
// exact identity and passed cancellation, deadline and lease checks.
review_fail :: proc "contextless" (g: ^Review_Gate, s: ^Sched, t: Ticket, cause: Term, joined_failure: bool) -> bool {
	if g == nil || s == nil || !g.bound || !g.live || g.ticket != t || !s.admitted || t.run_id != s.run_id {
		return false
	}
	#partial switch cause {
	case .Failed, .Cancelled, .Timeout, .Internal, .Out_Of_Memory:
	case: return false
	}
	live_retirement := s.phase == .Running
	if live_retirement {
		if !sched_is_live(s, t) || !sched_settle_fail(s, t, cause) { return false }
	} else {
		if s.phase != .Terminal || s.live_n != 0 || s.cause != cause || t.serial != s.used { return false }
	}
	g.live = false
	g.ticket = {}
	g.verified = false
	g.approved = false
	g.accepted = false
	g.retry_eligible = live_retirement && cause == .Failed && joined_failure
	return true
}

// convergence is a host-reported terminal convergence stop, not a pause.
review_retry_allowed :: proc "contextless" (g: ^Review_Gate, s: ^Sched, convergence: bool) -> bool {
	if g == nil || s == nil || !g.bound || g.live || g.accepted || !s.admitted || s.phase != .Terminal || s.live_n != 0 {
		return false
	}
	return s.cause == .Step_Limit || (s.cause == .Failed && (convergence || g.retry_eligible))
}

// Only the host may authorize a fresh attempt after a clean stop. Carry
// the revision and any outstanding repair, never the old attempt's proof.
review_restart :: proc "contextless" (prior: ^Review_Gate) -> (g: Review_Gate, ok: bool) {
	if prior == nil || !prior.bound || prior.live || prior.accepted || int(prior.pending) >= len(prior.steps) {
		return {}, false
	}
	if !review_bind(&g, prior.steps) { return {}, false }
	g.revision = prior.revision
	if prior.pending == .Repair { g.pending = .Repair }
	return g, true
}
