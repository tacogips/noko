// Replays Quint ITF traces through the public production decisions. Records and
// batch atomicity are adapter bookkeeping. The catalog tests and the process
// tests cover their durable form.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import de "../../../odin/definitionedit"
import dr "../../../odin/definitionretention"

CAPACITY :: 32

Sequences :: struct {
	values: [CAPACITY]i64,
	count:  int,
}

Flow :: struct {
	branch:   Sequences,
	index:    int,
	revision: i64,
}

Record :: struct {
	used:                               bool,
	wf:                                 string,
	keep, version, revision:            i64,
	removed:                            Sequences,
	out_version, out_revision:          i64,
}

State :: struct {
	flows:   [2]Flow,
	pins:    [2]Sequences,
	records: [8]Record,
}

Outcome :: struct {
	status:                    string,
	removed:                   Sequences,
	out_version, out_revision: i64,
}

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

text :: proc(v: json.Value) -> string {
	s, ok := v.(json.String)
	if !ok {os.exit(2)}
	return s
}

pairs :: proc(v: json.Value) -> json.Array {
	a, ok := object(v)["#map"].(json.Array)
	if !ok {os.exit(2)}
	return a
}

slot :: proc(wf: string) -> int {
	return 0 if wf == "a" else 1
}

sequences :: proc(v: json.Value) -> (s: Sequences) {
	items, ok := v.(json.Array)
	if !ok || len(items) > CAPACITY {os.exit(2)}
	for item, i in items {s.values[i] = number(item)}
	s.count = len(items)
	return
}

load_flow :: proc(v: json.Value) -> Flow {
	o := object(v)
	return {branch = sequences(o["branch"]), index = int(number(o["index"])), revision = number(o["revision"])}
}

fail :: proc(path: string, step: int, field: string) -> ! {
	fmt.printfln("STATE_MISMATCH trace=%s step=%d field=%s", path, step, field)
	os.exit(1)
}

append_all :: proc(to: ^Sequences, values: []i64) {
	if to.count + len(values) > CAPACITY {os.exit(2)}
	for value in values {
		to.values[to.count] = value
		to.count += 1
	}
}

// Decide on a copy. next changes only when the decision applies.
plan :: proc(flow: Flow, pins: Sequences, keep, version, revision: i64) -> (next: Flow, outcome: Outcome) {
	current, pinned := flow, pins
	d := dr.decide(current.branch.values[:current.branch.count], current.index, current.revision, {version, revision}, pinned.values[:pinned.count], int(keep), context.allocator)
	defer dr.release(&d)
	next = flow
	switch d.status {
	case .Applied:
		outcome.status = "Applied"
		next = {index = d.index, revision = d.revision}
		append_all(&next.branch, d.survivors)
		append_all(&outcome.removed, d.removed)
		outcome.out_version, outcome.out_revision = d.version, d.revision
	case .Unchanged: outcome.status = "Unchanged"
	case .Stale: outcome.status = "Stale"
	case .Full: outcome.status = "Full"
	case .Invalid: outcome.status = "Invalid"
	case .Out_Of_Memory: outcome.status = "Out_Of_Memory"
	}
	return
}

edit :: proc(flow: ^Flow, action: de.Action) -> (outcome: Outcome) {
	d := de.decide(flow.branch.values[:flow.branch.count], flow.index, flow.revision, action, {flow.branch.values[flow.index], flow.revision})
	#partial switch d.status {
	case .Applied:
	case .Empty:
		outcome.status = "Empty"
		return
	case:
		os.exit(2)
	}
	if d.count > CAPACITY {os.exit(2)}
	if action == .Update {flow.branch.values[d.index] = d.version}
	flow.branch.count, flow.index, flow.revision = d.count, d.index, d.revision
	return {status = "Applied", out_version = d.version, out_revision = d.revision}
}

apply :: proc(state: ^State, event: json.Object) -> Outcome {
	op, wf := text(event["op"]), text(event["wf"])
	keep, version, revision := number(event["keep"]), number(event["version"]), number(event["revision"])
	request := int(number(event["request"]))
	if request < 0 || request >= len(state.records) {os.exit(2)}
	owner := slot(wf)
	switch op {
	case "update": return edit(&state.flows[owner], .Update)
	case "undo": return edit(&state.flows[owner], .Undo)
	case "restart": return {status = "Applied"}
	case "fail": return {status = "Failed"}
	case "preview":
		_, outcome := plan(state.flows[owner], state.pins[owner], keep, version, revision)
		return outcome
	case "cleanup":
		r := state.records[request]
		if r.used {
			if r.wf == wf && r.keep == keep && r.version == version && r.revision == revision {
				return {"Replayed", r.removed, r.out_version, r.out_revision}
			}
			return {status = "Conflict"}
		}
		next, outcome := plan(state.flows[owner], state.pins[owner], keep, version, revision)
		if outcome.status == "Applied" {
			state.flows[owner] = next
			state.records[request] = {true, wf, keep, version, revision, outcome.removed, outcome.out_version, outcome.out_revision}
		}
		return outcome
	case "batch":
		first, one := plan(state.flows[0], state.pins[0], keep, version, revision)
		second, two := plan(state.flows[1], state.pins[1], keep, number(event["otherVersion"]), number(event["otherRevision"]))
		if one.status == "Stale" || two.status == "Stale" {return {status = "Stale"}}
		state.flows[0], state.flows[1] = first, second
		both := Outcome{status = "Applied", removed = one.removed}
		append_all(&both.removed, two.removed.values[:two.removed.count])
		return both
	}
	os.exit(2)
}

same :: proc(left, right: Sequences) -> bool {
	if left.count != right.count {return false}
	for i in 0 ..< left.count {
		if left.values[i] != right.values[i] {return false}
	}
	return true
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file_from_path(path, context.allocator)
	if read_err != nil {os.exit(2)}
	document, err := json.parse(data, parse_integers = true)
	if err != .None {os.exit(2)}
	states, ok := object(document)["states"].(json.Array)
	if !ok || len(states) == 0 {os.exit(2)}
	state: State
	for item, step in states {
		observed := object(item)
		event := object(observed["observed"])
		if step == 0 {
			if text(event["op"]) != "init" {os.exit(2)}
			for pair in pairs(observed["flows"]) {
				p := pair.(json.Array)
				state.flows[slot(text(p[0]))] = load_flow(p[1])
			}
			for pair in pairs(observed["pins"]) {
				p := pair.(json.Array)
				state.pins[slot(text(p[0]))] = sequences(p[1])
			}
		} else {
			outcome := apply(&state, event)
			if outcome.status != text(event["status"]) {fail(path, step, "status")}
			if !same(outcome.removed, sequences(event["removed"])) {fail(path, step, "removed")}
			if outcome.out_version != number(event["outVersion"]) {fail(path, step, "version")}
			if outcome.out_revision != number(event["outRevision"]) {fail(path, step, "revision")}
		}
		for pair in pairs(observed["flows"]) {
			p := pair.(json.Array)
			want := load_flow(p[1])
			have := state.flows[slot(text(p[0]))]
			if have.index != want.index {fail(path, step, "cursor")}
			if !same(have.branch, want.branch) {fail(path, step, "survivors")}
			if have.revision != want.revision {fail(path, step, "revision")}
		}
		used := 0
		for r in state.records {if r.used {used += 1}}
		if used != len(pairs(observed["records"])) {fail(path, step, "record")}
	}
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	// Traces are few and small, the process owns them until exit.
	for path in os.args[1:] {replay(path)}
	fmt.printfln("replayed %d traces", len(os.args) - 1)
}
