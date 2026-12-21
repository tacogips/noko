package reviewpersist

// Pure convergence and claim state for one durable review gate. It owns no
// files, clocks or processes. A host commits each returned state through the
// journal and rebuilds it by replaying the same calls.

MAX_VISITS :: 4
MAX_EQUAL :: 2

Conv :: struct {
	// Limits are stored at create for audit. Replay rejects any other value.
	max_visits, max_equal: u32,
	visits, streak: u32,
	previous: Digest,
	has_previous: bool,
	claim: u64,
	stopped: bool,
}

Next :: enum u8 {Rejected_State, Repair, Stop_Cap, Stop_Repeat}

conv_create :: proc() -> Conv {
	return {max_visits = MAX_VISITS, max_equal = MAX_EQUAL, claim = 1}
}

conv_valid :: proc(c: Conv) -> bool {
	if c.max_visits != MAX_VISITS || c.max_equal != MAX_EQUAL || c.claim == 0 {return false}
	if c.visits > c.max_visits || c.streak > c.visits || c.streak > c.max_equal {return false}
	if c.has_previous != (c.streak > 0) {return false}
	return true
}

@(private)
verdict :: proc(c: ^Conv) -> Next {
	// Cap has priority over repeat when both trigger on one rejection.
	if c.visits >= c.max_visits {
		c.stopped = true
		return .Stop_Cap
	}
	if c.streak >= c.max_equal {
		c.stopped = true
		return .Stop_Repeat
	}
	return .Repair
}

// A committed blocking rejection. Equal canonical sets extend the streak and
// a first or changed set starts it at one. Intervening repair and fresh
// verification never call this, so they preserve the streak. A stopped or
// invalid state is never changed.
conv_reject :: proc(c: ^Conv, set: Digest) -> Next {
	if c == nil || c.stopped || !conv_valid(c^) || c.visits == max(u32) {return .Rejected_State}
	c.visits += 1
	if c.has_previous && c.previous == set {
		c.streak += 1
	} else {
		c.streak = 1
	}
	c.previous = set
	c.has_previous = true
	return verdict(c)
}

// A modeled skip consumes a visit and keeps the streak as it was.
conv_skip :: proc(c: ^Conv) -> Next {
	if c == nil || c.stopped || !conv_valid(c^) || c.visits == max(u32) {return .Rejected_State}
	c.visits += 1
	return verdict(c)
}

// An approval ends the streak. Visits stay because the budget is never refunded.
conv_pass :: proc(c: ^Conv) -> bool {
	if c == nil || c.stopped || !conv_valid(c^) {return false}
	c.streak = 0
	c.previous = {}
	c.has_previous = false
	return true
}

// claim_reopen commits the next durable generation for a non terminal reopen.
// A terminal reopen is observational and returns the current generation.
claim_reopen :: proc(c: ^Conv, terminal: bool) -> (generation: u64, ok: bool) {
	if c == nil || !conv_valid(c^) {return 0, false}
	if terminal {return c.claim, true}
	if c.claim == max(u64) {return 0, false}
	c.claim += 1
	return c.claim, true
}

// A completion that carries another generation is stale and changes nothing.
claim_current :: proc(c: Conv, generation: u64) -> bool {
	return conv_valid(c) && generation == c.claim
}

// claim_replay accepts only the sequence 1, 2, 3 and so on. It rejects gaps,
// repeats and decrements found in stored claim records.
claim_replay :: proc(generations: []u64) -> bool {
	if len(generations) == 0 {return false}
	for g, i in generations {
		if g != u64(i + 1) {return false}
	}
	return true
}
