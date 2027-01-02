#+build darwin
package main

// The opt-in `--models` mount of `noko workflow serve --runtime`: one query
// root, `sessionModels`, resolved from one validated snapshot of the sealed
// model choices of the selected run. The snapshot is the one behind
// `noko workflow model inspect`, reached through runhost.model_inspect. It
// reports only choices sealed for this run. It claims no installed provider,
// availability, account, remote origin or catalog and it probes nothing. The
// pure admission and publication decisions live in odin/modelquery. Admission
// goes through the runtime session wrapper, so a request that fails admission
// reads nothing and a request that passes reads exactly once. The status and
// events mounts are untouched. This file shares no state with them.

import "core:mem"
import "core:time"
import modelquery "../../modelquery"
import runhost "../../runhost"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

MODELS_ROOT_FIELD :: "sessionModels"

// The injected inspect read. It runs once with the frozen launch operands and
// returns the checked projection already copied into the request arena. The
// production reader is models_read_inspect.
Models_Read_Proc :: #type proc(ctx: rawptr, root: string, id: u64, arena: mem.Allocator) -> (gql.Value, bool)

Models_Schema :: struct {
	models_fields: [8]gql.Field_Def,
	choice_fields: [4]gql.Field_Def,
	step_fields:   [4]gql.Field_Def,
	types:         [3]gql.Type_Def,
	queries:       [1]gql.Root,
	schema:        gql.Schema,
}

Models_Server :: struct {
	session:   rs.Runtime_Session,
	schema:    Models_Schema,
	principal: u8, // its address is the one read-only principal of this host
	root:      string,
	run_id:    u64,
	read:      Models_Read_Proc,
	read_ctx:  rawptr,
	reads:     int, // reads started at the resolver boundary
}

models_principal :: proc(server: ^Models_Server) -> rawptr {
	return rawptr(&server.principal)
}

@(private = "file")
models_schema_init :: proc(s: ^Models_Schema) {
	s^ = {}
	s.models_fields = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "journalRevision", type = gql.ty_nn("String")},
		{name = "modelRevision", type = gql.ty_nn("String")},
		{name = "terminal", type = gql.ty_nn("Boolean")},
		{name = "mode", type = gql.ty_nn("String")},
		{name = "default", type = gql.ty_nn("ModelChoice")},
		{name = "choices", type = gql.ty_nn_list_nn_items("ModelChoice")},
		{name = "steps", type = gql.ty_nn_list_nn_items("StepModel")},
	}
	s.choice_fields = {
		{name = "adapter", type = gql.ty_nn("String")},
		{name = "model", type = gql.ty_nn("String")},
		{name = "profile", type = gql.ty("String")},
		{name = "effort", type = gql.ty("String")},
	}
	s.step_fields = {
		{name = "step", type = gql.ty_nn("String")},
		{name = "desired", type = gql.ty_nn("ModelChoice")},
		{name = "lastDispatched", type = gql.ty("ModelChoice")},
		{name = "dispatches", type = gql.ty_nn("String")},
	}
	s.types = {
		{name = "SessionModels", kind = .Object, fields = s.models_fields[:]},
		{name = "ModelChoice", kind = .Object, fields = s.choice_fields[:]},
		{name = "StepModel", kind = .Object, fields = s.step_fields[:]},
	}
	s.queries = {{name = MODELS_ROOT_FIELD, result = gql.ty_nn("SessionModels"), resolve = models_resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:]}
}

models_server_init :: proc(server: ^Models_Server, root: string, run_id: u64, read: Models_Read_Proc, read_ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	if len(root) == 0 || run_id == 0 || read == nil { return false }
	server.root, server.run_id, server.read, server.read_ctx = root, run_id, read, read_ctx
	rs.rs_init(&server.session)
	models_schema_init(&server.schema)
	return true
}

models_server_mount_ok :: proc(server: ^Models_Server) -> bool {
	_, err := gql.mount(server.schema.schema, models_authorize, rawptr(server), runtime_limits())
	return err == .None
}

@(private = "file")
models_query_ctx :: proc(server: ^Models_Server, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> modelquery.Query_Ctx {
	return {
		principal_ok = principal != nil && principal == models_principal(server),
		is_query     = kind == .Query,
		field_ok     = field == MODELS_ROOT_FIELD,
		no_args      = args.kind != .Object || len(args.fields) == 0,
	}
}

// One rs_check per admitted request. A denial closes the gate and never reads.
@(private = "file")
models_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Models_Server)host
	if server == nil { return .Deny }
	if !modelquery.admit(models_query_ctx(server, principal, kind, field, args)) {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// Copy a borrowed string into the request arena.
@(private = "file")
models_copy :: proc(text: string, arena: mem.Allocator) -> (string, bool) {
	buf, err := make([]u8, len(text), arena)
	if err != nil { return "", false }
	copy(buf, text)
	return string(buf), true
}

@(private = "file")
models_choice_value :: proc(c: runhost.Model_Choice, arena: mem.Allocator) -> (gql.Value, bool) {
	adapter, a_ok := models_copy(c.adapter, arena)
	model, m_ok := models_copy(c.model, arena)
	fields, f_err := make([]gql.Field_Value, 4, arena)
	if !a_ok || !m_ok || f_err != nil { return {}, false }
	fields[0] = {name = "adapter", value = gql.v_str(adapter)}
	fields[1] = {name = "model", value = gql.v_str(model)}
	fields[2] = {name = "profile", value = gql.v_null()}
	fields[3] = {name = "effort", value = gql.v_null()}
	if c.has_profile {
		profile, p_ok := models_copy(c.profile, arena)
		if !p_ok { return {}, false }
		fields[2].value = gql.v_str(profile)
	}
	if c.has_effort {
		effort, e_ok := models_copy(c.effort, arena)
		if !e_ok { return {}, false }
		fields[3].value = gql.v_str(effort)
	}
	return gql.v_obj(fields), true
}

// Project the validated snapshot into the request arena. Only the public
// identifiers and fields of the design leave this procedure. Every choice must
// belong to the snapshot, so a missing member fails the whole projection.
models_project :: proc(snap: ^runhost.Model_Snapshot, arena: mem.Allocator) -> (gql.Value, bool) {
	id, id_ok := runtime_decimal(runhost.snapshot_id(snap), arena)
	journal, j_ok := runtime_decimal(runhost.snapshot_journal_revision(snap), arena)
	revision, r_ok := runtime_decimal(runhost.snapshot_model_revision(snap), arena)
	mode, mode_ok := models_copy("profiles" if runhost.snapshot_profile_mode(snap) else "models", arena)
	fields, f_err := make([]gql.Field_Value, 8, arena)
	if !id_ok || !j_ok || !r_ok || !mode_ok || f_err != nil { return {}, false }

	default_choice, d_ok := runhost.snapshot_default(snap)
	if !d_ok { return {}, false }
	default_value, dv_ok := models_choice_value(default_choice, arena)
	if !dv_ok { return {}, false }

	count := runhost.snapshot_choice_count(snap)
	choices, c_err := make([]gql.Value, count, arena)
	if c_err != nil { return {}, false }
	for i in 0 ..< count {
		if !modelquery.member_ok(i, count) { return {}, false }
		choice, ok := runhost.snapshot_choice_at(snap, i)
		if !ok { return {}, false }
		choices[i], ok = models_choice_value(choice, arena)
		if !ok { return {}, false }
	}

	step_count := runhost.snapshot_step_count(snap)
	steps, s_err := make([]gql.Value, step_count, arena)
	if s_err != nil { return {}, false }
	for i in 0 ..< step_count {
		step, ok := runhost.snapshot_step_at(snap, i)
		if !ok { return {}, false }
		name, n_ok := models_copy(step.step, arena)
		dispatches, d_ok2 := runtime_decimal(step.dispatches, arena)
		row, row_err := make([]gql.Field_Value, 4, arena)
		if !n_ok || !d_ok2 || row_err != nil { return {}, false }
		desired, dv := models_choice_value(step.desired, arena)
		if !dv { return {}, false }
		row[0] = {name = "step", value = gql.v_str(name)}
		row[1] = {name = "desired", value = desired}
		row[2] = {name = "lastDispatched", value = gql.v_null()}
		row[3] = {name = "dispatches", value = gql.v_str(dispatches)}
		if modelquery.has_last(step.dispatches) != step.has_last { return {}, false }
		if step.has_last {
			last, lv := models_choice_value(step.last, arena)
			if !lv { return {}, false }
			row[2].value = last
		}
		steps[i] = gql.v_obj(row)
	}

	fields[0] = {name = "sessionId", value = gql.v_str(id)}
	fields[1] = {name = "journalRevision", value = gql.v_str(journal)}
	fields[2] = {name = "modelRevision", value = gql.v_str(revision)}
	fields[3] = {name = "terminal", value = gql.v_bool(runhost.snapshot_terminal(snap))}
	fields[4] = {name = "mode", value = gql.v_str(mode)}
	fields[5] = {name = "default", value = default_value}
	fields[6] = {name = "choices", value = gql.v_list(choices)}
	fields[7] = {name = "steps", value = gql.v_list(steps)}
	return gql.v_obj(fields), true
}

Models_Sink :: struct {
	arena: mem.Allocator,
	value: gql.Value,
	ok:    bool,
}

@(private = "file")
models_sink :: proc(ctx: rawptr, snap: ^runhost.Model_Snapshot) -> bool {
	sink := cast(^Models_Sink)ctx
	if sink == nil || sink.ok { return false }
	sink.value, sink.ok = models_project(snap, sink.arena)
	return sink.ok
}

// Production read: the shared inspect path, projected while the snapshot is
// borrowed. Plan and history storage never outlive this call. ctx is nil in
// production; a test passes a ^mem.Allocator that the projection uses instead of
// the request arena.
// lifetime: the caller of the server owns that allocator for the whole request.
models_read_inspect :: proc(ctx: rawptr, root: string, id: u64, arena: mem.Allocator) -> (gql.Value, bool) {
	sink := Models_Sink{arena = arena if ctx == nil else (cast(^mem.Allocator)ctx)^}
	ok := runhost.model_inspect(root, id, context.allocator, models_sink, &sink)
	if !ok || !sink.ok { return {}, false }
	return sink.value, true
}

// Only an accepted wrapper dispatch may call the inspect read. Any non-success
// is resolver .Failed with null data and no detail.
@(private = "file")
models_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Models_Server)host
	if server == nil { return {}, .Failed }
	if !modelquery.admit(models_query_ctx(server, principal, kind, field, args)) { return {}, .Failed }
	if !modelquery.may_read(true, server.reads) { return {}, .Failed }
	if !rs.rs_dispatch(&server.session) { return {}, .Failed }
	server.reads += 1
	value, read_ok := server.read(server.read_ctx, server.root, server.run_id, arena)
	publish := modelquery.may_publish(true, read_ok, read_ok, server.reads)
	if !rs.rs_settle(&server.session, publish) || !publish { return {}, .Failed }
	return value, .None
}

// Production transport callback. Aliases are allowed here: the root budget of
// one root field occurrence bounds the request, and the engine plans every
// operation before authorization.
models_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Models_Server)ctx
	if server == nil || principal == nil || principal != models_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	mounted, err := gql.mount(server.schema.schema, models_authorize, rawptr(server), limits)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	return gql.execute_json(&mounted, principal, body, limits, allocator)
}

Models_Serve :: struct {
	server:     Models_Server,
	using shot: Oneshot,
}

@(private = "file")
models_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Models_Serve)ctx
	if serve == nil { return nil, false }
	serve.session = &serve.server.session
	serve.principal = models_principal(&serve.server)
	return oneshot_identify(&serve.shot, headers, arena)
}

@(private = "file")
models_mount_proc :: proc(ctx: rawptr) -> bool {
	return models_server_mount_ok(cast(^Models_Server)ctx)
}

models_serve_run :: proc(opts: Runtime_Serve_Options, start: time.Tick) -> int {
	serve: Models_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !models_server_init(&serve.server, opts.root, opts.run_id, models_read_inspect, nil) {
		return catalog_serve_fail("operands", 1)
	}
	defer {
		oneshot_close(&serve.shot, &serve.server.session)
		serve.server.schema = {}
	}
	serve.session = &serve.server.session
	serve.principal = models_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, models_mount_proc, rawptr(&serve.server),
		models_server_execute_proc, rawptr(&serve.server), models_serve_identify, rawptr(&serve),
		runtime_limits(), start,
	)
}
