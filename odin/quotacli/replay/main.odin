package main

// Replays Quint traces of odin/quotacli/model.qnt through the production
// pair check, publication decision and reset classification. Only the action
// inputs reach production. Expected state comes from the trace.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import quota "../../agentquota"
import cli ".."

Inp :: struct {
	route, source, code, fresh: string,
	ticket_ok, agree, clean, key_ok, credits, reset_present: bool,
	windows, reset, received: u64,
}
Action :: struct {
	op:  string,
	inp: Inp,
}
View :: struct {
	phase, disposition, freshness, reset: string,
	acquisitions, publications, launches: u64,
}
State :: struct {
	view: View,
}

text :: proc(r: q.Record, name: string) -> (string, q.Decode_Error) {
	return q.expect_string(q.field_value(r, name))
}
number :: proc(r: q.Record, name: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, name), u64)
}
flag :: proc(r: q.Record, name: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, name))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"op", "inp", "s"}) or_return
	v.op = text(row, "op") or_return
	i := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(i, {"route", "source", "code", "ticket_ok", "agree", "clean", "key_ok", "fresh", "windows", "credits", "reset_present", "reset", "received"}) or_return
	v.inp.route = text(i, "route") or_return
	v.inp.source = text(i, "source") or_return
	v.inp.code = text(i, "code") or_return
	v.inp.fresh = text(i, "fresh") or_return
	v.inp.ticket_ok = flag(i, "ticket_ok") or_return
	v.inp.agree = flag(i, "agree") or_return
	v.inp.clean = flag(i, "clean") or_return
	v.inp.key_ok = flag(i, "key_ok") or_return
	v.inp.credits = flag(i, "credits") or_return
	v.inp.reset_present = flag(i, "reset_present") or_return
	v.inp.windows = number(i, "windows") or_return
	v.inp.reset = number(i, "reset") or_return
	v.inp.received = number(i, "received") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (v: View, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(r, {"phase", "acquisitions", "publications", "launches", "disposition", "freshness", "reset"}) or_return
	v.phase = text(r, "phase") or_return
	v.disposition = text(r, "disposition") or_return
	v.freshness = text(r, "freshness") or_return
	v.reset = text(r, "reset") or_return
	v.acquisitions = number(r, "acquisitions") or_return
	v.publications = number(r, "publications") or_return
	v.launches = number(r, "launches") or_return
	return
}

START :: View{phase = "Start", disposition = "none", freshness = "none", reset = "none"}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" {return false}
	s.view = START
	return true
}

code_of :: proc(s: string) -> (quota.Code, bool) {
	switch s {
	case "Ok": return .Ok, true
	case "Malformed": return .Malformed, true
	case "Missing": return .Missing, true
	case "Oversize": return .Oversize, true
	}
	return .Invalid, false
}

fresh_of :: proc(s: string) -> (quota.Freshness, bool) {
	switch s {
	case "Fresh": return .Fresh, true
	case "Stale": return .Stale, true
	case "Invalid": return .Invalid, true
	}
	return .Invalid, false
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	v := &s.view
	switch a.op {
	case "select":
		route := cli.route_of(a.inp.route)
		source := cli.source_of(a.inp.source)
		key := quota.Key{route = route, account = 1, generation = 1, source = source, transport = .Response}
		ok := route != .Invalid && source != .Invalid && quota.supported(key)
		v.phase = "Selected" if ok else "Refused"
		v.disposition = "none" if ok else "rejected"
	case "idle":
		// An ended invocation stays as it is.
		if v.phase != "Published" && v.phase != "Failed" && v.phase != "Refused" {return false}
	case "read_fail":
		v.phase = "Failed"
		v.disposition = "rejected"
	case "settle":
		code, cok := code_of(a.inp.code)
		fresh, fok := fresh_of(a.inp.fresh)
		if !cok || !fok {return false}
		p := cli.Publication{
			ticket_ok = a.inp.ticket_ok, agree = a.inp.agree, code = code, cleanup_clear = a.inp.clean,
			key_ok = a.inp.key_ok, freshness = fresh, window_count = u8(min(a.inp.windows, 255)),
			credits_present = a.inp.credits,
		}
		v.acquisitions = 1
		if cli.publish_allowed(p) {
			v.phase = "Published"
			v.publications = 1
			v.disposition = "published"
			v.freshness = "Fresh" if fresh == .Fresh else "Stale"
			switch cli.reset_state(a.inp.reset_present, a.inp.reset, a.inp.received) {
			case .Absent: v.reset = "absent"
			case .Pending: v.reset = "pending"
			case .Expired: v.reset = "expired"
			}
		} else {
			v.phase = "Failed"
			v.disposition = "rejected"
		}
	case:
		return false
	}
	return true
}

compare :: proc(s: ^State, expected: View, diffs: ^[dynamic]q.Field_Diff) -> bool {
	a := s.view
	ok := true
	ok = q.check_field(diffs, "phase", expected.phase, a.phase) && ok
	ok = q.check_field(diffs, "acquisitions", expected.acquisitions, a.acquisitions) && ok
	ok = q.check_field(diffs, "publications", expected.publications, a.publications) && ok
	ok = q.check_field(diffs, "launches", expected.launches, a.launches) && ok
	ok = q.check_field(diffs, "disposition", expected.disposition, a.disposition) && ok
	ok = q.check_field(diffs, "freshness", expected.freshness, a.freshness) && ok
	ok = q.check_field(diffs, "reset", expected.reset, a.reset) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

main :: proc() {
	driver := q.Driver(State, View, Action){
		name = "quotacli", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
}
