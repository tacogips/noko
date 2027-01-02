package loopcli

// One publication over the granted set. Every answer derives from exactly that
// set in one confirmed interval. The gate compiles mutants of the lines with a
// trailing marker comment, so keep each marked statement on its own line.

import lv "../loopviews"

// Confirmed committed facts of one run. No prompt, path or reply text.
Facts :: struct {
	run_id, revision: u64,
	definition:       [32]u8,
	contract:         lv.Contract,
	status:           lv.Status,
	accepted:         bool,
	rows:             [lv.MAX_ROWS]lv.Closed,
	n:                int,
}

Publication :: struct {
	batch:    lv.Batch,
	grants:   [lv.MAX_RUNS]Grant,
	n:        int,
	sessions: [lv.MAX_RUNS]lv.Session,
}

pub_begin :: proc(p: ^Publication, grants: []Grant) -> bool {
	p^ = {}
	if len(grants) > lv.MAX_RUNS { return false }
	ids, revisions: [lv.MAX_RUNS]u64
	for grant, i in grants {
		ids[i], revisions[i] = grant.id, grant.revision
		p.grants[i] = grant
	}
	if !lv.batch_init(&p.batch, ids[:len(grants)], revisions[:len(grants)]) { return false }
	p.n = len(grants)
	return lv.batch_open(&p.batch)
}

@(private)
same_identity :: proc "contextless" (grant: Grant, facts: ^Facts) -> bool {
	return facts.run_id == grant.id && facts.definition == grant.definition &&
		facts.contract.definition == grant.definition
}

// Demand one granted run exactly once and confirm its loaded facts.
pub_admit :: proc(p: ^Publication, id: u64, facts: ^Facts) -> bool {
	slot, load, ok := lv.batch_demand(&p.batch, id)
	if !ok || !load {
		lv.batch_poison(&p.batch)
		return false
	}
	identical := same_identity(p.grants[slot], facts) // identity
	if !identical || facts.n < 0 || facts.n > lv.MAX_ROWS {
		lv.batch_poison(&p.batch)
		return false
	}
	if !lv.batch_confirm(&p.batch, slot, facts.revision) { return false }
	if !lv.project(&p.sessions[slot], facts.run_id, facts.revision, facts.contract, facts.status, facts.accepted, facts.rows[:facts.n]) {
		lv.batch_poison(&p.batch)
		return false
	}
	return true
}

// Every granted run must be opened, demanded and confirmed before the fence.
pub_fence :: proc(p: ^Publication, held: bool) -> bool {
	full := u16(1) << uint(p.n) - 1
	complete := p.batch.opened && p.batch.demanded == full && p.batch.confirmed == full // complete
	if !complete {
		lv.batch_poison(&p.batch)
		return false
	}
	return lv.batch_fence(&p.batch, held)
}

pub_settle :: proc(p: ^Publication, closed: bool) -> bool {
	return lv.batch_settle(&p.batch, closed) // close
}

pub_publish :: proc(p: ^Publication) -> bool {
	return lv.batch_publish(&p.batch)
}

// Confirmed sessions in ascending numeric run ID order. Creation time is not
// recorded locally, so all runs tie and the ID is the whole order.
pub_ordered :: proc(p: ^Publication, out: ^[lv.MAX_RUNS]^lv.Session) -> int {
	for i in 0 ..< p.n {
		item := &p.sessions[i]
		j := i
		for j > 0 && out[j - 1].id > item.id {
			out[j] = out[j - 1]
			j -= 1
		}
		out[j] = item
	}
	return p.n
}

Page :: struct {
	sessions:        [lv.MAX_RUNS]^lv.Session,
	selected:        [lv.MAX_RUNS]int, // indices into sessions
	n:               int,
	count, gates:    int,
}

// Filter before the limit. Totals cover exactly the selected page.
pub_page :: proc(p: ^Publication, filter: lv.Filter, out: ^Page) -> bool {
	out^ = {}
	total := pub_ordered(p, &out.sessions)
	sessions := out.sessions[:total]
	n, ok := lv.page(sessions, filter, &out.selected) // page
	if !ok { return false }
	out.n = n
	count, gates, counted := lv.totals(sessions, out.selected[:n]) // totals
	if !counted { return false }
	out.count, out.gates = count, gates
	return true
}

// review and accept are the pinned contract steps of those two roles.
gate_select :: proc(s: ^lv.Session, selector: Selector, out: ^[lv.MAX_GATES]lv.Gate_Row) -> (n: int) {
	for gate in s.gates[:s.n_gates] {
		switch selector {
		case .All:
		case .Review:
			if gate.step != s.contract.steps[1] { continue }
		case .Accept:
			if gate.step != s.contract.steps[3] { continue }
		}
		out[n] = gate
		n += 1
	}
	return
}

// Any selected rejection is 3, even after repair. A missing selected role is 1.
gate_exit :: proc "contextless" (gates: []lv.Gate_Row, selector: Selector) -> int {
	for gate in gates {
		if gate.decision == .Rejected { return 3 }
	}
	review, accept: bool
	for gate in gates {
		#partial switch gate.decision {
		case .Passed: review = true // pass
		case .Accepted: accept = true
		}
	}
	if (selector != .Accept && !review) || (selector != .Review && !accept) { return 1 }
	return 0
}
