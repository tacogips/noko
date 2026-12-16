package flowplan

Code :: enum u8 {
	None, Limit, Invalid_Json, Out_Of_Memory, Unsupported, Wrong_Type,
	Duplicate_Key, Missing_Field, Invalid_Id, Invalid_Text, Invalid_Value,
	Count_Limit, Duplicate_Id, Missing_Parent, Inheritance_Cycle, Unused_Base,
	Duplicate_Binding, Unknown_Binding, Missing_Binding, Missing_Parameter,
	Missing_Entry, Missing_Node, Unused_Node, Missing_Source, Ambiguous_Route,
	Invalid_Guard, Missing_Target, Role_Conflict, Invalid_Entry, Cycle,
	Unreachable, Projection_Limit, Invalid_Policy, Internal, Usage, Denied,
}

Phase :: enum u8 {None, Syntax, Schema, Resolution, Graph, Admission, Execution}
Root :: enum u8 {Source, Bindings, Caps, Config}

Segment :: struct {
	field: string, // static schema spelling only, empty denotes an index
	index: u32,
}

Location :: struct {
	root: Root,
	offset: u32,
	segments: [130]Segment,
	count: u32,
}

Denial :: enum u8 {None, Role, Dependency, Agent}

Diagnostic :: struct {
	denial: Denial,
	code: Code,
	phase: Phase,
	at, related: Location,
	has_related: bool,
}

@(private)
push_segment :: proc(loc: ^Location, field: string, index: u32 = 0) {
	assert(loc.count < len(loc.segments))
	loc.segments[loc.count] = {field,index}
	loc.count += 1
}

@(private)
safe_field :: proc(key: string) -> string {
	for name in ([?]string{
		"format","id","entryStepId","nodes","steps","transitions","extends","parameters","requires","bases",
		"maxIssues","name","type","default","nodeId","input","failurePolicy","kind","placement","role","text",
		"param","value","fromStepId","target","toStepId","equals","otherwise","targetStepId","joinStepId",
		"fanoutDecl","items","concurrency",
	}) {
		if name == key {return name}
	}
	return ""
}

// Descend through retained token ranges. Unknown keys are reported by
// ordinal. Never retain a borrowed key or value in a failed compilation.
@(private)
locate :: proc(s: ^Schema, offset: u32, missing: string = "", unknown: bool = false) -> (loc: Location) {
	loc.offset = offset
	i: u32
	for i < u32(len(s.tape)) {
		parent := s.tape[i]
		if parent.start >= offset || parent.kind != .Object && parent.kind != .Array {break}
		next := i
		ordinal: u32
		for j := i+1; j < parent.next; {
			value := j
			if parent.kind == .Object {value += 1}
			if s.tape[j].start <= offset && offset < s.tape[value].end {
				if parent.kind == .Object {
					field := safe_field(decoded(s,j))
					if field == "" || unknown && offset == s.tape[j].start {
						push_segment(&loc,"member")
						push_segment(&loc,"",ordinal)
					} else {push_segment(&loc,field)}
				} else {push_segment(&loc,"",ordinal)}
				next = value
				break
			}
			ordinal += 1
			j = s.tape[value].next
		}
		if next == i {break}
		i = next
	}
	if missing != "" {push_segment(&loc,missing)}
	return
}

@(private)
external_location :: proc(root: Root, index: int, value: bool) -> (loc: Location) {
	loc.root = root
	if root == .Caps {push_segment(&loc,"dependencies")}
	if index >= 0 {
		push_segment(&loc,"",u32(index))
		if root == .Bindings {push_segment(&loc,"value" if value else "name")}
	}
	return
}

@(private)
prepare_diagnostic :: proc(p: ^Preparation, e: Prepare_Error) -> (d: Diagnostic) {
	s := &p.schema
	switch e.phase {
	case .None: return {}
	case .Limit: return {phase=.Syntax,code=.Limit}
	case .Invalid_Json: return {phase=.Syntax,code=.Invalid_Json}
	case .Out_Of_Memory: return {phase=.Resolution,code=.Out_Of_Memory}
	case .Syntax:
		d.phase = .Syntax
		d.code = .Limit if e.syntax.code == .Limit else .Invalid_Json
		d.at.offset = u32(e.syntax.at)
		for i in 0..<e.syntax.depth {
			pos := e.syntax.path[i]
			if pos.object {push_segment(&d.at,"member")}
			push_segment(&d.at,"",pos.ordinal)
		}
	case .Schema:
		err := e.schema
		d.phase = .Schema
		codes := [?]Code{.None,.Unsupported,.Wrong_Type,.Duplicate_Key,.Missing_Field,.Invalid_Id,
		                  .Invalid_Text,.Invalid_Value,.Count_Limit,.Duplicate_Id}
		d.code = codes[err.code]
		d.at = locate(s,err.offset,err.missing,err.code == .Unsupported)
		d.has_related = err.related != 0
		if d.has_related {d.related = locate(s,s.tape[err.related].start)}
	case .Merge:
		err := e.merge
		d.phase = .Resolution
		codes := [?]Code{.None,.Count_Limit,.Duplicate_Id,.Missing_Parent,.Inheritance_Cycle,.Unused_Base,.Missing_Field}
		d.code = codes[err.code]
		field := ""
		if err.at.offset == s.tape[0].end-1 {
			names := [?]string{"id","extends","entryStepId","nodes","steps","transitions"}
			field = names[err.at.member]
		}
		d.at = locate(s,err.at.offset,field)
		d.has_related = err.has_related
		if d.has_related {d.related = locate(s,err.related.offset)}
	case .Binding:
		err := e.binding
		d.phase = .Resolution
		codes := [?]Code{.None,.Count_Limit,.Limit,.Invalid_Id,.Duplicate_Id,.Duplicate_Binding,
		                  .Unknown_Binding,.Invalid_Text,.Missing_Binding}
		d.code = codes[err.code]
		if err.code == .Duplicate_Id || err.code == .Missing_Binding {
			d.at = locate(s,e.offset)
			if err.code == .Duplicate_Id {d.related,d.has_related = locate(s,e.related_offset),true}
		} else {
			d.at = external_location(.Bindings,-1 if err.code == .Count_Limit else err.index,err.value)
			if err.code == .Duplicate_Binding {d.related,d.has_related = external_location(.Bindings,err.related,false),true}
		}
	case .Missing_Parameter:
		d.phase,d.code,d.at = .Resolution,.Missing_Parameter,locate(s,e.offset)
	}
	return
}
