package main

// ITF replay of odin/eventsserve/agents.qnt through agent_verdict, launch_step
// and match_and_deduplicate. State is rebuilt from the recorded inputs alone.
// The production mutants are built with -define:EVENTS_AGENTS_MUTANT=NAME.

import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import evs ".."

STATE_VARS := [?]string{"inp", "st", "log", "spawned", "journaled"}
INP_FIELDS := [?]string{"op", "event", "granted", "mock", "level", "limit", "journals"}
ST_FIELDS := [?]string{"phase", "event", "granted", "mock", "level", "limit", "verdict", "found", "recordFirst"}

EVENTS := [?]string{"", "e1", "e2"}
LEVELS := [?]string{"none", "read-only", "workspace-write", "danger-full-access"}

Op :: enum u8 {
	Init,
	Configure,
	Offer,
	Record,
	Stop,
	Spawn,
	Spawn_Failed,
	Confirm,
	Absent,
	Uncertain,
	Crash,
}

OPS := [Op]string {
	.Init         = "init",
	.Configure    = "configure",
	.Offer        = "offer",
	.Record       = "record",
	.Stop         = "stop",
	.Spawn        = "spawn",
	.Spawn_Failed = "spawnFailed",
	.Confirm      = "confirm",
	.Absent       = "absent",
	.Uncertain    = "uncertain",
	.Crash        = "crash",
}

Action :: struct {
	op:                      Op,
	event, level, limit:     string, // constants of this file
	granted, mock, journals: bool,
}

Run :: struct {
	phase:                       evs.Launch_Phase,
	event, level, limit:         string,
	verdict, found:              string,
	granted, mock:               bool,
	keys:                        [dynamic]evs.Key,
	kinds:                       [dynamic]string,
	spawned, journaled:          [dynamic]string,
}

Expected :: struct {
	phase, event, level, limit, verdict, found: string,
	granted, mock:                              bool,
	log, spawned, journaled:                    string,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

// The returned string is one of the known constants, never trace storage.
one_of :: proc(v: q.Value, known: []string, detail: string) -> (out: string, err: q.Decode_Error) {
	text := q.expect_string(v) or_return
	for each in known {
		if each == text {return each, nil}
	}
	return "", fault(detail)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op := q.expect_string(q.field_value(inp, "op")) or_return
	known := false
	for name, each in OPS {
		if name == op {out.op, known = each, true}
	}
	if !known {return out, fault("unknown op")}
	out.event = one_of(q.field_value(inp, "event"), EVENTS[:], "unknown event") or_return
	out.level = one_of(q.field_value(inp, "level"), LEVELS[:], "unknown level") or_return
	out.limit = one_of(q.field_value(inp, "limit"), LEVELS[:], "unknown limit") or_return
	out.granted = q.expect_bool(q.field_value(inp, "granted")) or_return
	out.mock = q.expect_bool(q.field_value(inp, "mock")) or_return
	out.journals = q.expect_bool(q.field_value(inp, "journals")) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	text :: proc(record: q.Record, name: string, a: mem.Allocator) -> (out: string, err: q.Decode_Error) {
		value := q.expect_string(q.field_value(record, name)) or_return
		return strings.clone(value, a), nil
	}
	r.phase = text(st, "phase", a) or_return
	r.event = text(st, "event", a) or_return
	r.level = text(st, "level", a) or_return
	r.limit = text(st, "limit", a) or_return
	r.verdict = text(st, "verdict", a) or_return
	r.found = text(st, "found", a) or_return
	r.granted = q.expect_bool(q.field_value(st, "granted")) or_return
	r.mock = q.expect_bool(q.field_value(st, "mock")) or_return

	log := strings.builder_make(a)
	for item in q.expect_list(q.field_value(row, "log")) or_return {
		entry := q.expect_record(item) or_return
		strings.write_string(&log, q.expect_string(q.field_value(entry, "event")) or_return)
		strings.write_byte(&log, ':')
		strings.write_string(&log, q.expect_string(q.field_value(entry, "kind")) or_return)
		strings.write_byte(&log, ',')
	}
	r.log = strings.to_string(log)
	spawned := strings.builder_make(a)
	for item in q.expect_list(q.field_value(row, "spawned")) or_return {
		fact := q.expect_record(item) or_return
		strings.write_string(&spawned, q.expect_string(q.field_value(fact, "event")) or_return)
		strings.write_byte(&spawned, ',')
	}
	r.spawned = strings.to_string(spawned)
	journaled := strings.builder_make(a)
	for item in q.expect_list(q.field_value(row, "journaled")) or_return {
		strings.write_string(&journaled, q.expect_string(item) or_return)
		strings.write_byte(&journaled, ',')
	}
	r.journaled = strings.to_string(journaled)
	return
}

configure :: proc(r: ^Run, a: Action) {
	r.phase = .Idle
	r.event, r.level, r.limit = "", "none", a.limit
	r.verdict, r.found = "idle", ""
	r.granted, r.mock = a.granted, a.mock
}

apply_init :: proc(r: ^Run, a: Action) -> bool {
	if a.op != .Init {return false}
	clear(&r.keys)
	clear(&r.kinds)
	clear(&r.spawned)
	clear(&r.journaled)
	configure(r, a)
	return true
}

append_log :: proc(r: ^Run, event, kind: string) {
	append(&r.keys, evs.Key{"s", event, "r"})
	append(&r.kinds, kind)
}

level_of :: proc(name: string) -> evs.Agent_Access {
	level, _ := evs.agent_access_parse(name)
	return level
}

offer :: proc(r: ^Run, a: Action) {
	r.phase, r.event, r.level, r.found = .Idle, a.event, a.level, ""
	plan := evs.match_and_deduplicate(r.keys[:], {"s", a.event, "r"}, .Serve, false)
	if plan.step == .Duplicate {
		r.verdict, r.found = "duplicate", r.kinds[plan.existing]
		return
	}
	verdict := evs.agent_verdict({
		agents = a.level != "none",
		mock = r.mock,
		granted = r.granted,
		route_ok = true,
		level = level_of(a.level),
		limit = level_of(r.limit),
	})
	switch verdict {
	case .In_Process:
		r.verdict = "in_process"
		append_log(r, a.event, "dispatched")
		return
	case .Launch:
		r.verdict = "launch"
		return
	case .Refused:
		r.verdict = "refused"
	case .Mock:
		r.verdict = "mock"
	case .Not_Granted:
		r.verdict = "not_granted"
	case .Above_Limit:
		r.verdict = "above_limit"
	case .Route:
		r.verdict = "route"
	}
	append_log(r, a.event, "failed")
}

// False rejects the trace: the production order forbids the step.
advance :: proc(r: ^Run, event: evs.Launch_Event) -> bool {
	evs.launch_step(&r.phase, event) or_return
	if r.phase == .Corrected {
		append_log(r, r.event, "failed")
	}
	if r.phase == .Corrected || r.phase == .Kept {
		r.verdict = "idle"
	}
	return true
}

apply_step :: proc(r: ^Run, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Configure:
		configure(r, a)
	case .Offer:
		offer(r, a)
	case .Record:
		evs.launch_may_record(r.phase, false) or_return
		advance(r, .Recorded) or_return
		append_log(r, r.event, "dispatched")
	case .Stop:
		if evs.launch_may_record(r.phase, true) {
			append_log(r, r.event, "dispatched")
		} else {
			r.verdict = "stopped"
		}
	case .Spawn:
		advance(r, .Spawned) or_return
		append(&r.spawned, r.event)
	case .Spawn_Failed:
		advance(r, .Spawn_Failed) or_return
	case .Confirm:
		advance(r, .Confirmed) or_return
		append(&r.journaled, r.event)
	case .Absent:
		advance(r, .Absent) or_return
	case .Uncertain:
		advance(r, .Uncertain) or_return
		if a.journals {append(&r.journaled, r.event)}
	case .Crash:
		if a.journals && r.phase == .Started {append(&r.journaled, r.event)}
		r.phase = .Idle
		r.event, r.level, r.verdict, r.found = "", "none", "idle", ""
	}
	return true
}

phase_name :: proc(p: evs.Launch_Phase) -> string {
	switch p {
	case .Idle: return "idle"
	case .Recorded: return "recorded"
	case .Started: return "started"
	case .Kept: return "kept"
	case .Corrected: return "corrected"
	}
	return ""
}

joined :: proc(items: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for item in items {
		strings.write_string(&b, item)
		strings.write_byte(&b, ',')
	}
	return strings.to_string(b)
}

compare :: proc(r: ^Run, x: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	log := strings.builder_make(context.temp_allocator)
	for key, i in r.keys {
		strings.write_string(&log, key.event)
		strings.write_byte(&log, ':')
		strings.write_string(&log, r.kinds[i])
		strings.write_byte(&log, ',')
	}
	ok := q.check_field(diffs, "phase", x.phase, phase_name(r.phase))
	ok = q.check_field(diffs, "event", x.event, r.event) && ok
	ok = q.check_field(diffs, "granted", x.granted, r.granted) && ok
	ok = q.check_field(diffs, "mock", x.mock, r.mock) && ok
	ok = q.check_field(diffs, "level", x.level, r.level) && ok
	ok = q.check_field(diffs, "limit", x.limit, r.limit) && ok
	ok = q.check_field(diffs, "verdict", x.verdict, r.verdict) && ok
	ok = q.check_field(diffs, "found", x.found, r.found) && ok
	ok = q.check_field(diffs, "log", x.log, strings.to_string(log)) && ok
	ok = q.check_field(diffs, "spawned", x.spawned, joined(r.spawned[:])) && ok
	ok = q.check_field(diffs, "journaled", x.journaled, joined(r.journaled[:])) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return OPS[a.op]
}

cleanup :: proc(r: ^Run) {
	delete(r.keys)
	delete(r.kinds)
	delete(r.spawned)
	delete(r.journaled)
	r^ = {}
}

main :: proc() {
	driver := q.Driver(Run, Expected, Action) {
		name            = "events_agents",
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
