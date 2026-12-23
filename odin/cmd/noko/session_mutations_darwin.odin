#+build darwin
package main

// The public stopSession, resumeSession and continueSession mutations of
// `noko workflow serve --control`
// (docs/migration/noko-graphql-session-mutations.md).
//
// The pinned engine encodes the selected shape once against a side effect free
// probe that answers with sentinels. The success and error storage is reserved
// before any store read. The shared sessionmutations.execute then answers, and
// the reply is written into the reserved bytes. A mutation never runs twice.

import "core:mem"
import "core:time"
import runhost "../../runhost"
import rs "../../runtimesession"
import rst "../../runstate"
import sm "../../sessionmutations"
import gql "../../../vendor/odin-graphql/graphql"

SESSION_STOP_FIELD :: "stopSession"
SESSION_RESUME_FIELD :: "resumeSession"
SESSION_CONTINUE_FIELD :: "continueSession"
SESSION_ENTRY_MODE :: "resume"
SESSION_ANSWER_MEMBER :: "answer"
SESSION_ERROR_MESSAGE :: "Session mutation refused"
SESSION_ERROR_BYTES :: 256

Session_Mutation_Schema :: struct {
	stop_fields:     [4]gql.Input_Field,
	resume_fields:   [3]gql.Input_Field,
	continue_fields: [3]gql.Input_Field,
	option_fields:   [1]gql.Input_Field,
	result_fields:   [3]gql.Field_Def,
	lineage_fields:  [5]gql.Field_Def,
	payload_fields:  [4]gql.Field_Def,
	types:           [6]gql.Type_Def,
	args:            [2]gql.Input_Field,
	queries:         [1]gql.Root,
	mutations:       [1]gql.Root,
	schema:          gql.Schema,
}

// The confirmed read of the bound run, injected for tests.
Session_Observe_Proc :: #type proc(ctx: rawptr) -> sm.Observation

// Keep this at a stable address for the whole run.
Session_Mutation_Host :: struct {
	serve:       Control_Serve,
	schema:      Session_Mutation_Schema,
	binding:     sm.Binding, // strings borrow argv
	observe:     Session_Observe_Proc,
	observe_ctx: rawptr,
	identity:    runhost.Identity_Record, // pinned by the first confirmed read
	pinned:      bool,
	request:     sm.Request, // measured by the one probe
	probe_calls: int,
}

session_mutation_field :: proc(verb: sm.Verb) -> string {
	switch verb {
	case .Stop: return SESSION_STOP_FIELD
	case .Resume: return SESSION_RESUME_FIELD
	case .Continue: return SESSION_CONTINUE_FIELD
	}
	return ""
}

@(private = "file")
session_schema_init :: proc(s: ^Session_Mutation_Schema, verb: sm.Verb) {
	s^ = {}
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
	s.types[0] = {name = "ControlPlaneResult", kind = .Object, fields = s.result_fields[:]}
	s.types[1] = {name = "SessionLineage", kind = .Object, fields = s.lineage_fields[:]}
	s.types[2] = {name = "SessionMutationPayload", kind = .Object, fields = s.payload_fields[:]}
	types, args := 3, 1
	result := "SessionMutationPayload"
	switch verb {
	case .Stop:
		s.stop_fields = {
			{name = "workflowId", type = gql.ty_nn("String")},
			{name = "sessionId", type = gql.ty_nn("String")},
			{name = "reason", type = gql.ty("String")},
			{name = "managerSessionId", type = gql.ty("String")},
		}
		s.types[types] = {name = "StopSessionInput", kind = .Input_Object, inputs = s.stop_fields[:]}
		s.args[0] = {name = "input", type = gql.ty_nn("StopSessionInput")}
		types += 1
	case .Resume:
		s.resume_fields = {
			{name = "workflowId", type = gql.ty_nn("String")},
			{name = "sessionId", type = gql.ty_nn("String")},
			{name = "managerSessionId", type = gql.ty("String")},
		}
		s.option_fields = {{name = "acknowledgeInterruptedExecutions", type = gql.ty_list_nn_items("String")}}
		s.types[types] = {name = "ResumeSessionInput", kind = .Input_Object, inputs = s.resume_fields[:]}
		s.types[types + 1] = {name = "ResumeSessionOptionsInput", kind = .Input_Object, inputs = s.option_fields[:]}
		s.args[0] = {name = "input", type = gql.ty_nn("ResumeSessionInput")}
		s.args[1] = {name = "options", type = gql.ty("ResumeSessionOptionsInput")}
		types += 2
		args = 2
	case .Continue:
		// continueSession returns the control result directly.
		result = "ControlPlaneResult"
		s.continue_fields = {
			{name = "workflowId", type = gql.ty_nn("String")},
			{name = "sessionId", type = gql.ty_nn("String")},
			{name = "input", type = gql.ty_nn("JSONObject")},
		}
		s.types = {}
		s.types[0] = {name = "ControlPlaneResult", kind = .Object, fields = s.result_fields[:]}
		s.types[1] = {name = "ContinueSessionInput", kind = .Input_Object, inputs = s.continue_fields[:]}
		s.types[2] = {name = "JSONObject", kind = .JSON_Object}
		s.args[0] = {name = "input", type = gql.ty_nn("ContinueSessionInput")}
	}
	s.queries[0] = {name = CONTROL_QUERY_FIELD, result = gql.ty("String"), resolve = session_probe_resolve}
	s.mutations[0] = {name = session_mutation_field(verb), args = s.args[:args], result = gql.ty_nn(result), resolve = session_probe_resolve}
	s.schema = {types = s.types[:types], queries = s.queries[:], mutations = s.mutations[:]}
}

// Initialise a zeroed host in place. opts.req is the launch request from
// runhost.control_request. run is the guarded owner call and observe the read.
session_mutation_init :: proc(
	host: ^Session_Mutation_Host, opts: Control_Serve_Options, observe: Session_Observe_Proc, observe_ctx: rawptr,
	owner: Control_Run_Proc, owner_ctx: rawptr,
) -> bool {
	if host == nil || observe == nil || !opts.session { return false }
	server := &host.serve.server
	if !control_server_init(server, opts.req, opts.revision_text, opts.question, owner, owner_ctx) { return false }
	server.field = session_mutation_field(opts.verb)
	host.binding = {verb = opts.verb, workflow_id = opts.workflow_id, session_id = opts.session_text, question = len(opts.question) != 0}
	if sm.scope(host.binding) != server.ctl.op { return false }
	host.observe, host.observe_ctx = observe, observe_ctx
	session_schema_init(&host.schema, opts.verb)
	return true
}

// The engine host pointer is the typed host. Admission rules are the control
// server's own.
@(private = "file")
session_authorize :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	host := cast(^Session_Mutation_Host)ctx
	if host == nil { return .Deny }
	return control_authorize(rawptr(&host.serve.server), principal, kind, field, args)
}

session_mutation_mount_ok :: proc(ctx: rawptr) -> bool {
	host := cast(^Session_Mutation_Host)ctx
	_, err := gql.mount(host.schema.schema, session_authorize, ctx, control_limits())
	return err == .None
}

@(private = "file")
session_input_shape :: proc(input: gql.Value) -> sm.Input_Shape {
	if input.kind != .Object { return .Other }
	if len(input.fields) == 0 { return .Empty }
	member := input.fields[0]
	if len(input.fields) != 1 || member.name != SESSION_ANSWER_MEMBER || member.value.kind != .Bool { return .Other }
	return .Answer_True if member.value.b else .Answer_False
}

// Measure what the request asserted. An equal ID is replaced by the launch
// operand, so no request string outlives the engine arena.
@(private = "file")
session_request :: proc(binding: sm.Binding, args: gql.Value) -> (request: sm.Request, ok: bool) {
	input := typed_present(args, "input") or_return
	workflow := typed_present(input, "workflowId") or_return
	session := typed_present(input, "sessionId") or_return
	request.verb = binding.verb
	if workflow.s == binding.workflow_id { request.workflow_id = binding.workflow_id }
	if session.s == binding.session_id { request.session_id = binding.session_id }
	_, request.has_reason = typed_present(input, "reason")
	_, request.has_manager = typed_present(input, "managerSessionId")
	if options, has := typed_present(args, "options"); has {
		if ids, listed := typed_present(options, "acknowledgeInterruptedExecutions"); listed { request.acknowledged = len(ids.items) }
	}
	if binding.verb == .Continue {
		value := typed_present(input, "input") or_return
		request.input = session_input_shape(value)
	}
	return request, true
}

// Each leaf of the probe answer is a two byte sentinel. The only Boolean of the
// shape is accepted and the probe answers it with true.
@(private = "file")
Session_Slot :: enum u8 {
	Accepted,
	Result,
	Diagnostic,
	Id,
	Session,
	Parent,
	Root,
	Mode,
	Step,
}

@(private = "file")
SESSION_SENTINELS := [Session_Slot]string {
	.Accepted = "true",
	.Result = "~r",
	.Diagnostic = "~d",
	.Id = "~i",
	.Session = "~s",
	.Parent = "~p",
	.Root = "~o",
	.Mode = "~m",
	.Step = "~n",
}

// The longest encoded value of each slot, quotes included.
@(private = "file")
SESSION_SLOT_BYTES := [Session_Slot]int {
	.Accepted = len("false"),
	.Result = len(`"completed"`),
	.Diagnostic = sm.DIAGNOSTIC_BYTES + 2,
	.Id = 22,
	.Session = len(`"completed"`),
	.Parent = 22,
	.Root = 22,
	.Mode = len(SESSION_ENTRY_MODE) + 2,
	.Step = len("null"),
}

@(private = "file")
session_probe_value :: proc(verb: sm.Verb, arena: mem.Allocator) -> (value: gql.Value, ok: bool) {
	diagnostics, derr := make([]gql.Value, 1, arena)
	if derr != nil { return {}, false }
	diagnostics[0] = gql.v_str(SESSION_SENTINELS[.Diagnostic])
	result := typed_object(arena,
		{name = "accepted", value = gql.v_bool(true)},
		{name = "status", value = gql.v_str(SESSION_SENTINELS[.Result])},
		{name = "diagnostics", value = gql.v_list(diagnostics)},
	) or_return
	if verb == .Continue { return result, true }
	lineage := typed_object(arena,
		{name = "sessionId", value = gql.v_str(SESSION_SENTINELS[.Id])},
		{name = "parentSessionId", value = gql.v_str(SESSION_SENTINELS[.Parent])},
		{name = "rootSessionId", value = gql.v_str(SESSION_SENTINELS[.Root])},
		{name = "entryMode", value = gql.v_str(SESSION_SENTINELS[.Mode])},
		{name = "sourceStepId", value = gql.v_str(SESSION_SENTINELS[.Step])},
	) or_return
	return typed_object(arena,
		{name = "result", value = result},
		{name = "sessionId", value = gql.v_str(SESSION_SENTINELS[.Id])},
		{name = "status", value = gql.v_str(SESSION_SENTINELS[.Session])},
		{name = "lineage", value = lineage},
	)
}

@(private = "file")
session_probe_resolve :: proc(ctx, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	host := cast(^Session_Mutation_Host)ctx
	if host == nil { return {}, .Failed }
	server := &host.serve.server
	if principal == nil || principal != control_principal(server) || kind != .Mutation || field != server.field || host.probe_calls != 0 {
		return {}, .Failed
	}
	request, measured := session_request(host.binding, args)
	value, built := session_probe_value(host.binding.verb, arena)
	if !measured || !built { return {}, .Failed }
	host.request = request
	host.probe_calls += 1
	return value, .None
}

// The next slot at or after from. Strings are skipped whole, so a key never
// matches. kind is meaningful only when found.
@(private = "file")
session_next_slot :: proc(template: []u8, from: int) -> (start, end: int, slot: Session_Slot, found: bool) {
	i := from
	for i < len(template) {
		if template[i] == '"' {
			j := i + 1
			for j < len(template) && template[j] != '"' { j += 2 if template[j] == '\\' else 1 }
			if j >= len(template) { break }
			key := j + 1 < len(template) && template[j + 1] == ':'
			if !key {
				text := string(template[i + 1:j])
				for sentinel, s in SESSION_SENTINELS {
					if s != .Accepted && text == sentinel { return i, j + 1, s, true }
				}
			}
			i = j + 1
			continue
		}
		word := SESSION_SENTINELS[.Accepted]
		if i + len(word) <= len(template) && string(template[i:i + len(word)]) == word { return i, i + len(word), .Accepted, true }
		i += 1
	}
	return len(template), len(template), .Accepted, false
}

// The worst case size of a filled template.
@(private = "file")
session_filled_bytes :: proc(template: []u8) -> int {
	total, at := len(template), 0
	for {
		start, end, slot, found := session_next_slot(template, at)
		if !found { return total }
		total += max(SESSION_SLOT_BYTES[slot] - (end - start), 0)
		at = end
	}
}

@(private = "file")
Session_Writer :: struct {
	out: []u8,
	n:   int,
}

@(private = "file")
put_text :: proc "contextless" (w: ^Session_Writer, text: string) {
	w.n += copy(w.out[w.n:], text)
}

// Every value is a host constant, a decimal or a diagnostic over a decimal ID.
// None holds a quote, a backslash or a control byte.
@(private = "file")
put_quoted :: proc "contextless" (w: ^Session_Writer, text: string) {
	put_text(w, `"`)
	put_text(w, text)
	put_text(w, `"`)
}

@(private = "file")
put_decimal :: proc "contextless" (w: ^Session_Writer, v: u64) {
	digits: [20]u8
	i, x := len(digits), v
	for {
		i -= 1
		digits[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	put_quoted(w, string(digits[i:]))
}

// Write the reply into storage of at least session_filled_bytes(template).
@(private = "file")
session_fill :: proc(storage, template: []u8, reply: sm.Reply, session_id: string) -> int {
	w := Session_Writer{out = storage}
	at := 0
	for {
		start, end, slot, found := session_next_slot(template, at)
		put_text(&w, string(template[at:start]))
		if !found { return w.n }
		switch slot {
		case .Accepted: put_text(&w, "true" if reply.accepted else "false")
		case .Result: put_quoted(&w, sm.status_name(reply.result))
		case .Diagnostic:
			// An accepted reply has an empty list.
			if reply.diagnostic != .None {
				text: [sm.DIAGNOSTIC_BYTES]u8
				put_quoted(&w, sm.diagnostic_text(reply.diagnostic, session_id, text[:]))
			}
		case .Id: put_quoted(&w, session_id)
		case .Session: put_quoted(&w, sm.status_name(reply.session))
		case .Parent:
			if reply.parent == 0 { put_text(&w, "null") } else { put_decimal(&w, reply.parent) }
		case .Root: put_decimal(&w, reply.root)
		case .Mode: put_quoted(&w, SESSION_ENTRY_MODE)
		case .Step: put_text(&w, "null")
		}
		at = end
	}
}

@(private = "file")
session_fill_error :: proc(storage: []u8, field: string, code: sm.Code) -> int {
	w := Session_Writer{out = storage}
	put_text(&w, `{"data":null,"errors":[{"message":"` + SESSION_ERROR_MESSAGE + `","path":[`)
	put_quoted(&w, field)
	put_text(&w, `],"extensions":{"code":`)
	put_quoted(&w, sm.code_name(code))
	put_text(&w, "}}]}")
	return w.n
}

// The owner admission: the pinned identity still matches, then the control
// server's live generation, scope and revision decision.
@(private = "file")
session_admit_proc :: proc(ctx: rawptr) -> bool {
	host := cast(^Session_Mutation_Host)ctx
	if host == nil { return false }
	server := &host.serve.server
	if host.pinned && !runhost.identity_matches(server.req.root, server.req.run_id, &host.identity) { return false }
	return control_admit_proc(rawptr(server))
}

@(private = "file")
session_owner_observe :: proc(ctx: rawptr) -> sm.Observation {
	host := cast(^Session_Mutation_Host)ctx
	return host.observe(host.observe_ctx)
}

@(private = "file")
session_owner_dispatch :: proc(ctx: rawptr, action: sm.Owner_Action, answer: bool) -> sm.Write_Result {
	host := cast(^Session_Mutation_Host)ctx
	server := &host.serve.server
	// The launch request was built for exactly this action.
	want: runhost.Operation
	switch action {
	case .Cancel: want = .Cancel
	case .Resume: want = .Resume
	case .Continue: want = .Continue
	}
	if server.op != want { return {} }
	server.dispatches += 1
	guard := runhost.Control_Guard{op = server.op, revision = server.ctl.revision, admit = session_admit_proc, admit_ctx = ctx}
	req := server.req
	if action == .Continue { req.answer = answer }
	result := server.run(server.run_ctx, req, &guard)
	return {confirmed = result.outcome == .Confirmed, revision = result.revision, terminal = result.terminal}
}

@(private = "file")
session_owner_live :: proc(ctx: rawptr) -> bool {
	host := cast(^Session_Mutation_Host)ctx
	return !control_expired(&host.serve.server)
}

@(private = "file")
session_outcome :: proc(cause: rst.Cause) -> sm.Head_Outcome {
	switch cause {
	case .None: return .Pending
	case .Succeeded: return .Succeeded
	case .Failed, .Step_Limit, .Timeout, .Stalled, .Exhausted: return .Workflow_Failed
	case .Cancelled: return .Cancelled
	case .Ambiguous, .Internal, .Out_Of_Memory: return .Unknown
	}
	return .Unknown
}

// Production confirmed read of the bound run. Read only.
session_observe_native :: proc(ctx: rawptr) -> sm.Observation {
	host := cast(^Session_Mutation_Host)ctx
	if host == nil { return {status = .Failed} }
	root, id := host.serve.server.req.root, host.serve.server.req.run_id
	receipt, reason := runhost.session_read(root, id)
	if reason == .Missing { return {status = .Absent} }
	if reason != .None { return {status = .Failed} }
	identity: runhost.Identity_Record
	if !runhost.identity_bound(root, id, host.binding.workflow_id, &identity) { return {status = .Absent} }
	if host.pinned && identity != host.identity { return {status = .Failed} }
	host.identity, host.pinned = identity, true
	ancestor, rooted := runhost.recovery_root(root, id)
	if !rooted { return {status = .Failed} }
	parent: u64
	if ancestor != id {
		projection, err := new(runhost.Lineage_Projection)
		if err != nil { return {status = .Failed} }
		defer free(projection)
		if runhost.lineage_project(root, id, projection) != .None || projection.l.child != id { return {status = .Failed} }
		parent = projection.l.parent
	}
	again, again_reason := runhost.session_read(root, id)
	if again_reason != .None || again.revision != receipt.revision || again.chain != receipt.chain ||
	   !runhost.identity_matches(root, id, &host.identity) {
		return {status = .Failed}
	}
	return {status = .Confirmed, revision = receipt.revision, outcome = session_outcome(receipt.terminal.cause), parent = parent, root = ancestor}
}

// Production transport callback. ctx is the typed host and principal the control
// server's own. Both replies are reserved before any store read.
session_mutation_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	host := cast(^Session_Mutation_Host)ctx
	if host == nil || principal == nil || principal != control_principal(&host.serve.server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	server := &host.serve.server
	lim := limits
	lim.root_fields = 1
	mounted, err := gql.mount(host.schema.schema, session_authorize, ctx, lim)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	host.probe_calls = 0
	// The engine can absorb a failed allocation, so remember every one of them.
	latch: Typed_Latch
	probing := typed_latch(&latch, allocator)
	probe, exec_err := gql.execute_single_json(&mounted, principal, body, lim, probing)
	if exec_err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	// A fixed engine refusal. Nothing was read.
	if probe.outcome != .Data { return probe, .None }
	defer gql.destroy_response(&probe, allocator)
	if host.probe_calls != 1 { return gql.error_response(.Validation, allocator = allocator), .None }
	size := session_filled_bytes(probe.body)
	if size > lim.response_bytes || SESSION_ERROR_BYTES > lim.response_bytes {
		return gql.error_response(.Forbidden, allocator = allocator), .None
	}
	success, success_err := make([]u8, size, allocator)
	if success_err != nil { return gql.error_response(.Internal, allocator = allocator), .None }
	failure, failure_err := make([]u8, SESSION_ERROR_BYTES, allocator)
	if failure_err != nil {
		delete(success, allocator)
		return gql.error_response(.Internal, allocator = allocator), .None
	}
	if latch.failed || !rs.rs_dispatch(&server.session) {
		delete(success, allocator)
		delete(failure, allocator)
		return gql.error_response(.Internal, allocator = allocator), .None
	}
	owner := sm.Owner{ctx = ctx, observe = session_owner_observe, dispatch = session_owner_dispatch, live = session_owner_live}
	reply := sm.execute(&server.ctl, server.ctl.generation, host.binding, host.request, owner)
	_ = rs.rs_settle(&server.session, reply.code == .None)
	if reply.code != .None {
		delete(success, allocator)
		n := session_fill_error(failure, server.field, reply.code)
		return gql.Response{body = failure[:n], outcome = .Failed, code = .Resolver}, .None
	}
	delete(failure, allocator)
	n := session_fill(success, probe.body, reply, host.binding.session_id)
	return gql.Response{body = success[:n], outcome = .Data}, .None
}

// One attempt on the control one-shot host.
session_mutation_serve_run :: proc(opts: Control_Serve_Options, start: time.Tick) -> int {
	host, herr := new(Session_Mutation_Host)
	if herr != nil { return catalog_serve_fail("operands", 1) }
	defer {
		mem.zero_explicit(host, size_of(Session_Mutation_Host))
		free(host)
	}
	server := &host.serve.server
	if !session_mutation_init(host, opts, session_observe_native, rawptr(host), control_run_native, rawptr(server)) {
		return catalog_serve_fail("operands", 1)
	}
	server.start = start
	defer {
		host.schema = {}
		control_serve_close(&host.serve)
	}
	host.serve.session = &server.session
	host.serve.principal = control_principal(server)
	return oneshot_run(
		&host.serve.shot, &server.session, session_mutation_mount_ok, rawptr(host),
		session_mutation_execute_proc, rawptr(host), control_serve_identify, rawptr(&host.serve),
		control_limits(), start,
	)
}
