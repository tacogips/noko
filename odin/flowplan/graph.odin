package flowplan

Node_Index :: distinct u32
Step_Index :: distinct u32
Edge_Index :: distinct u32
// Tags are fixed: a tag is never renumbered or reused. Sibling slices take the
// reserved numbers of docs/migration/noko-data-steps.md section 4.1.
Node_Kind :: enum u8 {
	Literal = 0,
	Pass    = 1,
	Fail    = 2,
	Agent   = 3,
	Command = 4,
	Sleep   = 5,
	Data    = 6,
	Records = 7,
	Plugin  = 8,
	Container = 9,
	Workflow = 10,
	Git     = 11,
	Native  = 12,
	Media   = 13,
}
Step_Role :: enum u8 {Ordinary, Worker, Join}
Route_Kind :: enum u8 {Finish, Local, Branch, Fanout}
Projection :: enum u8 {Incoming, Prefix, Constant}

@(private)
Graph_Code :: enum u8 {
	None, Missing_Entry, Missing_Node, Unused_Node, Missing_Source, Ambiguous_Route,
	Invalid_Guard, Missing_Target, Role_Conflict, Invalid_Entry, Unsupported,
	Cycle, Unreachable, Projection_Limit, Invalid_Policy, Count_Limit,
}

@(private)
Graph_Error :: struct {
	code: Graph_Code,
	offset, related: u32,
	has_related: bool,
}

@(private)
Graph_Node :: struct {
	kind: Node_Kind,
	authored_text: bool, // merged literal operand was a text token
	text: Span,
}

@(private)
Graph_Step :: struct {
	node: Node_Index,
	role: Step_Role,
	owner: Step_Index, // valid for worker and join
	route: Route_Kind,
	first: Edge_Index,
	projection: Projection,
	value, advisory: Span,
	incoming: u32,
	timeout_ms: u32,
}

@(private)
Graph_Edge :: struct {
	source, destination: Step_Index, // destination is the worker for a wave
	ordinal: u32, // authored order before grouping
	equals: Span, // nonempty on first branch arm only
	join: Step_Index,
	items: [8]Span,
	count, concurrency: u32,
	// A window edge never uses items or count. Its operands are the range
	// [window_first, window_first+window_count) of Graph.window_items.
	window: bool,
	window_first, window_count: u32,
	// A dynamic edge (dynamic.odin) has no items. "" is a valid pointer, so the
	// flag says which form this is.
	dynamic_items: bool,
	pointer: Span,
	dependencies, retry_declared, retry_failed: bool,
	branch_id_from, depends_on_from: Span,
	failure_policy: Failure_Policy,
	ownership: Write_Ownership,
}

// The one typed response declaration of a plan. Spans are plan-owned.
@(private)
Graph_Question :: struct {
	present: bool,
	edge: Edge_Index,
	layer, offset, item: u32,
	id, prompt: Span,
}

@(private)
Graph :: struct {
	entry: Step_Index,
	question: Graph_Question,
	mixed: Graph_Mixed,
	nodes: [128]Graph_Node,
	steps: [128]Graph_Step,
	edges: [256]Graph_Edge,
	n_nodes, n_steps, n_edges: u32,
	max_issues: u32, // zero means no authored limit and cycles forbidden
	// Flat plan-owned operand spans shared by every window edge in edge order.
	window_items: [WINDOW_MAX_ITEMS]Span,
	n_window: u32,
}

#assert(size_of(Graph) <= 64*1024)

@(private)
Source_Group :: struct {
	count: u32,
	ordinals: [2]u32,
}

@(private)
resolved_text :: proc(p: ^Preparation, i: u32) -> Span {
	if p.tokens[i].kind == .Object {return p.references[i]}
	return token_span(p.tokens[i])
}

// Only called for decimal tokens already bounded by positive in phase 2.
@(private)
validated_uint :: proc(s: ^Schema, i: u32) -> u32 {
	t := s.tape[i]
	n: u32
	for b in s.source[t.start:t.end] {n = 10*n + u32(b-'0')}
	return n
}

@(private)
graph_fault :: proc(s: ^Schema, code: Graph_Code, token: u32, related: u32 = 0) -> Graph_Error {
	return {code,s.tape[token].start,s.tape[related].start,related != 0}
}

@(private)
node_kind :: proc(s: ^Schema, token: u32) -> Node_Kind {
	switch decoded(s,lookup_member(s,token,"kind")) {
	case "literal": return .Literal
	case "pass": return .Pass
	case "agent": return .Agent
	case "fail": return .Fail
	case "command": return .Command
	case "sleep": return .Sleep
	case "data": return .Data
	case "records": return .Records
	case "plugin": return .Plugin
	case "container": return .Container
	case "workflow": return .Workflow
	case "git": return .Git
	case "native": return .Native
	case "media": return .Media
	}
	unreachable()
}

// Keep both arms until normalizeBranch has established an exclusive pair.
// Report malformed pairs in authored order, resolve valid pairs equality first.
@(private)
group_edges :: proc(p: ^Preparation, g: ^Graph, src: Step_Index, group: Source_Group) -> Graph_Error {
	if group.count == 0 {return {}}
	m, s := &p.merged, &p.schema
	st := &g.steps[src]
	ord := group.ordinals
	targets, equal, other: [2]u32
	wave: [2]bool
	for i in 0..<group.count {
		targets[i] = lookup_member(s,m.transitions[ord[i]].token,"target")
		wave[i] = decoded(s,lookup_member(s,targets[i],"kind")) == "fanout"
		equal[i] = lookup_member(s,targets[i],"equals")
		other[i] = lookup_member(s,targets[i],"otherwise")
	}
	if g.nodes[st.node].kind == .Fail {
		return graph_fault(s,.Ambiguous_Route,targets[0],m.nodes.rows[st.node].decl.token)
	}
	if group.count == 2 {
		if wave[0] || wave[1] {return graph_fault(s,.Ambiguous_Route,targets[1],targets[0])}
		if !(equal[0] != 0 && other[1] != 0 || other[0] != 0 && equal[1] != 0) {
			return graph_fault(s,.Invalid_Guard,targets[1],targets[0])
		}
		if other[0] != 0 {
			ord[0],ord[1] = ord[1],ord[0]
			targets[0],targets[1] = targets[1],targets[0]
			equal[0],equal[1] = equal[1],equal[0]
		}
		st.route = .Branch
	} else if wave[0] {
		st.route = .Fanout
	} else {
		if equal[0] != 0 || other[0] != 0 {return graph_fault(s,.Invalid_Guard,targets[0])}
		st.route = .Local
	}
	st.first = Edge_Index(g.n_edges)
	for i in 0..<group.count {
		target := targets[i]
		dest := lookup_member(s,target,"targetStepId" if wave[i] else "toStepId")
		mapping := lookup_member(s,target,"indexTargets")
		if mapping != 0 {dest = lookup_member(s,mapping+1,"targetStepId")}
		idx, found := resolve_record(&m.steps,decoded(s,dest))
		if !found {return graph_fault(s,.Missing_Target,dest)}
		edge := &g.edges[g.n_edges]
		g.n_edges += 1
		edge.source, edge.destination, edge.ordinal = src, Step_Index(idx), ord[i]
		if equal[i] != 0 {edge.equals = resolved_text(p,equal[i])}
		if i == 1 && g.edges[st.first].destination == edge.destination {
			return graph_fault(s,.Invalid_Guard,dest,lookup_member(s,targets[0],"toStepId"))
		}
		if !wave[i] {continue}
		join := lookup_member(s,target,"joinStepId")
		j, ok := resolve_record(&m.steps,decoded(s,join))
		if !ok {return graph_fault(s,.Missing_Target,join)}
		edge.join = Step_Index(j)
		if edge.destination == src {return graph_fault(s,.Role_Conflict,dest,m.steps.rows[src].decl.token)}
		if edge.join == src || edge.join == edge.destination {
			return graph_fault(s,.Role_Conflict,join,m.steps.rows[edge.join].decl.token)
		}
		for step, k in ([2]Step_Index{edge.destination,edge.join}) {
			row := &g.steps[step]
			if row.role != .Ordinary {
				return graph_fault(s,.Role_Conflict,dest if k == 0 else join,m.steps.rows[row.owner].decl.token)
			}
			row.role, row.owner = .Worker if k == 0 else .Join, src
		}
		if mapping != 0 {
			if err := lower_mixed(p,g,edge,mapping); err.code != .None {return err}
		}
		decl := lookup_member(s,target,"fanoutDecl")
		// Before the items loop: without items it would walk the root object.
		if lookup_member(s,decl,"itemsFrom") != 0 {dynamic_edge(s,edge,decl); continue}
		items := lookup_member(s,decl,"items")
		// The schema pass admits the window key only for an opted in compile.
		edge.window = lookup_member(s,decl,"window") != 0
		edge.window_first = g.n_window
		for item := items+1; item < s.tape[items].next; item = s.tape[item].next {
			if edge.window {
				if g.n_window == WINDOW_MAX_ITEMS {return graph_fault(s,.Count_Limit,item)}
				g.window_items[g.n_window] = resolved_text(p,item)
				g.n_window += 1
				edge.window_count += 1
				continue
			}
			edge.items[edge.count] = resolved_text(p,item)
			edge.count += 1
		}
		edge.concurrency = validated_uint(s,lookup_member(s,decl,"concurrency"))
		if question := lookup_member(s,decl,"question"); question != 0 {
			g.question = {
				present = true,
				edge    = Edge_Index(g.n_edges-1),
				layer   = m.transitions[ord[i]].layer,
				offset  = s.tape[question].start,
				item    = validated_uint(s,lookup_member(s,question,"item")),
				id      = token_span(s.tape[lookup_member(s,question,"id")]),
				prompt  = token_span(s.tape[lookup_member(s,question,"prompt")]),
			}
		}
	}
	return {}
}

// Static arcs include the synthetic worker return. They are used only for
// analysis. A worker completion is not a second dispatch of the join.
@(private)
successors :: proc(g: ^Graph, index: Step_Index, out: ^[2]Step_Index) -> int {
	st := &g.steps[index]
	if st.role == .Worker {
		out[0] = g.edges[g.steps[st.owner].first].join
		return 1
	}
	if st.route == .Finish {return 0}
	out[0] = g.edges[st.first].destination
	if st.route == .Fanout && g.mixed.present && g.mixed.edge == st.first {
		out[1] = g.mixed.worker
		return 2
	}
	if st.route == .Branch {
		out[1] = g.edges[st.first+1].destination
		return 2
	}
	return 1
}

@(private)
topology :: proc(p: ^Preparation, g: ^Graph) -> Graph_Error {
	queue: [128]Step_Index
	arcs: [2]Step_Index
	steps := p.merged.steps.rows[:g.n_steps]
	if g.max_issues == 0 {
		degree: [128]u32
		for _,i in steps {
			n := successors(g,Step_Index(i),&arcs)
			for target in arcs[:n] {degree[target] += 1}
		}
		tail := 0
		for _,i in steps {
			if degree[i] == 0 {queue[tail] = Step_Index(i); tail += 1}
		}
		for head := 0; head < tail; head += 1 {
			n := successors(g,queue[head],&arcs)
			for target in arcs[:n] {
				degree[target] -= 1
				if degree[target] == 0 {queue[tail] = target; tail += 1}
			}
		}
		for row,i in steps {
			if degree[i] != 0 {return graph_fault(&p.schema,.Cycle,row.decl.token)}
		}
	}
	seen: [128]bool
	seen[g.entry],queue[0] = true,g.entry
	tail := 1
	for head := 0; head < tail; head += 1 {
		n := successors(g,queue[head],&arcs)
		for target in arcs[:n] {
			if seen[target] {continue}
			seen[target],queue[tail] = true,target
			tail += 1
		}
	}
	for row,i in steps {
		if !seen[i] {return graph_fault(&p.schema,.Unreachable,row.decl.token)}
	}
	return {}
}

@(private)
MAX_PROMPT :: 196633

@(private)
check_policy :: proc(p: ^Preparation, g: ^Graph) -> Graph_Error {
	s := &p.schema
	steps := g.steps[:g.n_steps]
	for &st in steps {
		if st.role == .Worker {st.incoming = 4096}
		if st.role == .Join {st.incoming = MAX_PROMPT}
	}
	// Synchronous monotone max propagation. Every agent resets its output
	// bound, so even an authorized cycle cannot accumulate a growing prefix.
	for _ in 0..<g.n_steps {
		next: [128]u32
		for st,i in steps {next[i] = st.incoming}
		for st in steps {
			if st.route != .Local && st.route != .Branch {continue}
			node := g.nodes[st.node]
			bound: u32
			#partial switch node.kind {
			case .Literal: bound = node.text.size
			case .Pass: bound = st.incoming
			case .Fail: continue
			case: bound = kind_rules(node.kind).bound
			}
			for j in 0..<(2 if st.route == .Branch else 1) {
				dest := g.edges[st.first+Edge_Index(j)].destination
				next[dest] = max(next[dest],bound)
			}
		}
		changed := false
		for &st,i in steps {
			if next[i] != st.incoming {st.incoming,changed = next[i],true}
		}
		if !changed {break}
	}
	for st,i in steps {
		if st.projection == .Prefix && st.value.size > MAX_PROMPT-st.incoming {
			return graph_fault(s,.Projection_Limit,lookup_member(s,p.merged.steps.rows[i].decl.token,"input"))
		}
	}
	for st,i in steps {
		if st.advisory.size != 0 && (st.role != .Ordinary || g.nodes[st.node].kind != .Agent || st.route != .Local) {
			return graph_fault(s,.Invalid_Policy,lookup_member(s,p.merged.steps.rows[i].decl.token,"failurePolicy"))
		}
	}
	return {}
}

// Phase 4. The graph is private scratch until every pass succeeds.
@(private)
resolve_graph :: proc(p: ^Preparation, g: ^Graph) -> Graph_Error {
	g^ = {}
	m, s := &p.merged, &p.schema
	g.n_nodes,g.n_steps = m.nodes.count,m.steps.count
	if limit := lookup_member(s,0,"maxIssues"); limit != 0 {g.max_issues = validated_uint(s,limit)}
	entry, ok := resolve_record(&m.steps,m.entry.decl.id)
	if !ok {return graph_fault(s,.Missing_Entry,m.entry.decl.token)}
	g.entry = Step_Index(entry)
	steps := m.steps.rows[:m.steps.count]
	used: [128]bool
	for row,i in steps {
		token := lookup_member(s,row.decl.token,"nodeId")
		idx, found := resolve_record(&m.nodes,decoded(s,token))
		if !found {return graph_fault(s,.Missing_Node,token)}
		g.steps[i].node = Node_Index(idx)
		used[idx] = true
	}
	for row,i in m.nodes.rows[:m.nodes.count] {
		if !used[i] {return graph_fault(s,.Unused_Node,lookup_member(s,row.decl.token,"id"))}
		g.nodes[i].kind = node_kind(s,row.decl.token)
		if g.nodes[i].kind == .Literal {
			text := lookup_member(s,row.decl.token,"text")
			g.nodes[i].authored_text = s.tape[text].kind == .Text
			g.nodes[i].text = resolved_text(p,text)
		}
	}
	sources: [256]u32
	groups: [128]Source_Group
	for edge,i in m.transitions[:m.edge_count] {
		token := lookup_member(s,edge.token,"fromStepId")
		idx, found := resolve_record(&m.steps,decoded(s,token))
		if !found {return graph_fault(s,.Missing_Source,token)}
		sources[i] = idx
	}
	for idx,i in sources[:m.edge_count] {
		group := &groups[idx]
		if group.count == 2 {
			return graph_fault(s,.Ambiguous_Route,m.transitions[i].token,m.transitions[group.ordinals[0]].token)
		}
		group.ordinals[group.count] = u32(i)
		group.count += 1
	}
	for _,i in steps {
		if err := group_edges(p,g,Step_Index(i),groups[i]); err.code != .None {return err}
	}
	for row,i in steps {
		st := &g.steps[i]
		if st.route == .Local || st.route == .Branch {
			for j in 0..<groups[i].count {
				e := &g.edges[st.first+Edge_Index(j)]
				if g.steps[e.destination].role != .Ordinary {
					target := lookup_member(s,m.transitions[e.ordinal].token,"target")
					return graph_fault(s,.Role_Conflict,lookup_member(s,target,"toStepId"),steps[e.destination].decl.token)
				}
			}
		}
		kind := g.nodes[st.node].kind
		if st.role == .Worker && st.route != .Finish ||
		   st.role == .Join && !kind_rules(kind).join {
			return graph_fault(s,.Role_Conflict,row.decl.token,steps[st.owner].decl.token)
		}
	}
	start := g.steps[g.entry]
	kind := g.nodes[start.node].kind
	if start.role != .Ordinary || kind != .Literal && kind != .Fail {
		return graph_fault(s,.Invalid_Entry,m.entry.decl.token,steps[g.entry].decl.token)
	}
	for row,i in steps {
		st := &g.steps[i]
		if timeout := lookup_member(s,row.decl.token,"timeoutMs"); timeout != 0 {
			if g.nodes[st.node].kind != .Agent {return graph_fault(s,.Unsupported,timeout)}
			st.timeout_ms = validated_uint(s,timeout)
		}
		if input := lookup_member(s,row.decl.token,"input"); input != 0 {
			if !kind_rules(g.nodes[st.node].kind).input {return graph_fault(s,.Unsupported,input)}
			tag := decoded(s,lookup_member(s,input,"kind"))
			if tag != "incoming" {
				st.projection = .Prefix if tag == "prefix" else .Constant
				st.value = resolved_text(p,lookup_member(s,input,"value"))
			}
		}
		if policy := lookup_member(s,row.decl.token,"failurePolicy"); policy != 0 {
			if text := lookup_member(s,policy,"text"); text != 0 {st.advisory = resolved_text(p,text)}
		}
	}
	if err := topology(p,g); err.code != .None {return err}
	if err := check_policy(p,g); err.code != .None {return err}
	return check_question(p,g)
}

// Position of a layer in base-first inheritance order.
@(private)
layer_depth :: proc(m: ^Merged, layer: u32) -> int {
	for index,i in m.order[:m.depth] {
		if index == layer {return i}
	}
	return -1
}

// True when a layer closer to the root redefines a record that existed at or
// below the declaring layer. That would change what the declaration names.
@(private)
replaced_later :: proc(p: ^Preparation, row: Record, declared: u32, nodes: bool) -> bool {
	m := &p.merged
	at := layer_depth(m,declared)
	if layer_depth(m,row.origin.layer) <= at {return false}
	for index in m.order[:at+1] {
		layer := &p.schema.layers[index]
		rows := layer.nodes if nodes else layer.steps
		for decl in rows {
			if decl.id == row.decl.id {return true}
		}
	}
	return false
}

// The questioned worker must be an agent that receives its committed input
// unchanged. Windowed execution is excluded. An inherited declaration keeps
// its worker, join and worker node.
@(private)
check_question :: proc(p: ^Preparation, g: ^Graph) -> Graph_Error {
	if !g.question.present {return {}}
	m := &p.merged
	offset := g.question.offset
	e := &g.edges[g.question.edge]
	for edge in g.edges[:g.n_edges] {
		if edge.window || edge.dynamic_items {return {code=.Unsupported,offset=offset}}
	}
	worker := &g.steps[e.destination]
	node := u32(worker.node)
	if g.nodes[node].kind != .Agent || worker.projection != .Incoming ||
	   worker.role != .Worker || worker.owner != e.source || e.concurrency != 1 || g.question.item >= e.count {
		return {code=.Unsupported,offset=offset}
	}
	if replaced_later(p,m.steps.rows[e.destination],g.question.layer,false) ||
	   replaced_later(p,m.steps.rows[e.join],g.question.layer,false) ||
	   replaced_later(p,m.nodes.rows[node],g.question.layer,true) {
		return {code=.Role_Conflict,offset=offset}
	}
	return {}
}
