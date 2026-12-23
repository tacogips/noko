// Replays Quint traces of odin/nodecatalog/model.qnt through the public
// production decisions. The implementation is driven from the action inputs
// alone. Phase, selected scopes, error, seen package keys, sorted IDs, source
// masks and executable support are compared after every step.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import nc ".."

// Byte-sorted, so a model code order is the production order.
IDS := [6]string{"agent", "fail", "literal", "pass", "tools/mail", "zeta"}
QUERIES := [6]string{"", "ass", "a", "mail", "ail", "Pass"}
NAMES := [2]string{"mail", "post"}
DIRECTORIES := [2]string{"d0", "d1"}

Action :: struct {
	op:      string,
	a, b, c: int,
}

Expected :: struct {
	phase, err:     string,
	sides, support: [dynamic]bool,
	ids, masks:     [dynamic]int,
	seen:           [dynamic]int,
}

Replay_State :: struct {
	collector: nc.Collector,
	started:   bool,
}

steps, runs: int

num :: proc(r: q.Record, field: string) -> (int, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), int)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "a", "b", "c"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.a = num(r, "a") or_return
	v.b = num(r, "b") or_return
	v.c = num(r, "c") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"phase", "err", "verb", "scope", "query", "rows", "seen", "sides"}) or_return
	e.phase = q.expect_string(q.field_value(r, "phase")) or_return
	e.err = q.expect_string(q.field_value(r, "err")) or_return
	e.sides = make([dynamic]bool, a)
	e.support = make([dynamic]bool, a)
	e.ids = make([dynamic]int, a)
	e.masks = make([dynamic]int, a)
	e.seen = make([dynamic]int, a)
	sides := q.expect_list(q.field_value(r, "sides")) or_return
	for x in sides {
		append(&e.sides, q.expect_bool(x) or_return)
	}
	seen := q.expect_list(q.field_value(r, "seen")) or_return
	for x in seen {
		append(&e.seen, q.expect_int(x, int) or_return)
	}
	rows := q.expect_list(q.field_value(r, "rows")) or_return
	for x in rows {
		row_record := q.expect_record(x) or_return
		q.require_exact_fields(row_record, {"id", "mask", "exec"}) or_return
		append(&e.ids, num(row_record, "id") or_return)
		append(&e.masks, num(row_record, "mask") or_return)
		append(&e.support, q.expect_bool(q.field_value(row_record, "exec")) or_return)
	}
	return e, nil
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {
		return false
	}
	runs += 1
	nc.destroy(&s.collector)
	s.started = true
	return true
}

code_of :: proc(names: []string, name: string) -> int {
	for value, i in names {
		if value == name {
			return i
		}
	}
	return -1
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {
		return false
	}
	steps += 1
	c := &s.collector
	switch a.op {
	case "start":
		if c.phase == .Idle {
			nc.begin(c, {
				action = a.a == 0 ? nc.Action.List : nc.Action.Search,
				scope = nc.Scope(a.b),
				query = QUERIES[a.c / 2],
				refresh = a.c % 2 == 1,
			})
		}
	case "builtin":
		kinds := [4]string{nc.kind_id(.Literal), nc.kind_id(.Pass), nc.kind_id(.Fail), nc.kind_id(.Agent)}
		nc.add(c, kinds[a.a], .Builtin)
	case "declare":
		side := nc.Side(a.a)
		if nc.selects(c.request.scope, side) {
			nc.add(c, IDS[a.b], side == .User ? .User_Workflow : .Project_Workflow)
		}
	case "store":
		if nc.selects(c.request.scope, nc.Side(a.a)) {
			if err := nc.store_decision(c.request.action, a.b == 1); err != .None {
				nc.fail(c, err)
			}
		}
	case "record":
		if c.request.action == .List {
			contribute, err := nc.record_decision(a.a & 1 != 0, a.a & 2 != 0, a.a & 4 != 0, a.a & 8 != 0)
			if err != .None {
				nc.fail(c, err)
			} else if contribute {
				nc.add(c, IDS[a.b], .Store)
			}
		}
	case "pkg":
		nc.add_package(c, "r", NAMES[a.a], DIRECTORIES[a.b], {IDS[a.c]})
	case "broken":
		nc.fail(c, a.a == 0 ? .Invalid_Workflow : .Unsafe_Path)
	case "finish":
		nc.finish(c)
	case "reset":
		nc.destroy(c)
	case:
		return false
	}
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	c := &s.collector
	sides := [2]bool{false, false}
	if c.phase != .Idle {
		sides = {nc.selects(c.request.scope, .User), nc.selects(c.request.scope, .Project)}
	}
	ids := make([dynamic]int, context.temp_allocator)
	masks := make([dynamic]int, context.temp_allocator)
	support := make([dynamic]bool, context.temp_allocator)
	seen := make([dynamic]int, context.temp_allocator)
	for row in c.rows {
		append(&ids, code_of(IDS[:], row.id))
		mask := 0
		for source in nc.Source {
			if source in row.sources {
				mask += 1 << uint(source)
			}
		}
		append(&masks, mask)
		append(&support, nc.support(row.sources) == .Executable)
	}
	for key in c.packages {
		append(&seen, code_of(NAMES[:], key.name) * 10 + code_of(DIRECTORIES[:], key.directory))
	}
	ok := q.check_field(diffs, "phase", e.phase, fmt.tprint(c.phase))
	ok = q.check_field(diffs, "err", e.err, fmt.tprint(c.error)) && ok
	ok = q.check_list(diffs, "sides", e.sides[:], sides[:]) && ok
	ok = q.check_list(diffs, "ids", e.ids[:], ids[:]) && ok
	ok = q.check_list(diffs, "masks", e.masks[:], masks[:]) && ok
	ok = q.check_list(diffs, "support", e.support[:], support[:]) && ok
	ok = q.check_list(diffs, "seen", e.seen[:], seen[:]) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	nc.destroy(&s.collector)
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "nodecatalog", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {
		os.exit(code)
	}
	// The shrinker probes a valid init-only prefix as a passing control, so zero
	// transitions is not a failure here. mutants.py requires every full trace to
	// replay all of its transitions, using the count printed below.
	if runs == 0 {
		os.exit(1)
	}
	fmt.printfln("nodecatalog transitions=%d", steps)
}
