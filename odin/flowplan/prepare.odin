package flowplan

import "core:mem"
import lv "../launchvalues"
import sp "../stdoutprojection"

// Private front end. A prepared definition is NOT an executable plan.
// Graph validation, lowering and admission must all precede any effect.
@(private)
Preparation :: struct {
	allocator: mem.Allocator,
	schema: Schema,
	stdout_schema_scratch: sp.Schema_Scratch,
	merged: Merged,
	tokens: [65536]Token,
	decoded_source: [1048576]u8,
	pool: []u8,
	rows: [64]Parameter_Row,
	param_tokens: [64]u32,
	param_defaults: [64]u32,
	param_json: [64]bool,
	param_supplied: [64]bool,
	values: [64]Span,
	// Indexed by operand object token. Only read for a validated param.
	references: [65536]Span,
	revision, instance: [32]u8,
}

#assert(size_of(Preparation) <= 8*1024*1024)

@(private)
Prepare_Error :: struct {
	phase: enum u8 {None, Limit, Invalid_Json, Out_Of_Memory, Syntax, Schema, Merge, Binding, Missing_Parameter},
	syntax: Scan,
	schema: Schema_Error,
	merge: Merge_Error,
	binding: Binding_Error,
	offset, related_offset: u32,
}

@(private)
discard :: proc(owner: ^^Preparation) {
	if owner == nil || owner^ == nil {return}
	p := owner^
	owner^ = nil
	a := p.allocator
	if p.pool != nil {
		mem.zero_slice(p.pool)
		delete(p.pool,a)
	}
	if p.schema.source != nil {
		mem.zero_slice(p.schema.source)
		delete(p.schema.source,a)
	}
	mem.zero_item(p)
	free(p,a)
}

@(private)
token_span :: proc(t: Token) -> Span {
	return {t.offset,t.size}
}

// Precondition: schema_check succeeded. Lookup never descends into bases or
// nested option records. This walks only the retained tape, never bytes.
@(private)
lookup_member :: proc(s: ^Schema, obj: u32, name: string) -> u32 {
	for key := obj+1; key < s.tape[obj].next; key = s.tape[key+1].next {
		if decoded(s,key) == name {return key+1}
	}
	return 0
}

@(private)
bind_operand_reference :: proc(p: ^Preparation, operand, count: u32) -> Prepare_Error {
	s := &p.schema
	value := operand+2 // opening token, sole key, reference value
	ref := decoded(s,value)
	for row,j in p.rows[:count] {
		if material(p.pool,row.name) == ref {
			p.references[operand] = p.values[j]
			return {}
		}
	}
	return {phase=.Missing_Parameter,offset=s.tape[value].start}
}

@(private)
bind_parameters :: proc(p: ^Preparation, bindings: []Binding, used: u32, effective: ^lv.Options) -> Prepare_Error {
	s := &p.schema
	count: u32
	for layer in p.merged.order[:p.merged.depth] {
		obj := s.layers[layer].definition.token
		params := lookup_member(s,obj,"parameters")
		if params == 0 {continue}
		for i := params+1; i < s.tape[params].next; i = s.tape[i].next {
			name := lookup_member(s,i,"name")
			fallback := lookup_member(s,i,"default")
			p.rows[count].name = token_span(s.tape[name])
			p.param_tokens[count] = name
			p.param_defaults[count] = fallback
			p.param_json[count] = decoded(s,lookup_member(s,i,"type")) == "json"
			if fallback != 0 {p.rows[count].fallback = token_span(s.tape[fallback])}
			count += 1
		}
	}
	assert(count == s.param_count)
	cursor := used
	be: Binding_Error
	if effective == nil {
		be = resolve_bindings(p.pool,&cursor,p.rows[:count],bindings,p.values[:count])
	} else {
		be = resolve_effective_bindings(p, count, &cursor, effective.variables)
	}
	if be.code != .None {
		err := Prepare_Error{phase=.Binding,binding=be}
		if be.code == .Duplicate_Id || be.code == .Missing_Binding {
			err.offset = s.tape[p.param_tokens[be.index]].start
			if be.code == .Duplicate_Id {err.related_offset = s.tape[p.param_tokens[be.related]].start}
		}
		return err
	}
	// Scan each layer exactly once in inheritance order, including replaced
	// nodes and steps. Skip the nested base list when scanning the root.
	for index in p.merged.order[:p.merged.depth] {
		obj := s.layers[index].definition.token
		for i := obj+1; i < s.tape[obj].next; {
			if s.tape[i].kind != .Key {i += 1; continue}
			key := decoded(s,i)
			if key == "promptVariants" {
				variant_map := i+1
				for entry := variant_map+1; entry < s.tape[variant_map].next; entry = s.tape[entry+1].next {
					operand := entry+3 // name, value object, sole operand key, operand
					if s.tape[operand].kind == .Object {
						if err := bind_operand_reference(p,operand,count); err.phase != .None {return err}
					}
				}
				i = s.tape[variant_map].next
				continue
			}
			// Inheritance is visited separately. Configs, schemas and typed defaults are literal.
			if key == "bases" || key == "config" || key == "stdoutSchema" || (effective != nil && key == "parameters") {
				i = s.tape[i+1].next
				continue
			}
			if key == "native" && s.social_count != 0 {
				social := false
				for object in s.social_objects[:s.social_count] {
					if object == i+1 {social = true; break}
				}
				if social {
					i = s.tape[i+1].next
					continue
				}
			}
			if key == "param" {
				// Schema enforces a single-key object, so i-1 is its open.
				if err := bind_operand_reference(p,i-1,count); err.phase != .None {return err}
			}
			i += 1
		}
	}
	p.revision,p.instance = plan_hashes(s.source,p.pool,p.rows[:count],p.values[:count])
	return {}
}

@(private)
prepare :: proc(source: []u8, bindings: []Binding, a: mem.Allocator, diagnostic: ^Diagnostic = nil, window := false, effective: ^lv.Options = nil, watched := false) -> (result_owner: ^Preparation, problem: Prepare_Error) {
	if len(source) > 1048576 {return nil,{phase=.Limit}}
	if len(source) == 0 {return nil,{phase=.Invalid_Json}}
	p, err := new(Preparation,a)
	if err != nil {return nil,{phase=.Out_Of_Memory}}
	p.allocator = a
	publish := false
	defer if !publish {
		if diagnostic != nil {diagnostic^ = prepare_diagnostic(p,problem)}
		discard(&p)
	}
	s := &p.schema
	s.window = window
	s.effective = effective != nil
	s.watched = watched
	s.source,err = make([]u8,len(source),a)
	if err != nil {return nil,{phase=.Out_Of_Memory}}
	copy(s.source,source)
	s.pool = p.decoded_source[:len(source)]
	result := scan(s.source,s.pool,p.tokens[:])
	if result.code != .None {return nil,{phase=.Syntax,syntax=result}}
	s.tape = p.tokens[:result.count]
	s.allocator = a
	s.stdout_schema_scratch = &p.stdout_schema_scratch
	if !schema_check(s) {
		if s.allocation_failed {return nil,{phase=.Out_Of_Memory}}
		return nil,{phase=.Schema,schema=s.err}
	}
	n, be := binding_size(bindings)
	if be.code != .None {return nil,{phase=.Binding,binding=be}}
	me := merge_layers(s.layers[:s.definitions],s.tape[0].end-1,&p.merged)
	if me.code != .None {return nil,{phase=.Merge,merge=me}}
	if effective != nil {n = lv.MAX_BYTES}
	p.pool,err = make([]u8,len(source)+n,a)
	if err != nil {return nil,{phase=.Out_Of_Memory}}
	copy(p.pool,s.pool[:result.used])
	if failure := bind_parameters(p,bindings,u32(result.used),effective); failure.phase != .None {return nil,failure}
	publish = true
	return p,{}
}
