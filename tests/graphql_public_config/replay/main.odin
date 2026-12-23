package main

// ITF replay for tests/graphql_public_config/public_config.qnt. Every row
// decodes `inp`, runs the production decisions in the order the dispatcher
// calls them and compares every field of `s`.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import lw "../../../odin/localweb"

Runner :: struct {
	attempt:  lw.Graphql_Attempt,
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

admit :: proc(run: ^Runner) {
	run^ = {}
	if !lw.graphql_head(&run.attempt, true, 0, 1) || !lw.graphql_dispatch(&run.attempt, true, true) {
		fail("DECODE start")
	}
}

step :: proc(run: ^Runner, inp: json.Object) {
	switch text(inp, "op") {
	case "reset":
		admit(run)
	case "write":
		own := lw.Graphql_Authority{field = text(inp, "granted"), scope = scope(inp, "held"), write = flag(inp, "writeGrant")}
		resource := flag(inp, "resource")
		run.accepted = lw.graphql_authority_allows(own, text(inp, "asked"), scope(inp, "need"), true, resource) &&
			lw.graphql_write(&run.attempt, own.scope, own.write, resource, flag(inp, "sized"), flag(inp, "same"), flag(inp, "live"))
	case:
		fail("DECODE op")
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
	admit(&run)
	for state, row in states {
		fields := object(state, "state")
		if row > 0 {step(&run, object(fields["inp"], "inp"))}
		want := object(fields["s"], "s")
		if int(run.attempt.writes) != integer(want, "writes") || run.accepted != flag(want, "accepted") {
			fmt.eprintfln("MISMATCH %s row %d: writes=%d accepted=%v", path, row, run.attempt.writes, run.accepted)
			os.exit(1)
		}
	}
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: replay TRACE...")}
	for path in os.args[1:] {replay(path)}
	fmt.println("replayed", len(os.args) - 1)
}
