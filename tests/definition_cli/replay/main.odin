// Replays Quint ITF traces through the public production selection decision.
// Cursor and revision fences are adapter bookkeeping.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import dc "../../../odin/definitioncli"

LIMIT :: 64

State :: struct {
	rows:     [dynamic]dc.Row,
	cursor:   [2]i64,
	revision: [2]i64,
}

NAMES := [2]string{"a", "b"}

number :: proc(v: json.Value) -> i64 {
	#partial switch x in v {
	case json.Integer:
		return i64(x)
	case json.Float:
		return i64(x)
	case json.Object:
		digits := x["#bigint"].(json.String) or_else ""
		n: i64
		for c in digits {
			if c < '0' || c > '9' {os.exit(2)}
			n = n * 10 + i64(c - '0')
		}
		return n
	}
	os.exit(2)
}

object :: proc(v: json.Value) -> json.Object {
	o, ok := v.(json.Object)
	if !ok {os.exit(2)}
	return o
}

array :: proc(v: json.Value) -> json.Array {
	a, ok := v.(json.Array)
	if !ok {os.exit(2)}
	return a
}

text :: proc(v: json.Value) -> string {
	s, ok := v.(json.String)
	if !ok {os.exit(2)}
	return s
}

slot :: proc(wf: string) -> int {
	for name, i in NAMES {
		if name == wf {return i}
	}
	os.exit(2)
}

fail :: proc(path: string, step: int, field: string) -> ! {
	fmt.printfln("STATE_MISMATCH trace=%s step=%d field=%s", path, step, field)
	os.exit(1)
}

append_version :: proc(state: ^State, owner: int, expected: i64) -> (status: string, result: i64) {
	if expected != state.revision[owner] {return "Stale", 0}
	next := state.revision[owner] + 1
	if !dc.push(&state.rows, NAMES[owner], state.cursor[owner], next) {return "Refused", 0}
	state.cursor[owner], state.revision[owner] = next, next
	return "Applied", next
}

apply_event :: proc(state: ^State, event: json.Object, out: []i64) -> (status: string, count: int) {
	op := text(event["op"])
	owner := slot(text(event["wf"]))
	wf := NAMES[owner]
	arg, expected := number(event["arg"]), number(event["expected"])
	switch op {
	case "append":
		applied, value := append_version(state, owner, expected)
		if value != 0 {
			out[0] = value
			return applied, 1
		}
		return applied, 0
	case "move":
		if _, found := dc.find(state.rows[:], wf, arg, .Listed); !found {return "Missing", 0}
		state.cursor[owner] = arg
		state.revision[owner] += 1
		return "Applied", 0
	case "retain":
		if arg == state.cursor[owner] || !dc.unlist(state.rows[:], wf, arg) {return "Missing", 0}
		state.revision[owner] += 1
		return "Applied", 0
	case "lookup":
		scope: dc.Scope = .Owned if text(event["scope"]) == "Owned" else .Listed
		index, found := dc.find(state.rows[:], wf, arg, scope)
		if !found {return "Missing", 0}
		out[0] = state.rows[index].sequence
		return "Found", 1
	case "page":
		if expected < 1 || expected > i64(len(out)) {os.exit(2)}
		taken, found := dc.page(state.rows[:], wf, arg, out[:expected])
		if !found {return "UnknownCursor", 0}
		return "Found", taken
	case "fail":
		return "Failed", 0
	case "restart":
		return "Applied", 0
	}
	os.exit(2)
}

check_flows :: proc(state: ^State, observed: json.Object, path: string, step: int) {
	pairs := array(object(observed["flows"])["#map"])
	for pair in pairs {
		p := array(pair)
		owner := slot(text(p[0]))
		want := object(p[1])
		listed := array(want["listed"])
		out: [LIMIT]i64
		count, _ := dc.page(state.rows[:], NAMES[owner], 0, out[:])
		if count != len(listed) {fail(path, step, "listed")}
		for item, i in listed {
			if out[count - 1 - i] != number(item) {fail(path, step, "listed")}
		}
		for item in array(want["owned"]) {
			if _, found := dc.find(state.rows[:], NAMES[owner], number(item), .Owned); !found {fail(path, step, "owned")}
		}
		if state.cursor[owner] != number(want["cursor"]) {fail(path, step, "cursor")}
		if state.revision[owner] != number(want["revision"]) {fail(path, step, "revision")}
	}
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file_from_path(path, context.allocator)
	if read_err != nil {os.exit(2)}
	document, err := json.parse(data, parse_integers = true)
	if err != .None {os.exit(2)}
	states := array(object(document)["states"])
	if len(states) == 0 {os.exit(2)}
	state: State
	for item, step in states {
		observed := object(item)
		event := object(observed["observed"])
		if step == 0 {
			if text(event["op"]) != "init" {os.exit(2)}
			for name, owner in NAMES {
				if !dc.push(&state.rows, name, 0, 1) {os.exit(2)}
				state.cursor[owner], state.revision[owner] = 1, 1
			}
		} else {
			out: [LIMIT]i64
			status, count := apply_event(&state, event, out[:])
			if status != text(event["status"]) {fail(path, step, "status")}
			result := array(event["result"])
			if count != len(result) {fail(path, step, "result")}
			for value, i in result {
				if out[i] != number(value) {fail(path, step, "result")}
			}
		}
		check_flows(&state, observed, path, step)
	}
	delete(state.rows)
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	// Traces are few and small, the process owns them until exit.
	for path in os.args[1:] {replay(path)}
	fmt.printfln("replayed %d traces", len(os.args) - 1)
}
