package workcontrol

Proposal_Choice :: enum u8 { Invalid, Confirm, Dismiss }

Proposal_Grant :: struct {
	choice: Proposal_Choice,
	seal, entry: Digest,
	deadline: u64,
	attempted, dispatched, applied, settled, confirmed, replied, retired: bool,
}

proposal_grant :: proc "contextless" (choice: Proposal_Choice, seal, entry: Digest, ttl: u64) -> (Proposal_Grant, bool) {
	if choice != .Confirm && choice != .Dismiss || seal == {} || entry == {} ||
	   ttl < MIN_TTL_NS || ttl > MAX_TTL_NS {return {}, false}
	return {choice = choice, seal = seal, entry = entry, deadline = ttl}, true
}

proposal_live :: proc "contextless" (g: ^Proposal_Grant, now: u64) -> bool {
	if g == nil || g.choice == .Invalid || g.retired {return false}
	if now >= g.deadline {
		g.retired = true
		return false
	}
	return true
}

proposal_reserve :: proc "contextless" (g: ^Proposal_Grant, now: u64) -> bool {
	if !proposal_live(g, now) || g.attempted {return false}
	g.attempted = true
	return true
}

proposal_dispatch :: proc "contextless" (g: ^Proposal_Grant, choice: Proposal_Choice, seal, entry: Digest, proof: bool, now: u64) -> bool {
	if !proposal_live(g, now) || !g.attempted || g.dispatched ||
	   !proof || g.choice != choice || g.seal != seal || g.entry != entry {return false}
	g.dispatched = true
	return true
}

proposal_apply :: proc "contextless" (g: ^Proposal_Grant, now: u64) -> bool {
	if !proposal_live(g, now) || !g.dispatched || g.applied {return false}
	g.applied = true
	return true
}

proposal_settle :: proc "contextless" (g: ^Proposal_Grant, confirmed: bool) -> bool {
	if g == nil || !g.dispatched || g.settled || confirmed && !g.applied {return false}
	g.settled = true
	g.confirmed = confirmed
	return true
}

proposal_reply :: proc "contextless" (g: ^Proposal_Grant, now: u64) -> bool {
	if !proposal_live(g,now) || !g.confirmed || g.replied {return false}
	g.replied = true
	return true
}
