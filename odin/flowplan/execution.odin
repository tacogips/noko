package flowplan

// Execution accessors borrow the plan's immutable storage until release.
literal :: proc(p: ^Plan, i: Node_Index) -> (string, Diagnostic) {
	b := backing(p)
	if b == nil {return "", {code=.Internal, phase=.Execution, at=invalid_plan_location()}}
	if u32(i) >= b.graph.n_nodes {return "", {code=.Internal, phase=.Execution}}
	n := &b.graph.nodes[i]
	if n.kind != .Literal {return "", {code=.Usage, phase=.Execution, at=b.nodes[i].at}}
	return material(b.pool,n.text), {}
}

// Reports whether the merged literal operand was authored as text.
authored_literal :: proc(p: ^Plan, i: Node_Index) -> bool {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_nodes {return false}
	n := &b.graph.nodes[i]
	return n.kind == .Literal && n.authored_text
}

operand :: proc(p: ^Plan, i: Edge_Index) -> (string, Diagnostic) {
	b := backing(p)
	if b == nil {return "", {code=.Internal, phase=.Execution, at=invalid_plan_location()}}
	if u32(i) >= b.graph.n_edges {return "", {code=.Internal, phase=.Execution}}
	e := &b.graph.edges[i]
	if b.graph.steps[e.source].route != .Branch || e.equals.size == 0 {
		return "", {code=.Usage, phase=.Execution, at=b.steps[e.source].at}
	}
	return material(b.pool,e.equals), {}
}

item_text :: proc(p: ^Plan, i: Edge_Index, k: u32) -> (string, Diagnostic) {
	b := backing(p)
	if b == nil {return "", {code=.Internal, phase=.Execution, at=invalid_plan_location()}}
	if u32(i) >= b.graph.n_edges {return "", {code=.Internal, phase=.Execution}}
	e := &b.graph.edges[i]
	if k >= e.count {return "", {code=.Usage, phase=.Execution, at=b.steps[e.source].at}}
	return material(b.pool,e.items[k]), {}
}

// Prefix projections are two borrowed pieces. The consumer copies them into
// its stable per-job buffer before starting a driver.
Projected_Input :: struct { first, second: string }
project :: proc(p: ^Plan, i: Step_Index, incoming: string) -> (Projected_Input, Diagnostic) {
	b := backing(p)
	if b == nil {return {}, {code=.Internal, phase=.Execution, at=invalid_plan_location()}}
	if u32(i) >= b.graph.n_steps {return {}, {code=.Internal, phase=.Execution}}
	st := &b.graph.steps[i]
	if !kind_rules(b.graph.nodes[st.node].kind).input {return {}, {code=.Usage, phase=.Execution, at=b.steps[i].at}}
	if len(incoming) > MAX_PROMPT {return {}, {code=.Projection_Limit, phase=.Execution, at=b.steps[i].at}}
	value := material(b.pool,st.value)
	switch st.projection {
	case .Incoming: return {incoming,""}, {}
	case .Constant: return {value,""}, {}
	case .Prefix:
		if len(value) > MAX_PROMPT-len(incoming) {return {}, {code=.Projection_Limit, phase=.Execution, at=b.steps[i].at}}
		return {value,incoming}, {}
	}
	unreachable()
}

Recovery_Cause :: enum u8 {Recoverable, Failed, Cancelled, Timed_Out, Out_Of_Memory, Internal}
Recovery :: struct { recovered: bool, text: string }
recover :: proc(p: ^Plan, i: Step_Index, cause: Recovery_Cause) -> (Recovery, Diagnostic) {
	b := backing(p)
	if b == nil {return {}, {code=.Internal, phase=.Execution, at=invalid_plan_location()}}
	if u32(i) >= b.graph.n_steps {return {}, {code=.Internal, phase=.Execution}}
	st := &b.graph.steps[i]
	if b.graph.nodes[st.node].kind != .Agent {return {}, {code=.Usage, phase=.Execution, at=b.steps[i].at}}
	if cause == .Recoverable && st.advisory.size != 0 {return {true,material(b.pool,st.advisory)}, {}}
	return {}, {}
}
