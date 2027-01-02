package main

// ITF replay runner for odin/catalog/activation.qnt. It reaches production only
// through catalog.decide, catalog.decide_activation and
// catalog.launch_admission. Pins, claims, ownership and process exit are facts
// that the storage owner supplies, so the runner supplies them here. A rollback
// step evaluates the decision and publishes nothing. Grants are checked by the
// storage owner and are covered by native tests and real executables.
//
// A mutant build is selected with -define:ACTIVATION_MUTANT=NAME. It changes one
// decision input or one publication and must diverge from the trace.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import catalog "../../../odin/catalog"

MUTANT :: #config(ACTIVATION_MUTANT, "")

STATE_VARS := [?]string{"s", "inp", "prev"}
S_FIELDS := [?]string{"rows", "marker", "writes", "status"}
PAIR_FIELDS := [?]string{"a", "b"}
ROW_FIELDS := [?]string{"present", "live", "owned", "claimed", "active", "seq", "pins"}
INP_FIELDS := [?]string{"op", "wf", "seq", "was", "want"}
IDS := [2]string{"a", "b"}

Row :: struct {
	present, live, owned, claimed, active: bool,
	seq, pins:                             i64,
}

Action :: struct {
	op:        string,
	wf:        int,
	seq:       i64,
	was, want: bool,
}

Expected :: struct {
	rows:   [2]Row,
	marker: bool,
	writes: i64,
	status: string,
}

State :: struct {
	initialized: bool,
	rows:        [2]Row,
	marker:      bool,
	writes:      i64,
	status:      string,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {
		return 0, fault(detail)
	}
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.wf = int(ranged(q.field_value(inp, "wf"), 0, 1, "workflow outside the model alphabet") or_return)
	act.seq = ranged(q.field_value(inp, "seq"), 0, 1000, "seq outside the model alphabet") or_return
	act.was = q.expect_bool(q.field_value(inp, "was")) or_return
	act.want = q.expect_bool(q.field_value(inp, "want")) or_return
	switch act.op {
	case "init", "import", "select", "finish", "claim", "hide", "toggle", "rollback", "update", "delete", "restore", "reopen":
	case:
		return act, fault("unknown op")
	}
	return
}

decode_row :: proc(v: q.Value) -> (out: Row, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, ROW_FIELDS[:]) or_return
	out.present = q.expect_bool(q.field_value(r, "present")) or_return
	out.live = q.expect_bool(q.field_value(r, "live")) or_return
	out.owned = q.expect_bool(q.field_value(r, "owned")) or_return
	out.claimed = q.expect_bool(q.field_value(r, "claimed")) or_return
	out.active = q.expect_bool(q.field_value(r, "active")) or_return
	out.seq = ranged(q.field_value(r, "seq"), 0, 1000, "seq outside the model alphabet") or_return
	out.pins = ranged(q.field_value(r, "pins"), 0, 1000, "pins outside the model alphabet") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	pair := q.expect_record(q.field_value(st, "rows")) or_return
	q.require_exact_fields(pair, PAIR_FIELDS[:]) or_return
	e.rows[0] = decode_row(q.field_value(pair, "a")) or_return
	e.rows[1] = decode_row(q.field_value(pair, "b")) or_return
	e.marker = q.expect_bool(q.field_value(st, "marker")) or_return
	e.writes = ranged(q.field_value(st, "writes"), 0, 1000, "writes outside the model alphabet") or_return
	e.status = q.expect_string(q.field_value(st, "status")) or_return
	return
}

head_of :: proc(st: ^State, wf: int) -> (catalog.Head, bool) {
	r := st.rows[wf]
	if !r.present {
		return {}, false
	}
	authority: [16]u8
	authority[0] = 1
	return catalog.Head {
		key = {authority = authority, id = IDS[wf], sequence = r.seq},
		ordinal = i64(wf) + 1,
		live = r.live,
		user_owned = r.owned,
		claimed = r.claimed,
		inactive = !r.active,
	}, true
}

store :: proc(st: ^State, wf: int, head: catalog.Head) {
	r := &st.rows[wf]
	r.present = true
	r.live = head.live
	r.owned = head.user_owned
	r.claimed = head.claimed
	r.active = !head.inactive
	r.seq = head.key.sequence
}

decision_status :: proc(e: catalog.Decision_Error) -> string {
	#partial switch e {
	case .None:
		return "ok"
	case .Reserved:
		return "reserved"
	case .Missing:
		return "missing"
	case .Conflict:
		return "conflict"
	case .Pinned:
		return "pinned"
	}
	return "other"
}

toggle :: proc(st: ^State, act: Action, publish: bool) -> string {
	head, exists := head_of(st, act.wf)
	expected := head.key
	expected.sequence = act.seq
	was := act.was
	fence := st.rows[act.wf].pins == 0
	when MUTANT == "skip_revision" {
		expected.sequence = head.key.sequence
	}
	when MUTANT == "skip_state" {
		was = !head.inactive
	}
	when MUTANT == "skip_fence" {
		fence = true
	}
	d := catalog.decide_activation(head, exists, expected, was, act.want, fence)
	switch d.error {
	case .Missing:
		return "missing"
	case .Reserved:
		return "reserved"
	case .Conflict:
		return "conflict"
	case .Pinned:
		return "pinned"
	case .None:
	}
	if !publish || !d.write {
		return "ok"
	}
	next := d.next
	when MUTANT == "bump_revision" {
		next.key.sequence += 1
	}
	store(st, act.wf, next)
	when MUTANT == "cross_write" {
		st.rows[1 - act.wf].active = act.want
	}
	st.marker = true
	st.writes += 1
	return "ok"
}

select_head :: proc(st: ^State, act: Action) -> string {
	head, exists := head_of(st, act.wf)
	when MUTANT == "ignore_active" {
		head.inactive = false
	}
	admission := catalog.launch_admission(head, exists)
	if admission == .Missing {
		return "missing"
	}
	if act.seq != head.key.sequence {
		return "conflict"
	}
	if admission == .Inactive {
		return "inactive"
	}
	st.rows[act.wf].pins += 1
	return "ok"
}

change :: proc(st: ^State, act: Action) -> string {
	head, exists := head_of(st, act.wf)
	expected := head.key
	expected.id = IDS[act.wf]
	expected.sequence = act.seq
	intent: catalog.Intent
	switch act.op {
	case "update":
		intent = .Update
	case "delete":
		intent = .Delete
	case "restore":
		intent = .Restore
	}
	facts := catalog.Facts{exists = exists, ordinal = head.ordinal, exclusive_fence = st.rows[act.wf].pins == 0, target_content_exists = true}
	d := catalog.decide(head, intent, expected, facts)
	if d.error != .None {
		return decision_status(d.error)
	}
	next := d.next
	when MUTANT == "reset_bit" {
		next.inactive = false
	}
	store(st, act.wf, next)
	return "ok"
}

apply_init :: proc(st: ^State, act: Action) -> bool {
	if act.op != "init" {
		return false
	}
	st^ = State{initialized = true, status = "init"}
	for &r in st.rows {
		r.active = true
	}
	return true
}

apply_step :: proc(st: ^State, act: Action) -> bool {
	if !st.initialized {
		return false
	}
	r := &st.rows[act.wf]
	status := "ok"
	switch act.op {
	case "import":
		head, exists := head_of(st, act.wf)
		seed := catalog.Snapshot{id = IDS[act.wf]}
		d := catalog.decide(head, .Import, seed, {exists = exists, ordinal = i64(act.wf) + 1})
		status = decision_status(d.error)
		if d.error == .None {
			store(st, act.wf, d.next)
		}
	case "select":
		status = select_head(st, act)
	case "finish":
		if r.pins > 0 {
			r.pins -= 1
		} else {
			status = "missing"
		}
	case "claim":
		if r.present {
			r.claimed = !r.claimed
		} else {
			status = "missing"
		}
	case "hide":
		if r.present {
			r.owned = !r.owned
		} else {
			status = "missing"
		}
	case "toggle":
		status = toggle(st, act, true)
	case "rollback":
		status = toggle(st, act, false)
	case "update", "delete", "restore":
		status = change(st, act)
	case "reopen":
		for &row in st.rows {
			row.pins = 0
		}
	case:
		return false
	}
	st.status = status
	return true
}

compare :: proc(st: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, st.status)
	ok = q.check_field(diffs, "marker", e.marker, st.marker) && ok
	ok = q.check_field(diffs, "writes", e.writes, st.writes) && ok
	names := [2][7]string{
		{"a.present", "a.live", "a.owned", "a.claimed", "a.active", "a.seq", "a.pins"},
		{"b.present", "b.live", "b.owned", "b.claimed", "b.active", "b.seq", "b.pins"},
	}
	for want, i in e.rows {
		got := st.rows[i]
		ok = q.check_field(diffs, names[i][0], want.present, got.present) && ok
		ok = q.check_field(diffs, names[i][1], want.live, got.live) && ok
		ok = q.check_field(diffs, names[i][2], want.owned, got.owned) && ok
		ok = q.check_field(diffs, names[i][3], want.claimed, got.claimed) && ok
		ok = q.check_field(diffs, names[i][4], want.active, got.active) && ok
		ok = q.check_field(diffs, names[i][5], want.seq, got.seq) && ok
		ok = q.check_field(diffs, names[i][6], want.pins, got.pins) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "workflow-activation",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
