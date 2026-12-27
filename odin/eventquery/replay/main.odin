package main

// ITF replay runner for odin/eventquery/graphql_events.qnt.
//
// Trace text is untrusted. Names are matched against a static table, integers
// are range checked and nothing from a trace is printed as text. Every step
// drives the production eventquery decisions from the decoded inputs alone.
// Expected state is read only in compare.
//
// A build with -define:EVENTS_MUTANT=NAME applies one targeted fault to the
// arguments the replay hands to production. The replay must then reject a
// trace. Known names are principal, zerolimit, secondgrant and confirm.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import eventquery ".."

MUTANT :: #config(EVENTS_MUTANT, "")

STATE_VARS := [?]string{"inp", "admitted", "denied", "granted", "reads", "published", "failed", "finished"}
INP_FIELDS := [?]string{"op", "after", "limit", "principalOk", "confirmed", "projected"}

Op :: enum u8 {
	Init,
	Check,
	Dispatch,
	Settle,
	Interrupt,
	Finish,
}

Action :: struct {
	op:           Op,
	after, limit: i64,
	principal_ok: bool,
	confirmed:    bool,
	projected:    bool,
}

Expected :: struct {
	admitted, denied, granted, published, failed, finished: bool,
	reads:                                                 i64,
}

State :: struct {
	admitted, denied, granted, published, failed, finished: bool,
	reads:                                                  i64,
	read_enabled:                                           bool, // production may_read on the state before the next step
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_int :: proc(r: q.Record, name: string) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	return n, nil
}

get_str :: proc(r: q.Record, name: string) -> (v: string, err: q.Decode_Error) {
	s, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return s, nil
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return b, nil
}

get_record :: proc(r: q.Record, name: string) -> (v: q.Record, err: q.Decode_Error) {
	rec, e := q.expect_record(q.field_value(r, name))
	if e != nil {
		return nil, q.in_field(e, name)
	}
	return rec, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := get_record(row, "inp") or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	switch get_str(inp, "op") or_return {
	case "init":
		act.op = .Init
	case "check":
		act.op = .Check
	case "dispatch":
		act.op = .Dispatch
	case "settle":
		act.op = .Settle
	case "interrupt":
		act.op = .Interrupt
	case "finish":
		act.op = .Finish
	case:
		return act, fault("unknown operation")
	}
	act.after = get_int(inp, "after") or_return
	act.limit = get_int(inp, "limit") or_return
	if act.after < -1 || act.after > 4097 || act.limit < 0 || act.limit > 65 {
		return act, fault("input out of range")
	}
	act.principal_ok = get_bool(inp, "principalOk") or_return
	act.confirmed = get_bool(inp, "confirmed") or_return
	act.projected = get_bool(inp, "projected") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.admitted = get_bool(row, "admitted") or_return
	e.denied = get_bool(row, "denied") or_return
	e.granted = get_bool(row, "granted") or_return
	e.published = get_bool(row, "published") or_return
	e.failed = get_bool(row, "failed") or_return
	e.finished = get_bool(row, "finished") or_return
	e.reads = get_int(row, "reads") or_return
	if e.reads < 0 || e.reads > 1 {
		return e, fault("reads out of range")
	}
	return
}

// The production read gate on the current state. A mutant may hide the count.
observe_gate :: proc(s: ^State) {
	count := int(s.reads)
	when MUTANT == "secondgrant" {
		count = 0
	}
	s.read_enabled = eventquery.may_read(s.admitted && !s.denied && !s.granted, count)
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	s^ = State{}
	observe_gate(s)
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Check:
		if s.finished || s.granted || s.published {
			return false
		}
		ctx := eventquery.Query_Ctx{a.principal_ok, true, true}
		limit := a.limit
		when MUTANT == "principal" {
			ctx.principal_ok = true
		}
		when MUTANT == "zerolimit" {
			if limit == 0 {
				limit = eventquery.DEFAULT_LIMIT
			}
		}
		ok := eventquery.admit(ctx, a.after, limit)
		was_denied := s.denied
		s.denied = s.denied || !ok
		s.admitted = ok && !was_denied
	case .Dispatch:
		if s.finished || !s.read_enabled {
			return false
		}
		s.granted = true
		s.reads += 1
	case .Settle:
		if !s.granted || s.finished {
			return false
		}
		confirmed := a.confirmed
		when MUTANT == "confirm" {
			confirmed = true
		}
		s.published = eventquery.may_publish(true, confirmed, a.projected, int(s.reads))
		when MUTANT == "confirm" {
			if !a.confirmed && !a.projected {
				s.published = true
			}
		}
		s.failed = !s.published
		s.granted = false
	case .Interrupt:
		if !s.granted || s.finished {
			return false
		}
		s.granted = false
		s.published = false
		s.failed = true
	case .Finish:
		finish := Action{.Finish, 0, 0, true, false, false}
		if s.granted || a != finish {
			return false
		}
		if s.finished {
			return true
		}
		s.finished = true
	}
	observe_gate(s)
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "admitted", e.admitted, s.admitted)
	ok = q.check_field(diffs, "denied", e.denied, s.denied) && ok
	ok = q.check_field(diffs, "granted", e.granted, s.granted) && ok
	ok = q.check_field(diffs, "published", e.published, s.published) && ok
	ok = q.check_field(diffs, "failed", e.failed, s.failed) && ok
	ok = q.check_field(diffs, "finished", e.finished, s.finished) && ok
	ok = q.check_field(diffs, "reads", e.reads, s.reads) && ok
	// Independent expression of the model guard for the next dispatch.
	enabled := e.admitted && !e.denied && !e.granted && e.reads == 0
	ok = q.check_field(diffs, "readEnabled", enabled, s.read_enabled) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init:
		return "init"
	case .Check:
		return "check"
	case .Dispatch:
		return "dispatch"
	case .Settle:
		return "settle"
	case .Interrupt:
		return "interrupt"
	case .Finish:
		return "finish"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "graphqlevents",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
