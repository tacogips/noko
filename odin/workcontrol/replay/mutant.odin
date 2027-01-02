package main

// The targeted controls of the design. Each mutant changes exactly one decision
// and exists only in this replay runner, selected by -define:WC_MUTANT=NAME.
// With no mutant defined, every wrapper below calls the production procedure
// alone.
//
//   signature     dispatch ignores the proof
//   revision      dispatch ignores the bound task revision
//   expiry        dispatch, apply and reply ignore the deadline
//   spend         a second dispatch is allowed
//   confirmation  a confirmed settlement needs no apply call

import wc ".."

dispatch :: proc(g: ^wc.Grant, gen: u64, b: wc.Binding, now: u64) -> bool {
	when MUTANT == "signature" {
		mb := b
		mb.proof_ok = true
		return wc.wc_dispatch(g, gen, mb, now)
	} else when MUTANT == "revision" {
		mb := b
		mb.revision = g.revision
		return wc.wc_dispatch(g, gen, mb, now)
	} else when MUTANT == "expiry" {
		_ = now
		return wc.wc_dispatch(g, gen, b, 0)
	} else when MUTANT == "spend" {
		if gen == g.generation && !g.retired && g.attempts == 1 && g.dispatches < 2 && b.scope_ok && b.proof_ok && b.action == g.action && b.version == g.version && b.revision == g.revision && b.entry == g.entry && now < g.deadline {
			g.dispatches += 1
			return true
		}
		return false
	} else {
		return wc.wc_dispatch(g, gen, b, now)
	}
}

apply :: proc(g: ^wc.Grant, gen: u64, now: u64) -> bool {
	when MUTANT == "expiry" {
		_ = now
		return wc.wc_apply(g, gen, 0)
	} else {
		return wc.wc_apply(g, gen, now)
	}
}

reply :: proc(g: ^wc.Grant, gen: u64, now: u64) -> bool {
	when MUTANT == "expiry" {
		_ = now
		return wc.wc_reply(g, gen, 0)
	} else {
		return wc.wc_reply(g, gen, now)
	}
}

settle :: proc(g: ^wc.Grant, gen: u64, confirmed: bool) -> bool {
	when MUTANT == "confirmation" {
		if g == nil || gen == 0 || gen != g.generation || g.dispatches != 1 || g.closed { return false }
		if confirmed { g.confirmed = 1 }
		g.closed = true
		return true
	} else {
		return wc.wc_settle(g, gen, confirmed)
	}
}
