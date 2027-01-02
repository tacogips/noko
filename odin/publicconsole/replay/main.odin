package main

// ITF replay for odin/publicconsole/publicconsole.qnt. Every row decodes `inp`,
// runs the production decisions in the order the adapter calls them and
// compares every field of `s`.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import pc "../../../odin/publicconsole"

State :: struct {
	outcome:  string,
	entries:  int,
	shown:    int,
	revision: int,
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

query :: proc(name: string) -> pc.Query {
	switch name {
	case "instances": return .Instances
	case "instance": return .Instance
	case "overview": return .Overview
	}
	fail("DECODE query", name)
}

digest :: proc(value: int) -> (out: [32]u8) {
	out[0] = u8(value)
	return
}

step :: proc(state: ^State, inp: json.Object) {
	grant := pc.Grant_State{flag(inp, "composite"), flag(inp, "console"), flag(inp, "store")}
	caller := pc.Caller{flag(inp, "authenticated"), flag(inp, "readScope"), flag(inp, "live")}
	pinned := pc.Pin{revision = u64(integer(inp, "pinnedRow")), workflow = "report", plan_revision = digest(integer(inp, "pinnedPlan"))}
	current := pinned
	current.revision = u64(integer(inp, "liveRow"))
	current.plan_revision = digest(integer(inp, "livePlan"))
	facts := pc.Read_Facts {
		query = query(text(inp, "query")),
		sources = integer(inp, "sources"),
		store_ok = pc.list_complete(flag(inp, "storeOk"), false),
		max_revision = pc.latest(0, u64(integer(inp, "maxRevision"))),
		runs_ok = pc.run_current(pinned, current, digest(integer(inp, "receiptPlan"))),
	}
	entry := pc.admit(grant, caller)
	if entry == .Ok {state.entries += 1}
	state.shown, state.revision = 0, 0
	switch pc.classify(entry, facts) {
	case .Ok:
		revision, _ := pc.revision_of(facts.max_revision)
		state.outcome = "ok"
		state.shown = pc.shown(integer(inp, "rows"))
		state.revision = int(revision)
	case .Unauthenticated:
		state.outcome = "unauthenticated"
	case .Console_Unavailable:
		state.outcome = "unavailable"
	}
}

compare :: proc(state: State, want: json.Object, path: string, row: int) {
	same :=
		state.outcome == text(want, "outcome") &&
		state.entries == integer(want, "entries") &&
		state.shown == integer(want, "shown") &&
		state.revision == integer(want, "revision")
	if !same {
		fmt.eprintfln("MISMATCH %s row %d: outcome=%s entries=%d shown=%d revision=%d", path, row, state.outcome, state.entries, state.shown, state.revision)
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
	state := State{outcome = "none"}
	for entry, row in states {
		fields := object(entry, "state")
		if row > 0 {step(&state, object(fields["inp"], "inp"))}
		compare(state, object(fields["s"], "s"), path, row)
	}
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: replay TRACE...")}
	for path in os.args[1:] {replay(path)}
	fmt.println("replayed", len(os.args) - 1)
}
