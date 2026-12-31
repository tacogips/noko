package flowplan

// The workflow node of noko-plan-2, a step that runs another workflow
// (docs/migration/noko-workflow-calls.md sections 4 and 7.2): its closed
// schema, lowering, read accessor and the parameter declarations of a callee.

import "core:mem"

// How the step input becomes the callee's parameters.
Call_Input :: enum u8 {Object, Text, None}

// lifetime: id and parameter borrow the plan until release.
Workflow_View :: struct {
	id:        string,
	input_as:  Call_Input,
	parameter: string, // "" unless input_as is Text
}

@(private)
Workflow_Record :: struct {
	id, parameter: Span,
	input_as:      u32,
}

@(private)
schema_workflow :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	if !fields(s, i, {"id", "inputAs", "parameter"}, 1, &f) {return false}
	id, input_as, parameter := f.values[0], f.values[1], f.values[2]
	if !id_field(s, id) {return false}
	text := false
	if input_as != 0 {
		if !choice(s, input_as, {"object", "text", "none"}) {return false}
		text = decoded(s, input_as) == "text"
	}
	if !text {
		if parameter != 0 {return reject(s, parameter - 1, .Unsupported)}
		return true
	}
	return required(s, i, parameter, "parameter") && id_field(s, parameter)
}

// Token zero is the root object, so every optional token is tested before use.
@(private)
lower_workflow :: proc(p: ^Preparation, b: ^Backing, node: int, obj: u32) {
	s := &p.schema
	call := lookup_member(s, obj, "workflow")
	record: Workflow_Record
	record.id = token_span(s.tape[lookup_member(s, call, "id")])
	if input_as := lookup_member(s, call, "inputAs"); input_as != 0 {
		switch decoded(s, input_as) {
		case "text": record.input_as = u32(Call_Input.Text)
		case "none": record.input_as = u32(Call_Input.None)
		}
	}
	if parameter := lookup_member(s, call, "parameter"); parameter != 0 {
		record.parameter = token_span(s.tape[parameter])
	}
	b.workflows[node] = record
}

workflow :: proc(p: ^Plan, i: Node_Index) -> (Workflow_View, bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_nodes || b.graph.nodes[i].kind != .Workflow {return {}, false}
	r := b.workflows[i]
	view := Workflow_View{id = material(b.pool, r.id), input_as = Call_Input(r.input_as)}
	if view.input_as == .Text {view.parameter = material(b.pool, r.parameter)}
	return view, true
}

Parameter_Name :: struct {
	text:     [128]u8,
	n:        int,
	required: bool, // no default
}

// Reads the declarations of every layer of a definition without binding them: a
// definition with a required parameter does not compile without a value, and
// the diagnostic does not name the parameter. Nothing borrowed is returned.
declared_parameters :: proc(source: []u8, out: ^[64]Parameter_Name, a: mem.Allocator) -> (n: int, code: Code) {
	if len(source) > 1048576 {return 0, .Limit}
	if len(source) == 0 {return 0, .Invalid_Json}
	p, err := new(Preparation, a)
	if err != nil {return 0, .Out_Of_Memory}
	p.allocator = a
	defer discard(&p)
	s := &p.schema
	owned, serr := make([]u8, len(source), a)
	if serr != nil {return 0, .Out_Of_Memory}
	s.source = owned
	copy(s.source, source)
	s.pool = p.decoded_source[:len(source)]
	result := scan(s.source, s.pool, p.tokens[:])
	if result.code != .None {return 0, .Invalid_Json}
	s.tape = p.tokens[:result.count]
	s.allocator = a
	s.stdout_schema_scratch = &p.stdout_schema_scratch
	if !schema_check(s) {return 0, .Out_Of_Memory if s.allocation_failed else .Invalid_Value}
	count := 0
	for layer in s.layers[:s.definitions] {
		params := lookup_member(s, layer.definition.token, "parameters")
		if params == 0 {continue}
		for i := params + 1; i < s.tape[params].next; i = s.tape[i].next {
			if count == len(out) {return 0, .Count_Limit}
			name := decoded(s, lookup_member(s, i, "name"))
			row := &out[count]
			row^ = {}
			row.n = copy(row.text[:], name)
			row.required = lookup_member(s, i, "default") == 0
			count += 1
		}
	}
	return count, .None
}
