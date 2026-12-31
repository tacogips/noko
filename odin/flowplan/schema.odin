package flowplan

import "core:mem"
import "../agentaccess"
import sp "../stdoutprojection"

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
	effective: bool,
	watched: bool,
	source, pool: []u8,
	tape: []Token,
	allocator: mem.Allocator,
	allocation_failed: bool,
	social_objects: [512]u32,
	social_count: int,
	stdout_schema_scratch: ^sp.Schema_Scratch,
	extended: bool,
	commands: bool, // noko-plan-2: noko-plan-1 plus the command kind
	window: bool, // the caller opted in to checked window declarations
	window_items: u32, // operands of window declarations seen so far
	err: Schema_Error,
	layers: [16]Layer,
	definitions: u32,
	nodes, steps: [512]Declaration,
	transitions: [256]Transition_Ref,
	node_count, step_count, edge_count, param_count, dependency_count: u32,
	environment_count, variant_count: u32,
	question_count: u32, // boolean question declarations across every layer
}

#assert(size_of(Schema) + size_of(Merged) + 65536*size_of(Token) <= 8*1024*1024)

@(private)
Fields :: struct {
	values: [24]u32,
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
	// The common members, then one member per kind from "command" on.
	names: [24]string
	names[0], names[1], names[2], names[3] = "id", "kind", "text", agentaccess.KEY
	names[4], names[5], names[6] = "placement", "role", "requires"
	used := 7
	for name in KIND_NAMES[LEGACY_KINDS:] {
		names[used] = name
		used += 1
	}
	f: Fields
	if !s.commands {used = 7 if s.extended else 4}
	names[used], names[used+1] = "requiredEnvironment", "promptVariants"
	if !fields(s,i,names[:used+2],2,&f) {return false}
	environment, variants := f.values[used], f.values[used+1]
	f.values[used], f.values[used+1] = 0, 0
	if environment != 0 && !schema_environment(s,environment) {return false}
	id, kind, text, sandbox := f.values[0], f.values[1], f.values[2], f.values[3]
	placement, role, deps := f.values[4], f.values[5], f.values[6]
	if !id_field(s,id) || !choice(s,kind,KIND_NAMES[:len(KIND_NAMES) if s.commands else LEGACY_KINDS]) {return false}
	for name, k in KIND_NAMES[LEGACY_KINDS:] {
		value := f.values[7+k]
		if decoded(s,kind) == name {
			if !required(s,i,value,name) || !schema_kind_member(s,name,value) {return false}
		} else if value != 0 {return reject(s,value-1,.Unsupported)}
	}
	if decoded(s,kind) == "literal" {
		if !required(s,i,text,"text") || !schema_operand(s,text) {return false}
	} else if text != 0 {return reject(s,text-1,.Unsupported)}
	if sandbox != 0 {
		if decoded(s,kind) != "agent" && decoded(s,kind) != "command" {return reject(s,sandbox-1,.Unsupported)}
		if s.tape[sandbox].kind != .Text {return reject(s,sandbox,.Wrong_Type)}
		if _, ok := agentaccess.parse(decoded(s,sandbox)); !ok {return reject(s,sandbox,.Unsupported)}
	}
	if placement != 0 && !choice(s,placement,{"local"}) {return false}
	if role != 0 {
		if decoded(s,kind) == "agent" {
			if !choice(s,role,{"assistant","reviewer"}) {return false}
		} else if !choice(s,role,{"compute"}) {return false}
	}
	if deps != 0 && !dependencies(s,deps) {return false}
	if variants != 0 {
		if decoded(s,kind) != "agent" {return reject(s,variants-1,.Unsupported)}
		if !schema_variants(s,variants) {return false}
	}
	row^ = {decoded(s,id),s.tape[id].start,i}
	return true
}

@(private)
schema_step :: proc(s: ^Schema, i: u32, row: ^Declaration) -> bool {
	names := []string{"id","nodeId","input","failurePolicy","timeoutMs"}
	f: Fields
	timeouts := s.effective || (s.watched && s.extended)
	if !fields(s,i,names[:5 if timeouts else 4 if s.extended else 2],2,&f) {return false}
	id, node, input, policy := f.values[0], f.values[1], f.values[2], f.values[3]
	if !id_field(s,id) || !id_field(s,node) {return false}
	if timeout := f.values[4]; timeout != 0 && !positive(s,timeout,86_399_000) {return false}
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
	if !fields(s,target,{"kind","toStepId","equals","otherwise","targetStepId","joinStepId","fanoutDecl","indexTargets"},1,&f) ||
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
	if lookup_member(s,target,"indexTargets") != 0 {return schema_mixed(s,target)}
	if !fields(s,target,{"kind","targetStepId","joinStepId","fanoutDecl"},4,&f) ||
	   !id_field(s,f.values[1]) || !id_field(s,f.values[2]) {return false}
	wave := f.values[3]
	if s.commands && s.tape[wave].kind == .Object && lookup_member(s,wave,"itemsFrom") != 0 {return schema_dynamic(s,wave)}
	// The window key is only a member for an opted in noko-plan-1 source and the
	// question key only for noko-plan-1. Otherwise each is an unknown key.
	names := [4]string{"items","concurrency","",""}
	used, window_at, question_at := 2, 0, 0
	if s.window && s.extended {
		window_at, names[used] = used, "window"
		used += 1
	}
	if s.extended {
		question_at, names[used] = used, "question"
		used += 1
	}
	if !fields(s,wave,names[:used],2,&f) {return false}
	items, concurrency := f.values[0], f.values[1]
	flag := f.values[window_at] if window_at != 0 else 0
	question := f.values[question_at] if question_at != 0 else 0
	windowed := false
	if flag != 0 {
		if s.tape[flag].kind == .False {return reject(s,flag,.Invalid_Value)}
		if s.tape[flag].kind != .True {return reject(s,flag,.Wrong_Type)}
		windowed = true
	}
	// A question never applies to a windowed wave.
	if windowed && question != 0 {return reject(s,question-1,.Unsupported)}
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
	if windowed {return positive(s,concurrency,WINDOW_MAX_CONCURRENCY)}
	if count == 0 {return reject(s,items,.Count_Limit)}
	if !positive(s,concurrency,min(count,2)) {return false}
	return question == 0 || schema_question(s,question,count,concurrency)
}

// The closed typed response declaration. All five members are mandatory. No
// member accepts substitution, a default, null or a coercion. A question needs
// a serial wave and the whole definition may declare only one.
@(private)
schema_question :: proc(s: ^Schema, i, items, concurrency: u32) -> bool {
	if s.question_count != 0 {return reject(s,i-1,.Count_Limit)}
	s.question_count += 1
	f: Fields
	if !fields(s,i,{"id","item","prompt","response","required"},5,&f) || !id_field(s,f.values[0]) {return false}
	item, prompt, response, needed := f.values[1], f.values[2], f.values[3], f.values[4]
	t := s.tape[item]
	if t.kind != .Number {return reject(s,item,.Wrong_Type)}
	// At most eight items, so the canonical unsigned spelling is one digit.
	if t.end-t.start != 1 || s.source[t.start] < '0' || u32(s.source[t.start]-'0') >= items {
		return reject(s,item,.Invalid_Value)
	}
	if s.tape[prompt].kind != .Text {return reject(s,prompt,.Wrong_Type)}
	if !valid_prompt(decoded(s,prompt)) {return reject(s,prompt,.Invalid_Text)}
	if !choice(s,response,{"boolean"}) {return false}
	if s.tape[needed].kind == .False {return reject(s,needed,.Invalid_Value)}
	if s.tape[needed].kind != .True {return reject(s,needed,.Wrong_Type)}
	if validated_uint(s,concurrency) != 1 {return reject(s,concurrency,.Unsupported)}
	return true
}

// Visible printable ASCII of 1 through 128 bytes, as the run-wait contract.
@(private)
valid_prompt :: proc(value: string) -> bool {
	if len(value) == 0 || len(value) > QUESTION_MAX_PROMPT {return false}
	visible := false
	for i in 0..<len(value) {
		c := value[i]
		if c < 0x20 || c > 0x7e {return false}
		if c != ' ' {visible = true}
	}
	return visible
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
		   !id_field(s,f.values[0]) {return false}
		if s.effective && s.tape[f.values[1]].kind == .Text && decoded(s,f.values[1]) == "json" {
			s.param_count += 1
			continue
		}
		if !choice(s,f.values[1],{"text"}) {return false}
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
	if f.values[8] != 0 && !schema_environment(s,f.values[8]) {return false}
	return true
}

// The format discriminator selects a closed vocabulary. Never retry a
// rejected record under a more permissive vocabulary. Schema is single-use
// caller-owned scratch because its layer slices refer to its own arrays.
@(private)
schema_check :: proc(s: ^Schema) -> bool {
	root := []string{"format","id","entryStepId","nodes","steps","transitions","extends","parameters","requires","bases","maxIssues",""}
	f: Fields
	if s.tape[0].kind != .Object {return reject(s,0,.Wrong_Type)}
	for i: u32 = 1; i < s.tape[0].next; i = s.tape[i+1].next {
		if decoded(s,i) == "format" {
			s.commands = s.tape[i+1].kind == .Text && decoded(s,i+1) == "noko-plan-2"
			s.extended = s.commands || s.tape[i+1].kind == .Text && decoded(s,i+1) == "noko-plan-1"
			break
		}
	}
	used := 11 if s.extended else 6
	root[used] = "requiredEnvironment"
	if !fields(s,0,root[:used+1],2 if s.extended else 6,&f) ||
	   !choice(s,f.values[0],{"noko-local-v1","noko-plan-1","noko-plan-2"}) {return false}
	def: Fields
	environment := f.values[used]
	f.values[used] = 0
	copy(def.values[:8],f.values[1:9])
	def.values[8] = environment
	if !schema_definition(s,0,&def) {return false}
	bases, limit := f.values[9], f.values[10]
	if bases != 0 {
		if s.tape[bases].kind != .Array {return reject(s,bases,.Wrong_Type)}
		for j := bases+1; j < s.tape[bases].next; j = s.tape[j].next {
			if s.definitions == len(s.layers) {return reject(s,j,.Count_Limit)}
			if !fields(s,j,{"id","entryStepId","nodes","steps","transitions","extends","parameters","requires","requiredEnvironment"},1,&def) || !schema_definition(s,j,&def) {return false}
		}
	}
	return limit == 0 || positive(s,limit,256)
}
