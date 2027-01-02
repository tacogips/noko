// Feeds every event of ask.qnt traces to ask_step and compares ticket, asked and
// the post decision after each step.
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
import fence ".."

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

main :: proc() {
	if len(os.args) < 2 {fail("usage", "replay <trace>...")}
	steps := 0
	for path in os.args[1:] {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {fail(path, "cannot read the trace")}
		value, jerr := json.parse(data, .JSON, true)
		if jerr != .None {fail(path, "cannot parse the trace")}
		root, _ := value.(json.Object)
		states, ok := root["states"].(json.Array)
		if !ok || len(states) < 2 {fail(path, "no states")}
		a: fence.Ask
		for item, n in states {
			state, _ := item.(json.Object)
			where_ := fmt.tprintf("%s step %d", path, n)
			post := false
			if n > 0 {
				event, _ := state["ev"].(json.Object)
				kind := text_of(where_, event["kind"])
				e := fence.Ask_Event {
					key    = integer(where_, event["key"]),
					shown  = boolean(where_, event["shown"]),
					ticket = integer(where_, event["ticket"]),
					done   = boolean(where_, event["done"]),
				}
				switch kind {
				case "need": e.kind = .Need
				case "posted": e.kind = .Posted
				case "outcome": e.kind = .Outcome
				case "none":
				case: fail(where_, "unknown event %q", kind)
				}
				if kind != "none" {
					a, post = fence.ask_step(a, e)
					steps += 1
				}
			}
			want, wok := state["a"].(json.Object)
			if !wok {fail(where_, "no record")}
			if a.ticket != integer(where_, want["ticket"]) {mismatch(path, n, "ticket")}
			if a.asked != integer(where_, want["asked"]) {mismatch(path, n, "asked")}
			if post != boolean(where_, state["post"]) {mismatch(path, n, "post")}
		}
		json.destroy_value(value)
		delete(data)
	}
	fmt.printfln("replayed %d traces, %d steps", len(os.args) - 1, steps)
}
