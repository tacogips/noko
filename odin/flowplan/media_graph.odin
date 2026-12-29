package flowplan

@(private)
check_media_graph :: proc(p: ^Preparation, b: ^Backing) -> Graph_Error {
	g, s := &b.graph, &p.schema
	has_media := false
	for node in g.nodes[:g.n_nodes] {
		has_media |= node.kind == .Media
	}
	if !has_media {return {}}
	if p.merged.depth != 1 || b.n_deps != 0 || b.n_params != 0 || b.n_environment != 0 ||
	   g.question.present || g.mixed.present || g.nodes[g.steps[g.entry].node].kind != .Literal {
		return graph_fault(s, .Unsupported, 0)
	}
	seen: [128]bool
	step := g.entry
	previous := g.steps[step].node
	for i in 0 ..< g.n_steps {
		st := &g.steps[step]
		token := p.merged.steps.rows[step].decl.token
		if st.role != .Ordinary || st.projection != .Incoming ||
		   (st.route != .Local && st.route != .Finish) {
			return graph_fault(s, .Unsupported, token)
		}
		#partial switch g.nodes[st.node].kind {
		case .Literal:
			if i != 0 {return graph_fault(s, .Unsupported, token)}
		case .Pass, .Fail:
		case .Media:
			record := &b.media_ops[st.node]
			if seen[st.node] || record.op == .Invalid {return graph_fault(s, .Unsupported, token)}
			seen[st.node] = true
			if record.from_node.size != 0 {
				if b.media_ops[previous].op != .Text_To_Speech && b.media_ops[previous].op != .Audio_Segments ||
				   material(p.pool, b.nodes[previous].span) != material(p.pool, record.from_node) {
					return graph_fault(s, .Unsupported, token)
				}
				if b.media_ops[previous].op == .Text_To_Speech && record.attachment_index != 0 {
					return graph_fault(s, .Unsupported, token)
				}
				record.producer = previous
			}
		case:
			return graph_fault(s, .Unsupported, token)
		}
		if st.route == .Finish {
			if i + 1 == g.n_steps {return {}}
			break
		}
		e := &g.edges[st.first]
		if e.retry_declared || e.dependencies {return graph_fault(s, .Unsupported, token)}
		previous, step = st.node, e.destination
	}
	return graph_fault(s, .Unsupported, 0)
}
