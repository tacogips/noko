#+build darwin
package main

// The GraphQL side of `noko workflow serve --rerun` and `--lineage`
// (docs/migration/noko-graphql-rerun.md). Each launch mounts exactly one root,
// the mutation workflowRerun or the query sessionLineage, plus a denied
// placeholder of the other kind.
//
// The request is compiled by the pinned engine once against a probe resolver
// that never touches a store. The probe records one typed tuple and returns a
// fixed placeholder. Only then are the final responses reserved. For a rerun
// the success body is the reserved bytes with the confirmed child ID written
// into a fixed slot, so nothing can fail after the commit. For a lineage read
// the compact JSON of the confirmed lineage is encoded once as a JSON string
// with a checked size. Nothing here parses CLI output, spawns a process or
// holds a second coordinator. The write path enters runhost's typed guarded
// derive exactly once.

import "core:mem"
import "core:time"
import cs "../../controlsession"
import flowapi "../../flowapi"
import runhost "../../runhost"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

RERUN_FIELD :: "workflowRerun"
LINEAGE_FIELD :: "sessionLineage"
RERUN_PLACEHOLDER :: "00000000000000000000"
LINEAGE_PLACEHOLDER :: "0"
RERUN_DENIED_QUERY :: "rerunUnavailable"
LINEAGE_DENIED_MUTATION :: "lineageUnavailable"

Rerun_Mode :: enum u8 {
	Rerun,
	Lineage,
}

// The owner call, injected so tests can count and fail it.
Rerun_Run_Proc :: #type proc(ctx: rawptr, req: runhost.Derive_Request, guard: ^runhost.Rerun_Guard) -> runhost.Rerun_Result

// The confirmed lineage read, injected for tests. Bytes belong to the allocator.
Lineage_Read_Proc :: #type proc(ctx: rawptr, root: string, id: u64, a: mem.Allocator) -> ([]u8, bool)

Rerun_Schema :: struct {
	args:      [4]gql.Input_Field,
	queries:   [1]gql.Root,
	mutations: [1]gql.Root,
	schema:    gql.Schema,
}

// The immutable launch tuple. Strings borrow argv for the whole run.
Rerun_Server :: struct {
	session:     rs.Runtime_Session,
	ctl:         cs.Control,
	schema:      Rerun_Schema,
	principal:   u8, // its address is the one principal of this generation
	mode:        Rerun_Mode,
	field:       string,
	root:        string,
	parent_text: string,
	child_text:  string,
	step:        string,
	revision_text: string,
	req:         runhost.Derive_Request,
	authorized:  cs.Rerun_Tuple,
	requested:   cs.Rerun_Tuple,
	lineage_id:  u64,
	run:         Rerun_Run_Proc,
	read:        Lineage_Read_Proc,
	ctx:         rawptr,
	start:       time.Tick,
	probe_calls: int,
	dispatches:  int, // owner entries started
	admissions:  int, // owner admissions granted
	reads:       int, // lineage reads started
}

@(private = "file")
rerun_generation_counter: u64

rerun_principal :: proc(server: ^Rerun_Server) -> rawptr {
	return rawptr(&server.principal)
}

rerun_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

@(private = "file")
rerun_schema_init :: proc(server: ^Rerun_Server) {
	s := &server.schema
	s^ = {}
	count := 1
	if server.mode == .Rerun {
		s.args[0] = {name = "parentId", type = gql.ty_nn("String")}
		s.args[1] = {name = "childId", type = gql.ty_nn("String")}
		s.args[2] = {name = "fromStep", type = gql.ty_nn("String")}
		s.args[3] = {name = "ifRevision", type = gql.ty_nn("String")}
		count = 4
		s.queries[0] = {name = RERUN_DENIED_QUERY, result = gql.ty("String"), resolve = rerun_probe_resolve}
		s.mutations[0] = {name = server.field, args = s.args[:count], result = gql.ty_nn("String"), resolve = rerun_probe_resolve}
	} else {
		s.args[0] = {name = "childId", type = gql.ty_nn("String")}
		s.queries[0] = {name = server.field, args = s.args[:count], result = gql.ty_nn("String"), resolve = rerun_probe_resolve}
		s.mutations[0] = {name = LINEAGE_DENIED_MUTATION, result = gql.ty("String"), resolve = rerun_probe_resolve}
	}
	s.schema = {queries = s.queries[:], mutations = s.mutations[:]}
}

// Prepare a rerun server in place. False for an unusable launch tuple; the
// session is then still New and nothing was acquired. req borrows argv.
rerun_server_init :: proc(server: ^Rerun_Server, req: runhost.Derive_Request, parent_text, child_text, revision_text: string, run: Rerun_Run_Proc, ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	revision, revision_ok := runhost.canonical_run_id(revision_text)
	if !revision_ok || run == nil || !req.has_grant { return false }
	server.authorized = cs.Rerun_Tuple{parent = req.parent, child = req.child, revision = revision, step = req.step_id, grant = runhost.grant_fingerprint(req.has_grant, req.grant)}
	rerun_generation_counter += 1
	if !cs.cs_rerun_init(&server.ctl, rerun_generation_counter, server.authorized) { return false }
	server.mode, server.field, server.req = .Rerun, RERUN_FIELD, req
	server.root, server.parent_text, server.child_text, server.step, server.revision_text = req.root, parent_text, child_text, req.step_id, revision_text
	server.run, server.ctx = run, ctx
	server.start = time.tick_now()
	rs.rs_init(&server.session)
	rerun_schema_init(server)
	return true
}

// Prepare a lineage server in place. There is no write authority.
lineage_server_init :: proc(server: ^Rerun_Server, root, child_text: string, id: u64, read: Lineage_Read_Proc, ctx: rawptr) -> bool {
	if server == nil { return false }
	server^ = {}
	if read == nil || id == 0 || !runhost.root_spelling_ok(root) { return false }
	server.mode, server.field = .Lineage, LINEAGE_FIELD
	server.root, server.child_text, server.lineage_id = root, child_text, id
	server.read, server.ctx = read, ctx
	server.start = time.tick_now()
	rs.rs_init(&server.session)
	rerun_schema_init(server)
	return true
}

// The mount check behind rs_prepare.
rerun_server_mount_ok :: proc(server: ^Rerun_Server) -> bool {
	_, err := gql.mount(server.schema.schema, rerun_authorize, rawptr(server), rerun_limits())
	return err == .None
}

// Authorization admits only this generation's principal, the mode's operation
// kind and the one named root. Placeholders always deny.
rerun_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Rerun_Server)host
	if server == nil { return .Deny }
	want: gql.Op_Kind = .Mutation if server.mode == .Rerun else .Query
	allowed := principal != nil && principal == rerun_principal(server) && kind == want && field == server.field
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

@(private = "file")
rerun_arg_string :: proc(args: gql.Value, name: string) -> (text: string, ok: bool) {
	found := false
	for f in args.fields {
		if f.name != name { continue }
		if found || f.value.kind != .String { return "", false }
		text, found = f.value.s, true
	}
	return text, found
}

// Typed inputs of the coerced arguments, compared byte for byte with the launch
// operands. The client cannot choose a run, path, step or revision.
@(private = "file")
rerun_args_ok :: proc(server: ^Rerun_Server, args: gql.Value) -> bool {
	want := 4 if server.mode == .Rerun else 1
	if args.kind != .Object || len(args.fields) != want { return false }
	if server.mode == .Lineage {
		child, ok := rerun_arg_string(args, "childId")
		return ok && child == server.child_text
	}
	parent, p_ok := rerun_arg_string(args, "parentId")
	child, c_ok := rerun_arg_string(args, "childId")
	step, s_ok := rerun_arg_string(args, "fromStep")
	revision, r_ok := rerun_arg_string(args, "ifRevision")
	if !(p_ok && c_ok && s_ok && r_ok) { return false }
	if parent != server.parent_text || child != server.child_text || step != server.step || revision != server.revision_text { return false }
	// step borrows the request arena, which ends with the probe. The owner reads
	// this tuple later, so keep the equal launch string.
	server.requested = cs.Rerun_Tuple{parent = server.req.parent, child = server.req.child, revision = server.authorized.revision, step = server.step, grant = server.authorized.grant}
	return true
}

// The probe never dispatches. It records one typed admission and returns the
// fixed placeholder.
@(private = "file")
rerun_probe_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Rerun_Server)host
	if server == nil || principal == nil || principal != rerun_principal(server) || field != server.field { return {}, .Failed }
	want: gql.Op_Kind = .Mutation if server.mode == .Rerun else .Query
	if kind != want || server.probe_calls != 0 || !rerun_args_ok(server, args) { return {}, .Failed }
	server.probe_calls += 1
	return gql.v_str(RERUN_PLACEHOLDER if server.mode == .Rerun else LINEAGE_PLACEHOLDER), .None
}

// Expiry: retirement, a stop signal or the deadline of the host.
rerun_expired :: proc(server: ^Rerun_Server) -> bool {
	return server.ctl.retired || catalog_serve_stopped() != 0 || time.tick_diff(server.start, time.tick_now()) >= time.Duration(CATALOG_SERVE_RUN_NS)
}

// The owner admission callback, asked once before the first reservation.
rerun_admit_proc :: proc(ctx: rawptr, o: runhost.Rerun_Observed) -> bool {
	server := cast(^Rerun_Server)ctx
	if server == nil { return false }
	if rerun_expired(server) {
		_ = cs.cs_retire(&server.ctl)
		return false
	}
	observed := cs.Rerun_Tuple{parent = o.parent, child = o.child, revision = o.revision, step = o.step, grant = o.grant}
	facts := cs.Rerun_Facts{source_verified = o.source_verified, child_free = o.child_free, authority_live = true}
	if !cs.cs_rerun_admit(&server.ctl, server.ctl.generation, server.requested, server.authorized, observed, facts) { return false }
	server.admissions += 1
	return true
}

@(private = "file")
rerun_signalled :: proc(ctx: rawptr) -> bool {
	server := cast(^Rerun_Server)ctx
	return server == nil || rerun_expired(server)
}

@(private = "file")
rerun_arm_noop :: proc(ctx: rawptr) -> bool { return true }

@(private = "file")
rerun_disarm_noop :: proc(ctx: rawptr) {}

// Production owner call: the CLI's own derive in this process with the host's
// cancellation state and no second signal handler.
rerun_run_native :: proc(ctx: rawptr, req: runhost.Derive_Request, guard: ^runhost.Rerun_Guard) -> runhost.Rerun_Result {
	platform := runhost.native_control_platform(rerun_signalled, ctx, rerun_arm_noop, rerun_disarm_noop)
	return runhost.rerun_execute(req, guard, platform, context.allocator)
}

// Production confirmed lineage read.
lineage_read_native :: proc(ctx: rawptr, root: string, id: u64, a: mem.Allocator) -> ([]u8, bool) {
	return runhost.rerun_lineage_json(root, id, a)
}

// Both responses are reserved before the owner is entered. The probe response
// itself becomes the success reservation.
@(private = "file")
Rerun_Reserve :: struct {
	success: gql.Response,
	failure: gql.Response,
	slot:    int, // offset of the quoted placeholder in success.body
}

@(private = "file")
rerun_release :: proc(r: ^Rerun_Reserve, allocator: mem.Allocator) {
	if r.success.body != nil { gql.destroy_response(&r.success, allocator) }
	if r.failure.body != nil { gql.destroy_response(&r.failure, allocator) }
}

// Check the probe envelope exactly, then reserve.
@(private = "file")
rerun_reserve :: proc(server: ^Rerun_Server, probe: gql.Response, limits: gql.Limits, allocator: mem.Allocator) -> (r: Rerun_Reserve, ok: bool) {
	placeholder := RERUN_PLACEHOLDER if server.mode == .Rerun else LINEAGE_PLACEHOLDER
	prefix := `{"data":{"`
	slot := len(prefix) + len(server.field) + len(`":`)
	total := slot + len(placeholder) + 2 + 2
	if probe.outcome != .Data || server.probe_calls != 1 || len(probe.body) != total || total > limits.response_bytes { return {}, false }
	want, werr := make([]u8, total, allocator)
	if werr != nil { return {}, false }
	defer delete(want, allocator)
	n := copy(want, prefix)
	n += copy(want[n:], server.field)
	n += copy(want[n:], `":"`)
	n += copy(want[n:], placeholder)
	n += copy(want[n:], `"}}`)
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

// Production transport callback. ctx must be the Rerun_Server and principal its
// own principal. Probe failures and any budget miss return before the owner is
// entered, so no store is opened.
rerun_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Rerun_Server)ctx
	if server == nil || principal == nil || principal != rerun_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	lim := limits
	lim.root_fields = min(lim.root_fields, 1)
	mounted, err := gql.mount(server.schema.schema, rerun_authorize, rawptr(server), lim)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	server.probe_calls = 0
	probe, exec_err := gql.execute_single_json(&mounted, principal, body, lim, allocator)
	if exec_err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	if probe.outcome != .Data { return probe, .None }
	reserve, reserved := rerun_reserve(server, probe, lim, allocator)
	if !reserved {
		gql.destroy_response(&probe, allocator)
		return gql.error_response(.Forbidden, allocator = allocator), .None
	}
	if server.mode == .Rerun { return rerun_dispatch(server, &reserve, allocator), .None }
	return lineage_dispatch(server, &reserve, lim, allocator), .None
}

@(private = "file")
rerun_take_failure :: proc(r: ^Rerun_Reserve) -> gql.Response {
	out := r.failure
	r.failure = {}
	return out
}

// Spend the one dispatch, enter the owner once and select the response. Every
// other reservation is destroyed exactly once with its own allocator.
@(private = "file")
rerun_dispatch :: proc(server: ^Rerun_Server, r: ^Rerun_Reserve, allocator: mem.Allocator) -> gql.Response {
	defer rerun_release(r, allocator)
	if !rs.rs_dispatch(&server.session) { return rerun_take_failure(r) }
	if !cs.cs_reserve(&server.ctl, server.ctl.generation) || !cs.cs_dispatch(&server.ctl, server.ctl.generation) {
		_ = rs.rs_settle(&server.session, false)
		return rerun_take_failure(r)
	}
	server.dispatches += 1
	guard := runhost.Rerun_Guard{admit = rerun_admit_proc, admit_ctx = rawptr(server)}
	result := server.run(server.ctx, server.req, &guard)
	// An uncertain result is an ambiguous settlement: never a success, never retried.
	// workflowRerun names a child only when that child succeeded.
	confirmed := result.outcome == .Confirmed && result.terminal == .Succeeded && result.child == server.req.child &&
		server.admissions == 1 && cs.cs_rerun_settle(&server.ctl, server.ctl.generation, true, result.published)
	if !confirmed {
		_ = cs.cs_settle(&server.ctl, server.ctl.generation, false)
		_ = rs.rs_settle(&server.session, false)
		return rerun_take_failure(r)
	}
	_ = rs.rs_settle(&server.session, true)
	// Recheck liveness before handing off. Late success is suppressed.
	if rerun_expired(server) || !cs.cs_reply(&server.ctl, server.ctl.generation) { return rerun_take_failure(r) }
	slot := r.success.body[r.slot:r.slot + cs.RERUN_ID_SLOT]
	if !cs.cs_fill_id_slot(slot, result.child) { return rerun_take_failure(r) }
	out := r.success
	r.success = {}
	return out
}

// Encode text as the contents of a JSON string. False for a byte that needs
// an escape this encoder does not produce.
@(private = "file")
rerun_json_escape :: proc(dst: []u8, text: []u8) -> (n: int, ok: bool) {
	for c in text {
		switch {
		case c == '"' || c == '\\':
			if n + 2 > len(dst) { return 0, false }
			dst[n], dst[n + 1] = '\\', c
			n += 2
		case c < 0x20 || c == 0x7f:
			return 0, false
		case:
			if n + 1 > len(dst) { return 0, false }
			dst[n] = c
			n += 1
		}
	}
	return n, true
}

// One confirmed read. The read is granted by the session wrapper only once.
@(private = "file")
lineage_dispatch :: proc(server: ^Rerun_Server, r: ^Rerun_Reserve, limits: gql.Limits, allocator: mem.Allocator) -> gql.Response {
	defer rerun_release(r, allocator)
	if !rs.rs_dispatch(&server.session) { return rerun_take_failure(r) }
	server.reads += 1
	json, read_ok := server.read(server.ctx, server.root, server.lineage_id, allocator)
	defer if json != nil { delete(json, allocator) }
	if !read_ok || len(json) == 0 {
		_ = rs.rs_settle(&server.session, false)
		return rerun_take_failure(r)
	}
	prefix := `{"data":{"` + LINEAGE_FIELD + `":"`
	suffix := `"}}`
	// The escaped size is at most twice the input. Allocate for that and check.
	buf, aerr := make([]u8, len(prefix) + 2 * len(json) + len(suffix), allocator)
	if aerr != nil {
		_ = rs.rs_settle(&server.session, false)
		return rerun_take_failure(r)
	}
	n := copy(buf, prefix)
	m, esc_ok := rerun_json_escape(buf[n:len(buf) - len(suffix)], json)
	if !esc_ok || n + m + len(suffix) > limits.response_bytes || rerun_expired(server) {
		delete(buf, allocator)
		_ = rs.rs_settle(&server.session, false)
		return rerun_take_failure(r)
	}
	n += m
	n += copy(buf[n:], suffix)
	body, berr := make([]u8, n, allocator)
	if berr != nil {
		delete(buf, allocator)
		_ = rs.rs_settle(&server.session, false)
		return rerun_take_failure(r)
	}
	copy(body, buf[:n])
	delete(buf, allocator)
	_ = rs.rs_settle(&server.session, true)
	return gql.Response{body = body, outcome = .Data}
}
