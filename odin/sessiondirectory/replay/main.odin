package main

// ITF replay runner for odin/sessiondirectory/session_directory.qnt.
//
// Trace text is untrusted. Names are matched against a static table. Every step
// drives the public sessiondirectory decisions from the decoded inputs alone.
// Expected state is read only in compare.
//
// A build with -define:DIRECTORY_MUTANT=NAME applies one targeted fault to what
// the replay hands to production. The replay must then reject a trace. Known
// names are confirmation, limitfirst, tie, inclusive and latestworkflow.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sd ".."

MUTANT :: #config(DIRECTORY_MUTANT, "")

STATE_VARS := [?]string{"inp", "phase", "rows", "failed", "matched", "filterWf", "filterStatus", "published", "result"}
INP_FIELDS := [?]string{"op", "ok", "id", "wf", "startMs", "boot", "status", "limit", "after"}

CAPACITY :: 4
// Ids are mirrored under this bound to reverse the tie order.
MIRROR :: 100

Op :: enum u8 {
	Init,
	Admit,
	Confirm,
	Reject,
	Filter,
	Page,
	Latest,
	Finish,
}

Name :: enum u8 {
	None,
	A,
	B,
}

Action :: struct {
	op:     Op,
	ok:     bool,
	id:     u64,
	wf:     Name,
	start:  u64,
	boot:   u8,
	status: Maybe(sd.Status),
	limit:  int,
	after:  u64,
}

Ids :: struct {
	n:  int,
	id: [CAPACITY]u64,
}

Expected :: struct {
	phase:     Phase,
	rows:      i64,
	failed:    bool,
	published: bool,
	matched:   Ids,
	result:    Ids,
}

Phase :: enum u8 {
	Start,
	Scan,
	Filtered,
	Done,
}

State :: struct {
	phase:     Phase,
	storage:   [CAPACITY]sd.Row,
	scan:      sd.Scan,
	workflow:  Name,
	status:    Maybe(sd.Status),
	published: bool,
	matched:   Ids,
	result:    Ids,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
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

get_int :: proc(r: q.Record, name: string) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	if n < 0 || n >= MIRROR {
		return 0, fault("integer out of range")
	}
	return n, nil
}

get_ids :: proc(r: q.Record, name: string) -> (v: Ids, err: q.Decode_Error) {
	list, e := q.expect_list(q.field_value(r, name))
	if e != nil {
		return v, q.in_field(e, name)
	}
	if len(list) > CAPACITY {
		return v, fault("list too long")
	}
	for item, i in list {
		n := q.expect_int(item, i64) or_return
		if n <= 0 || n >= MIRROR {
			return v, fault("id out of range")
		}
		v.id[i] = u64(n)
	}
	v.n = len(list)
	return
}

parse_name :: proc(text: string) -> (Name, q.Decode_Error) {
	switch text {
	case "":
		return .None, nil
	case "a":
		return .A, nil
	case "b":
		return .B, nil
	}
	return .None, fault("unknown workflow")
}

parse_status :: proc(text: string) -> (Maybe(sd.Status), q.Decode_Error) {
	if text == "" {
		return nil, nil
	}
	status, known := sd.status_parse(text)
	if !known {
		return nil, fault("unknown status")
	}
	return status, nil
}

name_text :: proc(n: Name) -> string {
	switch n {
	case .None:
		return ""
	case .A:
		return "a"
	case .B:
		return "b"
	}
	return ""
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	rec, e := q.expect_record(q.field_value(row, "inp"))
	if e != nil {
		return act, q.in_field(e, "inp")
	}
	q.require_exact_fields(rec, INP_FIELDS[:]) or_return
	switch get_str(rec, "op") or_return {
	case "init":
		act.op = .Init
	case "admit":
		act.op = .Admit
	case "confirm":
		act.op = .Confirm
	case "reject":
		act.op = .Reject
	case "filter":
		act.op = .Filter
	case "page":
		act.op = .Page
	case "latest":
		act.op = .Latest
	case "finish":
		act.op = .Finish
	case:
		return act, fault("unknown operation")
	}
	act.ok = get_bool(rec, "ok") or_return
	act.id = u64(get_int(rec, "id") or_return)
	act.wf = parse_name(get_str(rec, "wf") or_return) or_return
	act.start = u64(get_int(rec, "startMs") or_return)
	act.boot = u8(get_int(rec, "boot") or_return)
	act.status = parse_status(get_str(rec, "status") or_return) or_return
	act.limit = int(get_int(rec, "limit") or_return)
	act.after = u64(get_int(rec, "after") or_return)
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	switch get_str(row, "phase") or_return {
	case "start":
		e.phase = .Start
	case "scan":
		e.phase = .Scan
	case "filtered":
		e.phase = .Filtered
	case "done":
		e.phase = .Done
	case:
		return e, fault("unknown phase")
	}
	list, le := q.expect_list(q.field_value(row, "rows"))
	if le != nil {
		return e, q.in_field(le, "rows")
	}
	e.rows = i64(len(list))
	e.failed = get_bool(row, "failed") or_return
	e.published = get_bool(row, "published") or_return
	e.matched = get_ids(row, "matched") or_return
	e.result = get_ids(row, "result") or_return
	return
}

// The id and cursor handed to production. The tie mutant mirrors both.
wire :: proc(id: u64) -> u64 {
	mapped := id
	when MUTANT == "tie" {
		if id != 0 {
			mapped = MIRROR - id
		}
	}
	return mapped
}

ids_of :: proc(page: ^sd.Page) -> (v: Ids) {
	v.n = min(page.count, CAPACITY)
	for i in 0 ..< v.n {
		v.id[i] = wire(page.items[i].run_id)
	}
	return
}

request :: proc(s: ^State, op: sd.Op) -> sd.Request {
	req := sd.Request{op = op}
	if s.workflow != .None {
		req.workflow = name_text(s.workflow)
	}
	req.status = s.status
	return req
}

run_page :: proc(s: ^State, a: Action) {
	req := request(s, .List)
	req.limit, req.after = a.limit, wire(a.after)
	scan := s.scan
	when MUTANT == "limitfirst" {
		scan.count = min(scan.count, a.limit)
	}
	when MUTANT == "inclusive" {
		if a.after != 0 {
			req.after, req.limit = 0, sd.MAX_PAGE
		}
	}
	page, reason := sd.scan_select(&scan, req)
	s.published = reason == .None
	s.result = ids_of(&page)
	when MUTANT == "inclusive" {
		if a.after != 0 {
			all := s.result
			s.result = {}
			for i in 0 ..< all.n {
				if all.id[i] != a.after && s.result.n == 0 {
					continue
				}
				if s.result.n < a.limit {
					s.result.id[s.result.n] = all.id[i]
					s.result.n += 1
				}
			}
		}
	}
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	s^ = State{}
	s.scan = {rows = s.storage[:]}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Admit:
		if s.phase != .Start {
			return false
		}
		s.phase = .Scan if a.ok else .Done
	case .Confirm:
		if s.phase != .Scan || a.wf == .None {
			return false
		}
		row := sd.Row{run_id = wire(a.id), start_ms = a.start}
		row.boot[0] = a.boot
		status, has := a.status.?
		if !has || !sd.row_set_workflow(&row, name_text(a.wf)) {
			return false
		}
		row.status = status
		if !sd.scan_confirm(&s.scan, row) {
			return false
		}
	case .Reject:
		if s.phase != .Scan {
			return false
		}
		when MUTANT != "confirmation" {
			sd.scan_reject(&s.scan)
		}
	case .Filter:
		if s.phase != .Scan {
			return false
		}
		s.phase, s.workflow, s.status = .Filtered, a.wf, a.status
		req := request(s, .List)
		req.limit = sd.MAX_PAGE
		page, _ := sd.scan_select(&s.scan, req)
		s.matched = ids_of(&page)
		s.published, s.result = false, {}
	case .Page:
		if s.phase != .Filtered {
			return false
		}
		run_page(s, a)
	case .Latest:
		if s.phase != .Filtered {
			return false
		}
		req := request(s, .Latest)
		when MUTANT == "latestworkflow" {
			req.workflow = nil
		}
		page, reason := sd.scan_select(&s.scan, req)
		s.published = reason == .None
		s.result = ids_of(&page)
	case .Finish:
		if s.phase != .Filtered && s.phase != .Done {
			return false
		}
		s.phase = .Done
	}
	return true
}

same :: proc(a, b: Ids) -> bool {
	return a == b
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "phase", e.phase, s.phase)
	ok = q.check_field(diffs, "rows", e.rows, i64(s.scan.count)) && ok
	ok = q.check_field(diffs, "published", e.published, s.published) && ok
	// Under the bypass mutant the scan never learns of the rejection, so the
	// rejection itself shows up in the published fields above and below.
	when MUTANT != "confirmation" {
		ok = q.check_field(diffs, "failed", e.failed, s.scan.failed) && ok
	}
	ok = q.check_field(diffs, "matched", true, same(e.matched, s.matched)) && ok
	ok = q.check_field(diffs, "result", true, same(e.result, s.result)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init:
		return "init"
	case .Admit:
		return "admit"
	case .Confirm:
		return "confirm"
	case .Reject:
		return "reject"
	case .Filter:
		return "filter"
	case .Page:
		return "page"
	case .Latest:
		return "latest"
	case .Finish:
		return "finish"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "sessiondirectory",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
