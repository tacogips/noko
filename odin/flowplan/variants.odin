package flowplan

@(private)
MAX_PROMPT_VARIANTS :: 128

@(private)
Prompt_Variant_Record :: struct {
	node: Node_Index,
	name, operand: Span,
}

@(private)
schema_variants :: proc(s: ^Schema, obj: u32) -> bool {
	if s.tape[obj].kind != .Object {return reject(s,obj,.Wrong_Type)}
	if s.tape[obj].next == obj+1 {return reject(s,obj,.Count_Limit)}
	for key := obj+1; key < s.tape[obj].next; key = s.tape[key+1].next {
		if s.variant_count == MAX_PROMPT_VARIANTS {return reject(s,key,.Count_Limit)}
		if !valid_id(decoded(s,key)) {return reject(s,key,.Invalid_Id)}
		for prior := obj+1; prior < key; prior = s.tape[prior+1].next {
			if decoded(s,prior) == decoded(s,key) {return reject(s,key,.Duplicate_Key,prior)}
		}
		value := key+1
		f: Fields
		if !fields(s,value,{"prompt","promptTemplate"},0,&f) {return false}
		prompt, template := f.values[0], f.values[1]
		if prompt == 0 && template == 0 {return required(s,value,0,"prompt or promptTemplate")}
		if prompt != 0 && template != 0 {return reject(s,max(prompt,template)-1,.Invalid_Value)}
		if !schema_operand(s,max(prompt,template)) {return false}
		s.variant_count += 1
	}
	return true
}

@(private)
lower_variants :: proc(p: ^Preparation, b: ^Backing, node_token: u32, node: Node_Index) {
	s := &p.schema
	obj := lookup_member(s,node_token,"promptVariants")
	if obj == 0 {return}
	for key := obj+1; key < s.tape[obj].next; key = s.tape[key+1].next {
		b.variants[b.n_variants] = {node,token_span(s.tape[key]),resolved_text(p,key+3)}
		b.n_variants += 1
	}
}

// The selection borrows the plan until its physical jobs join. A zero
// selection requests the ordinary projection.
Prompt_Variant :: struct {
	plan: Plan,
	step: Step_Index,
	choice: u32, // one-based
}

select_prompt_variant :: proc(p: ^Plan, ordinal: Step_Index, name: string) -> (Prompt_Variant, bool) {
	b := backing(p)
	if b == nil || u32(ordinal) >= b.graph.n_steps {return {}, false}
	step := b.graph.steps[ordinal]
	if step.role != .Ordinary || b.graph.nodes[step.node].kind != .Agent || b.roles[step.node] != .Assistant {return {}, false}
	for record,i in b.variants[:b.n_variants] {
		if record.node == step.node && material(b.pool,record.name) == name {
			return {p^,ordinal,u32(i)+1}, true
		}
	}
	return {}, false
}

// The returned text borrows the checked plan until release.
variant_prompt :: proc(p: ^Plan, selected: Prompt_Variant, ordinal: Step_Index, node_id: string) -> (string, bool) {
	b := backing(p)
	if b == nil || p^ != selected.plan || selected.step != ordinal ||
	   u32(ordinal) >= b.graph.n_steps || selected.choice == 0 || selected.choice > b.n_variants {
		return "", false
	}
	record := b.variants[selected.choice-1]
	step := b.graph.steps[ordinal]
	if step.role != .Ordinary || step.node != record.node || b.roles[step.node] != .Assistant || node_id != material(b.pool,b.nodes[record.node].span) {
		return "", false
	}
	return material(b.pool,record.operand), true
}
