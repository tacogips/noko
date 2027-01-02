package main

// ITF replay of odin/loopcli/loop_cli.qnt through the public publication
// decisions. Each step is applied from its recorded inputs alone. Expected
// fields are decoded separately, compared and never written into the state.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import lc "../../../odin/loopcli"
import lv "../../../odin/loopviews"

STATE_VARS := [?]string {
	"op", "ok", "inSlot", "inKind", "inId", "inDef", "inRev", "inFlag", "begun", "n", "limit", "filt", "sel",
	"confirmed", "refused", "fenced", "settled", "published", "publications", "k0", "k1", "k2", "selected",
	"sessions", "gates", "checkExit",
}

IDS := [3]u64{30, 10, 20}

Op :: enum u8 {Init, Begin, Admit, Fence, Settle, Publish}

Action :: struct {
	op:                            Op,
	slot, kind:                    int,
	id_ok, def_ok, rev_ok, flag:   bool,
	n, limit, filt, sel:           int,
}

Observed :: struct {
	ok, refused, fenced, settled, published:        bool,
	confirmed, publications, selected, sessions:    int,
	gates, check_exit:                              int,
}

State :: struct {
	publication: ^lc.Publication,
	facts:       ^lc.Facts,
	observed:    Observed,
	limit, filt: int,
	sel:         int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(row: q.Record, name: string, lo, hi: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(row, name), int) or_return
	if x < lo || x > hi { return 0, fault("integer outside the model alphabet") }
	return x, nil
}

flag :: proc(row: q.Record, name: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(row, name))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "op")) or_return
	switch name {
	case "init": r.op = .Init
	case "begin": r.op = .Begin
	case "admit": r.op = .Admit
	case "fence": r.op = .Fence
	case "settle": r.op = .Settle
	case "publish": r.op = .Publish
	case: return r, fault("unknown op")
	}
	r.slot = ranged(row, "inSlot", 0, 2) or_return
	r.kind = ranged(row, "inKind", 0, 3) or_return
	r.id_ok = flag(row, "inId") or_return
	r.def_ok = flag(row, "inDef") or_return
	r.rev_ok = flag(row, "inRev") or_return
	r.flag = flag(row, "inFlag") or_return
	// Request fields are inputs of begin only.
	if r.op == .Begin {
		r.n = ranged(row, "n", 1, 3) or_return
		r.limit = ranged(row, "limit", 1, 3) or_return
		r.filt = ranged(row, "filt", 0, 2) or_return
		r.sel = ranged(row, "sel", 0, 2) or_return
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Observed, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.ok = flag(row, "ok") or_return
	r.refused = flag(row, "refused") or_return
	r.fenced = flag(row, "fenced") or_return
	r.settled = flag(row, "settled") or_return
	r.published = flag(row, "published") or_return
	r.confirmed = ranged(row, "confirmed", 0, 7) or_return
	r.publications = ranged(row, "publications", 0, 1) or_return
	r.selected = ranged(row, "selected", 0, 7) or_return
	r.sessions = ranged(row, "sessions", 0, 3) or_return
	r.gates = ranged(row, "gates", 0, 9) or_return
	r.check_exit = ranged(row, "checkExit", 0, 3) or_return
	return
}

definition_of :: proc() -> (d: [32]u8) {
	d[0] = 7
	return
}

// One verified closure list per model kind. Contract steps are 1, 2, 3 and 4.
fill_facts :: proc(out: ^lc.Facts, kind: int, id, revision: u64) {
	out^ = {}
	definition := definition_of()
	out.run_id, out.revision, out.definition = id, revision, definition
	out.contract = {definition = definition, steps = {1, 2, 3, 4}}
	add :: proc(out: ^lc.Facts, role: lv.Role, verdict: lv.Verdict) {
		step := u32(role) + 1
		out.rows[out.n] = {role, step, u32(out.n + 1), .Success, verdict}
		out.n += 1
	}
	add(out, .Verify, .Passed)
	switch kind {
	case 0:
		add(out, .Review, .Passed)
		add(out, .Accept, .Accepted)
		out.status, out.accepted = .Succeeded, true
	case 1:
		add(out, .Review, .Rejected)
		add(out, .Repair, .Repaired)
		add(out, .Verify, .Passed)
		add(out, .Review, .Passed)
		add(out, .Accept, .Accepted)
		out.status, out.accepted = .Succeeded, true
	case 2:
		add(out, .Review, .Passed)
		out.status = .Incomplete
	case 3:
		add(out, .Review, .Rejected)
		add(out, .Repair, .Repaired)
		add(out, .Verify, .Passed)
		add(out, .Review, .Rejected)
		out.status = .Failed
	}
}

observe :: proc(s: ^State) {
	b := &s.publication.batch
	s.observed.confirmed = int(b.confirmed)
	s.observed.refused = b.poisoned
	s.observed.fenced = b.fenced
	s.observed.settled = b.settled
	s.observed.published = b.published
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	if s.publication == nil {
		s.publication = new(lc.Publication)
		s.facts = new(lc.Facts)
	}
	s.publication^ = {}
	s.observed = {ok = true}
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	p := s.publication
	switch action.op {
	case .Init:
		return false
	case .Begin:
		grants: [3]lc.Grant
		for i in 0 ..< action.n { grants[i] = {IDS[i], 1, definition_of()} }
		s.limit, s.filt, s.sel = action.limit, action.filt, action.sel
		s.observed.ok = lc.pub_begin(p, grants[:action.n])
	case .Admit:
		id := IDS[action.slot]
		fill_facts(s.facts, action.kind, id, 1)
		if !action.id_ok { s.facts.run_id += 1 }
		if !action.def_ok { s.facts.definition[1] = 1 }
		if !action.rev_ok { s.facts.revision += 1 }
		// A slot beyond the grants is an ID outside the batch.
		s.observed.ok = lc.pub_admit(p, id, s.facts)
	case .Fence:
		s.observed.ok = lc.pub_fence(p, action.flag)
	case .Settle:
		s.observed.ok = lc.pub_settle(p, action.flag)
	case .Publish:
		s.observed.ok = lc.pub_publish(p)
		if s.observed.ok { answer(s) }
	}
	observe(s)
	return true
}

answer :: proc(s: ^State) {
	p := s.publication
	filter := lv.Filter{limit = s.limit}
	if s.filt == 1 { filter.decision = lv.Decision.Rejected }
	if s.filt == 2 { filter.decision = lv.Decision.Accepted }
	page: lc.Page
	s.observed.publications += 1
	if !lc.pub_page(p, filter, &page) {
		s.observed.ok = false
		return
	}
	mask := 0
	for index in page.selected[:page.n] {
		for id, slot in IDS {
			if page.sessions[index].id == id { mask |= 1 << uint(slot) }
		}
	}
	s.observed.selected, s.observed.sessions, s.observed.gates = mask, page.count, page.gates
	selector := lc.Selector(s.sel)
	gates: [lv.MAX_GATES]lv.Gate_Row
	n := lc.gate_select(&p.sessions[0], selector, &gates)
	s.observed.check_exit = lc.gate_exit(gates[:n], selector)
}

compare :: proc(s: ^State, expected: Observed, diffs: ^[dynamic]q.Field_Diff) -> bool {
	a := s.observed
	ok := q.check_field(diffs, "ok", expected.ok, a.ok)
	ok = q.check_field(diffs, "confirmed", expected.confirmed, a.confirmed) && ok
	ok = q.check_field(diffs, "refused", expected.refused, a.refused) && ok
	ok = q.check_field(diffs, "fenced", expected.fenced, a.fenced) && ok
	ok = q.check_field(diffs, "settled", expected.settled, a.settled) && ok
	ok = q.check_field(diffs, "published", expected.published, a.published) && ok
	ok = q.check_field(diffs, "publications", expected.publications, a.publications) && ok
	ok = q.check_field(diffs, "selected", expected.selected, a.selected) && ok
	ok = q.check_field(diffs, "sessions", expected.sessions, a.sessions) && ok
	ok = q.check_field(diffs, "gates", expected.gates, a.gates) && ok
	ok = q.check_field(diffs, "checkExit", expected.check_exit, a.check_exit) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init: return "init"
	case .Begin: return "begin"
	case .Admit: return "admit"
	case .Fence: return "fence"
	case .Settle: return "settle"
	case .Publish: return "publish"
	}
	return "?"
}

cleanup :: proc(s: ^State) {
	free(s.publication)
	free(s.facts)
	s.publication, s.facts = nil, nil
}

main :: proc() {
	driver := q.Driver(State, Observed, Action){
		name            = "loopcli",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
