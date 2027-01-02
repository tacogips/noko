package main

// The targeted controls of the design. Each mutant changes exactly one decision
// and exists only in this replay runner, selected by -define:CS_MUTANT=NAME. With
// no mutant defined, every wrapper below calls the production procedure alone.
//
//   revision  admission ignores the checked revision
//   retire    admission ignores retirement
//   dispatch  a second dispatch is allowed
//   rearm     a second reservation is allowed after the first was spent

import cs ".."

reserve :: proc(c: ^cs.Control, gen: u64) -> bool {
	when MUTANT == "rearm" {
		if gen == c.generation && !c.retired && c.reserved < 2 {
			c.reserved += 1
			return true
		}
		return false
	} else {
		return cs.cs_reserve(c, gen)
	}
}

dispatch :: proc(c: ^cs.Control, gen: u64) -> bool {
	when MUTANT == "dispatch" {
		if gen == c.generation && !c.retired && c.reserved >= 1 && c.dispatches < 2 {
			c.dispatches += 1
			return true
		}
		return false
	} else {
		return cs.cs_dispatch(c, gen)
	}
}

admit :: proc(c: ^cs.Control, gen: u64, scope: cs.Operation, rev: u64, exact: bool) -> bool {
	when MUTANT == "revision" {
		return cs.cs_admit(c, gen, scope, c.revision, exact)
	} else when MUTANT == "retire" {
		if c.retired {
			was := c.retired
			c.retired = false
			ok := cs.cs_admit(c, gen, scope, rev, exact)
			c.retired = was
			return ok
		}
		return cs.cs_admit(c, gen, scope, rev, exact)
	} else {
		return cs.cs_admit(c, gen, scope, rev, exact)
	}
}
