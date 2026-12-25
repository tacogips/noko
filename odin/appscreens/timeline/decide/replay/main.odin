// Replays traces of odin/appscreens/timeline/decide/follow.qnt through the
// follow procedures and compares the state after every step.
//
// usage: replay <trace.itf.json>...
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
			case "post":
				_, due := rundecide.follow_due(&f)
				if !due {fail(where_, "nothing is due")}
				rundecide.follow_posted(&f, next)
				next += 1
			case "refuse":
				_, due := rundecide.follow_due(&f)
				if !due {fail(where_, "nothing is due")}
			case "work", "openSource":
			case "deliver":
				rundecide.follow_outcome(&f, f.ticket, argument == 1)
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
		_, due := rundecide.follow_due(&f)
		if f.wanted != wanted || (known && f.sent != sent) || f.known != known || f.ticket != ticket ||
		   f.held != held || f.ready != ready || due != want_due {
			fail(where_, "state %v due %v differs", f, due)
		}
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
