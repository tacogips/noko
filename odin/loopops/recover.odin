package loopops

// Single-source recovery selection and the gate policy of a local workflow.

import "core:mem"

Selector_Reason :: enum u8 {None, Conflicting_Selector, Missing_Selector, No_Gates, Gate_Not_Found}

Gate :: struct {
	id, step_id: string,
}

check_selector :: proc(has_step, has_gate: bool) -> Selector_Reason {
	if has_step && has_gate { return .Conflicting_Selector } // conflict
	if !has_step && !has_gate { return .Missing_Selector }
	return .None
}

// The step that rerun starts from. A refusal names no step.
select_recovery :: proc(has_step: bool, step: string, has_gate: bool, gate: string, table: []Gate) -> (string, Selector_Reason) {
	if reason := check_selector(has_step, has_gate); reason != .None { return "", reason }
	if !has_gate { return step, .None }
	if len(table) == 0 { return "", .No_Gates }
	for entry in table {
		if entry.id == gate { return entry.step_id, .None }
	}
	return "", .Gate_Not_Found
}

selector_message :: proc(reason: Selector_Reason) -> string {
	switch reason {
	case .None: return ""
	case .Conflicting_Selector: return "choose either --from-step or --from-gate"
	case .Missing_Selector: return "specify --from-step or --from-gate"
	case .No_Gates: return "workflow defines no gates"
	case .Gate_Not_Found: return "gate not found"
	}
	return ""
}

selector_exit :: proc(reason: Selector_Reason) -> int {
	return EXIT_OK if reason == .None else EXIT_REFUSED
}

// loop.gates entries with non-empty id and stepId and unique ids. The strings
// live in allocator.
decode_gate_policy :: proc(data: []u8, allocator: mem.Allocator) -> (table: []Gate, err: Decode_Error) {
	root := parse_json(data, allocator) or_return
	if root.kind != .Object { return nil, .Invalid_Type }
	loop, found := field(root, "loop", .Object, &err)
	if !found { return nil, err if err != .None else .No_Gates }
	gates, listed := field(loop, "gates", .Array, &err)
	if !listed { return nil, err if err != .None else .No_Gates }
	if len(gates.items) == 0 { return nil, .No_Gates }
	entries, alloc_error := make([]Gate, len(gates.items), allocator)
	if alloc_error != nil { return nil, .Out_Of_Memory }
	for item, i in gates.items {
		if item.kind != .Object { return nil, .Invalid_Type }
		id, has_id := field(item, "id", .String, &err)
		step, has_step := field(item, "stepId", .String, &err)
		if err != .None { return nil, err }
		if !has_id || !has_step || id.text == "" || step.text == "" { return nil, .Empty_Field }
		for prior in entries[:i] {
			if prior.id == id.text { return nil, .Duplicate_Gate }
		}
		entries[i] = {id.text, step.text}
	}
	return entries, .None
}

decode_message :: proc(err: Decode_Error) -> string {
	switch err {
	case .None: return ""
	case .Invalid_Json: return "invalid workflow JSON"
	case .Invalid_Type: return "invalid workflow field type"
	case .Limit: return "workflow exceeds a read limit"
	case .Out_Of_Memory: return "out of memory"
	case .No_Loop_Metadata: return "workflow defines no loop"
	case .No_Gates: return "workflow defines no gates"
	case .Empty_Field: return "gate requires non-empty id and stepId"
	case .Duplicate_Gate: return "duplicate gate id"
	}
	return "invalid workflow JSON"
}
