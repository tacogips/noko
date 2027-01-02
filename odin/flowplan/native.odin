package flowplan

import ocr "../connectors/documentocr/spec"

// Stable tags shared by the compiler and the explicitly installed host adapter.
Native_Op :: enum u8 {Invalid, Public_Search, Public_Page, Home_State, Home_States, Home_Config, Home_Service, Google_Service, Gmail_Collect, Gmail_Resume, Gmail_Draft_Create, Wrike, Resend, DocumentOCR, Docs, Sheets, Drive, Calendar, Gmail_Action, X, YouTube, Thread, Instagram, TikTok_Business, Google_Marketing, Google_Analytics, Meta_Marketing}
PUBLIC_NATIVE_VERSION :: 1

Native_View :: union {Public_Search_View, Public_Page_View, Home_View, Google_Service_View, Gmail_View, Wrike_View, Resend_View, DocumentOCR_View, Docs_View, Sheets_View, Drive_View, Calendar_View, Gmail_Action_View, X_View, YouTube_View, Thread_View, Instagram_View, TikTok_Business_View, Google_Marketing_View, Google_Analytics_View, Meta_Marketing_View}

@(private)
Native_Record :: struct {
	op: Native_Op,
	operands: Native_Operands,
}

@(private)
Native_Operands :: union {Public_Record, Home_Record, Google_Service_Record, Gmail_Record, Wrike_Record, Resend_Record, DocumentOCR_Record, Docs_Record, Sheets_Record, Drive_Record, Calendar_Record, Gmail_Action_Record, ^X_Record, ^YouTube_Record, ^Thread_Record, ^Instagram_Record, ^TikTok_Business_Record, ^Google_Marketing_Record, ^Google_Analytics_Record, ^Meta_Marketing_Record}

@(private)
Native_Descriptor :: struct {
	name: string,
	op: Native_Op,
	schema: proc(^Schema, u32) -> bool,
	lower: proc(^Schema, u32) -> Native_Operands,
	view: proc(^Backing, ^Native_Operands) -> Native_View,
}

@(private)
native_descriptors :: proc() -> [9]Native_Descriptor {
	return {
		{"public.search", .Public_Search, schema_public_search, lower_public_search, native_search_view},
		{"public.page", .Public_Page, schema_public_page, lower_public_page, native_page_view},
		{"homeassistant.state", .Home_State, schema_home, lower_home_native, native_home_view},
		{"homeassistant.states", .Home_States, schema_home, lower_home_native, native_home_view},
		{"homeassistant.config", .Home_Config, schema_home, lower_home_native, native_home_view},
		{"homeassistant.service", .Home_Service, schema_home, lower_home_native, native_home_view},
		{"gmail.collect", .Gmail_Collect, schema_gmail_read, lower_gmail, native_gmail_view},
		{"gmail.resume", .Gmail_Resume, schema_gmail_read, lower_gmail, native_gmail_view},
		{"gmail.draft_create", .Gmail_Draft_Create, schema_gmail_draft, lower_gmail, native_gmail_view},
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
	if op == .Wrike || wrike_operation(name) != .Invalid {
		return {"wrike", .Wrike, schema_wrike, lower_native_wrike, native_wrike_view}, true
	}
	if op == .Resend || resend_operation(name) != .Invalid {
		return {"resend", .Resend, schema_resend, lower_native_resend, native_resend_view}, true
	}
	if op == .DocumentOCR || documentocr_operation(name, ocr.Version.V1beta3).id != .Invalid {
		return {"google-document-ocr", .DocumentOCR, schema_documentocr, lower_native_documentocr, native_documentocr_view}, true
	}
	if op == .Docs || docs_operation(name) != .Invalid {
		return {"docs", .Docs, schema_docs, lower_native_docs, native_docs_view}, true
	}
	if op == .Sheets || sheets_operation(name) != .Invalid {
		return {"sheets", .Sheets, schema_sheets, lower_native_sheets, native_sheets_view}, true
	}
	if op == .Drive || drive_operation(name) != .Invalid {
		return {"drive", .Drive, schema_drive, lower_native_drive, native_drive_view}, true
	}
	if op == .Calendar || calendar_operation(name) != .Invalid {
		return {"calendar", .Calendar, schema_calendar, lower_native_calendar, native_calendar_view}, true
	}
	if op == .Gmail_Action || gmail_action_operation(name) != .Invalid {
		return {"gmail", .Gmail_Action, schema_gmail_action, lower_native_gmail_action, native_gmail_action_view}, true
	}
	if family := native_social_family(name); native_social_operation(op) || family != .Invalid {
		tag := op if native_social_operation(op) else family
		if name == "" || native_social_lookup(name).id != 0 {
			return {native_social_name(tag), tag, schema_social, nil, native_social_view}, true
		}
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
	if descriptor.schema(s, obj) {return true}
	if s.err.code == .None {return reject(s, obj, .Invalid_Value)}
	return false
}

@(private)
lower_native :: proc(p: ^Preparation, b: ^Backing, index: int, node: u32) -> Diagnostic {
	s := &p.schema
	obj := lookup_member(s, node, "native")
	descriptor, ok := native_descriptor(decoded(s, lookup_member(s, obj, "op")))
	if !ok {return {code = .Internal, phase = .Resolution, at = locate(s, s.tape[obj].start)}}
	if native_social_operation(descriptor.op) {
		return lower_native_social(p, b, index, obj, descriptor.op)
	}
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
	view := descriptor.view(b, &record.operands)
	if view == nil {return .Invalid, nil, false}
	if native_social_operation(record.op) && !native_social_matches(record.op, view) {
		return .Invalid, nil, false
	}
	if home, typed := view.(Home_View); typed && !native_home_matches(record.op, home.operation) {
		return .Invalid, nil, false
	}
	if mail, typed := view.(Gmail_View); typed && !gmail_view_valid(record.op, mail) {return .Invalid, nil, false}
	return record.op, view, true
}

@(private)
check_native_graph :: proc(p: ^Preparation, b: ^Backing) -> Graph_Error {
	g, s := &b.graph, &p.schema
	declared: u32
	service, social: bool
	for n, i in g.nodes[:g.n_nodes] {
		if n.kind == .Native {
			declared += 1
			service = service || native_service_operation(b.natives[i].op)
			social = social || native_social_operation(b.natives[i].op)
		}
	}
	if declared == 0 {return {}}
	if social {
		for node in g.nodes[:g.n_nodes] {
			if node.kind != .Native && node.kind != .Literal && node.kind != .Pass && node.kind != .Fail {
				return graph_fault(s, .Unsupported, 0)
			}
		}
	}
	if p.merged.depth != 1 || b.n_deps != 0 || b.n_params != 0 || g.question.present || g.mixed.present {
		return graph_fault(s, .Unsupported, 0)
	}
	seen: [128]bool
	connector, public: bool
	uses: u32
	for step, i in g.steps[:g.n_steps] {
		token := p.merged.steps.rows[i].decl.token
		if step.role != .Ordinary || step.route == .Fanout {return graph_fault(s, .Unsupported, token)}
		#partial switch g.nodes[step.node].kind {
		case .Literal, .Pass, .Fail:
		case .Native:
			if seen[step.node] || b.natives[step.node].op == .Invalid {return graph_fault(s, .Unsupported, token)}
			seen[step.node] = true
			uses += 1
			if b.natives[step.node].op == .Google_Service || gmail_operation(b.natives[step.node].op) || native_service_operation(b.natives[step.node].op) {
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
	if service && (declared != 1 || uses != 1) {return graph_fault(s, .Unsupported, 0)}
	return {}
}

@(private)
native_search_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	return public_search_view(b.pool, operands)
}

@(private)
native_page_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	return public_page_view(b.pool, operands)
}

@(private)
lower_home_native :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	return lower_home_record(s, obj)
}

@(private)
native_home_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	row, ok := &operands^.(Home_Record)
	if !ok {return nil}
	return home_record_view(b.pool, b.source, row)
}

native_home_matches :: proc(op: Native_Op, operation: Home_Operation) -> bool {
	#partial switch op {
	case .Home_State: return operation == .State
	case .Home_States: return operation == .States
	case .Home_Config: return operation == .Config
	case .Home_Service: return operation == .Service
	case: return false
	}
	return false
}
