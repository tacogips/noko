package main

// ITF replay for tests/graphql_dispatch/dispatch.qnt. Every row decodes `inp`,
// runs the production decisions in the order the dispatcher calls them and
// compares every field of `s`.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import lw "../../../odin/localweb"

Runner :: struct {
	attempt:  lw.Graphql_Attempt,
	effects:  int,
	accepted: bool,
}

fail :: proc(text: string, detail: string = "") -> ! {
	fmt.eprintln(text, detail)
	os.exit(1)
}

integer :: proc(obj: json.Object, key: string) -> int {
	#partial switch v in obj[key] {
	case json.Object:
		digits, ok := v["#bigint"].(json.String)
		if ok {
			value, parsed := strconv.parse_int(digits)
			if parsed {return value}
		}
	case json.Integer:
		return int(v)
	}
	fail("DECODE integer", key)
}

text :: proc(obj: json.Object, key: string) -> string {
	v, ok := obj[key].(json.String)
	if !ok {fail("DECODE string", key)}
	return v
}

flag :: proc(obj: json.Object, key: string) -> bool {
	v, ok := obj[key].(json.Boolean)
	if !ok {fail("DECODE boolean", key)}
	return v
}

object :: proc(value: json.Value, what: string) -> json.Object {
	v, ok := value.(json.Object)
	if !ok {fail("DECODE object", what)}
	return v
}

scope :: proc(obj: json.Object, key: string) -> lw.Graphql_Scope {
	value := integer(obj, key)
	if value < 0 || value > int(lw.Graphql_Scope.Admin) {fail("DECODE scope", key)}
	return lw.Graphql_Scope(value)
}

step :: proc(run: ^Runner, inp: json.Object) {
	a := &run.attempt
	live := flag(inp, "live")
	target := u64(integer(inp, "target"))
	switch text(inp, "op") {
	case "dispatch":
		run.accepted = lw.graphql_dispatch(a, true, live)
		return
	case "issue":
		allowed := lw.graphql_allows(scope(inp, "scope"), scope(inp, "need"), false, false, flag(inp, "resource"))
		run.accepted = lw.graphql_slot_issue(a, allowed, live, target)
		return
	case "consume":
		run.accepted = lw.graphql_slot_consume(a, u8(integer(inp, "slot")), live, target)
	case "field":
		slot := a.slots
		run.accepted = lw.graphql_slot_issue(a, true, live, target) && lw.graphql_slot_consume(a, slot, live, target)
	case "write":
		run.accepted = lw.graphql_write(a, scope(inp, "scope"), flag(inp, "grant"), flag(inp, "resource"), flag(inp, "sized"), flag(inp, "same"), live)
	case "read":
		run.accepted = lw.graphql_read(a, flag(inp, "resource"))
	case:
		fail("DECODE op")
	}
	if run.accepted {run.effects += 1}
}

phase_name :: proc(phase: lw.Graphql_Phase) -> string {
	#partial switch phase {
	case .Receiving: return "receiving"
	case .Dispatched: return "dispatched"
	case .Refused: return "refused"
	}
	return ""
}

compare :: proc(run: ^Runner, want: json.Object, path: string, row: int) {
	a := run.attempt
	same :=
		phase_name(a.phase) == text(want, "phase") &&
		int(a.slots) == integer(want, "slots") &&
		int(a.used) == integer(want, "used") &&
		int(a.writes) == integer(want, "writes") &&
		int(a.reads) == integer(want, "reads") &&
		run.effects == integer(want, "effects") &&
		run.accepted == flag(want, "accepted")
	if !same {
		fmt.eprintfln("MISMATCH %s row %d: phase=%s slots=%d used=%d writes=%d reads=%d effects=%d accepted=%v", path, row, phase_name(a.phase), a.slots, a.used, a.writes, a.reads, run.effects, run.accepted)
		os.exit(1)
	}
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {fail("DECODE read", path)}
	defer delete(data)
	value, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {fail("DECODE json", path)}
	defer json.destroy_value(value)
	states, ok := object(value, "trace")["states"].(json.Array)
	if !ok || len(states) < 2 {fail("DECODE states", path)}
	run: Runner
	if !lw.graphql_head(&run.attempt, true, 0, 1) {fail("DECODE start", path)}
	for state, row in states {
		fields := object(state, "state")
		if row > 0 {step(&run, object(fields["inp"], "inp"))}
		compare(&run, object(fields["s"], "s"), path, row)
	}
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: replay TRACE...")}
	for path in os.args[1:] {replay(path)}
	fmt.println("replayed", len(os.args) - 1)
}
