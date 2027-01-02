package main

// ITF replay runner for odin/sessionreport/session_reports.qnt.
//
// Trace text is untrusted. Every step drives the production sessionreport
// decisions from the decoded inputs alone. Expected state is read only in
// compare. This package imports neither runstate, runstore nor runhost.
//
// A build with -define:REPORT_MUTANT=NAME applies one targeted fault. Known
// names are inclusive, wrap, missingfresh, dropnull, reversefilter, reorder,
// premature, parkedrunning and uncertaincompleted.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sr ".."

MUTANT :: #config(REPORT_MUTANT, "")

MAX_ROWS :: 16

STATE_VARS := [?]string{"inp", "parsed", "admitted", "rows", "sessionCode", "executionCode", "staleRow", "logs", "staged", "confirmed", "failedLatch", "published", "owned", "writes"}
INP_FIELDS := [?]string{"op", "id", "flag", "other", "cause", "disposition", "outcome", "bound", "age", "value"}

Op :: enum u8 {Init, Parse, Admit, Observe, Session, Execution, Log, Age, Stage, Recheck, Publish, Early, Release}

Action :: struct {
	op:                                                  Op,
	id, cause, disposition, outcome, bound, age, value:  i64,
	flag, other:                                         bool,
}

Seq :: struct {
	n:     int,
	items: [MAX_ROWS]i64,
}

Expected :: struct {
	parsed, admitted, stale_row, staged, confirmed, failed, owned: bool,
	rows, logs:                                                    Seq,
	session_code, execution_code, published, writes:               i64,
}

State :: struct {
	using view: Expected,
	ids:        [MAX_ROWS]u64,
	n:          int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil {return false, q.in_field(e, name)}
	return b, nil
}

get_int :: proc(r: q.Record, name: string) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {return 0, q.in_field(e, name)}
	return n, nil
}

get_seq :: proc(r: q.Record, name: string) -> (s: Seq, err: q.Decode_Error) {
	list, e := q.expect_list(q.field_value(r, name))
	if e != nil {return {}, q.in_field(e, name)}
	if len(list) > MAX_ROWS {return {}, fault("list too long")}
	for v in list {
		n, ne := q.expect_int(v, i64)
		if ne != nil {return {}, q.in_field(ne, name)}
		s.items[s.n] = n
		s.n += 1
	}
	return s, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp, ie := q.expect_record(q.field_value(row, "inp"))
	if ie != nil {return act, q.in_field(ie, "inp")}
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op, oe := q.expect_string(q.field_value(inp, "op"))
	if oe != nil {return act, q.in_field(oe, "op")}
	switch op {
	case "init": act.op = .Init
	case "parse": act.op = .Parse
	case "admit": act.op = .Admit
	case "observe": act.op = .Observe
	case "session": act.op = .Session
	case "execution": act.op = .Execution
	case "log": act.op = .Log
	case "age": act.op = .Age
	case "stage": act.op = .Stage
	case "recheck": act.op = .Recheck
	case "publish": act.op = .Publish
	case "early": act.op = .Early
	case "release": act.op = .Release
	case: return act, fault("unknown operation")
	}
	act.id = get_int(inp, "id") or_return
	act.cause = get_int(inp, "cause") or_return
	act.disposition = get_int(inp, "disposition") or_return
	act.outcome = get_int(inp, "outcome") or_return
	act.bound = get_int(inp, "bound") or_return
	act.age = get_int(inp, "age") or_return
	act.value = get_int(inp, "value") or_return
	act.flag = get_bool(inp, "flag") or_return
	act.other = get_bool(inp, "other") or_return
	if act.id < 0 || act.cause < 0 || act.cause > 10 || act.disposition < 0 || act.disposition > 3 ||
	   act.outcome < 0 || act.outcome > 7 || act.bound < 0 || act.age < 0 || act.value < 0 {
		return act, fault("input out of range")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.parsed = get_bool(row, "parsed") or_return
	e.admitted = get_bool(row, "admitted") or_return
	e.stale_row = get_bool(row, "staleRow") or_return
	e.staged = get_bool(row, "staged") or_return
	e.confirmed = get_bool(row, "confirmed") or_return
	e.failed = get_bool(row, "failedLatch") or_return
	e.owned = get_bool(row, "owned") or_return
	e.rows = get_seq(row, "rows") or_return
	e.logs = get_seq(row, "logs") or_return
	e.session_code = get_int(row, "sessionCode") or_return
	e.execution_code = get_int(row, "executionCode") or_return
	e.published = get_int(row, "published") or_return
	e.writes = get_int(row, "writes") or_return
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {return false}
	s^ = State{}
	s.execution_code = -1
	return true
}

sync_rows :: proc(s: ^State) {
	s.rows = {}
	for i in 0 ..< s.n {
		s.rows.items[i] = i64(s.ids[i])
		s.rows.n += 1
	}
}

try_publish :: proc(s: ^State) {
	confirmed := s.confirmed
	when MUTANT == "premature" {
		confirmed = s.staged
	}
	if sr.publication(s.parsed, s.admitted, !s.failed, s.staged, confirmed, int(s.published)) {
		s.published += 1
	}
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Parse:
		s.parsed = a.flag
		s.failed = !a.flag
	case .Admit:
		s.admitted = a.flag
		s.failed = !a.flag
		s.owned = a.flag
	case .Observe:
		equal := a.other
		when MUTANT == "reversefilter" {
			equal = !equal
		}
		if sr.matches(a.flag, equal) {
			// A repeated id is refused by production and changes nothing.
			if sr.sorted_insert(s.ids[:], &s.n, u64(a.id)) {
				when MUTANT == "reorder" {
					if s.n > 1 {
						s.ids[0], s.ids[s.n - 1] = s.ids[s.n - 1], s.ids[0]
					}
				}
				sync_rows(s)
			}
		}
	case .Session:
		parked := a.other
		status := sr.session_status(sr.Cause(a.cause), a.flag, parked)
		when MUTANT == "parkedrunning" {
			if status == .Suspended {status = .Running}
		}
		s.session_code = i64(status)
	case .Execution:
		status, ok := sr.execution_status(sr.Disposition(a.disposition), sr.Outcome(a.outcome), sr.Cause(a.cause))
		when MUTANT == "uncertaincompleted" {
			if ok && sr.Disposition(a.disposition) == .Closed_Uncertain {status = .Completed}
		}
		code := i64(-1)
		if ok {
			switch status {
			case .Running: code = 0
			case .Completed: code = 1
			case .Failed: code = 2
			case .Cancelled: code = 3
			}
		}
		s.execution_code = code
		s.failed = !ok
	case .Log:
		include := sr.log_included(a.flag)
		when MUTANT == "dropnull" {
			include = include && a.value != 0
		}
		if include {
			if s.logs.n >= MAX_ROWS {return false}
			s.logs.items[s.logs.n] = a.value
			s.logs.n += 1
		}
	case .Age:
		has_age := a.other
		age := u64(a.age)
		result := sr.stale(a.flag, u64(a.bound), has_age, age)
		when MUTANT == "inclusive" {
			result = a.flag && (!has_age || age >= sr.limit_ms(u64(a.bound)))
		}
		when MUTANT == "wrap" {
			result = a.flag && (!has_age || age > u64(a.bound) * 1000)
		}
		when MUTANT == "missingfresh" {
			result = result && has_age
		}
		s.stale_row = result
	case .Stage:
		s.staged = a.flag
		s.failed = !a.flag
	case .Recheck:
		s.confirmed = a.flag
		s.failed = !a.flag
	case .Publish, .Early:
		try_publish(s)
	case .Release:
		if !s.owned {return false}
		s.owned = false
		s.n = 0
		s.rows, s.logs = {}, {}
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "parsed", e.parsed, s.parsed)
	ok = q.check_field(diffs, "admitted", e.admitted, s.admitted) && ok
	ok = q.check_field(diffs, "rows", e.rows, s.rows) && ok
	ok = q.check_field(diffs, "sessionCode", e.session_code, s.session_code) && ok
	ok = q.check_field(diffs, "executionCode", e.execution_code, s.execution_code) && ok
	ok = q.check_field(diffs, "staleRow", e.stale_row, s.stale_row) && ok
	ok = q.check_field(diffs, "logs", e.logs, s.logs) && ok
	ok = q.check_field(diffs, "staged", e.staged, s.staged) && ok
	ok = q.check_field(diffs, "confirmed", e.confirmed, s.confirmed) && ok
	ok = q.check_field(diffs, "failedLatch", e.failed, s.failed) && ok
	ok = q.check_field(diffs, "published", e.published, s.published) && ok
	ok = q.check_field(diffs, "owned", e.owned, s.owned) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init: return "init"
	case .Parse: return "parse"
	case .Admit: return "admit"
	case .Observe: return "observe"
	case .Session: return "session"
	case .Execution: return "execution"
	case .Log: return "log"
	case .Age: return "age"
	case .Stage: return "stage"
	case .Recheck: return "recheck"
	case .Publish: return "publish"
	case .Early: return "early"
	case .Release: return "release"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "sessionreports",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
