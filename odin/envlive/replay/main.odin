package main

// ITF replay for odin/envlive/model.qnt. Every row decodes its inputs from
// `inp`, runs the public production transition and compares the reply, both
// published snapshots and both watermarks.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import live ".."

// The model ceiling. Production hosts keep the u64 maximum.
CEILING :: 3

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

names_of :: proc(code: int) -> (names: live.Names) {
	lists := [4][]string{{}, {"A"}, {"A", "b"}, {"C"}}
	if code < 0 || code >= len(lists) {fail("DECODE names code")}
	for name in lists[code] {
		if !live.names_add(&names, name) {fail("DECODE names")}
	}
	return
}

reason_name :: proc(reason: live.Reason) -> string {
	switch reason {
	case .None: return "ok"
	case .Invalid: return "invalid"
	case .Revoked: return "revoked"
	case .Missing: return "missing"
	case .Stale: return "stale"
	case .Changed_Binding: return "binding"
	case .Conflict: return "conflict"
	case .Exhausted: return "exhausted"
	case .Capacity: return "capacity"
	case .Resource: return "resource"
	}
	return ""
}

slot_matches :: proc(cache: live.Cache, identity: string, want: json.Object) -> bool {
	snapshot, found := live.inspect(cache, identity)
	if found != flag(want, "known") {return false}
	if !found {return true}
	return snapshot.published == names_of(integer(want, "published")) &&
		snapshot.seen_names == names_of(integer(want, "seenNames")) &&
		snapshot.generation == u64(integer(want, "generation")) &&
		snapshot.seen == u64(integer(want, "seen"))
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
	cache, made := live.create(2, CEILING)
	if !made {fail("create")}
	defer live.destroy(&cache)
	for state, row in states {
		fields := object(state, "state")
		outcome: live.Outcome
		reason := ""
		if row > 0 {
			inp := object(fields["inp"], "inp")
			switch text(inp, "op") {
			case "observe":
				target := text(inp, "target")
				observation := live.Observation {
					authority = flag(inp, "authority"),
					live = flag(inp, "live"),
					identity = target,
					revision = u64(max(integer(inp, "revision"), 0)),
					names = names_of(integer(inp, "names")),
				}
				// An invalid model row is a row for another identity.
				if !flag(inp, "valid") {observation.identity = "foreign"}
				observation.binding[0] = u8(integer(inp, "binding"))
				verb: live.Verb = .Status
				if text(inp, "command") == "reload" {verb = .Reload}
				outcome = live.apply(&cache, verb, target, observation)
				reason = reason_name(outcome.reason)
			case "restart":
				live.destroy(&cache)
				cache, made = live.create(2, CEILING)
				if !made {fail("create")}
			case "change":
			case:
				fail("DECODE op")
			}
		}
		want := object(fields["s"], "s")
		reply := object(want["reply"], "reply")
		same := reason == text(reply, "reason")
		if same && reason == "ok" {
			same = outcome.generation == u64(integer(reply, "generation")) && outcome.names == names_of(integer(reply, "names"))
		}
		same = same && slot_matches(cache, "alpha", object(want["alpha"], "alpha"))
		same = same && slot_matches(cache, "beta", object(want["beta"], "beta"))
		if !same {
			fmt.eprintfln("MISMATCH %s row %d: reason=%s generation=%d", path, row, reason, outcome.generation)
			os.exit(1)
		}
	}
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: replay TRACE...")}
	for path in os.args[1:] {replay(path)}
	fmt.println("replayed", len(os.args) - 1)
}
