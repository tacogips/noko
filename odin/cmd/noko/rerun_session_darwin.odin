#+build darwin
package main

// `noko workflow serve --rerun-session`: the typed rerunSession mutation over
// the same controlsession rights and guarded runhost derive as --rerun. See
// docs/migration/noko-execute-and-rerun-compatibility.md.

import "core:mem"
import "core:time"
import cs "../../controlsession"
import fr "../../flowrun"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import rs "../../runtimesession"
import tr "../../typedrun"
import gql "../../../vendor/odin-graphql/graphql"

SESSION_RERUN_FIELD :: "rerunSession"
SESSION_RERUN_SENTINEL :: "rerunSessionUnavailable"

SESSION_RERUN_USAGE :: "usage: noko workflow serve --rerun-session --workflow-id ID --once --allow rerun --if-revision R --store ROOT --run-id C --from-run P --from-step S [--max-steps K] GRANT\n"
SESSION_RERUN_HELP :: SESSION_RERUN_USAGE + `Serve one authenticated GraphQL rerunSession mutation on 127.0.0.1. The other
operands are as for --rerun. Run P must be bound to the workflow ID by a typed
execute or rerun. K sets the child budget and may not exceed the parent limit.
Mutation: rerunSession(input: {workflowId: "ID", sessionId: "P", stepId: "S"})
  { result { accepted status diagnostics } sessionId status lineage { sessionId parentSessionId rootSessionId entryMode sourceStepId } }
options.maxSteps may only assert K. preserveHistory true imports a verified
linear literal/pass prefix through the selected final pass. managerSessionId
is unsupported.
`

Session_Rerun_Schema :: struct {
	input_fields:   [4]gql.Input_Field,
	option_fields:  [2]gql.Input_Field,
	result_fields:  [3]gql.Field_Def,
	lineage_fields: [5]gql.Field_Def,
	payload_fields: [4]gql.Field_Def,
	types:          [5]gql.Type_Def,
	args:           [2]gql.Input_Field,
	queries:        [1]gql.Root,
	mutations:      [1]gql.Root,
	schema:         gql.Schema,
}

// Keep this at a stable address for the whole run.
Session_Rerun :: struct {
	using serve:   Rerun_Serve,
	typed:         Session_Rerun_Schema,
	workflow_id:   string, // borrows argv
	identity:      runhost.Identity_Record,
	recovery_root: u64,
	has_local_max: bool,
	facts:         tr.Rerun_Facts,
	prefix_facts:  tr.Rerun_Facts,
	prefix_tuple:  cs.Rerun_Tuple,
	prefix_identity: runhost.Identity_Record,
	prefix_recovery_root: u64,
	prefix_generation: u64,
	prefix_max:    u32,
	probes:        int,
	status:        string, // the outcome the probe encodes
}

Session_Rerun_Options :: struct {
	legacy:        Rerun_Serve_Options,
	workflow_id:   string,
	has_local_max: bool,
}

session_rerun_parse :: proc(tail: []string) -> (opts: Session_Rerun_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--rerun-session" && tail[1] == "--help" { return {}, true, true }
	if len(tail) < 17 || len(tail) > 48 || tail[0] != "--rerun-session" || tail[1] != "--workflow-id" || !tr.name_valid(tail[2]) {
		return {}, false, false
	}
	legacy: [48]string
	legacy[0] = "--rerun"
	n := 1 + copy(legacy[1:], tail[3:16])
	rest := tail[16:]
	budget: u64
	if len(rest) >= 2 && rest[0] == "--max-steps" {
		value, value_ok := runhost.canonical_run_id(rest[1])
		if !value_ok || value > u64(fr.MAX_BUDGET) { return {}, false, false }
		budget = value
		rest = rest[2:]
	}
	n += copy(legacy[n:], rest)
	parsed, legacy_help, legacy_ok := rerun_serve_parse(legacy[:n])
	if !legacy_ok || legacy_help || parsed.mode != .Rerun { return {}, false, false }
	parsed.req.max_steps = u32(budget)
	return {legacy = parsed, workflow_id = tail[2], has_local_max = budget != 0}, false, true
}

session_rerun_schema_init :: proc(s: ^Session_Rerun_Schema, resolve: gql.Resolve_Proc) {
	s^ = {}
	s.input_fields = {
		{name = "workflowId", type = gql.ty_nn("String")},
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "stepId", type = gql.ty_nn("String")},
		{name = "managerSessionId", type = gql.ty("String")},
	}
	s.option_fields = {{name = "preserveHistory", type = gql.ty("Boolean")}, {name = "maxSteps", type = gql.ty("Int")}}
	s.result_fields = {
		{name = "accepted", type = gql.ty_nn("Boolean")},
		{name = "status", type = gql.ty_nn("String")},
		{name = "diagnostics", type = gql.ty_nn_list_nn_items("String")},
	}
	s.lineage_fields = {
		{name = "sessionId", type = gql.ty_nn("String")},
		{name = "parentSessionId", type = gql.ty("String")},
		{name = "rootSessionId", type = gql.ty_nn("String")},
		{name = "entryMode", type = gql.ty_nn("String")},
		{name = "sourceStepId", type = gql.ty("String")},
	}
	s.payload_fields = {
		{name = "result", type = gql.ty_nn("ControlPlaneResult")},
		{name = "sessionId", type = gql.ty("String")},
		{name = "status", type = gql.ty("String")},
		{name = "lineage", type = gql.ty("SessionLineage")},
	}
	s.types = {
		{name = "RerunSessionInput", kind = .Input_Object, inputs = s.input_fields[:]},
		{name = "RerunSessionOptionsInput", kind = .Input_Object, inputs = s.option_fields[:]},
		{name = "ControlPlaneResult", kind = .Object, fields = s.result_fields[:]},
		{name = "SessionLineage", kind = .Object, fields = s.lineage_fields[:]},
		{name = "SessionMutationPayload", kind = .Object, fields = s.payload_fields[:]},
	}
	s.args = {
		{name = "input", type = gql.ty_nn("RerunSessionInput")},
		{name = "options", type = gql.ty("RerunSessionOptionsInput")},
	}
	s.queries = {{name = SESSION_RERUN_SENTINEL, result = gql.ty("Boolean"), resolve = resolve}}
	s.mutations = {{name = SESSION_RERUN_FIELD, args = s.args[:], result = gql.ty_nn("SessionMutationPayload"), resolve = resolve}}
	s.schema = {types = s.types[:], queries = s.queries[:], mutations = s.mutations[:]}
}

// Initialise in place. The identity and recovery root were read by the caller.
session_rerun_init :: proc(host: ^Session_Rerun, opts: Session_Rerun_Options, identity: runhost.Identity_Record, root_run: u64, run: Rerun_Run_Proc, ctx: rawptr) -> bool {
	o := opts.legacy
	if !rerun_server_init(&host.server, o.req, o.parent_text, o.child_text, o.revision_text, run, ctx) { return false }
	host.server.field = SESSION_RERUN_FIELD
	host.workflow_id, host.has_local_max = opts.workflow_id, opts.has_local_max
	host.identity, host.recovery_root = identity, root_run
	session_rerun_schema_init(&host.typed, session_rerun_probe)
	return true
}

session_rerun_mount_ok :: proc(ctx: rawptr) -> bool {
	host := cast(^Session_Rerun)ctx
	_, err := gql.mount(host.typed.schema, rerun_authorize, rawptr(&host.serve.server), rerun_limits())
	return err == .None
}

// The engine has one host pointer for authorization and resolution. It is the
// Rerun_Server, which is the first field of the typed host.
@(private = "file")
session_rerun_of :: proc(server: ^Rerun_Server) -> ^Session_Rerun {
	return cast(^Session_Rerun)rawptr(uintptr(server) - offset_of(Session_Rerun, serve) - offset_of(Rerun_Serve, server))
}

@(private = "file")
session_rerun_facts :: proc(host: ^Session_Rerun, args: gql.Value) -> (f: tr.Rerun_Facts, ok: bool) {
	input := typed_present(args, "input") or_return
	workflow := typed_present(input, "workflowId") or_return
	session := typed_present(input, "sessionId") or_return
	step := typed_present(input, "stepId") or_return
	f.workflow_equal = workflow.s == host.workflow_id
	f.session_equal = session.s == host.server.parent_text
	f.step_equal = step.s == host.server.step
	_, f.has_manager = typed_present(input, "managerSessionId")
	f.has_local_max = host.has_local_max
	if options, has := typed_present(args, "options"); has {
		if v, has_history := typed_present(options, "preserveHistory"); has_history { f.preserve = v.b }
		if v, has_max := typed_present(options, "maxSteps"); has_max {
			f.has_max_steps = true
			f.bad_budget = v.i <= 0
			f.max_equal = v.i == i64(host.server.req.max_steps)
		}
	}
	return f, true
}

@(private = "file")
session_rerun_value :: proc(host: ^Session_Rerun, arena: mem.Allocator) -> (value: gql.Value, ok: bool) {
	root := runtime_decimal(host.recovery_root, arena) or_return
	diagnostics, derr := make([]gql.Value, 0, arena)
	if derr != nil { return {}, false }
	child, parent := gql.v_str(host.server.child_text), gql.v_str(host.server.parent_text)
	result := typed_object(arena,
		{name = "accepted", value = gql.v_bool(true)},
		{name = "status", value = gql.v_str("found")},
		{name = "diagnostics", value = gql.v_list(diagnostics)},
	) or_return
	lineage := typed_object(arena,
		{name = "sessionId", value = child},
		{name = "parentSessionId", value = parent},
		{name = "rootSessionId", value = gql.v_str(root)},
		{name = "entryMode", value = gql.v_str("rerun")},
		{name = "sourceStepId", value = gql.v_str(host.server.step)},
	) or_return
	return typed_object(arena,
		{name = "result", value = result},
		{name = "sessionId", value = child},
		{name = "status", value = gql.v_str(host.status)},
		{name = "lineage", value = lineage},
	)
}

@(private = "file")
session_rerun_probe :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Rerun_Server)ctx
	if server == nil || principal == nil || principal != rerun_principal(server) || kind != .Mutation || field != SESSION_RERUN_FIELD {
		return {}, .Failed
	}
	host := session_rerun_of(server)
	if host.probes != 0 { return {}, .Failed }
	facts, facts_ok := session_rerun_facts(host, args)
	value, built := session_rerun_value(host, arena)
	if !facts_ok || !built { return {}, .Failed }
	host.facts = facts
	host.probes += 1
	return value, .None
}

@(private = "file")
session_rerun_live :: proc(ctx: rawptr) -> bool {
	server := cast(^Rerun_Server)ctx
	if server == nil || rerun_expired(server) { return false }
	host := session_rerun_of(server)
	tuple := cs.Rerun_Tuple{
		parent = server.req.parent, child = server.req.child, revision = server.authorized.revision,
		step = server.req.step_id, grant = runhost.grant_fingerprint(server.req.has_grant, server.req.grant),
	}
	return host.prefix_tuple == tuple && server.authorized == tuple && server.requested == tuple &&
		host.prefix_generation == server.ctl.generation && host.prefix_max == server.req.max_steps &&
		host.prefix_facts == host.facts && host.prefix_identity == host.identity &&
		host.prefix_recovery_root == host.recovery_root && server.req.root == server.root && server.req.has_grant
}

// Probe, decide, reserve every reply, then derive once.
session_rerun_dispatch :: proc(host: ^Session_Rerun, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	if host == nil || principal == nil || principal != rerun_principal(&host.serve.server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	server := &host.serve.server
	lim := limits
	lim.root_fields = tr.root_limit(lim.root_fields)
	mounted, err := gql.mount(host.typed.schema, rerun_authorize, rawptr(server), lim)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	latch: Typed_Latch
	reserve := typed_latch(&latch, allocator)
	// completed, failed, cancelled, RESOLVER, INTERNAL
	replies: [5]gql.Response
	defer typed_release(replies[:], allocator)
	terminals := [3]tr.Terminal{.Succeeded, .Failed, .Cancelled}
	facts: tr.Rerun_Facts
	candidate := false
	for terminal, i in terminals {
		host.status, _ = tr.rerun_status(terminal)
		replies[i] = typed_probe(&mounted, principal, body, lim, reserve, &host.probes)
		if i == 0 {
			if replies[0].outcome != .Data { return typed_take(&replies[0]), .None }
			if !tr.probed_once(host.probes) { return gql.error_response(.Validation, allocator = allocator), .None }
			facts = host.facts
			decision := tr.decide_rerun_with_prefix(facts, {})
			if decision.refusal == .None || (decision.refusal == .Unsupported &&
			   facts.preserve && !facts.has_manager && !(facts.has_max_steps && !facts.has_local_max)) {
				candidate = runhost.rerun_prefix_candidate(server.req, &host.identity, allocator)
				if candidate { decision = tr.decide_rerun_with_prefix(facts, {state = .Candidate}) }
			}
			if decision.refusal != .None { return typed_refusal(decision.refusal, allocator), .None }
		} else if !typed_probe_ok(replies[i], host.probes) || host.facts != facts {
			return gql.error_response(.Resource_Limit, allocator = allocator), .None
		}
	}
	replies[3] = gql.error_response(.Resolver, allocator = reserve)
	replies[4] = gql.error_response(.Internal, allocator = reserve)
	if latch.failed || replies[3].body == nil || replies[4].body == nil || rerun_expired(server) || !rs.rs_dispatch(&server.session) {
		return gql.error_response(.Internal, allocator = allocator), .None
	}
	if !cs.cs_reserve(&server.ctl, server.ctl.generation) || !cs.cs_dispatch(&server.ctl, server.ctl.generation) {
		_ = rs.rs_settle(&server.session, false)
		return typed_take(&replies[4]), .None
	}
	server.requested = server.authorized
	server.requested.step = server.step
	if candidate {
		server.requested.grant = runhost.grant_fingerprint(server.req.has_grant, server.req.grant)
		host.prefix_tuple, host.prefix_generation = server.authorized, server.ctl.generation
		host.prefix_facts, host.prefix_max = facts, server.req.max_steps
		host.prefix_identity, host.prefix_recovery_root = host.identity, host.recovery_root
	}
	server.dispatches += 1
	guard := runhost.Rerun_Guard{admit = rerun_admit_proc, admit_ctx = rawptr(server), identity = &host.identity, accept_unsuccessful = true}
	if candidate {
		guard.prefix = runhost.Rerun_Prefix_Request{
			facts = facts, revision = server.authorized.revision, recovery_root = host.recovery_root,
			request_grant = server.requested.grant, live = session_rerun_live,
		}
	}
	result := server.run(server.ctx, server.req, &guard)
	confirmed := result.outcome == .Confirmed && result.child == server.req.child && server.admissions == 1 &&
		cs.cs_rerun_settle(&server.ctl, server.ctl.generation, true, result.published)
	if !confirmed {
		_ = cs.cs_settle(&server.ctl, server.ctl.generation, false)
		_ = rs.rs_settle(&server.session, false)
		return typed_take(&replies[3]), .None
	}
	chosen := 3
	// The terminal comes from the confirming read, never from a second one.
	bound := runhost.identity_matches(server.root, result.child, &host.identity)
	if tr.publishable(result.terminal != .Missing, bound, confirmed) {
		#partial switch result.terminal {
		case .Succeeded: chosen = 0
		case .Failed: chosen = 1
		case .Cancelled: chosen = 2
		}
	}
	if !rs.rs_settle(&server.session, chosen < 3) { chosen = 4 }
	// Late success is suppressed.
	if chosen < 3 && (rerun_expired(server) || !cs.cs_reply(&server.ctl, server.ctl.generation)) { chosen = 3 }
	return typed_take(&replies[chosen]), .None
}

@(private = "file")
session_rerun_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	return session_rerun_dispatch(cast(^Session_Rerun)ctx, principal, body, limits, allocator)
}

// Entry for argv after `workflow serve` when it begins with --rerun-session.
session_rerun_main :: proc(tail: []string) -> int {
	opts, help, ok := session_rerun_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, SESSION_RERUN_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, SESSION_RERUN_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	code := session_rerun_run(opts, start)
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 { return 128 + int(sig) }
	return code
}

@(private = "file")
session_rerun_run :: proc(opts: Session_Rerun_Options, start: time.Tick) -> int {
	// The parent must already be bound. No endpoint is announced otherwise.
	identity: runhost.Identity_Record
	req := opts.legacy.req
	if !runhost.identity_bound(req.root, req.parent, opts.workflow_id, &identity) { return catalog_serve_fail("operands", 1) }
	root_run, rooted := runhost.recovery_root(req.root, req.parent)
	if !rooted { return catalog_serve_fail("operands", 1) }
	host, herr := new(Session_Rerun)
	if herr != nil { return catalog_serve_fail("operands", 1) }
	defer {
		mem.zero_explicit(host, size_of(Session_Rerun))
		free(host)
	}
	if !session_rerun_init(host, opts, identity, root_run, rerun_run_native, nil) { return catalog_serve_fail("operands", 1) }
	host.server.ctx = rawptr(&host.server)
	host.server.start = start
	defer {
		rerun_serve_close(&host.serve)
		host.typed = {}
	}
	host.session = &host.server.session
	host.principal = rerun_principal(&host.server)
	return oneshot_run(
		&host.shot, &host.server.session, session_rerun_mount_ok, rawptr(host),
		session_rerun_execute_proc, rawptr(host), rerun_serve_identify, rawptr(&host.serve),
		rerun_limits(), start,
	)
}
