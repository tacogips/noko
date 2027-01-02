package flowplan

// The records node of noko-plan-2: its closed schema, lowering and read
// accessor. The operations themselves are in package statestep.

import ss "../statestep"

Records_View :: struct {
	op:         ss.Op,
	input_as:   ss.Input_As,
	repeatable: bool, // as authored
	load:       bool, // a literal "action":"load"
	config:     string, // borrows the plan's source until release
}

@(private)
Records_Record :: struct {
	op, input_as, start, end: u32, // start and end: source offsets of the config object
	repeatable, load:         bool,
}

@(private)
schema_records :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	if !fields(s, i, {"op", "config", "inputAs", "repeatable"}, 2, &f) {return false}
	op, config, input_as, repeatable := f.values[0], f.values[1], f.values[2], f.values[3]
	if s.tape[op].kind != .Text {return reject(s, op, .Wrong_Type)}
	if _, known := ss.op_of(decoded(s, op)); !known {return reject(s, op, .Unsupported)}
	t := s.tape[config]
	if t.kind != .Object {return reject(s, config, .Wrong_Type)}
	if t.end-t.start > ss.MAX_CONFIG_BYTES {return reject(s, config, .Invalid_Value)}
	if repeatable != 0 && !schema_boolean(s, repeatable) {return false}
	return input_as == 0 || choice(s, input_as, {"json", "text"})
}

// Checks the final merged node only. The diagnostic names the config value
// itself, never a key inside it, which may be user text.
@(private)
lower_records :: proc(p: ^Preparation, b: ^Backing, node: int, obj: u32) -> Diagnostic {
	s := &p.schema
	records := lookup_member(s, obj, "records")
	config := lookup_member(s, records, "config")
	t := s.tape[config]
	op, _ := ss.op_of(decoded(s, lookup_member(s, records, "op")))
	input_as := ss.Input_As.Json
	if stated := lookup_member(s, records, "inputAs"); stated != 0 && decoded(s, stated) == "text" {input_as = .Text}
	repeatable := lookup_member(s, records, "repeatable")
	source := string(s.source[t.start:t.end])
	load, reason := ss.check_config(op, source, p.allocator)
	if reason == .None && ss.is_transaction(op) {
		reason = ss.check_transaction(op, source, p.allocator)
	}
	#partial switch reason {
	case .None:
	case .Out_Of_Memory: return {code = .Out_Of_Memory, phase = .Resolution}
	case: return {code = .Invalid_Value, phase = .Resolution, at = locate(s, t.start)}
	}
	b.records[node] = {u32(op), u32(input_as), t.start, t.end, repeatable != 0 && s.tape[repeatable].kind == .True, load}
	return {}
}

records :: proc(p: ^Plan, i: Node_Index) -> (Records_View, bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_nodes || b.graph.nodes[i].kind != .Records {return {}, false}
	r := b.records[i]
	return {ss.Op(r.op), ss.Input_As(r.input_as), r.repeatable, r.load, string(b.source[r.start:r.end])}, true
}
