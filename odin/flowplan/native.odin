package flowplan

// Stable tags shared by the compiler and the explicitly installed host adapter.
Native_Op :: enum u8 {Invalid, Public_Search, Public_Page, Google_Service}
PUBLIC_NATIVE_VERSION :: 1

Native_View :: union {Public_Search_View, Public_Page_View, Google_Service_View}

@(private)
Native_Record :: struct {
	op: Native_Op,
	operands: Native_Operands,
}

@(private)
Native_Operands :: union {Public_Record, Google_Service_Record}

@(private)
Native_Descriptor :: struct {
	name: string,
	op: Native_Op,
	schema: proc(^Schema, u32) -> bool,
	lower: proc(^Schema, u32) -> Native_Operands,
	view: proc([]u8, ^Native_Operands) -> Native_View,
}

@(private)
native_descriptors :: proc() -> [2]Native_Descriptor {
	return {
		{"public.search", .Public_Search, schema_public_search, lower_public_search, public_search_view},
		{"public.page", .Public_Page, schema_public_page, lower_public_page, public_page_view},
	}
}

@(private)
native_descriptor :: proc(name: string, op := Native_Op.Invalid) -> (Native_Descriptor, bool) {
	table := native_descriptors()
	match: Native_Descriptor
	for row, i in table {
		if row.name == "" || row.op == .Invalid || row.schema == nil || row.lower == nil || row.view == nil {
			return {}, false
		}
		for prior in table[:i] {
			if prior.name == row.name || prior.op == row.op {return {}, false}
		}
		if row.name == name || row.op == op {match = row}
	}
	if match.op != .Invalid {return match, true}
	if op == .Google_Service || google_operation(name).id != .Invalid {
		return {"google-service", .Google_Service, schema_google_service, lower_google_service, google_service_view}, true
	}
	return {}, false
}

native_op_name :: proc(op: Native_Op) -> string {
	descriptor, _ := native_descriptor("", op)
	return descriptor.name
}

@(private)
schema_native :: proc(s: ^Schema, obj: u32) -> bool {
	if s.tape[obj].kind != .Object {return reject(s, obj, .Wrong_Type)}
	token := lookup_member(s, obj, "op")
	if !required(s, obj, token, "op") {return false}
	if s.tape[token].kind != .Text {return reject(s, token, .Wrong_Type)}
	descriptor, ok := native_descriptor(decoded(s, token))
	if !ok {return reject(s, token, .Unsupported)}
	return descriptor.schema(s, obj)
}

@(private)
lower_native :: proc(p: ^Preparation, b: ^Backing, index: int, node: u32) -> Diagnostic {
	s := &p.schema
	obj := lookup_member(s, node, "native")
	descriptor, ok := native_descriptor(decoded(s, lookup_member(s, obj, "op")))
	if !ok {return {code = .Internal, phase = .Resolution, at = locate(s, s.tape[obj].start)}}
	b.natives[index] = {descriptor.op, descriptor.lower(s, obj)}
	return {}
}

// The view and all of its strings borrow plan storage until release.
native :: proc(plan: ^Plan, index: Node_Index) -> (Native_Op, Native_View, bool) {
	b := backing(plan)
	if b == nil || u32(index) >= b.graph.n_nodes || b.graph.nodes[index].kind != .Native {
		return .Invalid, nil, false
	}
	record := &b.natives[index]
	descriptor, ok := native_descriptor("", record.op)
	if !ok {return .Invalid, nil, false}
	view := descriptor.view(b.pool, &record.operands)
	return record.op, view, view != nil
}

@(private)
check_native_graph :: proc(p: ^Preparation, b: ^Backing) -> Graph_Error {
	g, s := &b.graph, &p.schema
	has_native := false
	for n in g.nodes[:g.n_nodes] {
		if n.kind == .Native {has_native = true; break}
	}
	if !has_native {return {}}
	if p.merged.depth != 1 || b.n_deps != 0 || b.n_params != 0 || g.question.present || g.mixed.present {
		return graph_fault(s, .Unsupported, 0)
	}
	seen: [128]bool
	connector, public: bool
	for step, i in g.steps[:g.n_steps] {
		token := p.merged.steps.rows[i].decl.token
		if step.role != .Ordinary || step.route == .Fanout {return graph_fault(s, .Unsupported, token)}
		#partial switch g.nodes[step.node].kind {
		case .Literal, .Pass, .Fail:
		case .Native:
			if seen[step.node] || b.natives[step.node].op == .Invalid {return graph_fault(s, .Unsupported, token)}
			seen[step.node] = true
			if b.natives[step.node].op == .Google_Service {
				if connector || public {return graph_fault(s, .Unsupported, token)}
				connector = true
			} else {
				if connector {return graph_fault(s, .Unsupported, token)}
				public = true
			}
		case:
			return graph_fault(s, .Unsupported, token)
		}
	}
	return {}
}
