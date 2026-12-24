// Replays Quint ITF traces of the import batch rule through the public
// production grammar and decision.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import wc "../../../odin/workflowcli"

IDS := [2]string{"alpha", "beta"}

Entry :: struct {
	present, live, claimed: bool,
	revision:               i64,
}

fail :: proc(path: string, step: int, field: string) -> ! {
	fmt.printfln("STATE_MISMATCH trace=%s step=%d field=%s", path, step, field)
	os.exit(1)
}

number :: proc(v: json.Value) -> i64 {
	#partial switch x in v {
	case json.Integer:
		return i64(x)
	case json.Float:
		return i64(x)
	case json.Object:
		digits := x["#bigint"].(json.String) or_else ""
		n, ok := strconv.parse_i64(digits, 10)
		if !ok {os.exit(2)}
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

flag :: proc(v: json.Value) -> bool {
	b, ok := v.(json.Boolean)
	if !ok {os.exit(2)}
	return bool(b)
}

slot :: proc(id: string) -> int {
	for known, i in IDS {
		if known == id {return i}
	}
	os.exit(2)
}

outcome_name :: proc(outcome: wc.Import_Outcome, admitted, crash: bool) -> string {
	if admitted {
		return "Interrupted" if crash else "Admitted"
	}
	switch outcome {
	case .Repeated:
		return "Repeated"
	case .Ownership:
		return "Ownership"
	case .Deleted:
		return "Deleted"
	case .Exists:
		return "Exists"
	case .Create, .Overwrite:
	}
	return "Unexpected"
}

apply :: proc(entries: ^[2]Entry, event: json.Object) -> (outcome: string, at: int) {
	batch := array(event["batch"])
	switch text(event["op"]) {
	case "import":
		args := make([dynamic]string)
		append(&args, "import")
		for item in batch {append(&args, text(item))}
		if flag(event["overwrite"]) {append(&args, "--overwrite")}
		request, refusal, _ := wc.parse(args[:], context.allocator)
		if refusal != .None {os.exit(2)}
		facts := make([]wc.Import_Facts, len(request.paths))
		for id, i in request.paths {
			e := entries[slot(id)]
			facts[i] = {present = e.present, live = e.live, user_owned = e.present, claimed = e.claimed}
			for earlier in request.paths[:i] {
				if earlier == id {facts[i].repeated = true}
			}
		}
		decided, index, admitted := wc.import_plan(facts, request.overwrite)
		crash := flag(event["crash"])
		if admitted && !crash {
			for id in request.paths {
				e := &entries[slot(id)]
				e^ = {present = true, live = true, revision = e.revision + 1}
			}
		}
		return outcome_name(decided, admitted, crash), index
	case "delete":
		e := &entries[slot(text(batch[0]))]
		e.live = false
		e.revision += 1
		return "Admitted", -1
	case "claim":
		entries[slot(text(batch[0]))].claimed = true
		return "Admitted", -1
	}
	os.exit(2)
}

check_entries :: proc(entries: [2]Entry, observed: json.Object, path: string, step: int) {
	pairs := array(object(observed["entries"])["#map"])
	if len(pairs) != len(IDS) {fail(path, step, "entries")}
	for pair in pairs {
		p := array(pair)
		e := entries[slot(text(p[0]))]
		want := object(p[1])
		if e.present != flag(want["present"]) {fail(path, step, "present")}
		if e.live != flag(want["live"]) {fail(path, step, "live")}
		if e.claimed != flag(want["claimed"]) {fail(path, step, "claimed")}
		if e.revision != number(want["revision"]) {fail(path, step, "revision")}
	}
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file_from_path(path, context.allocator)
	if read_err != nil {os.exit(2)}
	document, err := json.parse(data, parse_integers = true)
	if err != .None {os.exit(2)}
	states := array(object(document)["states"])
	if len(states) < 2 {os.exit(2)}
	entries: [2]Entry
	check_entries(entries, object(states[0]), path, 0)
	for step in 1 ..< len(states) {
		observed := object(states[step])
		event := object(observed["observed"])
		outcome, at := apply(&entries, event)
		if outcome != text(event["outcome"]) {fail(path, step, "outcome")}
		if i64(at) != number(event["at"]) {fail(path, step, "at")}
		check_entries(entries, observed, path, step)
	}
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	for path in os.args[1:] {
		replay(path)
	}
	fmt.printfln("replayed %d traces", len(os.args) - 1)
}
