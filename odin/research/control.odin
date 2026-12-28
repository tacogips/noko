package research

@(private)
CONTROL_MUTANT :: #config(RESEARCH_CONTROL_MUTANT, "")

Attempt_State :: enum u8 {
	Missing,
	Live,
	Published,
	Cancelled,
	Expired,
	Failed,
}

Attempt_Decision :: enum u8 {
	Refused,
	Proceed,
	Expire,
	Settled,
}

attempt_decide :: proc(state: Attempt_State, matching: bool, start, expiry, now: i64) -> Attempt_Decision {
	if !matching || state == .Missing || start <= 0 || expiry <= start {return .Refused}
	if state != .Live {return .Settled}
	if now < start {return .Refused}
	if now >= expiry {return .Expire}
	return .Proceed
}

attempt_publication :: proc(state: Attempt_State, matching: bool, start, expiry, now: i64) -> Attempt_Decision {
	when CONTROL_MUTANT == "cancel_fence" {
		if state == .Cancelled {return attempt_decide(.Live, matching, start, expiry, now)}
	}
	return attempt_decide(state, matching, start, expiry, now)
}

conversation_visible :: proc(exists, removed: bool) -> bool {
	when CONTROL_MUTANT == "visibility" {return exists}
	return exists && !removed
}

conversation_removable :: proc(visible, unresolved, active: bool) -> bool {
	return visible && !unresolved && !active
}
