#+build darwin
package main

// The GraphQL side of `noko workflow serve --session-views`: one argument-free
// query root granted at launch (`sessionFamily`, `sessionResult` or
// `sessionProgress`), resolved from one confirmed snapshot of one run. The
// snapshot, its typed refusal code and its spellings come from
// runhost.session_view_read. The pure admission and publication decisions live
// in odin/sessionview. Admission goes through the runtime session wrapper, so a
// request that fails admission reads nothing and a request that passes reads
// exactly once. An authorized domain refusal publishes only a code and a null
// view. Every other failure is a resolver error with null data.

import "core:mem"
import runhost "../../runhost"
import rs "../../runtimesession"
import sv "../../sessionview"
import gql "../../../vendor/odin-graphql/graphql"

// The one `sessionProgress` schema and projector of every launch. A launch
// mounts one profile of the same field table under the same type name.
Progress_Profile :: enum u8 {
	Views, // --session-views: sessionId, revision, terminal, engine
	Compatibility, // --session-activity and its helpers: all 18 keys
	Health, // typed sessionHealth.progress: the six durable keys
}

// The keys with a durable source come first. The last twelve have none and are
// null in the compatibility object only.
PROGRESS_DURABLE_KEYS :: 6

@(rodata)
progress_keys := [18]string{
	"sessionId", "revision", "terminal", "status", "engine", "latestBackendEventAgeMs",
	"parentSessionId", "workflowId", "previousStatus", "failureKind", "currentStep", "currentStage",
	"newExecutionCount", "effectiveStepBudget", "gateVisitCounts", "activeBackend", "createdAt", "updatedAt",
}
@(rodata)
progress_engine_keys := [5]string{"engineRevision", "attempts", "receipts", "allowanceUsed", "allowanceLeft"}

// The confirmed backend event age of the same report as the view.
Progress_Age :: struct {
	known: bool,
	ms:    u64,
}
Views_Age_Proc :: #type proc(ctx: rawptr) -> Progress_Age

progress_key_mounted :: proc "contextless" (profile: Progress_Profile, i: int) -> bool {
	switch profile {
	case .Views: return i == 0 || i == 1 || i == 2 || i == 4
	case .Compatibility: return true
	case .Health: return i < PROGRESS_DURABLE_KEYS
	}
	return false
}

// Fill the mounted view fields of one profile and the engine fields.
progress_fields_init :: proc(profile: Progress_Profile, fields: ^[18]gql.Field_Def, engine: ^[5]gql.Field_Def) -> int {
	count := 0
	for name, i in progress_keys {
		if !progress_key_mounted(profile, i) { continue }
		ref: gql.Type_Ref
		switch i {
		case 0, 1: ref = gql.ty_nn("String")
		case 2, 3: ref = gql.ty("String")
		case 4: ref = gql.ty("SessionProgressEngine")
		case: ref = gql.ty("JSON")
		}
		fields[count] = {name = name, type = ref}
		count += 1
	}
	for name, i in progress_engine_keys {
		engine[i] = {name = name, type = gql.ty_nn("String")}
	}
	return count
}

// The one progress object of a confirmed view. False means no partial data.
progress_project :: proc(profile: Progress_Profile, view: runhost.Session_View, age: Progress_Age, arena: mem.Allocator) -> (gql.Value, bool) {
	count := 0
	for i in 0 ..< len(progress_keys) {
		if progress_key_mounted(profile, i) { count += 1 }
	}
	fields, fields_err := make([]gql.Field_Value, count, arena)
	if fields_err != nil { return {}, false }
	slot := 0
	for name, i in progress_keys {
		if !progress_key_mounted(profile, i) { continue }
		value := gql.v_null()
		ok := true
		switch i {
		case 0: value, ok = views_decimal(view.id, arena)
		case 1: value, ok = views_decimal(view.revision, arena)
		case 2, 3: value, ok = views_text(view.terminal, arena)
		case 4:
			if view.has_engine {
				engine, engine_err := make([]gql.Field_Value, len(progress_engine_keys), arena)
				if engine_err != nil { return {}, false }
				values := [5]u64{view.engine_revision, u64(view.attempts), u64(view.receipts), u64(view.allowance_used), u64(view.allowance_left)}
				for engine_name, k in progress_engine_keys {
					number, number_ok := views_decimal(values[k], arena)
					if !number_ok { return {}, false }
					engine[k] = {name = engine_name, value = number}
				}
				value = gql.v_obj(engine)
			}
		case 5:
			if age.known {
				if age.ms > sv.TIME_MS_MAX { return {}, false }
				value = gql.v_int(i64(age.ms))
			}
		}
		if !ok { return {}, false }
		fields[slot] = {name = name, value = value}
		slot += 1
	}
	return gql.v_obj(fields), true
}

// The injected snapshot read. Production uses views_read_confirmed.
Views_Read_Proc :: #type proc(ctx: rawptr, root: string, id: u64, grant: sv.Grant) -> (runhost.Session_View, sv.Code)

// The frozen launch tuple. Authorization and resolution compare the live
// fields with this copy, so a request can never widen the tuple.
Views_Tuple :: struct {
	root:  string,
	id:    u64,
	grant: sv.Grant,
}

Views_Schema :: struct {
	envelope_fields: [2]gql.Field_Def,
	family_fields:   [5]gql.Field_Def,
	child_fields:    [4]gql.Field_Def,
	result_fields:   [4]gql.Field_Def,
	progress_fields: [18]gql.Field_Def,
	engine_fields:   [5]gql.Field_Def,
	types:           [3]gql.Type_Def,
	type_count:      int,
	queries:         [1]gql.Root,
	schema:          gql.Schema,
}

Views_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Views_Schema,
	principal: u8, // its address is the one read-only principal of this launch
	root:      string,
	run_id:    u64,
	grant:     sv.Grant,
	tuple:     Views_Tuple,
	read:      Views_Read_Proc,
	read_ctx:  rawptr,
	reads:     int, // reads charged at the resolver boundary
	profile:   Progress_Profile,
	age:       Views_Age_Proc, // nil outside the compatibility profile
	// The admission gate. It is this server's own session unless an outer host
	// that owns the one-shot lifetime lends its session.
	gate:      ^rs.Runtime_Session,
}

views_principal :: proc(server: ^Views_Server) -> rawptr {
	return rawptr(&server.principal)
}

views_read_confirmed :: proc(ctx: rawptr, root: string, id: u64, grant: sv.Grant) -> (runhost.Session_View, sv.Code) {
	return runhost.session_view_read(root, id, grant)
}

@(private = "file")
views_envelope_name :: proc(g: sv.Grant) -> string {
	switch g {
	case .Family: return "SessionFamilyEnvelope"
	case .Result: return "SessionResultEnvelope"
	case .Progress: return "SessionProgressEnvelope"
	case .None:
	}
	return ""
}

@(private = "file")
views_view_name :: proc(g: sv.Grant) -> string {
	switch g {
	case .Family: return "SessionFamilyView"
	case .Result: return "SessionResultView"
	case .Progress: return "SessionProgressView"
	case .None:
	}
	return ""
}

// Only the granted field and its own types are mounted.
@(private = "file")
views_schema_init :: proc(s: ^Views_Schema, grant: sv.Grant, profile: Progress_Profile) {
	s^ = {}
	s.envelope_fields = {
		{name = "code", type = gql.ty_nn("String")},
		{name = "view", type = gql.ty(views_view_name(grant))},
	}
	s.types[0] = {name = views_envelope_name(grant), kind = .Object, fields = s.envelope_fields[:]}
	switch grant {
	case .Family:
		s.family_fields = {
			{name = "sessionId", type = gql.ty_nn("String")},
			{name = "revision", type = gql.ty_nn("String")},
			{name = "terminal", type = gql.ty("String")},
			{name = "link", type = gql.ty("String")},
			{name = "child", type = gql.ty("SessionFamilyChild")},
		}
		s.child_fields = {
			{name = "ordinal", type = gql.ty_nn("String")},
			{name = "attempt", type = gql.ty_nn("String")},
			{name = "phase", type = gql.ty_nn("String")},
			{name = "terminal", type = gql.ty("String")},
		}
		s.types[1] = {name = "SessionFamilyView", kind = .Object, fields = s.family_fields[:]}
		s.types[2] = {name = "SessionFamilyChild", kind = .Object, fields = s.child_fields[:]}
		s.type_count = 3
	case .Result:
		s.result_fields = {
			{name = "sessionId", type = gql.ty_nn("String")},
			{name = "revision", type = gql.ty_nn("String")},
			{name = "terminal", type = gql.ty("String")},
			{name = "status", type = gql.ty_nn("String")},
		}
		s.types[1] = {name = "SessionResultView", kind = .Object, fields = s.result_fields[:]}
		s.type_count = 2
	case .Progress:
		count := progress_fields_init(profile, &s.progress_fields, &s.engine_fields)
		s.types[1] = {name = "SessionProgressView", kind = .Object, fields = s.progress_fields[:count]}
		s.types[2] = {name = "SessionProgressEngine", kind = .Object, fields = s.engine_fields[:]}
		s.type_count = 3
	case .None:
	}
	s.queries = {{name = sv.grant_field(grant), result = gql.ty_nn(views_envelope_name(grant)), resolve = views_resolve}}
	s.schema = {types = s.types[:s.type_count], queries = s.queries[:]}
}

// Prepare the server in place. False for an unusable operand; the session is
// then still New and nothing was acquired.
views_server_init :: proc(server: ^Views_Server, root: string, run_id: u64, grant: sv.Grant, read: Views_Read_Proc, read_ctx: rawptr, profile := Progress_Profile.Views) -> bool {
	if server == nil { return false }
	server^ = {}
	if len(root) == 0 || run_id == 0 || grant == .None || read == nil { return false }
	server.root, server.run_id, server.grant, server.read, server.read_ctx = root, run_id, grant, read, read_ctx
	server.tuple = {root = root, id = run_id, grant = grant}
	rs.rs_init(&server.session)
	server.gate, server.profile = &server.session, profile
	views_schema_init(&server.schema, grant, profile)
	return true
}

views_server_mount_ok :: proc(server: ^Views_Server) -> bool {
	_, err := gql.mount(server.schema.schema, views_authorize, rawptr(server), runtime_limits())
	return err == .None
}

@(private = "file")
views_tuple_ok :: proc(server: ^Views_Server) -> bool {
	t := server.tuple
	return t.grant != .None && t.grant == server.grant && t.id != 0 && t.id == server.run_id &&
		len(t.root) != 0 && t.root == server.root && raw_data(t.root) == raw_data(server.root)
}

@(private = "file")
views_query_ctx :: proc(server: ^Views_Server, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> sv.Query_Ctx {
	return {
		principal_ok = principal != nil && principal == views_principal(server),
		tuple_ok     = views_tuple_ok(server),
		is_query     = kind == .Query,
		args_empty   = args.kind != .Object || len(args.fields) == 0,
		field        = field,
	}
}

// One rs_check per admitted request. A denial closes the gate and never reads.
@(private = "file")
views_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Views_Server)host
	if server == nil { return .Deny }
	if !sv.admit(server.grant, views_query_ctx(server, principal, kind, field, args)) {
		_ = rs.rs_check(server.gate, false)
		return .Deny
	}
	if server.gate.base.admitted { return .Allow }
	return .Allow if rs.rs_check(server.gate, true) else .Deny
}

// Copy a static or arena string into the request arena.
@(private = "file")
views_text :: proc(text: string, arena: mem.Allocator) -> (gql.Value, bool) {
	if len(text) == 0 { return gql.v_null(), true }
	buf, err := make([]u8, len(text), arena)
	if err != nil { return {}, false }
	copy(buf, text)
	return gql.v_str(string(buf)), true
}

@(private = "file")
views_decimal :: proc(v: u64, arena: mem.Allocator) -> (gql.Value, bool) {
	text, ok := runtime_decimal(v, arena)
	return gql.v_str(text), ok
}

// Copy the approved scalars of one view into the request arena. Every field of
// the granted view is present, in schema order. False means no partial data.
@(private = "file")
views_project_view :: proc(grant: sv.Grant, view: runhost.Session_View, arena: mem.Allocator) -> (gql.Value, bool) {
	count := 4
	if grant == .Family { count = 5 }
	fields, fields_err := make([]gql.Field_Value, count, arena)
	if fields_err != nil { return {}, false }
	id, id_ok := views_decimal(view.id, arena)
	revision, rev_ok := views_decimal(view.revision, arena)
	terminal, term_ok := views_text(view.terminal, arena)
	if !id_ok || !rev_ok || !term_ok { return {}, false }
	fields[0] = {name = "sessionId", value = id}
	fields[1] = {name = "revision", value = revision}
	fields[2] = {name = "terminal", value = terminal}
	switch grant {
	case .Family:
		link, link_ok := views_text(view.link, arena)
		if !link_ok { return {}, false }
		fields[3] = {name = "link", value = link}
		fields[4] = {name = "child", value = gql.v_null()}
		if view.has_child {
			child, child_err := make([]gql.Field_Value, 4, arena)
			ordinal, ordinal_ok := views_decimal(view.child_ordinal, arena)
			attempt, attempt_ok := views_decimal(view.child_attempt, arena)
			phase, phase_ok := views_text(view.child_phase, arena)
			child_terminal, child_terminal_ok := views_text(view.child_terminal, arena)
			if child_err != nil || !ordinal_ok || !attempt_ok || !phase_ok || !child_terminal_ok { return {}, false }
			child[0] = {name = "ordinal", value = ordinal}
			child[1] = {name = "attempt", value = attempt}
			child[2] = {name = "phase", value = phase}
			child[3] = {name = "terminal", value = child_terminal}
			fields[4].value = gql.v_obj(child)
		}
	case .Result:
		status, status_ok := views_text(sv.result_status(view.terminal), arena)
		if !status_ok { return {}, false }
		fields[3] = {name = "status", value = status}
	case .Progress, .None: // progress_project owns the progress view
		return {}, false
	}
	return gql.v_obj(fields), true
}

// Build the envelope. A refusal carries the code and a null view.
@(private = "file")
views_project :: proc(server: ^Views_Server, code: sv.Code, view: runhost.Session_View, arena: mem.Allocator) -> (gql.Value, bool) {
	fields, fields_err := make([]gql.Field_Value, 2, arena)
	text, text_ok := views_text(sv.code_name(code), arena)
	if fields_err != nil || !text_ok { return {}, false }
	fields[0] = {name = "code", value = text}
	fields[1] = {name = "view", value = gql.v_null()}
	if code == .Ok {
		value: gql.Value
		ok: bool
		if server.grant == .Progress {
			age: Progress_Age
			if server.age != nil { age = server.age(server.read_ctx) }
			value, ok = progress_project(server.profile, view, age, arena)
		} else {
			value, ok = views_project_view(server.grant, view, arena)
		}
		if !ok { return {}, false }
		fields[1].value = value
	}
	return gql.v_obj(fields), true
}

// Only an accepted wrapper dispatch may call the snapshot read, and the read is
// charged before the frozen reader runs. Any non-publication is resolver
// .Failed with null data and no detail.
@(private = "file")
views_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Views_Server)host
	if server == nil { return {}, .Failed }
	if !sv.admit(server.grant, views_query_ctx(server, principal, kind, field, args)) { return {}, .Failed }
	if !sv.may_read(true, server.reads) { return {}, .Failed }
	if !rs.rs_dispatch(server.gate) { return {}, .Failed }
	server.reads += 1
	view, code := server.read(server.read_ctx, server.root, server.run_id, server.grant)
	value: gql.Value
	projected := false
	value, projected = views_project(server, code, view, arena)
	// Settle first. Only a live settlement of a complete projection publishes.
	settled := rs.rs_settle(server.gate, projected)
	publication := sv.publication(settled, code, projected, server.reads)
	if publication == .None { return {}, .Failed }
	return value, .None
}

// Production transport callback. Aliases are allowed here: the one raw root
// budget bounds the request, and the engine plans every operation before
// authorization.
views_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Views_Server)ctx
	if server == nil || principal == nil || principal != views_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	mounted, err := gql.mount(server.schema.schema, views_authorize, rawptr(server), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_json(&mounted, principal, body, limits, allocator)
}
