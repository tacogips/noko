package main

// ITF replay runner for odin/sessionreport/log_events.qnt.
//
// Trace text is untrusted. Every step drives the production sessionreport fold
// and decisions from the decoded inputs alone. Expected state is read only in
// compare. This package imports neither runstate, runstore nor runhost.
//
// A build with -define:EVENTS_MUTANT=anyattempt ignores attempt identity.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sr ".."

MUTANT :: #config(EVENTS_MUTANT, "")

STATE_VARS := [?]string{"inp", "live", "pending", "first", "second", "failed", "confirmed", "published", "logs", "owned"}
INP_FIELDS := [?]string{"op", "attempt", "cls", "count", "previous", "last", "flag"}

Op :: enum u8 {Init, Bind, Admit, Commit, Join, Confirm, Publish, Release}

Action :: struct {
	op:                                  Op,
	attempt, cls, count, previous, last: i64,
	flag:                                bool,
}

// The model state. Unused slots of every list stay zero.
State :: struct {
	live:                    i64,
	pending:                 sr.Recent,
	stored:                  [2]sr.Recent,
	failed, confirmed, owned: bool,
	published:               i64,
	logs:                    [2]sr.Recent,
	logs_n:                  int,
}

Expected :: State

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

decode_classes :: proc(value: q.Value, name: string) -> (r: sr.Recent, err: q.Decode_Error) {
	list, e := q.expect_list(value)
	if e != nil {return {}, q.in_field(e, name)}
	if len(list) > sr.RECENT_EVENT_LIMIT {return {}, fault("list too long")}
	for v in list {
		n, ne := q.expect_int(v, i64)
		if ne != nil {return {}, q.in_field(ne, name)}
		if n < i64(sr.Event_Class.Output) || n > i64(max(sr.Event_Class)) {return {}, fault("class out of range")}
		r.items[r.n] = sr.Event_Class(n)
		r.n += 1
	}
	return r, nil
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
	case "bind": act.op = .Bind
	case "admit": act.op = .Admit
	case "commit": act.op = .Commit
	case "join": act.op = .Join
	case "confirm": act.op = .Confirm
	case "publish": act.op = .Publish
	case "release": act.op = .Release
	case: return act, fault("unknown operation")
	}
	act.attempt = get_int(inp, "attempt") or_return
	act.cls = get_int(inp, "cls") or_return
	act.count = get_int(inp, "count") or_return
	act.previous = get_int(inp, "previous") or_return
	act.last = get_int(inp, "last") or_return
	act.flag = get_bool(inp, "flag") or_return
	if act.attempt < 0 || act.attempt > 2 || act.cls < 0 || act.cls > i64(max(sr.Event_Class)) ||
	   act.count < 0 || act.count > 64 || act.previous < 0 || act.last < 0 {
		return act, fault("input out of range")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.live = get_int(row, "live") or_return
	e.pending = decode_classes(q.field_value(row, "pending"), "pending") or_return
	e.stored[0] = decode_classes(q.field_value(row, "first"), "first") or_return
	e.stored[1] = decode_classes(q.field_value(row, "second"), "second") or_return
	e.failed = get_bool(row, "failed") or_return
	e.confirmed = get_bool(row, "confirmed") or_return
	e.owned = get_bool(row, "owned") or_return
	e.published = get_int(row, "published") or_return
	rows, re := q.expect_list(q.field_value(row, "logs"))
	if re != nil {return e, q.in_field(re, "logs")}
	if len(rows) > len(e.logs) {return e, fault("too many logs")}
	for v in rows {
		e.logs[e.logs_n] = decode_classes(v, "logs") or_return
		e.logs_n += 1
	}
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {return false}
	s^ = State{owned = true}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Bind:
		s.live = a.attempt
		s.pending = {}
	case .Admit:
		for _ in 0 ..< a.count {sr.recent_push(&s.pending, sr.Event_Class(a.cls))}
	case .Commit:
		if a.attempt < 1 {return false}
		same := a.attempt == s.live
		when MUTANT == "anyattempt" {
			same = true
		}
		if sr.batch_owned(true, same, s.pending.n) {
			sr.recent_fold(&s.stored[a.attempt - 1], s.pending)
			s.pending = {}
		}
	case .Join:
		s.failed = !sr.batch_follows(u64(a.previous), u64(a.last), int(a.count))
	case .Confirm:
		s.confirmed = a.flag
		s.failed = !a.flag
	case .Publish:
		if sr.publication(true, true, !s.failed, true, s.confirmed, int(s.published)) {
			s.published += 1
			s.logs, s.logs_n = {}, 0
			for stored in s.stored {
				if !sr.log_included(stored.n > 0) {continue}
				s.logs[s.logs_n] = stored
				s.logs_n += 1
			}
		}
	case .Release:
		if !s.owned {return false}
		s.owned = false
		s.live = 0
		s.pending, s.stored, s.logs, s.logs_n = {}, {}, {}, 0
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "live", e.live, s.live)
	ok = q.check_field(diffs, "pending", e.pending, s.pending) && ok
	ok = q.check_field(diffs, "first", e.stored[0], s.stored[0]) && ok
	ok = q.check_field(diffs, "second", e.stored[1], s.stored[1]) && ok
	ok = q.check_field(diffs, "failed", e.failed, s.failed) && ok
	ok = q.check_field(diffs, "confirmed", e.confirmed, s.confirmed) && ok
	ok = q.check_field(diffs, "published", e.published, s.published) && ok
	ok = q.check_field(diffs, "logs", e.logs, s.logs) && ok
	ok = q.check_field(diffs, "logs_n", e.logs_n, s.logs_n) && ok
	ok = q.check_field(diffs, "owned", e.owned, s.owned) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init: return "init"
	case .Bind: return "bind"
	case .Admit: return "admit"
	case .Commit: return "commit"
	case .Join: return "join"
	case .Confirm: return "confirm"
	case .Publish: return "publish"
	case .Release: return "release"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "logevents",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
