// Replays traces of odin/appscreens/timeline/decide/follow.qnt through the
// follow procedures and compares the state after every step.
//
// usage: replay <trace.itf.json>...
//
// Exit 3 with "mismatch step=N field=NAME trace=PATH" when production differs
// from a trace; exit 1 when a trace cannot be replayed.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"

import rundecide ".."

fail :: proc(where_: string, what: string, args: ..any) -> ! {
	fmt.eprintf("replay %s: ", where_)
	fmt.eprintfln(what, ..args)
	os.exit(1)
}

MISMATCH :: 3

// Production differs from the trace; a trace that cannot be read is fail's.
mismatch :: proc(path: string, step: int, field: string) -> ! {
	fmt.eprintfln("mismatch step=%d field=%s trace=%s", step, field, path)
	os.exit(MISMATCH)
}

integer :: proc(where_: string, value: json.Value) -> u64 {
	#partial switch v in value {
	case json.Object:
		text, ok := v["#bigint"].(json.String)
		if !ok {break}
		n, parsed := strconv.parse_int(text, 10)
		if parsed && n >= 0 {return u64(n)}
	case json.Integer:
		if v >= 0 {return u64(v)}
	}
	fail(where_, "not a number")
}

flag :: proc(where_: string, value: json.Value) -> bool {
	v, ok := value.(json.Boolean)
	if !ok {fail(where_, "not a bool")}
	return bool(v)
}

play :: proc(path: string, states: json.Array) -> int {
	f := rundecide.follow_start()
	next := u64(1) // the next ticket
	posted := u64(0) // the ticket of the last post
	steps := 0
	for item, n in states {
		state, _ := item.(json.Object)
		name, _ := state["lastAction"].(json.String)
		where_ := fmt.tprintf("%s step %d %s", path, n, name)
		argument := integer(where_, state["argument"])
		if n > 0 {
			switch name {
			case "want":
				rundecide.follow_want(&f, argument)
			case "post", "refuse":
				// Neither changes wanted, so this is the key the model sends.
				key, due := rundecide.follow_due(&f)
				if !due {mismatch(path, n, "due")}
				if key != integer(where_, state["wanted"]) {mismatch(path, n, "key")}
				if name == "post" {
					rundecide.follow_posted(&f, next)
					posted = next
					next += 1
				}
			case "work", "openSource":
			case "deliver":
				rundecide.follow_outcome(&f, posted, argument == 1)
			case "data":
				rundecide.follow_data(&f, true)
			case "notice":
				rundecide.follow_data(&f, false)
			case:
				fail(where_, "unknown action")
			}
			steps += 1
		}
		wanted := integer(where_, state["wanted"])
		sent := integer(where_, state["sent"])
		known := flag(where_, state["known"])
		ticket := integer(where_, state["ticket"])
		held := flag(where_, state["held"])
		ready := flag(where_, state["ready"])
		want_due := ready && ticket == 0 && !held && (!known || wanted != sent)
		key, due := rundecide.follow_due(&f)
		if f.wanted != wanted {mismatch(path, n, "wanted")}
		if known && f.sent != sent {mismatch(path, n, "sent")}
		if f.known != known {mismatch(path, n, "known")}
		if f.ticket != ticket {mismatch(path, n, "ticket")}
		if f.held != held {mismatch(path, n, "held")}
		if f.ready != ready {mismatch(path, n, "ready")}
		if due != want_due {mismatch(path, n, "due")}
		if key != wanted {mismatch(path, n, "key")}
		if f.pending != integer(where_, state["asked"]) {mismatch(path, n, "pending")}
		free_all(context.temp_allocator)
	}
	return steps
}

main :: proc() {
	if len(os.args) < 2 {fail("usage", "replay <trace>...")}
	steps := 0
	for path in os.args[1:] {
		data, err := os.read_entire_file(path, context.allocator)
		value, jerr := json.parse(data, .JSON, true)
		if err != nil || jerr != .None {fail(path, "cannot read the trace")}
		root, _ := value.(json.Object)
		states, ok := root["states"].(json.Array)
		if !ok || len(states) < 2 {fail(path, "no states")}
		steps += play(path, states)
		json.destroy_value(value)
		delete(data)
	}
	fmt.printfln("replayed %d traces, %d steps", len(os.args) - 1, steps)
}
