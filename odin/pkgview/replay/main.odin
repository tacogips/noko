// Replays Quint traces of odin/pkgview/model.qnt through the production pure
// decisions. Only action inputs drive the implementation. PKG_MUTANT builds
// inject one targeted composition fault that the clean traces must reject.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import view ".."

MUTANT :: #config(PKG_MUTANT, "")

Action :: struct {
	op:       string,
	arg, num: int,
}

Expected :: struct {
	facts, snap:                     [8]int,
	captured, cancelled, dependency: bool,
	candidate, accepted, writes:     int,
	defs, issues:                    int,
	rows:                            [dynamic]int,
	status:                          string,
}

Replay_State :: struct {
	facts, snap:                     [8]int,
	captured, cancelled, dependency: bool,
	candidate, accepted, writes:     int,
	defs, issues:                    int,
	rows:                            [4]int,
	row_count:                       int,
	status:                          string,
	started:                         bool,
}

steps, runs: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (int, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), int)
}

facts_of :: proc(r: q.Record, field: string) -> (out: [8]int, err: q.Decode_Error) {
	list := q.expect_list(q.field_value(r, field)) or_return
	if len(list) != 8 {return out, bad("facts outside model")}
	for x, i in list {out[i] = q.expect_int(x, int) or_return}
	return out, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "arg", "num"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.arg = num(r, "arg") or_return
	v.num = num(r, "num") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"facts", "snap", "captured", "cancelled", "candidate", "accepted", "writes", "dependency", "defs", "issues", "rows"}) or_return
	e.facts = facts_of(r, "facts") or_return
	e.snap = facts_of(r, "snap") or_return
	e.captured = q.expect_bool(q.field_value(r, "captured")) or_return
	e.cancelled = q.expect_bool(q.field_value(r, "cancelled")) or_return
	e.dependency = q.expect_bool(q.field_value(r, "dependency")) or_return
	e.candidate = num(r, "candidate") or_return
	e.accepted = num(r, "accepted") or_return
	e.writes = num(r, "writes") or_return
	e.defs = num(r, "defs") or_return
	e.issues = num(r, "issues") or_return
	e.rows = make([dynamic]int, a)
	list := q.expect_list(q.field_value(r, "rows")) or_return
	for x in list {append(&e.rows, q.expect_int(x, int) or_return)}
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init_state" {return false}
	runs += 1
	s^ = {}
	for i in 0 ..< 8 {s.facts[i], s.snap[i] = 1, 1}
	s.candidate, s.defs, s.dependency = 1, 1, true
	s.status = "None"
	s.started = true
	return true
}

reason_name :: proc(r: view.Reason) -> string {
	#partial switch r {
	case .None: return "None"
	case .Cancelled: return "Cancelled"
	case .Roots_Changed: return "Roots_Changed"
	case .Evidence_Changed: return "Evidence_Changed"
	case .Identity: return "Identity"
	case .Version: return "Version"
	case .Pin: return "Pin"
	case .Fingerprint: return "Fingerprint"
	case .Workflows: return "Workflows"
	}
	return "Other"
}

// Build the two sides of the production join from the model's fact values.
join :: proc(values: [8]int) -> view.Reason {
	text := [3]string{"0", "1", "2"}
	f := values
	when MUTANT == "root" {f[0] = 1}
	when MUTANT == "digest" {f[4] = 1}
	when MUTANT == "receipt" {f[7] = 1}
	claimed_refs := [1]view.Workflow_Ref{{"one", "1"}}
	observed_refs := [1]view.Workflow_Ref{{"one", text[f[6]]}}
	claimed := view.Facts{"1", "l", "i", "n", "1", "1", "1", "workflow", "1", "1", claimed_refs[:]}
	observed := view.Facts {
		text[f[0]], "l", "i", "n", text[f[1]] if f[7] == 1 else "missing", text[f[2]], text[f[3]], "workflow", text[f[4]], text[f[5]], observed_refs[:],
	}
	return view.compare_facts(claimed, observed)
}

has_dependency :: proc(present: bool) -> bool {
	rows := [2]view.Installed_Row {
		{name = "app", kind = "workflow", verified = true},
		{name = "lib", kind = "workflow", verified = true},
	}
	requirement := [1]view.Dependency{{name = "lib"}}
	rows[0].dependencies = requirement[:]
	when MUTANT == "dependency" {return true}
	return view.dependency_closure(rows[:2 if present else 1], "app")
}

listing :: proc(s: ^Replay_State, mask, limit: int) {
	both := [2]string{"a", "b"}
	a := [1]string{"a"}
	b := [1]string{"b"}
	names := [4]string{"1", "2", "3", "4"}
	records := [4]view.Record{
		{"r", "1", ".", both[:], nil},
		{"r", "2", ".", b[:], nil},
		{"r", "3", ".", a[:], nil},
		{"r", "4", ".", nil, nil},
	}
	wanted: []string
	switch mask {
	case 1: wanted = a[:]
	case 2: wanted = b[:]
	case 3: wanted = both[:]
	}
	members := view.kept_names(records[:], {tags = wanted}, context.temp_allocator)
	when MUTANT == "alltags" {
		if mask == 3 {members = members[:1]}
	}
	out := make([dynamic]view.Row, context.temp_allocator)
	for scope in 0 ..< 2 {
		rows := [2]view.Row{{name = names[scope * 2 + 1]}, {name = names[scope * 2]}}
		view.sort_rows(rows[:])
		selected := make([dynamic]view.Row, context.temp_allocator)
		view.select_rows(&selected, rows[:], "", mask != 0, members)
		when MUTANT == "earlylimit" {
			append(&out, ..view.truncate_rows(selected[:], u64(limit)))
		} else {
			append(&out, ..selected[:])
		}
	}
	kept := out[:]
	when MUTANT != "earlylimit" {kept = view.truncate_rows(out[:], u64(limit))}
	for row, i in kept {
		s.rows[i] = int(row.name[0] - '0')
	}
	s.row_count = len(kept)
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	s.row_count = 0
	s.status = "None"
	switch a.op {
	case "init":
		exists := a.num >= 0
		refusal := view.init_decision(a.arg == 1, exists, a.arg != 2, a.arg == 3 || a.arg == 4, a.arg == 4, max(a.num, 0))
		when MUTANT == "overwrite" {
			if refusal == .Replace {refusal = .None}
		}
		switch refusal {
		case .None: s.writes += 1
		case .Working_Directory: s.status = "Working_Directory"
		case .Not_Directory: s.status = "Not_Directory"
		case .Manifest_Exists: s.status = "Manifest_Exists"
		case .Replace: s.status = "Replace"
		case .Occupied: s.status = "Occupied"
		}
	case "capture":
		s.captured, s.snap = true, s.facts
	case "mutate":
		if a.arg < 0 || a.arg > 7 || a.num < 1 || a.num > 2 {return false}
		s.facts[a.arg] = a.num
	case "publish": s.candidate += 1
	case "cancel": s.cancelled = true
	case "commit":
		if !s.captured {
			s.status = "Unavailable"
			break
		}
		reason := join(s.facts) if s.snap == s.facts else view.Reason.Evidence_Changed
		next, outcome := view.commit(s.accepted, s.candidate, reason, s.cancelled)
		when MUTANT == "lost" {
			if outcome != .None {next = 0}
		}
		s.accepted = next
		s.status = reason_name(outcome)
		s.captured, s.cancelled = false, false
	case "dependency": s.dependency = a.arg == 1
	case "defs": s.defs = a.arg
	case "issues": s.issues = a.arg
	case "classify":
		issues := s.issues
		when MUTANT == "gate" {issues = 0}
		state, _ := view.classify(true, join(s.facts), s.defs, has_dependency(s.dependency), issues)
		switch state {
		case .Invalid: s.status = "Invalid"
		case .ValidLocal: s.status = "ValidLocal"
		case .Installed: s.status = "Installed"
		case .Blocked: s.status = "Blocked"
		case .Ready: s.status = "Ready"
		}
	case "refresh":
		refused := view.refresh_refused(true)
		when MUTANT == "refresh" {refused = false}
		s.status = "Refused" if refused else "None"
	case "list": listing(s, a.arg, a.num)
	case: return false
	}
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	facts, snap := e.facts, e.snap
	ok = q.check_list(diffs, "facts", facts[:], s.facts[:]) && ok
	ok = q.check_list(diffs, "snap", snap[:], s.snap[:]) && ok
	ok = q.check_field(diffs, "captured", e.captured, s.captured) && ok
	ok = q.check_field(diffs, "cancelled", e.cancelled, s.cancelled) && ok
	ok = q.check_field(diffs, "dependency", e.dependency, s.dependency) && ok
	ok = q.check_field(diffs, "candidate", e.candidate, s.candidate) && ok
	ok = q.check_field(diffs, "accepted", e.accepted, s.accepted) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_field(diffs, "defs", e.defs, s.defs) && ok
	ok = q.check_field(diffs, "issues", e.issues, s.issues) && ok
	ok = q.check_list(diffs, "rows", e.rows[:], s.rows[:s.row_count]) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action) {
		name = "pkgview", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {
		fmt.eprintln("no replayed steps")
		os.exit(1)
	}
}
