package main

// Seeded defects of the commit decision, compiled into the replay runner only
// with -define:LG_MUTANT=N. They are the targeted first divergences of the
// design. Production never calls this file: commit() in main.odin calls
// lg.lg_commit unless MUTANT is non-zero.
//
//   1 ignored drift: the intent fact is not consulted
//   2 bypassed owner: the owner fact is not consulted
//   3 commit after invalidation: a spent right may commit again
//   4 reused right: a commit leaves the right live

import lg ".."

mutant_commit :: proc(g: ^lg.Gate, f: lg.Facts, kind: int) -> bool {
	facts := f
	switch kind {
	case 1: facts.intent = true
	case 2: facts.owner = true
	case 3:
		if g.phase == .Invalidated && g.borrow && g.authenticated && g.admitted && !g.claimed && f.intent && f.owner && f.unused && f.live {
			g.phase = .Committed
			g.ever_committed = true
			return true
		}
	case 4:
		ok := lg.lg_commit(g, f)
		if ok { g.rights = 1 }
		return ok
	}
	return lg.lg_commit(g, facts)
}

// 5 ignores deactivation at the same key.
mutant_catalog_commit :: proc(g: ^lg.Gate, f: lg.Facts, catalog: lg.Catalog_Facts) -> bool {
	facts := catalog
	facts.active = true
	return lg.lg_catalog_commit(g, f, facts)
}
