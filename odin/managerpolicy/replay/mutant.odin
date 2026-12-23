package main

// Targeted controls. Each removes exactly one protection from the facts given
// to production or from how the runner records a fresh publication. They exist
// only in this runner. Replaying a correct trace through one must diverge.
//
//   owner    another manager is treated as the claimant
//   content  changed intent counts as the same request
//   link     a foreign link is accepted
//   terminal the terminal head is ignored
//   reissue  a duplicate publishes again
//   order    the previous order is reused
//   history  a fresh publication overwrites the previous one
//   spend    a spent failure can be consumed again

import mp ".."

MUTANT :: #config(MANAGER_MUTANT, "")

mutate_facts :: proc(f: ^mp.Facts) {
	when MUTANT == "owner" {
		if f.claim == .Other { f.claim = .Same }
	} else when MUTANT == "content" {
		if f.hit == .Changed { f.hit = .Same }
	} else when MUTANT == "link" {
		f.node_ok = true
	} else when MUTANT == "terminal" {
		f.terminal = false
	} else when MUTANT == "reissue" {
		if f.hit == .Same { f.hit = .Absent }
	} else when MUTANT == "order" {
		if f.last_order > 0 { f.last_order -= 1 }
	} else when MUTANT == "spend" {
		if f.source == .Failed_Spent { f.source = .Failed_Open }
	}
}

fresh_slot :: proc(count: int) -> int {
	when MUTANT == "history" {
		return max(count - 1, 0)
	} else {
		return count
	}
}
