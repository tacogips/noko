package main

// ITF replay runner for odin/routine/model.qnt.
//
// Trace text is untrusted. Names are matched against static tables and integers
// are range checked. Every step drives the public production decisions of
// package routine from the decoded inputs alone. Expected state is read only in
// compare.
//
// A build with -define:ROUTINE_MUTANT=NAME plants one defect inside the
// production decisions. The replay must then reject a named trace.

import "core:mem"
import "core:os"
import "core:slice"
import q "../../../vendor/raven/quint-odin"
import routine ".."

STATE_VARS := [?]string{"inp", "s", "receipts", "bound"}
INP_FIELDS := [?]string{"op", "cmd", "req", "now", "approved", "stored", "active", "queued", "actor", "auth", "scope", "granted", "bound"}
CMD_FIELDS := [?]string{"verb", "expected", "status", "policy", "cap", "hasNote", "stepMinutes"}
S_FIELDS := [?]string{"owner", "present", "deleted", "status", "policy", "cap", "stepMinutes", "revision", "createdMs", "updatedMs", "completedMs", "anchorMs", "hasNote", "receiptCount", "outcome", "active", "queued"}

ID :: "00000000000000000000000000000001"
REQUEST_LIMIT :: 16
ACTORS := [?]string{"local", "bob", "root"}
SCOPE_NAMES := [routine.Scope]string{.None = "none", .Read = "read", .Operate = "operate", .Admin = "admin"}

STATUS_NAMES := [routine.Status]string{.Active = "active", .Disabled = "disabled", .Completed = "completed"}
POLICY_NAMES := [routine.Policy]string{.None = "none", .Skip = "skip", .Cancel_Running = "cancelRunning", .Queue = "queue", .Concurrent = "concurrent"}
VERDICT_NAMES := [routine.Verdict]string{.Ineligible = "ineligible", .Start = "start", .Skip = "skip", .Replace = "replace", .Enqueue = "enqueue", .Full = "full"}

Op :: enum u8 {
	Init,
	Write,
	Simulate,
	Finish,
	Restart,
	Read,
	Bound,
}

Action :: struct {
	op:               Op,
	bound:            Bound_Input,
	actor:            int, // index into ACTORS
	auth, granted:    bool,
	scope:            routine.Scope,
	cmd:              routine.Command,
	req:              i64,
	now:              i64,
	approved, stored: bool,
	counts:           routine.Counts,
}

Expected :: struct {
	bound: Bound_Observable,
	receipts: [len(ACTORS)][REQUEST_LIMIT]Receipt,
	present, deleted, has_note:                       bool,
	owner, status, policy, outcome:                   string,
	cap, step_minutes, revision, receipt_count:       i64,
	created_ms, updated_ms, completed_ms, anchor_ms:  i64,
	active, queued:                                   i64,
}

Receipt :: struct {
	used: bool,
	n:    int,
	data: [256]u8,
}

State :: struct {
	bound: Bound_State,
	present:  bool,
	record:   routine.Record,
	receipts: [len(ACTORS)][REQUEST_LIMIT]Receipt,
	outcome:  string,
	counts:   routine.Counts,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_int :: proc(r: q.Record, name: string) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil { return 0, q.in_field(e, name) }
	return n, nil
}

get_str :: proc(r: q.Record, name: string) -> (v: string, err: q.Decode_Error) {
	text, e := q.expect_string(q.field_value(r, name))
	if e != nil { return "", q.in_field(e, name) }
	return text, nil
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil { return false, q.in_field(e, name) }
	return b, nil
}

get_record :: proc(r: q.Record, name: string) -> (v: q.Record, err: q.Decode_Error) {
	rec, e := q.expect_record(q.field_value(r, name))
	if e != nil { return nil, q.in_field(e, name) }
	return rec, nil
}

get_u32 :: proc(r: q.Record, name: string) -> (v: u32, err: q.Decode_Error) {
	n := get_int(r, name) or_return
	if n < 0 || n > i64(max(u32)) { return 0, fault("input out of range") }
	return u32(n), nil
}

// Maps a trace spelling to the canonical static name, so nothing borrows the trace.
canonical :: proc(names: []string, value: string) -> (string, int, bool) {
	for name, i in names {
		if name == value { return name, i, true }
	}
	return "", 0, false
}

decode_command :: proc(row: q.Record) -> (c: routine.Command, err: q.Decode_Error) {
	q.require_exact_fields(row, CMD_FIELDS[:]) or_return
	name := get_str(row, "verb") or_return
	switch name {
	case "none", "create":
		c.action = .Create
	case "setStatus":
		c.action = .Set_Status
	case "setOverlap":
		c.action = .Set_Overlap
	case "complete":
		c.action = .Complete
	case "delete":
		c.action = .Delete
	case:
		return c, fault("unknown action")
	}
	c.expected = get_int(row, "expected") or_return
	status := get_str(row, "status") or_return
	policy := get_str(row, "policy") or_return
	status_names := slice.enumerated_array(&STATUS_NAMES)
	policy_names := slice.enumerated_array(&POLICY_NAMES)
	_, si, sok := canonical(status_names, status)
	_, pi, pok := canonical(policy_names, policy)
	if !sok || !pok { return c, fault("unknown status or policy") }
	c.status, c.policy = routine.Status(si), routine.Policy(pi)
	c.cap = get_u32(row, "cap") or_return
	c.has_note = get_bool(row, "hasNote") or_return
	if c.has_note { c.note = "done" }
	c.step_minutes = get_u32(row, "stepMinutes") or_return
	if c.action == .Create {
		c.name, c.task, c.workflow = "parity", "synthetic task", "example"
		c.sequence = 1
	} else {
		c.target = ID
	}
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := get_record(row, "inp") or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	switch get_str(inp, "op") or_return {
	case "init":
		act.op = .Init
	case "write":
		act.op = .Write
	case "simulate":
		act.op = .Simulate
	case "finish":
		act.op = .Finish
	case "restart":
		act.op = .Restart
	case "read":
		act.op = .Read
	case "bound":
		act.op = .Bound
	case:
		return act, fault("unknown operation")
	}
	act.bound = decode_bound_input(get_record(inp, "bound") or_return) or_return
	actor := get_str(inp, "actor") or_return
	scope := get_str(inp, "scope") or_return
	scope_names := slice.enumerated_array(&SCOPE_NAMES)
	_, ai, aok := canonical(ACTORS[:], actor)
	_, ci, cok := canonical(scope_names, scope)
	if !aok || !cok { return act, fault("unknown actor or scope") }
	act.actor, act.scope = ai, routine.Scope(ci)
	act.auth = get_bool(inp, "auth") or_return
	act.granted = get_bool(inp, "granted") or_return
	act.cmd = decode_command(get_record(inp, "cmd") or_return) or_return
	act.req = get_int(inp, "req") or_return
	if act.req < 0 || act.req >= REQUEST_LIMIT { return act, fault("request out of range") }
	act.now = get_int(inp, "now") or_return
	act.approved = get_bool(inp, "approved") or_return
	act.stored = get_bool(inp, "stored") or_return
	act.counts.active = get_u32(inp, "active") or_return
	act.counts.queued = get_u32(inp, "queued") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.bound = decode_bound_expected(get_record(row, "bound") or_return) or_return
	receipts := q.expect_map(q.field_value(row, "receipts")) or_return
	for entry in receipts {
		key := q.expect_tuple(entry.key, 2) or_return
		actor := q.expect_string(key[0]) or_return
		request := q.expect_int(key[1], i64) or_return
		_, index, known := canonical(ACTORS[:], actor)
		if !known || request < 0 || request >= REQUEST_LIMIT || e.receipts[index][request].used {
			return e, fault("bad receipt key")
		}
		command := decode_command(q.expect_record(entry.value) or_return) or_return
		receipt := &e.receipts[index][request]
		n, encoded := routine.encode_command(command, receipt.data[:])
		if !encoded { return e, fault("bad receipt command") }
		receipt.used, receipt.n = true, n
	}
	state := get_record(row, "s") or_return
	q.require_exact_fields(state, S_FIELDS[:]) or_return
	e.present = get_bool(state, "present") or_return
	e.deleted = get_bool(state, "deleted") or_return
	e.has_note = get_bool(state, "hasNote") or_return
	e.owner = get_str(state, "owner") or_return
	e.status = get_str(state, "status") or_return
	e.policy = get_str(state, "policy") or_return
	e.outcome = get_str(state, "outcome") or_return
	e.cap = get_int(state, "cap") or_return
	e.step_minutes = get_int(state, "stepMinutes") or_return
	e.revision = get_int(state, "revision") or_return
	e.receipt_count = get_int(state, "receiptCount") or_return
	e.created_ms = get_int(state, "createdMs") or_return
	e.updated_ms = get_int(state, "updatedMs") or_return
	e.completed_ms = get_int(state, "completedMs") or_return
	e.anchor_ms = get_int(state, "anchorMs") or_return
	e.active = get_int(state, "active") or_return
	e.queued = get_int(state, "queued") or_return
	return
}

error_outcome :: proc(e: routine.Error) -> string {
	#partial switch e {
	case .None:
		return "ok"
	case .Invalid:
		return "invalid"
	case .Missing:
		return "missing"
	case .Stale:
		return "stale"
	case .Transition:
		return "transition"
	case .Unapproved:
		return "unapproved"
	case .Exhausted:
		return "exhausted"
	case .Time:
		return "time"
	}
	return "unexpected"
}

// Production admission. A refusal is the whole outcome of the request.
admitted :: proc(s: ^State, a: Action, need: routine.Scope) -> bool {
	switch routine.admit(a.auth, a.scope, need, a.granted) {
	case .Unauthenticated:
		s.outcome = "unauthenticated"
	case .Scope_Insufficient:
		s.outcome = "scope"
	case .Grant_Mismatch:
		s.outcome = "grant"
	case .Allow:
		return true
	}
	return false
}

// The store's order: admission, command shape, receipt, visibility, decision,
// then atomic commit.
write :: proc(s: ^State, a: Action) {
	if !admitted(s, a, .Operate) { return }
	if !routine.command_valid(a.cmd) {
		s.outcome = "invalid"
		return
	}
	encoded: [256]u8
	n, ok := routine.encode_command(a.cmd, encoded[:])
	if !ok {
		s.outcome = "unexpected"
		return
	}
	receipt := &s.receipts[a.actor][a.req]
	same := receipt.used && string(receipt.data[:receipt.n]) == string(encoded[:n])
	actor := ACTORS[a.actor]
	seen := s.present && routine.visible(s.record.owner, actor, a.scope == .Admin)
	switch routine.receipt_verdict(receipt.used, same) {
	case .Replay:
		s.outcome = "replay" if seen else "missing"
		return
	case .Conflict:
		s.outcome = "conflict"
		return
	case .Fresh:
	}
	link := routine.Link{sequence = 1}
	// A visible row keeps its stored owner, as in the store.
	owner := actor
	if a.cmd.action != .Create && seen { owner = s.record.owner }
	next, err := routine.decide(s.record, s.present, a.cmd, owner, ID, a.now, a.approved ? &link : nil)
	if err != .None {
		s.outcome = error_outcome(err)
		return
	}
	if !routine.commit_allowed(1, a.stored) {
		s.outcome = "storage"
		return
	}
	s.record, s.present, s.outcome = next, true, "ok"
	receipt.used, receipt.n, receipt.data = true, n, encoded
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init { return false }
	s^ = State{outcome = "init", bound = {ob = {phase = "empty", active = true, head = 1, diagnostic = "init"}}}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Write:
		write(s, a)
	case .Bound:
		bound_step(&s.bound, a.bound)
	case .Simulate:
		verdict, next := routine.project(s.record, a.now, a.approved, a.counts)
		s.outcome, s.counts = VERDICT_NAMES[verdict], next
	case .Finish:
		s.counts = routine.finish(s.counts)
		s.outcome = "finished"
	case .Restart:
		s.counts = {}
		s.outcome = "restarted"
	case .Read:
		if admitted(s, a, .Read) {
			seen := s.present && !s.record.deleted && routine.visible(s.record.owner, ACTORS[a.actor], a.scope == .Admin)
			s.outcome = "visible" if seen else "missing"
		}
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	r := s.record
	used: i64
	ok := q.check_field(diffs, "outcome", e.outcome, s.outcome)
	for &owned, actor in s.receipts {
		for &receipt, request in owned {
			if receipt.used { used += 1 }
			want := e.receipts[actor][request]
			ok = q.check_field(diffs, "receipts.key", want.used, receipt.used) && ok
			if want.used && receipt.used {
				ok = q.check_field(diffs, "receipts.command", string(want.data[:want.n]), string(receipt.data[:receipt.n])) && ok
			}
		}
	}
	ok = q.check_field(diffs, "owner", e.owner, r.owner) && ok
	ok = q.check_field(diffs, "present", e.present, s.present) && ok
	ok = q.check_field(diffs, "deleted", e.deleted, r.deleted) && ok
	ok = q.check_field(diffs, "status", e.status, STATUS_NAMES[r.status]) && ok
	ok = q.check_field(diffs, "policy", e.policy, POLICY_NAMES[r.policy]) && ok
	ok = q.check_field(diffs, "cap", e.cap, i64(r.cap)) && ok
	ok = q.check_field(diffs, "stepMinutes", e.step_minutes, i64(r.step_minutes)) && ok
	ok = q.check_field(diffs, "revision", e.revision, r.revision) && ok
	ok = q.check_field(diffs, "createdMs", e.created_ms, r.created_ms) && ok
	ok = q.check_field(diffs, "updatedMs", e.updated_ms, r.updated_ms) && ok
	ok = q.check_field(diffs, "completedMs", e.completed_ms, r.completed_ms) && ok
	ok = q.check_field(diffs, "anchorMs", e.anchor_ms, r.anchor_ms) && ok
	ok = q.check_field(diffs, "hasNote", e.has_note, r.has_note) && ok
	ok = q.check_field(diffs, "receiptCount", e.receipt_count, used) && ok
	ok = q.check_field(diffs, "active", e.active, i64(s.counts.active)) && ok
	ok = q.check_field(diffs, "queued", e.queued, i64(s.counts.queued)) && ok
	return compare_bound(s.bound.ob, e.bound, diffs) && ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init:
		return "init"
	case .Write:
		return "write"
	case .Simulate:
		return "simulate"
	case .Finish:
		return "finish"
	case .Restart:
		return "restart"
	case .Read:
		return "read"
	case .Bound:
		return "bound"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "routine",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
