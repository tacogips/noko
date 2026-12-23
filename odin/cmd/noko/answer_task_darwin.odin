#+build darwin
package main

// `noko task serve --profile answer`: one authenticated loopback answerTask
// mutation for one launch granted task question
// (docs/migration/noko-graphql-answer-task.md). The request is compiled and
// every possible response is reserved before the first store operation. The
// one delivery reads the sealed packet, continues the run through runhost's
// guarded entry and confirms the recorded answer from the reopened journal.
// Nothing here writes a journal or a task row and nothing retries.

import "base:runtime"
import "core:mem"
import "core:time"
import ag "../../answergraphql"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import rs "../../runtimesession"
import th "../../taskhandover"
import gql "../../../vendor/odin-graphql/graphql"

ANSWER_PROFILE :: "answer"
ANSWER_QUERY_FIELD :: "answerUnavailable"
// Everything after --once is the complete launch grant of workflow continue.
ANSWER_GRANT_AT :: 17

// Every string and the request borrow argv for the whole run.
Answer_Options :: struct {
	root, topic, task, actor, question: string,
	generation, run_id, revision:       u64,
	req:                                runhost.Request,
}

Answer_Lookup_Proc :: #type proc(ctx: rawptr, root, topic, task: string) -> (runhost.Task_Sealed, bool, runhost.Task_Code)
Answer_Events_Proc :: #type proc(ctx: rawptr, root: string, run_id, after, limit: u64) -> (runhost.Event_Page, bool)

// The three store operations, injected so tests can count and fail them.
Answer_Ports :: struct {
	ctx:     rawptr,
	lookup:  Answer_Lookup_Proc,
	deliver: Control_Run_Proc,
	events:  Answer_Events_Proc,
}

// Keep this storage at a stable address until the mounted server is unused.
Answer_Server :: struct {
	session:        rs.Runtime_Session,
	storage:        ag.Storage,
	types:          [4]gql.Type_Def,
	queries:        [1]gql.Root,
	mutations:      [1]gql.Root,
	schema:         gql.Schema,
	principal:      u8, // its address is the one principal of this host
	options:        Answer_Options,
	ports:          Answer_Ports,
	start:          time.Tick,

	// The one request. The render passes only reserve responses.
	rendering:      bool,
	render:         th.Answer_Code,
	decoded:        int,
	request_code:   th.Answer_Code,
	answer:         bool,
	pin:            th.Answer_Pin,
	recheck_failed: bool,

	// Store operations, counted separately.
	calls, rechecks, continuations, admissions: int,
}

answer_task_selected :: proc(tail: []string) -> bool {
	return len(tail) >= 2 && tail[0] == "--profile" && tail[1] == ANSWER_PROFILE
}

// The one ordered form. Nothing is opened or read.
answer_task_parse :: proc(root, topic: string, tail: []string) -> (options: Answer_Options, ok: bool) {
	if len(tail) <= ANSWER_GRANT_AT || !answer_task_selected(tail) { return }
	if tail[2] != "--task" || tail[4] != "--generation" || tail[6] != "--principal" || tail[8] != "--run-id" ||
	   tail[10] != "--question-id" || tail[12] != "--if-revision" || tail[14] != "--allow" || tail[15] != ANSWER_PROFILE ||
	   tail[16] != "--once" {
		return
	}
	generation, generation_ok := task_parse_u64(tail[5])
	run_id, run_ok := task_parse_u64(tail[9])
	revision, revision_ok := task_parse_u64(tail[13])
	if !generation_ok || !run_ok || !revision_ok || generation == 0 || run_id == 0 || revision == 0 { return }
	if !th.task_id_ok(tail[3]) || !th.answer_actor_ok(tail[7]) || !th.question_id_ok(tail[11]) { return }
	req, req_ok := runhost.control_request(.Continue, tail[9], root, tail[13], tail[11], tail[ANSWER_GRANT_AT:])
	if !req_ok { return }
	return {
		root = root, topic = topic, task = tail[3], actor = tail[7], question = tail[11],
		generation = generation, run_id = run_id, revision = revision, req = req,
	}, true
}

answer_principal :: proc(server: ^Answer_Server) -> rawptr {
	return rawptr(&server.principal)
}

answer_server_init :: proc(server: ^Answer_Server, options: Answer_Options) {
	server^ = {}
	server.options = options
	server.start = time.tick_now() // the host overwrites it with the process start
	server.ports = {ctx = rawptr(server), lookup = answer_lookup_native, deliver = answer_run_native, events = answer_events_native}
	rs.rs_init(&server.session)
	shared := ag.shared_types(&server.storage)
	inputs := ag.input_types(&server.storage)
	server.types = {shared[0], shared[1], inputs[0], inputs[1]}
	server.queries[0] = {name = ANSWER_QUERY_FIELD, result = gql.ty("String"), resolve = answer_resolve}
	server.mutations[0] = ag.root(&server.storage, answer_resolve)
	server.schema = {types = server.types[:], queries = server.queries[:], mutations = server.mutations[:]}
}

answer_server_mount_ok :: proc(server: ^Answer_Server) -> bool {
	_, err := gql.mount(server.schema, answer_authorize, rawptr(server), work_limits())
	return err == .None
}

@(private = "file")
answer_granted :: proc(server: ^Answer_Server, principal: rawptr, kind: gql.Op_Kind, field: string) -> bool {
	identity := principal != nil && principal == answer_principal(server)
	return th.admit(.Answer, identity, kind == .Mutation, field)
}

@(private = "file")
answer_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Answer_Server)host
	if server == nil { return .Deny }
	if !answer_granted(server, principal, kind, field) {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

@(private = "file")
answer_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Answer_Server)host
	if server == nil || !answer_granted(server, principal, kind, field) || !server.session.base.admitted { return {}, .Failed }
	return ag.resolve(rawptr(server), answer_callback, args, arena)
}

// The probe pass classifies the request without any store operation. A render
// pass projects one possible outcome.
@(private = "file")
answer_callback :: proc(ctx: rawptr, input: ag.Input) -> ag.Payload {
	server := cast(^Answer_Server)ctx
	if server.rendering { return answer_payload(server, server.render) }
	answer, shaped := ag.publish_answer(input.answer)
	server.decoded += 1
	server.answer = answer
	server.request_code = th.answer_request_code({
		identity = true,
		principal_supplied = input.has_principal,
		principal_equal = input.principal == server.options.actor,
		ids_valid = th.task_id_ok(input.task_id) && th.question_id_ok(input.question_id),
		task_equal = input.task_id == server.options.task,
		question_equal = input.question_id == server.options.question,
		answer_shape_ok = shaped,
	})
	return answer_payload(server, .Ok)
}

@(private = "file")
answer_task_code :: proc(code: th.Answer_Code) -> runhost.Task_Code {
	switch code {
	case .Ok:            return .None
	case .Unauthorized:  return .Unauthorized
	case .Invalid_Input: return .Invalid_Input
	case .Not_Found:     return .Not_Found
	case .Conflict:      return .Conflict
	case .Internal:      return .Internal
	}
	return .Internal
}

@(private = "file")
answer_code_of :: proc(code: runhost.Task_Code) -> th.Answer_Code {
	switch code {
	case .None:          return .Ok
	case .Unauthorized:  return .Unauthorized
	case .Invalid_Input: return .Invalid_Input
	case .Not_Found:     return .Not_Found
	case .Conflict:      return .Conflict
	case .Internal:      return .Internal
	}
	return .Internal
}

@(private = "file")
answer_payload :: proc(server: ^Answer_Server, code: th.Answer_Code) -> ag.Payload {
	if code == .Ok { return {task_id = server.options.task} }
	name, message := task_code_name(answer_task_code(code))
	return {code = name, message = message}
}

@(private = "file")
answer_scope :: proc(server: ^Answer_Server) -> th.Answer_Scope {
	o := &server.options
	return {generation = o.generation, run_id = o.run_id, revision = o.revision, question = o.question}
}

// The view borrows the question text of sealed.
@(private = "file")
answer_view :: proc(sealed: ^runhost.Task_Sealed, found: bool) -> th.Answer_View {
	view := th.Answer_View{
		found = found, current = sealed.current, terminal = sealed.terminal, needs_answer = sealed.needs_answer,
		presence = sealed.presence, generation = sealed.generation, run_id = sealed.run_id,
		question = runhost.task_text(&sealed.question_id),
	}
	copy(view.pin.handover[:], runhost.task_text(&sealed.handover))
	copy(view.pin.request[:], runhost.task_text(&sealed.request))
	view.pin.digest, view.pin.instance, view.pin.park_chain = sealed.digest, sealed.instance, sealed.park_chain
	return view
}

// The lifetime of this attempt. A stop signal counts as expiry.
answer_expired :: proc(server: ^Answer_Server) -> bool {
	return catalog_serve_stopped() != 0 || time.tick_diff(server.start, time.tick_now()) >= time.Duration(CATALOG_SERVE_RUN_NS)
}

// Called by the run owner after its own checks and before the answer. The same
// sealed packet must still be admissible. No second writer is taken.
answer_admit_proc :: proc(ctx: rawptr) -> bool {
	server := cast(^Answer_Server)ctx
	if server == nil || answer_expired(server) { return false }
	server.rechecks += 1
	o := &server.options
	sealed, found, failed := server.ports.lookup(server.ports.ctx, o.root, o.topic, o.task)
	if failed != .None {
		server.recheck_failed = failed == .Internal
		return false
	}
	if !th.answer_admit(answer_scope(server), server.pin, answer_view(&sealed, found)) || answer_expired(server) { return false }
	server.admissions += 1
	return true
}

// Read the confirmed journal from the granted Park to its head.
@(private = "file")
answer_reopen :: proc(server: ^Answer_Server, confirmed: u64) -> (evidence: th.Answer_Evidence) {
	o := &server.options
	after := o.revision - 1
	serial: u32
	attempt: u64
	for {
		page, read := server.ports.events(server.ports.ctx, o.root, o.run_id, after, runhost.SESSION_EVENTS_MAX_LIMIT)
		if !read || page.head_revision != confirmed { return {} }
		for row in page.rows[:page.count] {
			if !row.has_key { continue }
			if row.revision == o.revision && row.kind == .Park {
				evidence.park_found, serial, attempt = true, row.serial, row.attempt
			} else if evidence.park_found && row.serial == serial && row.attempt == attempt &&
			          (row.kind == .Answer_True || row.kind == .Answer_False) {
				evidence.answers += 1
				evidence.value_equal = (row.kind == .Answer_True) == server.answer
			}
		}
		if !page.has_more { break }
		if page.next_after <= after { return {} }
		after = page.next_after
	}
	evidence.head_equal = true
	sealed, found, failed := server.ports.lookup(server.ports.ctx, o.root, o.topic, o.task)
	view := answer_view(&sealed, found)
	evidence.packet_settled = failed == .None && found && view.pin == server.pin && !view.needs_answer
	return
}

@(private = "file")
answer_delivery :: proc(outcome: runhost.Control_Outcome) -> th.Answer_Delivery {
	switch outcome {
	case .Confirmed:   return .Confirmed
	case .Refused:     return .Refused
	case .Unavailable: return .Unavailable
	case .Failed:      return .Failed
	}
	return .Failed
}

@(private = "file")
answer_attempt :: proc(server: ^Answer_Server) -> th.Answer_Code {
	o := &server.options
	server.calls += 1
	sealed, found, failed := server.ports.lookup(server.ports.ctx, o.root, o.topic, o.task)
	if failed != .None { return answer_code_of(failed) }
	view := answer_view(&sealed, found)
	if code := th.answer_view_code(answer_scope(server), view); code != .Ok { return code }
	if answer_expired(server) { return .Conflict }
	server.pin = view.pin
	req := o.req
	req.answer = server.answer
	guard := runhost.Control_Guard{op = .Continue, revision = o.revision, admit = answer_admit_proc, admit_ctx = rawptr(server)}
	server.continuations += 1
	result := server.ports.deliver(server.ports.ctx, req, &guard)
	if result.outcome != .Confirmed && server.recheck_failed { return .Internal }
	evidence: th.Answer_Evidence
	if result.outcome == .Confirmed { evidence = answer_reopen(server, result.revision) }
	return th.answer_settle_code(answer_delivery(result.outcome), server.admissions, evidence)
}

// Spend the one dispatch of this session.
@(private = "file")
answer_dispatch :: proc(server: ^Answer_Server) -> th.Answer_Code {
	if !rs.rs_dispatch(&server.session) { return .Internal }
	code := answer_attempt(server)
	_ = rs.rs_settle(&server.session, code == .Ok)
	return code
}

// Production transport callback. ctx must be the Answer_Server and principal
// its own principal. Engine refusals and budget misses return before any store
// operation, and no response is built after the answer was committed.
answer_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Answer_Server)ctx
	if server == nil || principal == nil || principal != answer_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	lim := limits
	lim.root_fields = 1
	mounted, err := gql.mount(server.schema, answer_authorize, rawptr(server), lim)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	server.rendering, server.decoded = false, 0
	probe, probe_err := gql.execute_single_json(&mounted, principal, body, lim, allocator)
	if probe_err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	if probe.outcome != .Data { return probe, .None }
	gql.destroy_response(&probe, allocator)
	if server.decoded != 1 { return gql.error_response(.Forbidden, allocator = allocator), .None }

	reserved: [th.Answer_Code]gql.Response
	defer for &held in reserved {
		if held.body != nil { gql.destroy_response(&held, allocator) }
	}
	server.rendering = true
	for code in th.Answer_Code {
		server.render = code
		rendered, render_err := gql.execute_single_json(&mounted, principal, body, lim, allocator)
		reserved[code] = rendered
		if render_err != .None || rendered.outcome != .Data { return gql.error_response(.Forbidden, allocator = allocator), .None }
	}
	result := server.request_code
	if result == .Ok { result = answer_dispatch(server) }
	out := reserved[result]
	reserved[result] = {}
	return out, .None
}

@(private = "file")
answer_lookup_native :: proc(ctx: rawptr, root, topic, task: string) -> (runhost.Task_Sealed, bool, runhost.Task_Code) {
	return runhost.task_lookup(root, topic, task, "", runtime.heap_allocator())
}

@(private = "file")
answer_events_native :: proc(ctx: rawptr, root: string, run_id, after, limit: u64) -> (runhost.Event_Page, bool) {
	page, reason := runhost.session_events(root, run_id, after, limit)
	return page, reason == .None
}

@(private = "file")
answer_signalled :: proc(ctx: rawptr) -> bool {
	server := cast(^Answer_Server)ctx
	return server == nil || answer_expired(server)
}

@(private = "file")
answer_arm_noop :: proc(ctx: rawptr) -> bool { return true }

@(private = "file")
answer_disarm_noop :: proc(ctx: rawptr) {}

// The CLI's own continuation in this process, with the host's cancellation
// state and no second signal handler.
@(private = "file")
answer_run_native :: proc(ctx: rawptr, req: runhost.Request, guard: ^runhost.Control_Guard) -> runhost.Control_Result {
	platform := runhost.native_control_platform(answer_signalled, ctx, answer_arm_noop, answer_disarm_noop)
	return runhost.control_execute(req, guard, platform, context.allocator)
}

@(private = "file")
answer_mount_proc :: proc(ctx: rawptr) -> bool {
	return answer_server_mount_ok(cast(^Answer_Server)ctx)
}

answer_task_serve_main :: proc(root, topic: string, tail: []string) -> int {
	options, ok := answer_task_parse(root, topic, tail)
	if !ok {
		_ = pdfcli.write_all(.Err, TASK_HELP)
		return 2
	}
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	code := answer_task_run(options, start)
	// Every resource is released by now. Restore the signals and report the stop.
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 { return 128 + int(sig) }
	return code
}

@(private = "file")
answer_task_run :: proc(options: Answer_Options, start: time.Tick) -> int {
	server, server_err := new(Answer_Server)
	if server_err != nil { return catalog_serve_fail("operands", 1) }
	defer {
		mem.zero_explicit(server, size_of(Answer_Server))
		free(server)
	}
	answer_server_init(server, options)
	server.start = start
	shot: Oneshot
	defer mem.zero_explicit(&shot, size_of(shot))
	defer oneshot_close(&shot, &server.session)
	shot.session = &server.session
	shot.principal = answer_principal(server)
	return oneshot_run(
		&shot, &server.session, answer_mount_proc, rawptr(server),
		answer_execute_proc, rawptr(server), oneshot_identify, rawptr(&shot),
		work_limits(), start,
	)
}
