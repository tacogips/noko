// Replays Quint ITF traces through the public production grammar and decisions.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import dc "../../../odin/definitioncli"
import wc "../../../odin/workflowcli"

IDS := [2]string{"alpha", "beta"}

State :: struct {
	records: [2]wc.Record_Meta,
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

slot :: proc(wf: string) -> int {
	for id, i in IDS {
		if id == wf {return i}
	}
	os.exit(2)
}

caller_of :: proc(name: string) -> wc.Caller_Context {
	caller := wc.Caller_Context{read = true, project_store_root = "/p"}
	if name == "owner" {
		caller.source, caller.author, caller.delete = true, true, true
	}
	return caller
}

outcome_name :: proc(refusal: wc.Refusal) -> string {
	switch refusal {
	case .None:
		return "Admitted"
	case .Removed_Flag:
		return "RemovedFlag"
	case .Usage:
		return "Usage"
	case .Forbidden:
		return "Forbidden"
	case .Id_Mismatch:
		return "IdMismatch"
	case .Missing:
		return "Missing"
	case .Ownership:
		return "Ownership"
	case .Stale_Revision:
		return "Stale"
	}
	os.exit(2)
}

request_of :: proc(args: []string) -> wc.Request {
	request, refusal, _ := wc.parse(args, context.allocator)
	if refusal != .None {os.exit(2)}
	return request
}

apply :: proc(state: ^State, event: json.Object, listed: ^[dynamic]string) -> string {
	op := text(event["op"])
	wf := text(event["wf"])
	at := slot(wf)
	scope := text(event["scope"])
	arg := text(event["arg"])
	expected := number(event["expected"])
	caller := caller_of(text(event["caller"]))
	record := &state.records[at]
	switch op {
	case "list":
		args := make([dynamic]string)
		append(&args, "list", "--scope", scope)
		if arg != "any" {append(&args, "--activation", arg)}
		request := request_of(args[:])
		for candidate in state.records {
			if wc.matches_list_filter(candidate, request, caller) {append(listed, candidate.id)}
		}
		return "Admitted"
	case "show":
		request := request_of({"show", wf, "--scope", scope})
		return outcome_name(wc.decide_show(record^, request.scope, caller))
	case "update":
		args := make([dynamic]string)
		append(&args, "update", wf, "-")
		if expected != 0 {
			buffer := make([]u8, 32)
			append(&args, "--expected-revision", strconv.write_int(buffer, expected, 10))
		}
		refusal := wc.decide_update(record^, request_of(args[:]), arg, caller)
		if refusal == .None {record.revision += 1}
		return outcome_name(refusal)
	case "delete":
		request_of({"delete", wf})
		refusal := wc.decide_delete(record^, caller)
		if refusal == .None {
			record.live = false
			record.revision += 1
		}
		return outcome_name(refusal)
	case "restore":
		// The version grammar owns restore. Its storage checks use the same
		// ownership rule as an unfenced update.
		args := make([dynamic]string)
		append(&args, wf, "1")
		if arg == "yes" {append(&args, "--yes")}
		command, diagnostic := dc.parse_versions("restore", args[:], context.allocator)
		if diagnostic != "" {os.exit(2)}
		if !record.live {return "Missing"}
		if .Yes not_in command.given {return "Consent"}
		refusal := wc.decide_update(record^, wc.Request{id = wf}, wf, caller)
		if refusal == .None {record.revision += 1}
		return outcome_name(refusal)
	case "removed":
		if scope == "restore" {
			_, diagnostic := dc.parse_versions("restore", {wf, "1", arg}, context.allocator)
			// Any other usage diagnostic is not a removed-flag refusal.
			return "RemovedFlag" if strings.contains(diagnostic, "has been removed") else "Usage"
		}
		_, refusal, _ := wc.parse({scope, wf, arg}, context.allocator)
		return outcome_name(refusal)
	case "claim":
		record.claimed = true
		return "Admitted"
	case "deactivate":
		record.active = false
		return "Admitted"
	case "install":
		record.source_scope = .Project
		record.source_store_root = arg
		return "Admitted"
	}
	os.exit(2)
}

check_entries :: proc(state: ^State, observed: json.Object, path: string, step: int) {
	for pair in array(object(observed["entries"])["#map"]) {
		p := array(pair)
		record := state.records[slot(text(p[0]))]
		want := object(p[1])
		if record.live != flag(want["live"]) {fail(path, step, "live")}
		if record.claimed != flag(want["claimed"]) {fail(path, step, "claimed")}
		if record.active != flag(want["active"]) {fail(path, step, "active")}
		if record.revision != number(want["revision"]) {fail(path, step, "revision")}
	}
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file_from_path(path, context.allocator)
	if read_err != nil {os.exit(2)}
	document, err := json.parse(data, parse_integers = true)
	if err != .None {os.exit(2)}
	states := array(object(document)["states"])
	if len(states) < 2 {os.exit(2)}
	state: State
	state.records[0] = {
		id = "alpha", present = true, live = true, own_authority = true, source_kind = .User,
		user_owned = true, active = true, revision = 1,
	}
	state.records[1] = {
		id = "beta", present = true, live = true, own_authority = true, source_kind = .Package,
		source_scope = .User, active = true, revision = 1,
	}
	check_entries(&state, object(states[0]), path, 0)
	for step in 1 ..< len(states) {
		observed := object(states[step])
		event := object(observed["observed"])
		listed := make([dynamic]string)
		outcome := apply(&state, event, &listed)
		if outcome != text(event["outcome"]) {fail(path, step, "outcome")}
		want := array(event["listed"])
		if len(want) != len(listed) {fail(path, step, "listed")}
		for item, i in want {
			if text(item) != listed[i] {fail(path, step, "listed")}
		}
		check_entries(&state, observed, path, step)
	}
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	for path in os.args[1:] {
		replay(path)
	}
	fmt.printfln("replayed %d traces", len(os.args) - 1)
}
