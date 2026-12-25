// Feeds every event of confirm.qnt traces to confirm_step and compares the whole
// record and the send decision after each step.
//
// usage: replay <trace.itf.json>...
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import decide ".."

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
		n, parsed := strconv.parse_u64(text, 10)
		if parsed {return n}
	case json.Integer:
		return u64(v)
	}
	fail(where_, "not a number")
}

text_of :: proc(where_: string, value: json.Value) -> string {
	text, ok := value.(json.String)
	if !ok {fail(where_, "not a string")}
	return text
}

boolean :: proc(where_: string, value: json.Value) -> bool {
	b, ok := value.(json.Boolean)
	if !ok {fail(where_, "not a boolean")}
	return b
}

kind_of :: proc(where_, name: string) -> decide.Confirm_Event_Kind {
	switch name {
	case "arm": return .Arm
	case "shown": return .Shown
	case "confirm": return .Confirm
	case "back": return .Back
	case "data": return .Data
	case "posted": return .Posted
	case "refused": return .Refused
	case "outcome": return .Outcome
	}
	fail(where_, "unknown event %q", name)
}

phase_name :: proc(phase: decide.Confirm_Phase) -> string {
	switch phase {
	case .Idle: return "Idle"
	case .Armed: return "Armed"
	case .Ready: return "Ready"
	case .Sent: return "Sent"
	}
	return ""
}

compare :: proc(where_: string, c: decide.Confirm, send: bool, state: json.Object) {
	want, ok := state["c"].(json.Object)
	if !ok {fail(where_, "no record")}
	if phase_name(c.phase) != text_of(where_, want["phase"]) ||
	   c.run != integer(where_, want["run"]) ||
	   c.ticket != integer(where_, want["ticket"]) {
		fail(where_, "production %v, model %v", c, want)
	}
	if send != boolean(where_, state["sent"]) {fail(where_, "send is %v", send)}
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
		c: decide.Confirm
		for item, n in states {
			state, _ := item.(json.Object)
			where_ := fmt.tprintf("%s step %d", path, n)
			send := false
			if n > 0 {
				event, _ := state["ev"].(json.Object)
				e := decide.Confirm_Event {
					kind   = kind_of(where_, text_of(where_, event["kind"])),
					run    = integer(where_, event["run"]),
					ticket = integer(where_, event["ticket"]),
					live   = boolean(where_, event["live"]),
				}
				c, send = decide.confirm_step(c, e)
				steps += 1
			}
			compare(where_, c, send, state)
		}
		json.destroy_value(value)
		delete(data)
	}
	fmt.printfln("replayed %d traces, %d steps", len(os.args) - 1, steps)
}
