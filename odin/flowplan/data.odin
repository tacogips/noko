package flowplan

// The data node of noko-plan-2: its closed schema, lowering, gather rule and
// read accessor. The operations themselves are in package datastep.

import ds "../datastep"

Data_View :: struct {
	op:       ds.Op,
	input_as: ds.Input_As,
	config:   string, // borrows the plan's source until release
}

@(private)
Data_Record :: struct {
	op, input_as, start, end: u32, // start and end: source offsets of the config object
}

@(private)
schema_data :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	if !fields(s, i, {"op", "config", "inputAs"}, 2, &f) {return false}
	op, config, input_as := f.values[0], f.values[1], f.values[2]
	if s.tape[op].kind != .Text {return reject(s, op, .Wrong_Type)}
	id, known := ds.op_of(decoded(s, op))
	if !known {return reject(s, op, .Unsupported)}
	t := s.tape[config]
	if t.kind != .Object {return reject(s, config, .Wrong_Type)}
	if t.end-t.start > ds.MAX_CONFIG_BYTES {return reject(s, config, .Invalid_Value)}
	if input_as == 0 {return true}
	if id == .Gather {return reject(s, input_as-1, .Unsupported)}
	if id == .Time_Signal {return choice(s, input_as, {"json"})}
	return choice(s, input_as, {"json", "text"})
}

// Checks the final merged node only. The diagnostic names the config value
// itself, never a key inside it, which may be user text.
@(private)
lower_data :: proc(p: ^Preparation, b: ^Backing, node: int, obj: u32) -> Diagnostic {
	s := &p.schema
	data := lookup_member(s, obj, "data")
	config := lookup_member(s, data, "config")
	t := s.tape[config]
	op, _ := ds.op_of(decoded(s, lookup_member(s, data, "op")))
	input_as := ds.Input_As.Json
	if stated := lookup_member(s, data, "inputAs"); stated != 0 && decoded(s, stated) == "text" {input_as = .Text}
	#partial switch ds.check_config(op, string(s.source[t.start:t.end]), p.allocator) {
	case .None:
	case .Out_Of_Memory: return {code = .Out_Of_Memory, phase = .Resolution}
	case: return {code = .Invalid_Value, phase = .Resolution, at = locate(s, t.start)}
	}
	b.datas[node] = {u32(op), u32(input_as), t.start, t.end}
	return {}
}

// A gather node joins a fan-out whose source step is noko/array-batch, and takes
// no input projection: the runner builds what it reads.
@(private)
check_data :: proc(p: ^Preparation, b: ^Backing) -> Diagnostic {
	s, m := &p.schema, &p.merged
	g := &b.graph
	for st, i in g.steps[:g.n_steps] {
		if g.nodes[st.node].kind != .Data || b.datas[st.node].op != u32(ds.Op.Gather) {continue}
		good := st.role == .Join && lookup_member(s, m.steps.rows[i].decl.token, "input") == 0
		if good {
			source := g.steps[st.owner].node
			good = g.nodes[source].kind == .Data && b.datas[source].op == u32(ds.Op.Batch)
		}
		if !good {return {code = .Role_Conflict, phase = .Graph, at = b.steps[i].at}}
	}
	return {}
}

data :: proc(p: ^Plan, i: Node_Index) -> (Data_View, bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_nodes || b.graph.nodes[i].kind != .Data {return {}, false}
	r := b.datas[i]
	return {ds.Op(r.op), ds.Input_As(r.input_as), string(b.source[r.start:r.end])}, true
}
