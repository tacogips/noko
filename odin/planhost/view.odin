package planhost

// Checked numeric projection of an admitted plan (design.md "Projection
// and bounds"). Views are data only: they confer no launch permission and
// no reader reinterpretation. Every index is checked before use, edge
// ordinals must form an exact bijection, and a wave expands to the two
// adjacent pairs (source, worker), (worker, join) once per wave.

import fp "../flowplan"

MAX_NODES :: 128
MAX_STEPS :: 128
MAX_EDGES :: 256
MAX_PAIRS :: 512

View :: struct {
	revision, instance: [32]u8,
	max_issues:          u32,
	entry:               u32,
	node_count:          u32,
	step_count:          u32,
	node_steps:          [MAX_NODES]u32,
	step_node:           [MAX_STEPS]u32,
	edge_from:           [MAX_PAIRS]u32,
	edge_to:             [MAX_PAIRS]u32,
	edge_count:          u32,
}

#assert(size_of(View) <= 32 * 1024)

@(private)
project_fail :: proc(dst: ^View) -> fp.Diagnostic {
	dst^ = {}
	return {code = .Internal, phase = .Execution}
}

// Project p into dst in authored ordinal order. On any inconsistency dst
// is cleared and an Internal diagnostic is returned (fail closed, before
// publication).
project :: proc(p: ^fp.Plan, dst: ^View) -> fp.Diagnostic {
	dst^ = {}
	s, ok := fp.summary(p)
	if !ok { return project_fail(dst) }
	if s.nodes > MAX_NODES || s.steps > MAX_STEPS || s.edges > MAX_EDGES { return project_fail(dst) }
	if u32(s.entry) >= s.steps { return project_fail(dst) }
	dst.revision, dst.instance = s.revision, s.instance
	dst.max_issues = s.max_issues
	dst.entry = u32(s.entry)
	dst.node_count, dst.step_count = s.nodes, s.steps

	for i in 0 ..< s.steps {
		st, found := fp.step(p, fp.Step_Index(i))
		if !found || u32(st.node) >= s.nodes { return project_fail(dst) }
		dst.step_node[i] = u32(st.node)
		dst.node_steps[u32(st.node)] += 1
	}

	placed: [MAX_EDGES]fp.Edge_View
	seen: [MAX_EDGES]bool
	for i in 0 ..< s.edges {
		e, found := fp.edge(p, fp.Edge_Index(i))
		if !found { return project_fail(dst) }
		if e.ordinal >= s.edges || seen[e.ordinal] { return project_fail(dst) }
		seen[e.ordinal] = true
		placed[e.ordinal] = e
	}
	for i in 0 ..< s.edges {
		if !seen[i] { return project_fail(dst) }
		e := placed[i]
		if u32(e.source) >= s.steps || u32(e.destination) >= s.steps { return project_fail(dst) }
		// Local edge: source -> destination. Wave: source -> worker,
		// then worker -> join, adjacent, independent of item count.
		if dst.edge_count >= MAX_PAIRS { return project_fail(dst) }
		dst.edge_from[dst.edge_count] = u32(e.source)
		dst.edge_to[dst.edge_count] = u32(e.destination)
		dst.edge_count += 1
		if e.wave {
			if u32(e.join) >= s.steps { return project_fail(dst) }
			if dst.edge_count >= MAX_PAIRS { return project_fail(dst) }
			dst.edge_from[dst.edge_count] = u32(e.destination)
			dst.edge_to[dst.edge_count] = u32(e.join)
			dst.edge_count += 1
		}
	}
	// The typed response must name one projected wave: source to worker then
	// worker to join, adjacent.
	q, status := fp.question(p)
	if status == .Invalid { return project_fail(dst) }
	if status == .Present {
		matched := false
		for i in 0 ..< max(int(dst.edge_count) - 1, 0) {
			if dst.edge_from[i] == u32(q.source) && dst.edge_to[i] == u32(q.worker) &&
			   dst.edge_from[i + 1] == u32(q.worker) && dst.edge_to[i + 1] == u32(q.join) {
				matched = true
				break
			}
		}
		if !matched { return project_fail(dst) }
	}
	return {}
}
