// Replays Quint ITF traces through the public production decisions. Only the
// recorded operation inputs drive the state. Denial and damage are adapter
// bookkeeping that the native tests cover in durable form.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import de "../../../odin/definitionedit"
import dr "../../../odin/definitionretention"

Flow :: struct {
	branch:       [64]i64,
	count, index: int,
	revision:     i64,
}

State :: struct {
	flows:        [2]Flow,
	entries:      [64]de.History_Event, // newest first
	entry_count:  int,
	commits:      i64,
	damaged:      bool,
}

number :: proc(v: json.Value) -> i64 {
	#partial switch x in v {
	case json.Integer:
		return i64(x)
	case json.Float:
		return i64(x)
	case json.Object:
		digits := x["#bigint"].(json.String) or_else ""
		negative := len(digits) > 0 && digits[0] == '-'
		n: i64
		for c, i in digits {
			if negative && i == 0 {continue}
			if c < '0' || c > '9' {os.exit(2)}
			n = n * 10 + i64(c - '0')
		}
		return -n if negative else n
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

flag :: proc(v: json.Value) -> bool {
	b, ok := v.(json.Boolean)
	if !ok {os.exit(2)}
	return b
}

array :: proc(v: json.Value) -> json.Array {
	a, ok := v.(json.Array)
	if !ok {os.exit(2)}
	return a
}

slot :: proc(wf: string) -> int {
	switch wf {
	case "a": return 0
	case "b": return 1
	}
	os.exit(2)
}

fail :: proc(path: string, step: int, field: string) -> ! {
	fmt.printfln("STATE_MISMATCH trace=%s step=%d field=%s", path, step, field)
	os.exit(1)
}

operation_name :: proc(op: de.History_Operation) -> string {
	switch op {
	case .Edit: return "edit"
	case .Undo: return "undo"
	case .Redo: return "redo"
	case .Retention: return "retention"
	case .Seed: return "seed"
	case .Restore: return "restore"
	case .Force: return "force"
	}
	os.exit(2)
}

record :: proc(state: ^State, key: string, version: i64, operation: de.History_Operation) {
	if state.entry_count >= len(state.entries) {os.exit(2)}
	for i := state.entry_count; i > 0; i -= 1 {
		state.entries[i] = state.entries[i - 1]
	}
	state.commits += 1
	state.entries[0] = {key, state.commits, version, operation}
	state.entry_count += 1
}

move :: proc(state: ^State, wf, kind: string) {
	key := "a" if slot(wf) == 0 else "b"
	f := &state.flows[slot(wf)]
	action: de.Action
	operation: de.History_Operation
	switch kind {
	case "Update": action, operation = .Update, .Edit
	case "Undo": action, operation = .Undo, .Undo
	case "Redo": action, operation = .Redo, .Redo
	case: os.exit(2)
	}
	d := de.decide(f.branch[:f.count], f.index, f.revision, action, {f.branch[f.index], f.revision})
	if d.status != .Applied || d.count > len(f.branch) {os.exit(2)}
	if action == .Update {f.branch[d.index] = d.version}
	f.count, f.index, f.revision = d.count, d.index, d.revision
	record(state, key, d.version, operation)
}

// A seed records the initial branch. A patch, restore or force starts a new
// branch at the fresh head, and a patch is audited as an edit.
publish :: proc(state: ^State, wf, kind: string) {
	key := "a" if slot(wf) == 0 else "b"
	f := &state.flows[slot(wf)]
	operation: de.History_Operation
	switch kind {
	case "seed":
		record(state, key, f.branch[f.index], .Seed)
		return
	case "patch": operation = .Edit
	case "restore": operation = .Restore
	case "force": operation = .Force
	case: os.exit(2)
	}
	fresh := f.revision + 1
	f^ = {count = 1, revision = fresh}
	f.branch[0] = fresh
	record(state, key, fresh, operation)
}

cleanup :: proc(state: ^State, wf: string, inputs: json.Array) {
	key := "a" if slot(wf) == 0 else "b"
	f := &state.flows[slot(wf)]
	removed: [64]i64
	if len(inputs) > len(removed) {os.exit(2)}
	for item, i in inputs {removed[i] = number(item)}
	version := f.branch[f.index]
	count, cursor, ok := dr.remove(f.branch[:f.count], f.index, removed[:len(inputs)])
	if !ok {os.exit(2)}
	f.count, f.index = count, cursor
	f.revision += 1
	record(state, key, version, .Retention)
}

ask :: proc(state: ^State, observed: json.Object, path: string, step: int) {
	wf := text(observed["wf"])
	limit := int(number(observed["limit"]))
	f := &state.flows[slot(wf)]
	out: [64]de.History_Row
	count := 0
	status := "Denied"
	if flag(observed["allowed"]) {
		selected: de.History_Status
		count, selected = de.select_history(wf, state.entries[:state.entry_count], f.branch[:f.count], f.index, limit, out[:])
		switch {
		case selected == .Invalid_Limit: status = "InvalidLimit"
		case selected != .Selected: os.exit(2)
		case state.damaged: status, count = "Damaged", 0
		case: status = "Selected"
		}
	}
	if status != text(observed["status"]) {fail(path, step, "status")}
	rows := array(observed["rows"])
	if count != len(rows) {fail(path, step, "count")}
	for item, i in rows {
		want := object(item)
		if out[i].audit_id != number(want["id"]) {fail(path, step, "id")}
		if out[i].version != number(want["version"]) {fail(path, step, "version")}
		if operation_name(out[i].operation) != text(want["op"]) {fail(path, step, "operation")}
		if out[i].retained != flag(want["retained"]) {fail(path, step, "retained")}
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
		observed := object(object(item)["observed"])
		name := text(observed["name"])
		if (step == 0) != (name == "init") {os.exit(2)}
		switch name {
		case "init":
			for &f in state.flows {
				f = {count = 1, revision = 1}
				f.branch[0] = 1
			}
			if text(observed["status"]) != "Applied" || len(array(observed["rows"])) != 0 {fail(path, step, "status")}
		case "move": move(&state, text(observed["wf"]), text(observed["kind"]))
		case "publish": publish(&state, text(observed["wf"]), text(observed["kind"]))
		case "cleanup": cleanup(&state, text(observed["wf"]), array(observed["removed"]))
		case "reset":
			f := &state.flows[slot(text(observed["wf"]))]
			fresh := f.revision + 1
			f^ = {count = 1, revision = fresh}
			f.branch[0] = fresh
			state.commits += 1
		case "remove":
			f := &state.flows[slot(text(observed["wf"]))]
			f^ = {revision = f.revision + 1}
			state.commits += 1
		case "reopen":
		case "damage": state.damaged = true
		case "ask": ask(&state, observed, path, step)
		case: os.exit(2)
		}
	}
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	// Traces are few and small, the process owns them until exit.
	for path in os.args[1:] {replay(path)}
	fmt.printfln("replayed %d traces", len(os.args) - 1)
}
