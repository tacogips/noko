package flowplan

import ds "../datastep"

@(private)
Graph_Mixed :: struct {
	present: bool,
	edge: Edge_Index,
	worker: Step_Index,
	pin: Span,
}

@(private)
hex_nibble :: proc "contextless" (b: u8) -> (u8, bool) {
	switch b {
	case '0'..='9': return b-'0', true
	case 'a'..='f': return b-'a'+10, true
	}
	return 0, false
}

@(private)
mixed_digest :: proc "contextless" (text: string) -> (digest: [32]u8, ok: bool) {
	if len(text) != 64 {return {}, false}
	for i in 0..<len(digest) {
		hi, high := hex_nibble(text[2*i])
		lo, low := hex_nibble(text[2*i+1])
		if !high || !low {return {}, false}
		digest[i] = hi*16 + lo
	}
	return digest, true
}

@(private)
schema_mixed :: proc(s: ^Schema, target: u32) -> bool {
	if !s.commands {return reject(s,target,.Unsupported)}
	f: Fields
	if !fields(s,target,{"kind","indexTargets","joinStepId","fanoutDecl"},4,&f) ||
	   !id_field(s,f.values[2]) {return false}
	mapping, wave := f.values[1], f.values[3]
	if s.tape[mapping].kind != .Array {return reject(s,mapping,.Wrong_Type)}
	end := s.tape[mapping].next
	first := mapping+1
	if first >= end {return reject(s,mapping,.Count_Limit)}
	second := s.tape[first].next
	if second >= end || s.tape[second].next != end {return reject(s,mapping,.Count_Limit)}
	if !fields(s,first,{"targetStepId","retryFailed"},2,&f) || !id_field(s,f.values[0]) {return false}
	first_id := f.values[0]
	if s.tape[f.values[1]].kind != .True {return reject(s,f.values[1],.Invalid_Value)}
	if !fields(s,second,{"targetStepId","calleeDigest"},2,&f) || !id_field(s,f.values[0]) {return false}
	if decoded(s,first_id) == decoded(s,f.values[0]) {return reject(s,f.values[0],.Duplicate_Id,first_id)}
	pin := f.values[1]
	if s.tape[pin].kind != .Text {return reject(s,pin,.Wrong_Type)}
	if _, ok := mixed_digest(decoded(s,pin)); !ok {return reject(s,pin,.Invalid_Value)}
	if !fields(s,wave,{"itemsFrom","concurrency","writeOwnership","dependencies","failurePolicy"},5,&f) {return false}
	if !schema_dynamic(s,wave) {return false}
	items, capacity, ownership, deps, policy := f.values[0], f.values[1], f.values[2], f.values[3], f.values[4]
	if decoded(s,items) != "/items" || validated_uint(s,capacity) != 2 ||
	   decoded(s,lookup_member(s,ownership,"mode")) != "shared-workspace" ||
	   decoded(s,lookup_member(s,deps,"branchIdFrom")) != "/0/id" ||
	   decoded(s,lookup_member(s,deps,"dependsOnFrom")) != "/0/deps" ||
	   decoded(s,policy) != "collect-all" {return reject(s,wave,.Invalid_Value)}
	return true
}

@(private)
lower_mixed :: proc(p: ^Preparation, g: ^Graph, edge: ^Graph_Edge, mapping: u32) -> Graph_Error {
	s := &p.schema
	second := s.tape[mapping+1].next
	id := lookup_member(s,second,"targetStepId")
	index, found := resolve_record(&p.merged.steps,decoded(s,id))
	if !found {return graph_fault(s,.Missing_Target,id)}
	worker := Step_Index(index)
	row := &g.steps[worker]
	if g.mixed.present || worker == edge.source || row.role != .Ordinary {
		return graph_fault(s,.Role_Conflict,id)
	}
	pin := lookup_member(s,second,"calleeDigest")
	row.role, row.owner = .Worker, edge.source
	g.mixed = {present = true, edge = Edge_Index(g.n_edges-1), worker = worker, pin = token_span(s.tape[pin])}
	return {}
}

@(private)
check_mixed_batch :: proc(s: ^Schema, config: u32) -> bool {
	f: Fields
	if !fields(s,config,{"items","size","bindItems","uniqueBy"},4,&f) {return false}
	items := f.values[0]
	size := s.tape[f.values[1]]
	if s.tape[items].kind != .Array || size.kind != .Number ||
	   string(s.source[size.start:size.end]) != "1" ||
	   s.tape[f.values[2]].kind != .True || decoded(s,f.values[3]) != "id" {return false}
	ids: [2]string
	deps: [2]u32
	next := items+1
	for i in 0..<len(ids) {
		if next >= s.tape[items].next || !fields(s,next,{"id","deps"},2,&f) ||
		   !id_field(s,f.values[0]) || s.tape[f.values[1]].kind != .Array {return false}
		ids[i], deps[i] = decoded(s,f.values[0]), f.values[1]
		next = s.tape[next].next
	}
	if next != s.tape[items].next || ids[0] == ids[1] {return false}
	has_parent: [2]bool
	for list,i in deps {
		child := list+1
		if child == s.tape[list].next {continue}
		if s.tape[child].kind != .Text || s.tape[child].next != s.tape[list].next ||
		   decoded(s,child) != ids[1-i] {return false}
		has_parent[i] = true
	}
	return !has_parent[0] || !has_parent[1]
}

@(private)
check_mixed :: proc(p: ^Preparation, b: ^Backing) -> Diagnostic {
	g, s := &b.graph, &p.schema
	if !g.mixed.present {return {}}
	e := &g.edges[g.mixed.edge]
	bad := Diagnostic{code = .Invalid_Policy, phase = .Graph, at = b.steps[e.source].at}
	if g.n_steps != 5 || g.n_nodes != 5 || g.n_edges != 2 || g.entry == e.source {return bad}
	seed := g.steps[g.entry]
	batch, local, external, join := g.steps[e.source], g.steps[e.destination], g.steps[g.mixed.worker], g.steps[e.join]
	if seed.route != .Local || g.edges[seed.first].destination != e.source ||
	   g.nodes[seed.node].kind != .Literal || material(p.pool,g.nodes[seed.node].text) != "{}" ||
	   join.route != .Finish ||
	   g.nodes[batch.node].kind != .Data || b.datas[batch.node].op != u32(ds.Op.Batch) ||
	   b.datas[batch.node].input_as != u32(ds.Input_As.Json) ||
	   g.nodes[join.node].kind != .Data || b.datas[join.node].op != u32(ds.Op.Gather) ||
	   g.nodes[local.node].kind != .Command || g.nodes[external.node].kind != .Workflow {return bad}
	for step in p.merged.steps.rows[:g.n_steps] {
		if lookup_member(s,step.decl.token,"input") != 0 ||
		   lookup_member(s,step.decl.token,"failurePolicy") != 0 {return bad}
	}
	nodes := &p.merged.nodes.rows
	batch_obj := lookup_member(s,nodes[batch.node].decl.token,"data")
	join_obj := lookup_member(s,nodes[join.node].decl.token,"data")
	f: Fields
	if !check_mixed_batch(s,lookup_member(s,batch_obj,"config")) ||
	   !fields(s,lookup_member(s,join_obj,"config"),{"groupId","selectedIdsFrom"},2,&f) ||
	   decoded(s,f.values[0]) != p.merged.steps.rows[e.source].decl.id ||
	   decoded(s,f.values[1]) != "/ids" {return bad}
	if s.tape[lookup_member(s,nodes[seed.node].decl.token,"text")].kind != .Text {return bad}
	cmd := b.commands[local.node]
	if !cmd.repeatable || cmd.output != .Stdout || cmd.accept_any || cmd.tracking {return bad}
	argv := lookup_member(s,lookup_member(s,nodes[local.node].decl.token,"command"),"argv")
	for arg := argv+1; arg < s.tape[argv].next; arg = s.tape[arg].next {
		if s.tape[arg].kind != .Text {return bad}
	}
	call := b.workflows[external.node]
	if Call_Input(call.input_as) != .Text || material(p.pool,call.parameter) != "batch" {return bad}
	return {}
}
