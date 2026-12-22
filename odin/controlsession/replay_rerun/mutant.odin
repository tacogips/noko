package main

// The targeted controls of the design. Each mutant changes exactly one decision
// and exists only in this replay runner, selected by -define:RR_MUTANT=NAME.
// With no mutant defined, every wrapper below calls the production procedure
// alone.
//
//   parent, child, rev, step, grant   the admission ignores that one binding
//                                     of the requested and observed tuple
//   twice                             a second admission is allowed
//   uncertain                         a reply follows an uncertain settlement

import cs ".."

admit :: proc(c: ^cs.Control, gen: u64, requested, auth, observed: cs.Rerun_Tuple, facts: cs.Rerun_Facts) -> bool {
	r, o := requested, observed
	when MUTANT == "parent" {
		r.parent, o.parent = auth.parent, auth.parent
	} else when MUTANT == "child" {
		r.child, o.child = auth.child, auth.child
	} else when MUTANT == "rev" {
		r.revision, o.revision = auth.revision, auth.revision
	} else when MUTANT == "step" {
		r.step, o.step = auth.step, auth.step
	} else when MUTANT == "grant" {
		r.grant, o.grant = auth.grant, auth.grant
	} else when MUTANT == "twice" {
		if c.admissions == 1 { c.admissions = 0 }
	}
	return cs.cs_rerun_admit(c, gen, r, auth, o, facts)
}

reply :: proc(c: ^cs.Control, gen: u64) -> bool {
	when MUTANT == "uncertain" {
		if c.closed && c.admissions == 1 && c.settlements == 0 { c.settlements = 1 }
	}
	return cs.cs_reply(c, gen)
}
