// Replays Quint ITF traces through the public production decision. Receipts,
// grants and audit counts are adapter bookkeeping. The catalog tests and the
// process tests cover their durable form.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import de "../../../odin/definitionedit"

// Adapter mutants: wrong_owner and double_publication.
MUTANT :: #config(REPLAY_MUTANT, "")

Flow :: struct {
	branch:   [64]i64,
	count:    int,
	index:    int,
	revision: i64,
}

Receipt :: struct {
	used:                   bool,
	wf, kind:               string,
	version, revision:      i64,
	out_version, out_revision: i64,
}

State :: struct {
	flows:    [2]Flow,
	author:   bool,
	receipts: [16]Receipt,
	audit:    i64,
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

load_flow :: proc(v: json.Value) -> (f: Flow) {
	o := object(v)
	branch, ok := o["branch"].(json.Array)
	if !ok || len(branch) > len(f.branch) {os.exit(2)}
	for item, i in branch {f.branch[i] = number(item)}
	f.count = len(branch)
	f.index = int(number(o["index"]))
	f.revision = number(o["revision"])
	return
}

fail :: proc(path: string, step: int, field: string) -> ! {
	fmt.printfln("STATE_MISMATCH trace=%s step=%d field=%s", path, step, field)
	os.exit(1)
}

apply_edit :: proc(state: ^State, event: json.Object, preview: bool) -> (status: string, out_version, out_revision: i64) {
	wf, kind := text(event["wf"]), text(event["kind"])
	version, revision := number(event["version"]), number(event["revision"])
	request := int(number(event["request"]))
	if request < 0 || request >= len(state.receipts) {os.exit(2)}
	if !state.author {return "Denied", 0, 0}
	if !preview && state.receipts[request].used {
		r := state.receipts[request]
		if r.wf == wf && r.kind == kind && r.version == version && r.revision == revision {
			return "Replayed", r.out_version, r.out_revision
		}
		return "Conflict", 0, 0
	}
	action: de.Action
	switch kind {
	case "Update": action = .Update
	case "Undo": action = .Undo
	case "Redo": action = .Redo
	case: os.exit(2)
	}
	owner := slot(wf)
	when MUTANT == "wrong_owner" {
		owner = 1 - owner
	}
	f := &state.flows[owner]
	d := de.decide(f.branch[:f.count], f.index, f.revision, action, {version, revision})
	switch d.status {
	case .Applied:
	case .Stale: return "Stale", 0, 0
	case .Empty: return "Empty", 0, 0
	case .Full: return "Full", 0, 0
	case .Invalid: return "Invalid", 0, 0
	}
	if !preview {
		if d.count > len(f.branch) {os.exit(2)}
		if action == .Update {f.branch[d.index] = d.version}
		f.count, f.index, f.revision = d.count, d.index, d.revision
		state.audit += 1
		when MUTANT == "double_publication" {
			f.revision += 1
		}
		state.receipts[request] = {true, wf, kind, version, revision, d.version, d.revision}
	}
	return "Applied", d.version, d.revision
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
		op := text(event["op"])
		if step == 0 {
			if op != "init" {os.exit(2)}
			for pair in pairs(observed["flows"]) {
				p := pair.(json.Array)
				state.flows[slot(text(p[0]))] = load_flow(p[1])
			}
			state.author = true
		} else {
			status, out_version, out_revision := "Applied", i64(0), i64(0)
			switch op {
			case "edit": status, out_version, out_revision = apply_edit(&state, event, false)
			case "preview": status, out_version, out_revision = apply_edit(&state, event, true)
			case "fail": status = "Failed"
			case "ordinary":
				f := &state.flows[slot(text(event["wf"]))]
				fresh := f.revision + 1
				f^ = {count = 1, revision = fresh}
				f.branch[0] = fresh
				out_version, out_revision = fresh, fresh
			case "grant": state.author = true
			case "revoke": state.author = false
			case "restart":
			case: os.exit(2)
			}
			if status != text(event["status"]) {fail(path, step, "status")}
			if out_version != number(event["outVersion"]) {fail(path, step, "version")}
			if out_revision != number(event["outRevision"]) {fail(path, step, "revision")}
		}
		for pair in pairs(observed["flows"]) {
			p := pair.(json.Array)
			want := load_flow(p[1])
			have := state.flows[slot(text(p[0]))]
			if have.index != want.index {fail(path, step, "cursor")}
			if have.count != want.count {fail(path, step, "branch")}
			for i in 0 ..< want.count {
				if have.branch[i] != want.branch[i] {fail(path, step, "branch")}
			}
			if have.revision != want.revision {fail(path, step, "revision")}
		}
		used := 0
		for r in state.receipts {if r.used {used += 1}}
		if used != len(pairs(observed["receipts"])) {fail(path, step, "receipt")}
		if state.audit != number(observed["audit"]) {fail(path, step, "audit")}
	}
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	// Traces are few and small, the process owns them until exit.
	for path in os.args[1:] {replay(path)}
	fmt.printfln("replayed %d traces", len(os.args) - 1)
}
