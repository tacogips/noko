package rerunevidence

// Pure choice and projection of the producer a refused selection may name.
// Production and external replay share these value decisions.

// The only values a refusal may publish. The zero value publishes nothing.
Blocker :: struct {
	instance: Instance,
	reason:   Reason,
}

// Choose the producer to name among candidates given in issue order. A witnessed
// failure outranks uncertain, open and fenced work. The first candidate wins a
// tie. Successful and unissued candidates are never chosen.
prefer_blocker :: proc(history: []Attempt, candidates: []Instance) -> (best: Instance, ok: bool) {
	rank := 4
	for who in candidates {
		a, found := latest(history, who)
		if !found {continue}
		this := 4
		switch a.outcome {
		case .Failure: this = 0
		case .Uncertain: this = 1
		case .Open: this = 2
		case .Revoked: this = 3
		case .Success:
		}
		if this < rank {
			rank, best, ok = this, who, true
		}
	}
	return
}

// The fixed word of a publishable reason. Every other reason has none.
blocker_word :: proc(reason: Reason) -> (string, bool) {
	#partial switch reason {
	case .Latest_Failed: return "latest_failed", true
	case .Latest_Revoked: return "latest_revoked", true
	}
	return "", false
}

// Project a refusal for a caller that has completed its visibility checks. A
// false guard, an accepted decision or any other reason yields no detail.
disclose :: proc(d: Decision, visible: bool) -> (Blocker, bool) {
	if !visible || d.ok {return {}, false}
	if _, named := blocker_word(d.reason); !named {return {}, false}
	return Blocker{instance = d.blocking, reason = d.reason}, true
}
