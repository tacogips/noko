package main

// ITF replay runner for odin/catalog/consolidate.qnt. It reaches production only
// through the public catalog.decide_consolidation. The runner keeps what the
// owner would commit and builds every decision input from its own state and the
// recorded inputs. Nothing from the expected state is copied into it. Every head,
// counter and status is compared after init and after every step.
//
// A mutant build is selected with -define:CONSOLIDATE_MUTANT=NAME. It breaks one
// comparison or one publication rule and must diverge from a directed trace.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import catalog "../../../odin/catalog"

MUTANT :: #config(CONSOLIDATE_MUTANT, "")

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"one", "two", "fresh", "history", "commits", "rkey", "rprint", "status", "pinned"}
HEAD_FIELDS := [?]string{"present", "seq", "live", "claimed", "active"}
INP_FIELDS := [?]string{"op", "granted", "count", "first", "second", "target", "expfirst", "expsecond", "activate", "rkey", "fault"}

NAMES := [4]string{"", "one", "two", "three"}

Head :: struct {
	present:       bool,
	seq:           i64,
	live, claimed: bool,
	active:        bool,
}

Action :: struct {
	op:                          string,
	granted, activate:           bool,
	count, first, second:        i64,
	target, expfirst, expsecond: i64,
	rkey, fault:                 i64,
}

State :: struct {
	initialized:            bool,
	heads:                  [3]Head,
	history, commits:       i64,
	rkey, rprint, pinned:   i64,
	status:                 string,
}

Expected :: State

fault_of :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {
		return 0, fault_of(detail)
	}
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.granted = q.expect_bool(q.field_value(inp, "granted")) or_return
	act.activate = q.expect_bool(q.field_value(inp, "activate")) or_return
	act.count = ranged(q.field_value(inp, "count"), 0, 2, "count") or_return
	act.first = ranged(q.field_value(inp, "first"), 0, 3, "first") or_return
	act.second = ranged(q.field_value(inp, "second"), 0, 2, "second") or_return
	act.target = ranged(q.field_value(inp, "target"), 0, 3, "target") or_return
	act.expfirst = ranged(q.field_value(inp, "expfirst"), 0, 1000, "expfirst") or_return
	act.expsecond = ranged(q.field_value(inp, "expsecond"), 0, 1000, "expsecond") or_return
	act.rkey = ranged(q.field_value(inp, "rkey"), 0, 2, "rkey") or_return
	act.fault = ranged(q.field_value(inp, "fault"), 0, 3, "fault") or_return
	switch act.op {
	case "init", "consolidate", "edit", "claim", "pin", "reopen":
	case:
		return act, fault_of("unknown op")
	}
	return
}

decode_head :: proc(v: q.Value) -> (h: Head, err: q.Decode_Error) {
	row := q.expect_record(v) or_return
	q.require_exact_fields(row, HEAD_FIELDS[:]) or_return
	h.present = q.expect_bool(q.field_value(row, "present")) or_return
	h.seq = ranged(q.field_value(row, "seq"), 0, 1000, "seq") or_return
	h.live = q.expect_bool(q.field_value(row, "live")) or_return
	h.claimed = q.expect_bool(q.field_value(row, "claimed")) or_return
	h.active = q.expect_bool(q.field_value(row, "active")) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.heads[0] = decode_head(q.field_value(st, "one")) or_return
	e.heads[1] = decode_head(q.field_value(st, "two")) or_return
	e.heads[2] = decode_head(q.field_value(st, "fresh")) or_return
	e.history = ranged(q.field_value(st, "history"), 0, 10000, "history") or_return
	e.commits = ranged(q.field_value(st, "commits"), 0, 10, "commits") or_return
	e.rkey = ranged(q.field_value(st, "rkey"), 0, 2, "rkey") or_return
	e.rprint = ranged(q.field_value(st, "rprint"), 0, 1 << 40, "rprint") or_return
	e.pinned = ranged(q.field_value(st, "pinned"), 0, 10000, "pinned") or_return
	e.status = q.expect_string(q.field_value(st, "status")) or_return
	return
}

fingerprint :: proc(a: Action) -> i64 {
	activate: i64 = 1 if a.activate else 0
	return (((((a.count * 10 + a.first) * 10 + a.second) * 10 + a.target) * 10 + a.expfirst) * 10 + a.expsecond) * 10 + activate
}

status_of :: proc(refusal: catalog.Consolidation_Refusal) -> string {
	#partial switch refusal {
	case .None: return "ok"
	case .Denied: return "denied"
	case .Bad_Count: return "count"
	case .Duplicate: return "duplicate"
	case .Overlap: return "overlap"
	case .Reserved: return "reserved"
	case .Missing: return "missing"
	case .Conflict: return "conflict"
	}
	return "other"
}

consolidate :: proc(st: ^State, a: Action) -> bool {
	if a.first < 1 || a.first > 2 || a.second < 1 || a.count < 1 || a.target < 1 {
		return false
	}
	authority: [16]u8
	authority[0] = 1
	which := [2]i64{a.first, a.second}
	expected := [2]i64{a.expfirst, a.expsecond}
	sources: [2]catalog.Consolidation_Source_State
	count := int(a.count)
	for i in 0 ..< count {
		h := st.heads[which[i] - 1]
		id := NAMES[which[i]]
		head := catalog.Head{key = {authority = authority, id = id, sequence = h.seq}, ordinal = which[i], live = h.live, user_owned = true, claimed = h.claimed}
		sources[i] = {expected = {authority = authority, id = id, sequence = expected[i]}, head = head, exists = h.present}
	}
	granted := a.granted
	when MUTANT == "ignore_authority" {
		granted = true
	}
	when MUTANT == "skip_last_cas" {
		sources[count - 1].expected = sources[count - 1].head.key
	}
	target := NAMES[a.target]
	when MUTANT == "allow_overlap" {
		if a.target != 3 {
			target = NAMES[3]
		}
	}
	present: i64 = 1 if st.heads[2].present else 0
	decision := catalog.decide_consolidation({
		authority = authority, granted = granted,
		replacement_id = target, replacement_exists = target == NAMES[3] && st.heads[2].present,
		ordinal = 3 + present, history = st.history, identities = 2 + present,
		sources = sources[:count],
	})
	#partial switch decision.refusal {
	case .Denied, .Bad_Count, .Duplicate, .Overlap:
		st.status = status_of(decision.refusal)
		return true
	}
	if st.rkey == a.rkey {
		st.status = "replay" if st.rprint == fingerprint(a) else "keyconflict"
		return true
	}
	if decision.refusal != .None {
		st.status = status_of(decision.refusal)
		return true
	}
	fresh := Head{present = true, seq = decision.replacement.key.sequence, live = decision.replacement.live, active = a.activate}
	when MUTANT == "force_activation" {
		fresh.active = true
	}
	if a.fault != 0 {
		when MUTANT == "partial_publication" {
			st.heads[2] = fresh
		}
		st.status = "fault"
		return true
	}
	for i in 0 ..< decision.count {
		h := &st.heads[which[i] - 1]
		h.seq = decision.retired[i].key.sequence
		h.live = decision.retired[i].live
		h.active = false
		when MUTANT == "tombstone_sources" {
			h.live = false
		}
	}
	st.heads[2] = fresh
	st.history += i64(decision.count) + 1
	st.commits += 1
	when MUTANT == "double_commit" {
		st.commits += 1
	}
	st.rkey = a.rkey
	st.rprint = fingerprint(a)
	st.status = "ok"
	return true
}

apply_init :: proc(st: ^State, a: Action) -> bool {
	if a.op != "init" {
		return false
	}
	born := Head{present = true, seq = 1, live = true, active = true}
	st^ = State{initialized = true, heads = {born, born, {}}, history = 2, status = "init"}
	return true
}

apply_step :: proc(st: ^State, a: Action) -> bool {
	if !st.initialized {
		return false
	}
	switch a.op {
	case "consolidate":
		return consolidate(st, a)
	case "edit", "claim", "pin":
		if a.first < 1 || a.first > 3 {
			return false
		}
		h := &st.heads[a.first - 1]
		if a.op == "edit" {
			h.seq += 1
			st.history += 1
			st.status = "ok"
		} else if a.op == "claim" {
			h.claimed = true
			st.status = "ok"
		} else if h.present && h.live && h.active {
			st.pinned += 1
			st.status = "ok"
		} else {
			st.status = "missing"
		}
	case "reopen":
		st.status = "ok"
	case:
		return false
	}
	return true
}

compare :: proc(st: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, st.status)
	labels := [3]string{"one", "two", "fresh"}
	for label, i in labels {
		ok = q.check_field(diffs, label, e.heads[i], st.heads[i]) && ok
	}
	ok = q.check_field(diffs, "history", e.history, st.history) && ok
	ok = q.check_field(diffs, "commits", e.commits, st.commits) && ok
	ok = q.check_field(diffs, "rkey", e.rkey, st.rkey) && ok
	ok = q.check_field(diffs, "rprint", e.rprint, st.rprint) && ok
	ok = q.check_field(diffs, "pinned", e.pinned, st.pinned) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "catalog-consolidate",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
