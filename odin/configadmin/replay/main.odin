package main

// ITF replay runner for odin/configadmin/configadmin.qnt.
//
// Trace text is untrusted data. Names are decoded to enums and integers are
// range checked. Each mutate step builds a typed Request and calls the
// production reservation, decision and record codec. The runner emulates only
// publication: it keeps the encoded record when the gate admits and the model
// input says rename happened.
//
// CA_MUTANT builds drop one decision each: revision, profile, binding,
// presence, preserve and increment. A correct trace must diverge.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import rs "../../runtimesession"
import ca ".."

MUTANT :: #config(CA_MUTANT, "")

STATE_VARS := [?]string {
	"op", "inKind", "inPrincipal", "inCovered", "inProfile", "inExpected", "inValue", "inBase", "inFault",
	"accepted", "outcome", "armed", "revision", "unrelated", "assist", "vendor", "port", "httpEnabled",
	"dirOne", "dirTwo", "storage", "vars", "bindOne", "bindTwo", "schedule",
}

CAPACITY :: 2147483647

Op :: enum u8 {
	Init,
	Arm,
	Compete,
	Exhaust,
	Mutate,
}

State :: struct {
	session:   rs.Runtime_Session,
	blob:      [ca.MAX_RECORD_BYTES]u8,
	n:         int,
	revision:  int,
	unrelated: int,
	accepted:  bool,
	outcome:   string,
	armed:     bool,
}

Action :: struct {
	op:                        Op,
	kind:                      ca.Kind,
	principal, covered:        bool,
	profile, base:             bool,
	expected, value:           int,
	before, after:             bool,
}

Expected :: struct {
	accepted, armed, http_enabled:        bool,
	dir_one, dir_two, bind_one, bind_two: bool,
	outcome:                              string,
	revision, unrelated, assist, vendor:  int,
	port, storage, vars, schedule:        int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(row: q.Record, name: string, hi: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(row, name), int) or_return
	if x < 0 || x > hi {return 0, fault("integer outside the model alphabet")}
	return x, nil
}

flag :: proc(row: q.Record, name: string) -> (out: bool, err: q.Decode_Error) {
	return q.expect_bool(q.field_value(row, name))
}

text :: proc(row: q.Record, name: string) -> (out: string, err: q.Decode_Error) {
	return q.expect_string(q.field_value(row, name))
}

decode_kind :: proc(name: string) -> (ca.Kind, bool) {
	switch name {
	case "none": return .None, true
	case "assistant": return .Assistant, true
	case "http": return .Http, true
	case "directory": return .Add_Directory, true
	case "storage": return .Storage, true
	case "instance": return .Instance, true
	case "event": return .Event, true
	}
	return .None, false
}

// Outcome names are a closed set, so no trace text reaches a diagnostic.
outcome_name :: proc(name: string) -> (string, bool) {
	for known in ([]string{"init", "arm", "compete", "exhaust", "spent", "admit", "denied", "conflict", "exhausted", "invalid", "io", "uncertain"}) {
		if known == name {return known, true}
	}
	return "", false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	switch text(row, "op") or_return {
	case "init": act.op = .Init
	case "arm": act.op = .Arm
	case "compete": act.op = .Compete
	case "exhaust": act.op = .Exhaust
	case "mutate": act.op = .Mutate
	case: return {}, fault("unknown op")
	}
	kind, known := decode_kind(text(row, "inKind") or_return)
	if !known || (act.op == .Mutate) == (kind == .None) {return {}, fault("unknown kind")}
	act.kind = kind
	act.principal = flag(row, "inPrincipal") or_return
	act.covered = flag(row, "inCovered") or_return
	act.profile = flag(row, "inProfile") or_return
	act.base = flag(row, "inBase") or_return
	act.expected = ranged(row, "inExpected", CAPACITY + 1) or_return
	act.value = ranged(row, "inValue", 3) or_return
	switch text(row, "inFault") or_return {
	case "none":
	case "before": act.before = true
	case "after": act.after = true
	case: return {}, fault("unknown fault")
	}
	return act, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = flag(row, "accepted") or_return
	r.armed = flag(row, "armed") or_return
	r.http_enabled = flag(row, "httpEnabled") or_return
	r.dir_one = flag(row, "dirOne") or_return
	r.dir_two = flag(row, "dirTwo") or_return
	r.bind_one = flag(row, "bindOne") or_return
	r.bind_two = flag(row, "bindTwo") or_return
	name, known := outcome_name(text(row, "outcome") or_return)
	if !known {return {}, fault("unknown outcome")}
	r.outcome = name
	r.revision = ranged(row, "revision", CAPACITY) or_return
	r.unrelated = ranged(row, "unrelated", 1 << 20) or_return
	r.assist = ranged(row, "assist", 2) or_return
	r.vendor = ranged(row, "vendor", 1) or_return
	r.port = ranged(row, "port", 2) or_return
	r.storage = ranged(row, "storage", 2) or_return
	r.vars = ranged(row, "vars", 2) or_return
	r.schedule = ranged(row, "schedule", 2) or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	s^ = {}
	s.revision, s.accepted, s.outcome = 1, true, "init"
	return true
}

// Build the typed request and the launch grant of one model mutate step.
build :: proc(act: Action) -> (req: ca.Request, grant: ca.Grant) {
	v := act.value
	// The presence mutant reads an omitted member as a present empty one.
	if MUTANT == "presence" && v == 3 {v = 0}
	pick := 2 if v == 2 else 1
	req.kind = act.kind
	req.expected_revision = i64(act.expected)
	req.expected_profile = "p" if act.profile else "q"
	grant = ca.Grant{kind = act.kind, name = "p", identity = "i", workflow = "w", source_identity = "s"}
	switch act.kind {
	case .None:
	case .Assistant:
		if v == 3 {
			req.vendor, req.model = "openai", "fake-openai"
		} else {
			words := [3]string{"", "one", "two"}
			req.assistance = words[v]
		}
	case .Http:
		if v == 3 {req.enabled = true} else {req.port = i64(v)}
	case .Add_Directory:
		req.path = "/g/two" if pick == 2 else "/g/one"
		if v == 0 || v == 3 {req.path = "relative"}
		grant.directory = req.path
	case .Storage:
		if v == 0 {
			req.directory = "relative"
		} else if v != 3 {
			req.directory = "/s/two" if v == 2 else "/s/one"
		}
		grant.storage = ca.storage_target(&req, "/d")
	case .Instance:
		req.identity = "i"
		if v == 3 {
			req.workdir = ""
		} else {
			shapes := [3]string{"[]", `{"n":1}`, `{"n":2}`}
			req.variables = shapes[v]
		}
	case .Event:
		req.identity = "i"
		req.binding_source, req.binding_workflow = "src", "w"
		req.event = ca.Event{
			binding_id = "b2" if pick == 2 else "b1",
			source_id = "src",
			kind = "cron",
			schedule = "two" if pick == 2 else "one",
		}
		if v == 0 || v == 3 {req.event.schedule = " "}
	}
	if !act.covered {grant.kind = .None}
	return
}

mutate :: proc(s: ^State, act: Action) {
	s.armed = false
	s.accepted = false
	if !rs.rs_dispatch(&s.session) {
		s.outcome = "spent"
		return
	}
	req, grant := build(act)
	principal := act.principal
	if MUTANT == "revision" {req.expected_revision = i64(s.revision)}
	if MUTANT == "profile" {req.expected_profile = "p"}
	if MUTANT == "binding" {
		principal, grant.kind = true, act.kind
	}
	stored_image: [ca.MAX_RECORD_BYTES]u8
	stored_n := copy(stored_image[:], s.blob[:s.n])
	// The preserve mutant patches an empty record instead of the stored one.
	if MUTANT == "preserve" {stored_n = 0}
	rec: ca.Record
	if !ca.decode(string(stored_image[:stored_n]), &rec) {
		s.outcome = "io"
		return
	}
	choices := [2]ca.Choice{{ca.DEFAULT_VENDOR, "fake-claude-default", true}, {ca.VENDOR_OPENAI, "fake-openai", false}}
	outcome, next := ca.decide(&rec, &req, &grant, "/d", choices[:], ca.Facts{
		principal = principal,
		base = act.base,
		name = "p",
		stored = u64(s.revision),
		probe = .Admit,
	})
	switch outcome {
	case .Denied: s.outcome = "denied"
	case .Conflict: s.outcome = "conflict"
	case .Exhausted: s.outcome = "exhausted"
	case .Invalid, .Unavailable: s.outcome = "invalid"
	case .Io: s.outcome = "io"
	case .Admit:
		if act.before {
			s.outcome = "io"
			return
		}
		n, fits := ca.encode(&rec, s.blob[:])
		if !fits {
			s.outcome = "io"
			return
		}
		s.n = n
		s.revision = int(next)
		if MUTANT == "increment" {s.revision += 1}
		s.accepted = true
		s.outcome = "uncertain" if act.after else "admit"
	}
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	switch action.op {
	case .Init: return false // init is only valid as the first state
	case .Arm:
		rs.rs_init(&s.session)
		s.armed = rs.rs_prepare(&s.session, true) && rs.rs_bind(&s.session, true) && rs.rs_begin(&s.session) &&
			rs.rs_identify(&s.session, true) && rs.rs_check(&s.session, true)
		s.accepted, s.outcome = true, "arm"
	case .Compete:
		s.accepted, s.outcome = s.revision < CAPACITY, "compete"
		if s.accepted {
			s.revision += 1
			s.unrelated += 1
		}
	case .Exhaust:
		s.revision, s.accepted, s.outcome = CAPACITY, true, "exhaust"
	case .Mutate:
		mutate(s, action)
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	rec: ca.Record
	decoded := ca.decode(string(s.blob[:s.n]), &rec)
	assist := 1 if rec.assistance == "one" else (2 if rec.assistance == "two" else 0)
	vendor := 1 if rec.vendor == "openai" else 0
	dir_one, dir_two, bind_one, bind_two := false, false, false, false
	for path in rec.directories[:rec.directory_count] {
		if path == "/g/one" {dir_one = true}
		if path == "/g/two" {dir_two = true}
	}
	storage := 1 if rec.storage == "/s/one" else (2 if rec.storage == "/s/two" else 0)
	vars, schedule := 0, 0
	for &inst in rec.instances[:rec.instance_count] {
		if inst.variables == `{"n":1}` {vars = 1}
		if inst.variables == `{"n":2}` {vars = 2}
		for event in inst.events[:inst.event_count] {
			if event.binding_id == "b1" {bind_one = true}
			if event.binding_id == "b2" {bind_two = true}
			schedule = 2 if event.schedule == "two" else 1
		}
	}
	ok := q.check_field(diffs, "accepted", expected.accepted, s.accepted)
	ok = q.check_field(diffs, "armed", expected.armed, s.armed) && ok
	ok = q.check_field(diffs, "outcome", expected.outcome, s.outcome) && ok
	ok = q.check_field(diffs, "revision", expected.revision, s.revision) && ok
	ok = q.check_field(diffs, "unrelated", expected.unrelated, s.unrelated) && ok
	ok = q.check_field(diffs, "decoded", true, decoded) && ok
	ok = q.check_field(diffs, "assist", expected.assist, assist) && ok
	ok = q.check_field(diffs, "vendor", expected.vendor, vendor) && ok
	ok = q.check_field(diffs, "port", expected.port, int(rec.port)) && ok
	ok = q.check_field(diffs, "httpEnabled", expected.http_enabled, rec.enabled == .True) && ok
	ok = q.check_field(diffs, "dirOne", expected.dir_one, dir_one) && ok
	ok = q.check_field(diffs, "dirTwo", expected.dir_two, dir_two) && ok
	ok = q.check_field(diffs, "storage", expected.storage, storage) && ok
	ok = q.check_field(diffs, "vars", expected.vars, vars) && ok
	ok = q.check_field(diffs, "bindOne", expected.bind_one, bind_one) && ok
	ok = q.check_field(diffs, "bindTwo", expected.bind_two, bind_two) && ok
	ok = q.check_field(diffs, "schedule", expected.schedule, schedule) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init: return "init"
	case .Arm: return "arm"
	case .Compete: return "compete"
	case .Exhaust: return "exhaust"
	case .Mutate: return "mutate"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "configadmin",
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
