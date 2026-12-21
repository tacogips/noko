#+build darwin
package main

// The GraphQL side of `noko workflow serve --control`: one mutation root, the
// granted workflowCancel, workflowResume or workflowContinue, and a query
// placeholder that always denies.
//
// The request is compiled by the pinned engine once, against a probe resolver
// that never touches a store. The probe returns a fixed ten digit placeholder.
// Only then are both final responses reserved, the selected one with a quoted
// slot for the revision. A single owner call follows, through runhost's typed
// guarded entry. The success body is the reserved bytes with the confirmed
// revision written into the slot, so nothing can fail after the commit. Nothing
// here parses CLI output, spawns a process or holds a second coordinator.

import "core:mem"
import "core:time"
import cs "../../controlsession"
import flowapi "../../flowapi"
import runhost "../../runhost"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

CONTROL_PLACEHOLDER :: "0000000000"
CONTROL_QUERY_FIELD :: "controlUnavailable"

// The owner call, injected so tests can count and fail it. Production uses
// control_run_native.
Control_Run_Proc :: #type proc(ctx: rawptr, req: runhost.Request, guard: ^runhost.Control_Guard) -> runhost.Control_Result

// Keep this storage at a stable address until the mounted server is unused.
Control_Schema :: struct {
	args:      [3]gql.Input_Field,
	queries:   [1]gql.Root,
	mutations: [1]gql.Root,
	schema:    gql.Schema,
}

// The immutable launch tuple. Strings borrow argv for the whole run.
Control_Server :: struct {
	session:       rs.Runtime_Session,
	ctl:           cs.Control,
	schema:        Control_Schema,
	principal:     u8, // its address is the one principal of this generation
	op:            runhost.Operation,
	field:         string,
	revision_text: string,
	question:      string,
	req:           runhost.Request, // launch request including any grant
	run:           Control_Run_Proc,
	run_ctx:       rawptr,
	start:         time.Tick,
	probe_calls:   int,
	probe_answer:  bool,
	dispatches:    int, // owner entries started
	admissions:    int, // owner admissions granted
}

@(private = "file")
control_generation_counter: u64

control_field_name :: proc(op: runhost.Operation) -> string {
	#partial switch op {
	case .Cancel: return "workflowCancel"
	case .Resume: return "workflowResume"
	case .Continue: return "workflowContinue"
	}
	return ""
}

control_scope :: proc(op: runhost.Operation) -> cs.Operation {
	#partial switch op {
	case .Cancel: return .Cancel
	case .Resume: return .Resume
	case .Continue: return .Continue
	}
	return .None
}

control_principal :: proc(server: ^Control_Server) -> rawptr {
	return rawptr(&server.principal)
}

control_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

@(private = "file")
control_schema_init :: proc(server: ^Control_Server) {
	s := &server.schema
	s^ = {}
	s.args[0] = {name = "ifRevision", type = gql.ty_nn("String")}
	count := 1
	if server.op == .Continue {
		s.args[1] = {name = "questionId", type = gql.ty_nn("String")}
		s.args[2] = {name = "answer", type = gql.ty_nn("Boolean")}
		count = 3
	}
	s.queries[0] = {name = CONTROL_QUERY_FIELD, result = gql.ty("String"), resolve = control_probe_resolve}
	s.mutations[0] = {name = server.field, args = s.args[:count], result = gql.ty_nn("String"), resolve = control_probe_resolve}
	s.schema = {queries = s.queries[:], mutations = s.mutations[:]}
}

// Prepare the server in place. False for an unusable launch tuple; the session
// is then still New and nothing was acquired. req must be the launch request
// from runhost.control_request.
control_server_init :: proc(server: ^Control_Server, req: runhost.Request, revision_text, question: string, run: Control_Run_Proc, run_ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	field := control_field_name(req.op)
	revision, revision_ok := runhost.canonical_run_id(revision_text)
	if len(field) == 0 || !revision_ok || run == nil { return false }
	control_generation_counter += 1
	if !cs.cs_init(&server.ctl, control_scope(req.op), control_generation_counter, revision) { return false }
	server.op, server.field, server.req = req.op, field, req
	server.revision_text, server.question = revision_text, question
	server.run, server.run_ctx = run, run_ctx
	server.start = time.tick_now() // the host overwrites it with the process start
	rs.rs_init(&server.session)
	control_schema_init(server)
	return true
}

// The mount check behind rs_prepare.
control_server_mount_ok :: proc(server: ^Control_Server) -> bool {
	_, err := gql.mount(server.schema.schema, control_authorize, rawptr(server), control_limits())
	return err == .None
}

// Authorization admits only this generation's principal, the mutation kind and
// the one granted root. The query placeholder always denies.
@(private = "file")
control_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Control_Server)host
	if server == nil { return .Deny }
	allowed := principal != nil && principal == control_principal(server) && kind == .Mutation && field == server.field
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

// Typed inputs of the coerced arguments, compared with the launch operands. The
// client cannot choose a run, path or any other scope.
@(private = "file")
control_args_ok :: proc(server: ^Control_Server, args: gql.Value) -> bool {
	want := 3 if server.op == .Continue else 1
	if args.kind != .Object || len(args.fields) != want { return false }
	seen_revision, seen_question, seen_answer := false, false, false
	for f in args.fields {
		switch f.name {
		case "ifRevision":
			if seen_revision || f.value.kind != .String || f.value.s != server.revision_text { return false }
			seen_revision = true
		case "questionId":
			if server.op != .Continue || seen_question || f.value.kind != .String || f.value.s != server.question { return false }
			seen_question = true
		case "answer":
			if server.op != .Continue || seen_answer || f.value.kind != .Bool { return false }
			seen_answer = true
			server.probe_answer = f.value.b
		case: return false
		}
	}
	return seen_revision && (server.op != .Continue || (seen_question && seen_answer))
}

// The probe never dispatches. It records one typed admission and returns the
// fixed placeholder.
@(private = "file")
control_probe_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Control_Server)host
	if server == nil || principal == nil || principal != control_principal(server) || kind != .Mutation || field != server.field { return {}, .Failed }
	if server.probe_calls != 0 || !control_args_ok(server, args) { return {}, .Failed }
	server.probe_calls += 1
	return gql.v_str(CONTROL_PLACEHOLDER), .None
}

// The owner admission callback. Checked after owner validation and before the
// first effect: a live generation, the bound scope and revision, no expiry.
@(private = "file")
control_admit_proc :: proc(ctx: rawptr) -> bool {
	server := cast(^Control_Server)ctx
	if server == nil { return false }
	if control_expired(server) {
		_ = cs.cs_retire(&server.ctl)
		return false
	}
	if !cs.cs_admit(&server.ctl, server.ctl.generation, control_scope(server.op), server.ctl.revision, true) { return false }
	server.admissions += 1
	return true
}

// The deadline of the platform cancellation callback. SIGINT and SIGTERM set a
// stop flag that counts as expiry, so the owner cancels, drains and settles.
control_expired :: proc(server: ^Control_Server) -> bool {
	return server.ctl.retired || catalog_serve_stopped() != 0 || time.tick_diff(server.start, time.tick_now()) >= time.Duration(CATALOG_SERVE_RUN_NS)
}

@(private = "file")
control_signalled :: proc(ctx: rawptr) -> bool {
	server := cast(^Control_Server)ctx
	return server == nil || control_expired(server)
}

@(private = "file")
control_arm_noop :: proc(ctx: rawptr) -> bool { return true }

@(private = "file")
control_disarm_noop :: proc(ctx: rawptr) {}

// Production owner call: the CLI's own use case in this process, with the host's
// cancellation state and no second signal handler.
control_run_native :: proc(ctx: rawptr, req: runhost.Request, guard: ^runhost.Control_Guard) -> runhost.Control_Result {
	platform := runhost.native_control_platform(control_signalled, ctx, control_arm_noop, control_disarm_noop)
	return runhost.control_execute(req, guard, platform, context.allocator)
}

// Both responses are reserved before the owner is entered. Returns false when
// they do not fit or cannot be allocated, with nothing left allocated.
@(private = "file")
Control_Reserve :: struct {
	success: gql.Response, // the probe envelope, with the slot to fill
	failure: gql.Response, // the fixed redacted error
	slot:    int, // offset of the quoted placeholder in success.body
}

@(private = "file")
control_release :: proc(r: ^Control_Reserve, allocator: mem.Allocator) {
	if r.success.body != nil { gql.destroy_response(&r.success, allocator) }
	if r.failure.body != nil { gql.destroy_response(&r.failure, allocator) }
}

// Check the probe envelope exactly, then reserve. The probe response itself
// becomes the success reservation.
@(private = "file")
control_reserve :: proc(server: ^Control_Server, probe: gql.Response, limits: gql.Limits, allocator: mem.Allocator) -> (r: Control_Reserve, ok: bool) {
	prefix := `{"data":{"`
	suffix := `"}}`
	slot := len(prefix) + len(server.field) + len(`":`)
	total := slot + len(CONTROL_PLACEHOLDER) + 2 + 2
	if probe.outcome != .Data || server.probe_calls != 1 || len(probe.body) != total || total > limits.response_bytes { return {}, false }
	want, werr := make([]u8, total, allocator)
	if werr != nil { return {}, false }
	defer delete(want, allocator)
	n := copy(want, prefix)
	n += copy(want[n:], server.field)
	n += copy(want[n:], `":"`)
	n += copy(want[n:], CONTROL_PLACEHOLDER)
	n += copy(want[n:], suffix)
	if n != total || string(want) != string(probe.body) { return {}, false }
	r.failure = gql.error_response(.Resolver, allocator = allocator)
	if r.failure.body == nil { return {}, false }
	if len(r.failure.body) > limits.response_bytes {
		gql.destroy_response(&r.failure, allocator)
		return {}, false
	}
	r.slot = slot
	r.success = probe
	return r, true
}

// Production transport callback. ctx must be the Control_Server and principal
// its own principal. Probe failures and any budget miss return before the owner
// is entered, so no store is opened.
control_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Control_Server)ctx
	if server == nil || principal == nil || principal != control_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	lim := limits
	lim.root_fields = 1
	mounted, err := gql.mount(server.schema.schema, control_authorize, rawptr(server), lim)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	server.probe_calls = 0
	probe, exec_err := gql.execute_single_json(&mounted, principal, body, lim, allocator)
	if exec_err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	if probe.outcome != .Data {
		// A fixed engine refusal. Nothing was dispatched.
		return probe, .None
	}
	reserve, reserved := control_reserve(server, probe, lim, allocator)
	if !reserved {
		gql.destroy_response(&probe, allocator)
		return gql.error_response(.Forbidden, allocator = allocator), .None
	}
	response := control_dispatch(server, &reserve, allocator)
	return response, .None
}

// Spend the one dispatch, enter the owner once and select the response. Every
// other reservation is destroyed exactly once with its own allocator.
@(private = "file")
control_dispatch :: proc(server: ^Control_Server, r: ^Control_Reserve, allocator: mem.Allocator) -> gql.Response {
	defer control_release(r, allocator)
	if !rs.rs_dispatch(&server.session) { return control_take_failure(r) }
	if !cs.cs_reserve(&server.ctl, server.ctl.generation) || !cs.cs_dispatch(&server.ctl, server.ctl.generation) {
		_ = rs.rs_settle(&server.session, false)
		return control_take_failure(r)
	}
	server.dispatches += 1
	guard := runhost.Control_Guard{op = server.op, revision = server.ctl.revision, admit = control_admit_proc, admit_ctx = rawptr(server)}
	req := server.req
	if server.op == .Continue { req.answer = server.probe_answer }
	result := server.run(server.run_ctx, req, &guard)
	confirmed := result.outcome == .Confirmed && server.admissions == 1 && cs.cs_settle(&server.ctl, server.ctl.generation, true)
	if !confirmed {
		_ = cs.cs_settle(&server.ctl, server.ctl.generation, false)
		_ = rs.rs_settle(&server.session, false)
		return control_take_failure(r)
	}
	_ = rs.rs_settle(&server.session, true)
	// Recheck liveness before handing off. Late success is suppressed.
	if control_expired(server) || !cs.cs_reply(&server.ctl, server.ctl.generation) { return control_take_failure(r) }
	slot := r.success.body[r.slot:r.slot + len(CONTROL_PLACEHOLDER) + 2]
	if !cs.cs_fill_slot(slot, result.revision) { return control_take_failure(r) }
	out := r.success
	r.success = {}
	return out
}

// Transfer the fixed failure to the caller.
@(private = "file")
control_take_failure :: proc(r: ^Control_Reserve) -> gql.Response {
	out := r.failure
	r.failure = {}
	return out
}
