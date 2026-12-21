package flowplan

// Phase 2 consumes the successful scan. Token zero is the root, so zero
// can mark an absent member value. Only schema constants enter diagnostics.
@(private)
Schema_Error :: struct {
	code: enum u8 {None, Unsupported, Wrong_Type, Duplicate_Key, Missing_Field, Invalid_Id, Invalid_Text, Invalid_Value, Count_Limit, Duplicate_Id},
	token, offset, related: u32,
	missing: string,
}

@(private)
Schema :: struct {
	source, pool: []u8,
	tape: []Token,
	extended: bool,
	window: bool, // the caller opted in to checked window declarations
	window_items: u32, // operands of window declarations seen so far
	err: Schema_Error,
	layers: [16]Layer,
	definitions: u32,
	nodes, steps: [512]Declaration,
	transitions: [256]Transition_Ref,
	node_count, step_count, edge_count, param_count, dependency_count: u32,
}

#assert(size_of(Schema) + size_of(Merged) + 65536*size_of(Token) <= 8*1024*1024)

@(private)
Fields :: struct {
	values: [11]u32,
}

@(private)
reject :: proc(s: ^Schema, i: u32, code: type_of(Schema_Error{}.code), related: u32 = 0) -> bool {
	s.err = {code = code, token = i, offset = s.tape[i].start, related = related}
	return false
}

@(private)
decoded :: proc(s: ^Schema, i: u32) -> string {
	t := s.tape[i]
	return material(s.pool, {t.offset,t.size})
}

@(private)
required :: proc(s: ^Schema, obj, value: u32, field: string) -> bool {
	if value != 0 {return true}
	s.err = {code = .Missing_Field, token = obj, offset = s.tape[obj].end-1, missing = field}
	return false
}

// Scan only the immediate members. Compare decoded keys against a bounded
// whitelist, then check mandatory fields in declaration order.
@(private)
fields :: proc(s: ^Schema, obj: u32, names: []string, mandatory: int, f: ^Fields) -> bool {
	assert(len(names) <= len(f.values) && mandatory <= len(names))
	if s.tape[obj].kind != .Object {return reject(s,obj,.Wrong_Type)}
	f^ = {}
	for i := obj+1; i < s.tape[obj].next; i = s.tape[i+1].next {
		key := decoded(s,i)
		found := false
		for name,k in names {
			if key != name {continue}
			if f.values[k] != 0 {return reject(s,i,.Duplicate_Key,f.values[k]-1)}
			f.values[k], found = i+1, true
			break
		}
		if !found {return reject(s,i,.Unsupported)}
	}
	for k in 0..<mandatory {
		if !required(s,obj,f.values[k],names[k]) {return false}
	}
	return true
}

@(private)
id_field :: proc(s: ^Schema, i: u32) -> bool {
	if s.tape[i].kind != .Text {return reject(s,i,.Wrong_Type)}
	return valid_id(decoded(s,i)) || reject(s,i,.Invalid_Id)
}

@(private)
text_field :: proc(s: ^Schema, i: u32) -> bool {
	if s.tape[i].kind != .Text {return reject(s,i,.Wrong_Type)}
	return valid_text(decoded(s,i)) || reject(s,i,.Invalid_Text)
}

@(private)
schema_operand :: proc(s: ^Schema, i: u32) -> bool {
	if !s.extended || s.tape[i].kind != .Object {return text_field(s,i)}
	f: Fields
	return fields(s,i,{"param"},1,&f) && id_field(s,f.values[0])
}

@(private)
choice :: proc(s: ^Schema, i: u32, names: []string) -> bool {
	if s.tape[i].kind != .Text {return reject(s,i,.Wrong_Type)}
	for name in names {
		if name == decoded(s,i) {return true}
	}
	return reject(s,i,.Unsupported)
}

@(private)
positive :: proc(s: ^Schema, i, limit: u32) -> bool {
	t := s.tape[i]
	if t.kind != .Number {return reject(s,i,.Wrong_Type)}
	n: u32
	for b in s.source[t.start:t.end] {
		if b < '0' || b > '9' {return reject(s,i,.Invalid_Value)}
		digit := u32(b-'0')
		if digit > limit || n > (limit-digit)/10 {return reject(s,i,.Invalid_Value)}
		n = n*10 + digit
	}
	return n != 0 || reject(s,i,.Invalid_Value)
}

@(private)
dependencies :: proc(s: ^Schema, i: u32) -> bool {
	if s.tape[i].kind != .Array {return reject(s,i,.Wrong_Type)}
	for j := i+1; j < s.tape[i].next; j = s.tape[j].next {
		if s.dependency_count == 256 {return reject(s,j,.Count_Limit)}
		if !id_field(s,j) {return false}
		for k := i+1; k < j; k += 1 {
			if decoded(s,k) == decoded(s,j) {return reject(s,j,.Duplicate_Id,k)}
		}
		s.dependency_count += 1
	}
	return true
}

@(private)
schema_node :: proc(s: ^Schema, i: u32, row: ^Declaration) -> bool {
	names := []string{"id","kind","text","placement","role","requires"}
	f: Fields
	if !fields(s,i,names[:6 if s.extended else 3],2,&f) {return false}
	id, kind, text, placement, role, deps := f.values[0], f.values[1], f.values[2], f.values[3], f.values[4], f.values[5]
	if !id_field(s,id) || !choice(s,kind,{"literal","pass","fail","agent"}) {return false}
	if decoded(s,kind) == "literal" {
		if !required(s,i,text,"text") || !schema_operand(s,text) {return false}
	} else if text != 0 {return reject(s,text-1,.Unsupported)}
	if placement != 0 && !choice(s,placement,{"local"}) {return false}
	if role != 0 {
		if decoded(s,kind) == "agent" {
			if !choice(s,role,{"assistant","reviewer"}) {return false}
		} else if !choice(s,role,{"compute"}) {return false}
	}
	if deps != 0 && !dependencies(s,deps) {return false}
	row^ = {decoded(s,id),s.tape[id].start,i}
	return true
}

@(private)
schema_step :: proc(s: ^Schema, i: u32, row: ^Declaration) -> bool {
	names := []string{"id","nodeId","input","failurePolicy"}
	f: Fields
	if !fields(s,i,names[:4 if s.extended else 2],2,&f) {return false}
	id, node, input, policy := f.values[0], f.values[1], f.values[2], f.values[3]
	if !id_field(s,id) || !id_field(s,node) {return false}
	if input != 0 {
		if !fields(s,input,{"kind","value"},1,&f) || !choice(s,f.values[0],{"incoming","constant","prefix"}) {return false}
		v := f.values[1]
		if decoded(s,f.values[0]) == "incoming" {
			if v != 0 {return reject(s,v-1,.Unsupported)}
		} else if !required(s,input,v,"value") || !schema_operand(s,v) {return false}
	}
	if policy != 0 {
		if !fields(s,policy,{"kind","text"},1,&f) || !choice(s,f.values[0],{"fail","advisory"}) {return false}
		v := f.values[1]
		if decoded(s,f.values[0]) == "fail" {
			if v != 0 {return reject(s,v-1,.Unsupported)}
		} else if !required(s,policy,v,"text") || !schema_operand(s,v) {return false}
	}
	row^ = {decoded(s,id),s.tape[id].start,i}
	return true
}

@(private)
schema_edge :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	if !fields(s,i,{"fromStepId","target"},2,&f) || !id_field(s,f.values[0]) {return false}
	target := f.values[1]
	if !fields(s,target,{"kind","toStepId","equals","otherwise","targetStepId","joinStepId","fanoutDecl"},1,&f) ||
	   !choice(s,f.values[0],{"local","fanout"}) {return false}
	if decoded(s,f.values[0]) == "local" {
		if !fields(s,target,{"kind","toStepId","equals","otherwise"},2,&f) || !id_field(s,f.values[1]) {return false}
		eq, other := f.values[2], f.values[3]
		if eq != 0 && !schema_operand(s,eq) {return false}
		if other != 0 {
			if eq != 0 {return reject(s,max(eq,other),.Invalid_Value)}
			if s.tape[other].kind == .False {return reject(s,other,.Invalid_Value)}
			if s.tape[other].kind != .True {return reject(s,other,.Wrong_Type)}
		}
		return true
	}
	if !fields(s,target,{"kind","targetStepId","joinStepId","fanoutDecl"},4,&f) ||
	   !id_field(s,f.values[1]) || !id_field(s,f.values[2]) {return false}
	wave := f.values[3]
	// The window key is only a member for an opted in noko-plan-1 source.
	// Otherwise it is an unknown key exactly as before.
	names := []string{"items","concurrency","window"}
	if !fields(s,wave,names[:3 if s.window && s.extended else 2],2,&f) {return false}
	items, flag := f.values[0], f.values[2]
	windowed := false
	if flag != 0 {
		if s.tape[flag].kind == .False {return reject(s,flag,.Invalid_Value)}
		if s.tape[flag].kind != .True {return reject(s,flag,.Wrong_Type)}
		windowed = true
	}
	if s.tape[items].kind != .Array {return reject(s,items,.Wrong_Type)}
	count: u32
	for j := items+1; j < s.tape[items].next; j = s.tape[j].next {
		if windowed {
			if count == WINDOW_MAX_ITEMS || s.window_items == WINDOW_MAX_ITEMS {return reject(s,j,.Count_Limit)}
		} else if count == 8 {return reject(s,j,.Count_Limit)}
		if !schema_operand(s,j) {return false}
		count += 1
		if windowed {s.window_items += 1}
	}
	if windowed {return positive(s,f.values[1],WINDOW_MAX_CONCURRENCY)}
	if count == 0 {return reject(s,items,.Count_Limit)}
	return positive(s,f.values[1],min(count,2))
}

@(private)
schema_array :: proc(s: ^Schema, i: u32, layer: ^Layer, member: Member) -> bool {
	if s.tape[i].kind != .Array {return reject(s,i,.Wrong_Type)}
	n, k, e := s.node_count, s.step_count, s.edge_count
	for j := i+1; j < s.tape[i].next; j = s.tape[j].next {
		#partial switch member {
		case .Nodes:
			if s.node_count == len(s.nodes) {return reject(s,j,.Count_Limit)}
			if !schema_node(s,j,&s.nodes[s.node_count]) {return false}
			s.node_count += 1
		case .Steps:
			if s.step_count == len(s.steps) {return reject(s,j,.Count_Limit)}
			if !schema_step(s,j,&s.steps[s.step_count]) {return false}
			s.step_count += 1
		case .Transitions:
			if s.edge_count == len(s.transitions) {return reject(s,j,.Count_Limit)}
			if !schema_edge(s,j) {return false}
			s.transitions[s.edge_count] = {j, s.tape[j].start}
			s.edge_count += 1
		}
	}
	#partial switch member {
	case .Nodes: layer.nodes = s.nodes[n:s.node_count]
	case .Steps: layer.steps = s.steps[k:s.step_count]
	case .Transitions: layer.transitions = s.transitions[e:s.edge_count]
	}
	return true
}

@(private)
schema_parameters :: proc(s: ^Schema, i: u32) -> bool {
	if s.tape[i].kind != .Array {return reject(s,i,.Wrong_Type)}
	for j := i+1; j < s.tape[i].next; j = s.tape[j].next {
		if s.param_count == 64 {return reject(s,j,.Count_Limit)}
		f: Fields
		if !fields(s,j,{"name","type","default"},2,&f) ||
		   !id_field(s,f.values[0]) || !choice(s,f.values[1],{"text"}) {return false}
		if f.values[2] != 0 && !text_field(s,f.values[2]) {return false}
		s.param_count += 1
	}
	return true
}

@(private)
schema_definition :: proc(s: ^Schema, obj: u32, f: ^Fields) -> bool {
	if s.definitions == len(s.layers) {return reject(s,obj,.Count_Limit)}
	layer := &s.layers[s.definitions]
	s.definitions += 1
	id, entry, parent := f.values[0], f.values[1], f.values[5]
	if !id_field(s,id) {return false}
	layer.definition = {decoded(s,id),s.tape[id].start,obj}
	if entry != 0 {
		if !id_field(s,entry) {return false}
		layer.entry = {decoded(s,entry),s.tape[entry].start,entry}
	}
	for member,k in ([3]Member{.Nodes,.Steps,.Transitions}) {
		index := f.values[k+2]
		if index != 0 && !schema_array(s,index,layer,member) {return false}
	}
	if parent != 0 {
		if !id_field(s,parent) {return false}
		layer.parent = {decoded(s,parent),s.tape[parent].start,parent}
	}
	if f.values[6] != 0 && !schema_parameters(s,f.values[6]) {return false}
	if f.values[7] != 0 && !dependencies(s,f.values[7]) {return false}
	return true
}

// The format discriminator selects a closed vocabulary. Never retry a
// rejected record under a more permissive vocabulary. Schema is single-use
// caller-owned scratch because its layer slices refer to its own arrays.
@(private)
schema_check :: proc(s: ^Schema) -> bool {
	root := []string{"format","id","entryStepId","nodes","steps","transitions","extends","parameters","requires","bases","maxIssues"}
	f: Fields
	if s.tape[0].kind != .Object {return reject(s,0,.Wrong_Type)}
	for i: u32 = 1; i < s.tape[0].next; i = s.tape[i+1].next {
		if decoded(s,i) == "format" {
			s.extended = s.tape[i+1].kind == .Text && decoded(s,i+1) == "noko-plan-1"
			break
		}
	}
	if !fields(s,0,root[:11 if s.extended else 6],2 if s.extended else 6,&f) ||
	   !choice(s,f.values[0],{"noko-local-v1","noko-plan-1"}) {return false}
	def: Fields
	copy(def.values[:8],f.values[1:9])
	if !schema_definition(s,0,&def) {return false}
	bases, limit := f.values[9], f.values[10]
	if bases != 0 {
		if s.tape[bases].kind != .Array {return reject(s,bases,.Wrong_Type)}
		for j := bases+1; j < s.tape[bases].next; j = s.tape[j].next {
			if s.definitions == len(s.layers) {return reject(s,j,.Count_Limit)}
			if !fields(s,j,root[1:9],1,&def) || !schema_definition(s,j,&def) {return false}
		}
	}
	return limit == 0 || positive(s,limit,256)
}
