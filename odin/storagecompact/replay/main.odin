package main

// ITF replay runner for odin/storagecompact/model.qnt. Each row decodes its
// operation and inputs from `inp` and the expected observables from `s`. The
// steps call the public production decisions used at the effect site. Expected
// values are only compared. Mutant builds use -define:SC_MUTANT=NAME with NAME
// apply, lock, drift or overlap, and must diverge.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sc ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"phase", "refusal", "apply", "live", "measured", "issued", "completed", "kept", "reclaim"}
INP_FIELDS := [?]string{"op", "apply", "live", "seen", "bytes", "pages", "free", "page", "unchanged", "lock", "same", "why"}
SEEN_FIELDS := [?]string{"ino", "octets"}
MUTANT :: #config(SC_MUTANT, "")
MAX_SEEN :: 4
PATHS := [MAX_SEEN]string{"/s/a", "/s/b", "/s/c", "/s/d"}

Op :: enum u8 {
	Start,
	New,
	Discover,
	Measure,
	Seal,
	Issue,
	Complete,
	Fail,
}

Action :: struct {
	op:                                    Op,
	apply, live, unchanged, same:          bool,
	ino:                                   [MAX_SEEN]u64,
	length:                                [MAX_SEEN]u64,
	seen:                                  int,
	bytes, pages, free, page:              i64,
	lock:                                  sc.Lock,
	why:                                   sc.Refusal,
}

Observed :: struct {
	phase, refusal:                   string,
	apply, live:                      bool,
	measured, issued, completed, kept: int,
	reclaim:                          u64,
}

State :: struct {
	run:     sc.Run,
	kept:    int,
	reclaim: u64,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

integer :: proc(v: q.Value) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	return i64(x), nil
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "start": return .Start, true
	case "new": return .New, true
	case "discover": return .Discover, true
	case "measure": return .Measure, true
	case "seal": return .Seal, true
	case "issue": return .Issue, true
	case "complete": return .Complete, true
	case "fail": return .Fail, true
	}
	return .Start, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op_name := q.expect_string(q.field_value(inp, "op")) or_return
	known: bool
	r.op, known = decode_op(op_name)
	if !known {return r, fault("unknown op")}
	r.apply = q.expect_bool(q.field_value(inp, "apply")) or_return
	r.live = q.expect_bool(q.field_value(inp, "live")) or_return
	r.unchanged = q.expect_bool(q.field_value(inp, "unchanged")) or_return
	r.same = q.expect_bool(q.field_value(inp, "same")) or_return
	r.bytes = integer(q.field_value(inp, "bytes")) or_return
	r.pages = integer(q.field_value(inp, "pages")) or_return
	r.free = integer(q.field_value(inp, "free")) or_return
	r.page = integer(q.field_value(inp, "page")) or_return
	lock := q.expect_string(q.field_value(inp, "lock")) or_return
	switch lock {
	case "Unheld": r.lock = .Unheld
	case "Exclusive": r.lock = .Exclusive
	case "Busy": r.lock = .Busy
	case: return r, fault("unknown lock")
	}
	why := q.expect_string(q.field_value(inp, "why")) or_return
	switch why {
	case "None": r.why = .None
	case "Busy": r.why = .Busy
	case "Sqlite": r.why = .Sqlite
	case "Changed": r.why = .Changed
	case: return r, fault("unknown refusal")
	}
	seen := q.expect_list(q.field_value(inp, "seen")) or_return
	if len(seen) > MAX_SEEN {return r, fault("too many observations")}
	r.seen = len(seen)
	for value, i in seen {
		record := q.expect_record(value) or_return
		q.require_exact_fields(record, SEEN_FIELDS[:]) or_return
		r.ino[i] = u64(integer(q.field_value(record, "ino")) or_return)
		r.length[i] = u64(integer(q.field_value(record, "octets")) or_return)
	}
	return r, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Observed, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	s := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(s, S_FIELDS[:]) or_return
	r.phase = q.expect_string(q.field_value(s, "phase")) or_return
	r.refusal = q.expect_string(q.field_value(s, "refusal")) or_return
	r.apply = q.expect_bool(q.field_value(s, "apply")) or_return
	r.live = q.expect_bool(q.field_value(s, "live")) or_return
	r.measured = int(integer(q.field_value(s, "measured")) or_return)
	r.issued = int(integer(q.field_value(s, "issued")) or_return)
	r.completed = int(integer(q.field_value(s, "completed")) or_return)
	r.kept = int(integer(q.field_value(s, "kept")) or_return)
	r.reclaim = u64(integer(q.field_value(s, "reclaim")) or_return)
	return r, nil
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Start {return false}
	s^ = {}
	return true
}

discover :: proc(s: ^State, a: Action) {
	found: [MAX_SEEN]sc.Candidate
	scratch: [MAX_SEEN]int
	for i in 0 ..< a.seen {
		found[i] = {PATHS[i], {ino = a.ino[i], size = a.length[i]}, i}
	}
	kept, why := sc.select(found[:a.seen], scratch[:])
	when MUTANT == "overlap" {
		kept, why = a.seen, .None
	}
	if why != .None {
		sc.run_fail(&s.run, why)
		return
	}
	s.kept = kept
}

issue :: proc(s: ^State, a: Action) {
	unchanged, lock := a.unchanged, a.lock
	when MUTANT == "apply" {
		if !s.run.apply {
			s.run.apply = true
			if s.run.phase == .Done {s.run.phase = .Ready}
		}
	}
	when MUTANT == "lock" {
		lock = .Exclusive
	}
	when MUTANT == "drift" {
		unchanged = true
	}
	sc.run_issue(&s.run, unchanged, lock)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Start:
		return false
	case .New:
		s^ = {}
		s.run = sc.run_new(a.apply, a.live)
	case .Discover:
		discover(s, a)
	case .Measure:
		e, why := sc.run_measure(&s.run, sc.Raw{u64(a.bytes), a.pages, a.free, a.page})
		if why == .None {s.reclaim = e.reclaimable_bytes}
	case .Seal:
		sc.run_seal(&s.run)
	case .Issue:
		issue(s, a)
	case .Complete:
		sc.run_complete(&s.run, a.same)
	case .Fail:
		sc.run_fail(&s.run, a.why)
	}
	return true
}

compare :: proc(s: ^State, e: Observed, diffs: ^[dynamic]q.Field_Diff) -> bool {
	phase := fmt.tprintf("%v", s.run.phase)
	refusal := fmt.tprintf("%v", s.run.refusal)
	ok := q.check_field(diffs, "phase", e.phase, phase)
	ok = q.check_field(diffs, "refusal", e.refusal, refusal) && ok
	ok = q.check_field(diffs, "apply", e.apply, s.run.apply) && ok
	ok = q.check_field(diffs, "live", e.live, s.run.allow_live) && ok
	ok = q.check_field(diffs, "measured", e.measured, s.run.measured) && ok
	ok = q.check_field(diffs, "issued", e.issued, s.run.issued) && ok
	ok = q.check_field(diffs, "completed", e.completed, s.run.completed) && ok
	ok = q.check_field(diffs, "kept", e.kept, s.kept) && ok
	ok = q.check_field(diffs, "reclaim", e.reclaim, s.reclaim) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return fmt.tprintf("%v", a.op)
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Observed, Action){
		name            = "storagecompact",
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
