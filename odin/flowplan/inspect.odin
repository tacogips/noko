package flowplan

import "../agentaccess"

Summary :: struct {
	id: string,
	entry: Step_Index,
	nodes, steps, edges, parameters, dependencies, agents, commands, plugins, natives: u32,
	max_issues, max_width: u32,
	explicit_limit: bool,
	revision, instance: [32]u8,
}

Node_View :: struct {
	id: string,
	at: Location,
	kind: Node_Kind,
	role: Role,
	literal_size: u32,
	access: agentaccess.Access, // source .None for non-agent nodes
}

Step_View :: struct {
	id: string,
	at: Location,
	node: Node_Index,
	role: Step_Role,
	owner: Step_Index,
	route: Route_Kind,
	first: Edge_Index,
	projection: Projection,
	value_size, advisory_size, incoming_limit: u32,
}

Edge_View :: struct {
	source, destination: Step_Index,
	ordinal, equals_size: u32,
	wave: bool,
	join: Step_Index,
	items, concurrency: u32,
	dynamic_items: bool, // itemsFrom; wave is true and items is zero
}

QUESTION_MAX_PROMPT :: 128

Response_Type :: enum u8 {Invalid, Boolean}
Question_Status :: enum u8 {Absent, Present, Invalid}

// The pinned typed response of a plan. id and prompt borrow the plan.
Question_View :: struct {
	source: Step_Index,
	edge: Edge_Index,
	worker, join: Step_Index,
	item: u32,
	id, prompt: string,
	response: Response_Type,
	required: bool,
}

// Checked access to the one question record. Absent means the plan declares
// none. Invalid means the plan or its record is inconsistent and nothing may
// run from it.
question :: proc(p: ^Plan) -> (v: Question_View, status: Question_Status) {
	b := backing(p)
	if b == nil {return {},.Invalid}
	g := &b.graph
	q := g.question
	if !q.present {return {},.Absent}
	if u32(q.edge) >= g.n_edges {return {},.Invalid}
	e := &g.edges[q.edge]
	if u32(e.source) >= g.n_steps || u32(e.destination) >= g.n_steps || u32(e.join) >= g.n_steps {return {},.Invalid}
	source, worker, join := &g.steps[e.source], &g.steps[e.destination], &g.steps[e.join]
	if source.route != .Fanout || source.first != q.edge || e.window || e.concurrency != 1 || q.item >= e.count ||
	   worker.role != .Worker || worker.owner != e.source || join.role != .Join || join.owner != e.source ||
	   g.nodes[worker.node].kind != .Agent || worker.projection != .Incoming {
		return {},.Invalid
	}
	id, prompt := material(b.pool,q.id), material(b.pool,q.prompt)
	if !valid_id(id) || !valid_prompt(prompt) {return {},.Invalid}
	return {e.source,q.edge,e.destination,e.join,q.item,id,prompt,.Boolean,true},.Present
}

summary :: proc(p: ^Plan) -> (v: Summary, ok: bool) {
	b := backing(p)
	if b == nil {return {},false}
	g := &b.graph
	v.id,v.entry = material(b.pool,b.workflow),g.entry
	v.nodes,v.steps,v.edges = g.n_nodes,g.n_steps,g.n_edges
	v.parameters,v.dependencies = b.n_params,b.n_deps
	v.revision,v.instance = b.revision,b.instance
	v.explicit_limit = g.max_issues != 0
	v.max_issues = g.max_issues if v.explicit_limit else 256
	if b.effective_limit != 0 {v.max_issues = b.effective_limit}
	v.max_width = b.effective_width
	for st in g.steps[:g.n_steps] {
		if g.nodes[st.node].kind == .Agent {v.agents += 1}
		if g.nodes[st.node].kind == .Command {v.commands += 1}
		if g.nodes[st.node].kind == .Plugin {v.plugins += 1}
		if g.nodes[st.node].kind == .Native {v.natives += 1}
	}
	return v,true
}

node :: proc(p: ^Plan, i: Node_Index) -> (Node_View,bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_nodes {return {},false}
	n := &b.graph.nodes[i]
	return {material(b.pool,b.nodes[i].span),b.nodes[i].at,n.kind,b.roles[i],n.text.size,b.access[i]},true
}

step :: proc(p: ^Plan, i: Step_Index) -> (Step_View,bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_steps {return {},false}
	st := &b.graph.steps[i]
	return {material(b.pool,b.steps[i].span),b.steps[i].at,st.node,st.role,st.owner,st.route,
	        st.first,st.projection,st.value.size,st.advisory.size,st.incoming},true
}

// The explicit per-step timeout, present only on effective agent steps.
step_timeout_ms :: proc(p: ^Plan, i: Step_Index) -> u64 {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_steps {return 0}
	return u64(b.graph.steps[i].timeout_ms)
}

edge :: proc(p: ^Plan, i: Edge_Index) -> (Edge_View,bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_edges {return {},false}
	e := &b.graph.edges[i]
	// A window edge reports zero legacy items so a legacy consumer rejects it.
	// Use window_edge for its mode, count and operands.
	return {e.source,e.destination,e.ordinal,e.equals.size,e.count != 0 || e.window || e.dynamic_items,e.join,e.count,e.concurrency,e.dynamic_items},true
}

item :: proc(p: ^Plan, i: Edge_Index, k: u32) -> (u32,bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_edges || k >= b.graph.edges[i].count {return 0,false}
	return b.graph.edges[i].items[k].size,true
}

requirement :: proc(p: ^Plan, i: u32) -> (string,Location,bool) {
	b := backing(p)
	if b == nil || i >= b.n_deps {return "",{},false}
	return material(b.pool,b.deps[i].span),b.deps[i].at,true
}

// Read-only membership queries over the effective requirements. Both return
// the first offending ID in input order with a safe capability location, or
// a zero diagnostic. Neither changes admission semantics.
unrequired_dependency :: proc(p: ^Plan, ids: []string) -> Diagnostic {
	b := backing(p)
	if b == nil {return {code=.Internal,phase=.Admission,at=invalid_plan_location()}}
	for id,i in ids {
		found := false
		for dep in b.deps[:b.n_deps] {
			if material(b.pool,dep.span) == id {found = true; break}
		}
		if !found {return {code=.Denied,denial=.Dependency,phase=.Admission,at=external_location(.Caps,i,false)}}
	}
	return {}
}

unapproved_dependency :: proc(ids, ceiling: []string) -> Diagnostic {
	for id,i in ids {
		found := false
		for approved in ceiling {
			if approved == id {found = true; break}
		}
		if !found {return {code=.Denied,denial=.Dependency,phase=.Admission,at=external_location(.Caps,i,false)}}
	}
	return {}
}

parameter :: proc(p: ^Plan, i: Param_Index) -> (string,u32,Location,bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.n_params {return "",0,{},false}
	return material(b.pool,b.params[i].span),b.param_sizes[i],b.params[i].at,true
}

find_step :: proc(p: ^Plan, id: string) -> (Step_Index,bool) {
	b := backing(p)
	if b == nil {return 0,false}
	for row,i in b.steps[:b.graph.n_steps] {
		if material(b.pool,row.span) == id {return Step_Index(i),true}
	}
	return 0,false
}

find_node :: proc(p: ^Plan, id: string) -> (Node_Index,bool) {
	b := backing(p)
	if b == nil {return 0,false}
	for row,i in b.nodes[:b.graph.n_nodes] {
		if material(b.pool,row.span) == id {return Node_Index(i),true}
	}
	return 0,false
}

Finish :: struct {}
Next :: struct {step: Step_Index}
Wave :: struct {edge: Edge_Index}
Route :: union {Finish,Next,Wave}

// A worker must complete through its owning wave. It cannot route itself.
route :: proc(p: ^Plan, i: Step_Index, output: string) -> (Route,Diagnostic) {
	b := backing(p)
	if b == nil {return nil,{code=.Internal,phase=.Execution,at=invalid_plan_location()}}
	if u32(i) >= b.graph.n_steps {return nil,{code=.Internal,phase=.Execution}}
	st := &b.graph.steps[i]
	if st.role == .Worker || b.graph.nodes[st.node].kind == .Fail {
		return nil,{code=.Usage,phase=.Execution,at=b.steps[i].at}
	}
	switch st.route {
	case .Finish: return Finish{},{}
	case .Fanout: return Wave{st.first},{}
	case .Local: return Next{b.graph.edges[st.first].destination},{}
	case .Branch:
		index := st.first
		if material(b.pool,b.graph.edges[index].equals) != output {index += 1}
		return Next{b.graph.edges[index].destination},{}
	}
	unreachable()
}
