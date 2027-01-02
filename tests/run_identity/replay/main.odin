package main

// ITF importer for tests/run_identity/RunIdentity.qnt. It derives the store
// state from each row's inputs, decides creation with the production
// runhost.reservation_permitted and compares every observable at every step.
// No expected field is copied into the derived state.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import rh "../../../odin/runhost"

// Transition mutants for the replay controls. Empty in the real importer.
MUTANT :: #config(RI_MUTANT, "")

Ids :: bit_set[1 ..= 2]

State :: struct {
	hs, js, damaged, pruned, faulty: Ids,
	authority:                       bool,
	result:                          string,
}

name_state :: proc(faulty, present: bool) -> rh.Name_State {
	if faulty {return .Unknown}
	return .Occupied if present else .Absent
}

free_id :: proc(s: ^State, id: int) -> bool {
	authority: rh.Reservation_Authority = .Verified if s.authority else .Unverified
	if MUTANT == "block_neighbour" && s.damaged != {} {return false}
	return rh.reservation_permitted(authority, name_state(id in s.faulty, id in s.hs), name_state(id in s.faulty, id in s.js))
}

apply :: proc(s: ^State, op: string, id: int) -> bool {
	s.result = "ok"
	needs_id := op != "break_owner" && op != "restart"
	if needs_id && (id < 1 || id > 2) {return false}
	switch op {
	case "create", "cut_host", "cut_run":
		if !free_id(s, id) {
			s.result = "refused"
			return true
		}
		s.result = "created" if op == "create" else "interrupted"
		s.hs += {id}
		if op != "cut_host" {s.js += {id}}
	case "seed_run":
		s.js += {id}
	case "lose_host":
		s.hs -= {id}
	case "lose_run":
		s.js -= {id}
	case "prune":
		s.pruned += {id}
		if MUTANT == "free_on_prune" {
			s.hs -= {id}
			s.js -= {id}
		}
	case "damage":
		s.damaged += {id}
	case "fault":
		s.faulty += {id}
	case "break_owner":
		s.authority = false
	case "restart":
		s.faulty = {}
		s.authority = true
	case:
		return false
	}
	return true
}

integer :: proc(v: json.Value) -> (int, bool) {
	#partial switch x in v {
	case json.Integer:
		return int(x), true
	case json.Object:
		text, ok := x["#bigint"].(json.String)
		if !ok || len(text) != 1 || text[0] < '0' || text[0] > '9' {return 0, false}
		return int(text[0] - '0'), true
	}
	return 0, false
}

id_set :: proc(v: json.Value) -> (out: Ids, ok: bool) {
	object := v.(json.Object) or_return
	items := object["#set"].(json.Array) or_return
	for item in items {
		id := integer(item) or_return
		if id < 1 || id > 2 {return {}, false}
		out += {id}
	}
	return out, true
}

expected :: proc(row: json.Object) -> (s: State, ok: bool) {
	s.hs = id_set(row["hs"]) or_return
	s.js = id_set(row["js"]) or_return
	s.damaged = id_set(row["damaged"]) or_return
	s.pruned = id_set(row["pruned"]) or_return
	s.faulty = id_set(row["faulty"]) or_return
	authority := row["authority"].(json.Boolean) or_return
	result := row["result"].(json.String) or_return
	s.authority, s.result = bool(authority), string(result)
	return s, true
}

difference :: proc(a, b: State) -> string {
	switch {
	case a.hs != b.hs: return "hs"
	case a.js != b.js: return "js"
	case a.damaged != b.damaged: return "damaged"
	case a.pruned != b.pruned: return "pruned"
	case a.faulty != b.faulty: return "faulty"
	case a.authority != b.authority: return "authority"
	case a.result != b.result: return "result"
	}
	return ""
}

replay :: proc(path: string) -> bool {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {
		fmt.printfln("decode %s: unreadable", path)
		return false
	}
	defer delete(data)
	root, err := json.parse(data, parse_integers = true)
	defer json.destroy_value(root)
	if err != .None {
		fmt.printfln("decode %s: json", path)
		return false
	}
	object, is_object := root.(json.Object)
	states, has_states := object["states"].(json.Array)
	if !is_object || !has_states || len(states) < 2 {
		fmt.printfln("decode %s: states", path)
		return false
	}
	actual := State{authority = true, result = "init"}
	for item, step in states {
		row, row_ok := item.(json.Object)
		inp, inp_ok := row["inp"].(json.Object)
		op, op_ok := inp["op"].(json.String)
		id, id_ok := integer(inp["id"])
		want, want_ok := expected(row)
		if !row_ok || !inp_ok || !op_ok || !id_ok || !want_ok || (step == 0) != (string(op) == "init") {
			fmt.printfln("decode %s: step %d", path, step)
			return false
		}
		if step > 0 && !apply(&actual, string(op), id) {
			fmt.printfln("decode %s: step %d operation", path, step)
			return false
		}
		if field := difference(actual, want); field != "" {
			fmt.printfln("mismatch %s step %d field %s", path, step, field)
			return false
		}
	}
	return true
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	for path in os.args[1:] {
		if !replay(path) {os.exit(1)}
	}
	fmt.printfln("replayed %d traces", len(os.args) - 1)
}
