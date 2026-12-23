// Replays Quint traces of tests/memory_defaults/defaults.qnt through the public
// production policy of odin/memoryrecordcli. Expected values come only from the
// trace. Run through the Raven runner or directly with trace paths.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import cli "../../../odin/memoryrecordcli"
import q "../../../vendor/raven/quint-odin"

OUTCOMES := [cli.Policy_Outcome]string {
	.Proceed          = "proceed",
	.Usage_Bad        = "bad",
	.Usage_Incomplete = "incomplete",
	.Unsafe_Home      = "unsafe-home",
	.Link             = "link",
	.Not_Found        = "not-found",
}
ROOTS := [cli.Root_Choice]string{.None = "none", .Explicit = "explicit", .Ambient = "ambient"}
DIRS := [cli.Dir_Effect]string{.None = "none", .Create = "create"}
DBS := [cli.Db_Effect]string{.None = "none", .Create = "create", .Use = "use"}
MODES := [cli.Payload_Mode]string{.None = "none", .Inline = "inline", .File = "file"}
ROOT_ARGS := [cli.Root_Arg]string{.Absent = "absent", .Absolute = "absolute", .Relative = "relative"}
SOURCES := [cli.Payload_Source]string{.Absent = "absent", .Inline = "inline", .File = "file", .Both = "both"}
OUTPUTS := [cli.Output_Format]string{.Absent = "absent", .Json = "json", .Text = "text"}

Action :: struct {
	op:            string,
	facts:         cli.Legacy_Facts,
	unsafe_home:   bool,
}

Sim :: struct {
	dirs, ambient_db, explicit_db: bool,
	decision:                      cli.Legacy_Decision,
	started:                       bool,
}

Expected :: struct {
	outcome, root, dir, db, payload: string,
	dirs, ambient_db, explicit_db:   bool,
}

runs: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

pick :: proc(names: [$E]string, text: string) -> (E, q.Decode_Error) {
	for name, value in names {
		if name == text {
			return value, nil
		}
	}
	return E(0), bad("input outside model")
}

text :: proc(r: q.Record, field: string) -> (string, q.Decode_Error) {
	return q.expect_string(q.field_value(r, field))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"world", "ask", "answer"}) or_return
	r := q.expect_record(q.field_value(row, "ask")) or_return
	q.require_exact_fields(r, {"op", "verb", "root", "home", "links", "payload", "output"}) or_return
	op := text(r, "op") or_return
	v.op = fmt.aprintf("%s", op, allocator = a)
	name := text(r, "verb") or_return
	verb, known := cli.verb_of(name)
	if !known {
		return {}, bad("unknown verb")
	}
	v.facts.verb = verb
	root := text(r, "root") or_return
	v.facts.root_arg = pick(ROOT_ARGS, root) or_return
	home := text(r, "home") or_return
	if home != "safe" && home != "unsafe" {
		return {}, bad("unknown home")
	}
	v.unsafe_home = home == "unsafe"
	v.facts.has_links = q.expect_bool(q.field_value(r, "links")) or_return
	source := text(r, "payload") or_return
	v.facts.payload = pick(SOURCES, source) or_return
	output := text(r, "output") or_return
	v.facts.output = pick(OUTPUTS, output) or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	world := q.expect_record(q.field_value(row, "world")) or_return
	q.require_exact_fields(world, {"dirs", "ambientDb", "explicitDb"}) or_return
	e.dirs = q.expect_bool(q.field_value(world, "dirs")) or_return
	e.ambient_db = q.expect_bool(q.field_value(world, "ambientDb")) or_return
	e.explicit_db = q.expect_bool(q.field_value(world, "explicitDb")) or_return
	r := q.expect_record(q.field_value(row, "answer")) or_return
	q.require_exact_fields(r, {"outcome", "root", "dir", "db", "payload"}) or_return
	outcome := text(r, "outcome") or_return
	root := text(r, "root") or_return
	dir := text(r, "dir") or_return
	db := text(r, "db") or_return
	payload := text(r, "payload") or_return
	e.outcome = fmt.aprintf("%s", outcome, allocator = a)
	e.root = fmt.aprintf("%s", root, allocator = a)
	e.dir = fmt.aprintf("%s", dir, allocator = a)
	e.db = fmt.aprintf("%s", db, allocator = a)
	e.payload = fmt.aprintf("%s", payload, allocator = a)
	return e, nil
}

apply_init :: proc(s: ^Sim, a: Action) -> bool {
	if a.op != "init" {
		return false
	}
	runs += 1
	s^ = {started = true}
	return true
}

apply_step :: proc(s: ^Sim, a: Action) -> bool {
	if !s.started || a.op != "ask" {
		return false
	}
	facts := a.facts
	facts.home = .Unsafe if a.unsafe_home else (.Ready if s.dirs else .Missing_Dirs)
	facts.db_exists = s.explicit_db if facts.root_arg == .Absolute else s.ambient_db
	d := cli.decide_legacy_policy(facts)
	s.decision = d
	s.dirs ||= d.dirs == .Create
	s.ambient_db ||= d.db == .Create && d.root == .Ambient
	s.explicit_db ||= d.db == .Create && d.root == .Explicit
	return true
}

compare :: proc(s: ^Sim, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	// The initial state records no decision.
	ok := true
	if e.outcome != "init" {
		d := s.decision
		ok = q.check_field(diffs, "outcome", e.outcome, OUTCOMES[d.outcome]) && ok
		ok = q.check_field(diffs, "root", e.root, ROOTS[d.root]) && ok
		ok = q.check_field(diffs, "dir_effect", e.dir, DIRS[d.dirs]) && ok
		ok = q.check_field(diffs, "db_effect", e.db, DBS[d.db]) && ok
		ok = q.check_field(diffs, "payload", e.payload, MODES[d.payload]) && ok
	}
	ok = q.check_field(diffs, "dirs", e.dirs, s.dirs) && ok
	ok = q.check_field(diffs, "ambient_db", e.ambient_db, s.ambient_db) && ok
	ok = q.check_field(diffs, "explicit_db", e.explicit_db, s.explicit_db) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(Sim, Expected, Action) {
		name            = "memorydefaults",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	if code := q.run_cli(driver); code != 0 {
		os.exit(code)
	}
	// An init-only prefix is a valid replay. The shrinker probes it, so the gate
	// rather than this runner requires every generated trace to hold a step.
	if runs == 0 {
		fmt.eprintln("no trace was replayed")
		os.exit(1)
	}
}
