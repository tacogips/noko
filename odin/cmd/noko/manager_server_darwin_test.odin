#+test
#+build darwin
package main

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import mj "../../managerjournal"
import mp "../../managerpolicy"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

// Synthetic owner at the typed boundary. It opens nothing.
Manager_Fake :: struct {
	calls: int,
	code:  mp.Code,
}

manager_fake_perform :: proc(ctx: rawptr, root: string, call: ^Manager_Call) {
	f := cast(^Manager_Fake)ctx
	f.calls += 1
	call.reply.code = f.code
	call.reply.found = true
	call.reply.message.id, _ = strings.clone("comm-7-1", call.allocator)
	call.reply.message.body, _ = strings.clone("hello", call.allocator)
	call.reply.message.order = 1
	call.reply.message.revision = 3
	call.reply.message.status = .Failed if f.code == .Continuation_Failed else .Delivered
}

Manager_Failing :: struct {
	inner:          mem.Allocator,
	count, fail_at: int,
}

manager_failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Manager_Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		at := f.count
		f.count += 1
		if at == f.fail_at { return nil, .Out_Of_Memory }
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

MANAGER_ZEROS :: "0000000000000000000000000000000000000000000000000000000000000000"
MANAGER_VARIABLES :: `{"i":{"workflowId":"` + MANAGER_ZEROS + `","workflowExecutionId":"7","managerSessionId":"m","ifRevision":"3","idempotencyKey":"k","message":"hello"}}`
MANAGER_SEND :: `{"query":"mutation($i: SendManagerMessageInput!) { s: sendManagerMessage(input: $i) { managerMessageId status } }","variables":` + MANAGER_VARIABLES + `}`

@(private = "file")
manager_ready :: proc(t: ^testing.T, server: ^Manager_Server, fake: ^Manager_Fake) {
	testing.expect(t, manager_server_init(server, .Send, "/CANARY-ROOT-SENTINEL", 7, 3, manager_fake_perform, fake))
	testing.expect(t, manager_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	testing.expect(t, rs.rs_identify(&server.session, true))
}

@(private = "file")
manager_post :: proc(server: ^Manager_Server, body: string) -> string {
	response, err := manager_server_execute_proc(rawptr(server), manager_principal(server), transmute([]byte)body, manager_limits(), context.allocator)
	if err != .None { return "" }
	defer gql.destroy_response(&response, context.allocator)
	text, _ := strings.clone(string(response.body), context.temp_allocator)
	return text
}

@(test)
manager_send_projects_the_committed_receipt_once :: proc(t: ^testing.T) {
	fake := Manager_Fake{}
	server: Manager_Server
	manager_ready(t, &server, &fake)
	text := manager_post(&server, MANAGER_SEND)
	testing.expect_value(t, text, `{"data":{"s":{"managerMessageId":"comm-7-1","status":"delivered"}}}`)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.owner_calls, 1)
}

@(test)
manager_refused_documents_never_reach_the_owner :: proc(t: ^testing.T) {
	root :: `sendManagerMessage(input: $i) { status }`
	documents := [?]string{
		`mutation($i: SendManagerMessageInput!) { ` + root + ` ` + root + ` }`,
		`mutation($i: SendManagerMessageInput!) { ...A ...B } fragment A on Mutation { ...C } fragment B on Mutation { ...C } fragment C on Mutation { ` + root + ` }`,
		`mutation($i: SendManagerMessageInput!) { ` + root + ` x: sendManagerMessage(input: $i) @skip(if: true) { status } }`,
		`mutation($i: SendManagerMessageInput!) { sendManagerMessage(input: $i) @skip(if: true) { status } }`,
		`mutation($i: SendManagerMessageInput!) { sendManagerMessage(input: $i) { absent } }`,
		`mutation($i: SendManagerMessageInput!) { replayCommunication(input: $i) { status } }`,
	}
	// The first three documents reach the granted root twice.
	for document, index in documents {
		fake := Manager_Fake{}
		server: Manager_Server
		manager_ready(t, &server, &fake)
		body := strings.concatenate({`{"query":"`, document, `","variables":`, MANAGER_VARIABLES, `}`}, context.temp_allocator)
		text := manager_post(&server, body)
		testing.expect(t, strings.contains(text, `"errors"`) && !strings.contains(text, "comm-7-1"), text)
		if index < 3 { testing.expect(t, strings.contains(text, `"code":"RESOURCE_LIMIT","limit":"root_fields"`), text) }
		testing.expect_value(t, fake.calls, 0)
	}
}

@(test)
manager_owner_refusal_is_a_fixed_error :: proc(t: ^testing.T) {
	fake := Manager_Fake{code = .Continuation_Failed}
	server: Manager_Server
	manager_ready(t, &server, &fake)
	text := manager_post(&server, MANAGER_SEND)
	testing.expect(t, strings.contains(text, `"code":"CONTINUATION_FAILED","communicationId":"comm-7-1"`), text)
	testing.expect(t, !strings.contains(text, `"data"`), text)
	testing.expect_value(t, fake.calls, 1)
}

@(test)
manager_projection_allocation_failure_commits_once :: proc(t: ^testing.T) {
	succeeded := false
	for fail_at in 0 ..< 4096 {
		fake := Manager_Fake{}
		server: Manager_Server
		manager_ready(t, &server, &fake)
		failing := Manager_Failing{inner = context.allocator, fail_at = fail_at}
		server.project_allocator = mem.Allocator{procedure = manager_failing_proc, data = &failing}
		text := manager_post(&server, MANAGER_SEND)
		testing.expect_value(t, fake.calls, 1)
		if strings.contains(text, "comm-7-1") {
			testing.expect_value(t, text, `{"data":{"s":{"managerMessageId":"comm-7-1","status":"delivered"}}}`)
		} else {
			testing.expect(t, strings.contains(text, "SESSION_CONTROL_UNAVAILABLE"), text)
		}
		if failing.count <= fail_at {
			succeeded = true
			break
		}
	}
	testing.expect(t, succeeded, "the allocation sweep never completed")
}

@(test)
manager_read_without_a_session_id_is_null_and_opens_nothing :: proc(t: ^testing.T) {
	documents := [?]string{
		`{"query":"{ managerSession { revision } }"}`,
		`{"query":"{ managerSession(managerSessionId: null, afterOrder: null, limit: null) { revision } }"}`,
		`{"query":"query($m: String, $a: String, $n: Int) { managerSession(managerSessionId: $m, afterOrder: $a, limit: $n) { revision } }","variables":{"m":null}}`,
	}
	for body in documents {
		fake := Manager_Fake{}
		server: Manager_Server
		testing.expect(t, manager_server_init(&server, .Read, "/CANARY-ROOT-SENTINEL", 7, 0, manager_fake_perform, &fake))
		testing.expect(t, manager_server_mount_ok(&server))
		testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
		testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
		testing.expect_value(t, manager_post(&server, body), `{"data":{"managerSession":null}}`)
		testing.expect_value(t, fake.calls, 0)
	}
}

@(test)
manager_send_accepts_null_optionals_and_returns_legacy_fields :: proc(t: ^testing.T) {
	body := `{"query":"mutation($i: SendManagerMessageInput!) { sendManagerMessage(input: $i) { workflowId workflowExecutionId managerSessionId parsedIntent { kind targetId reason } createdCommunicationIds queuedNodeIds rejectionReason } }","variables":{"i":{"workflowId":"` +
		MANAGER_ZEROS + `","workflowExecutionId":"7","managerSessionId":"m","ifRevision":"3","idempotencyKey":"k","message":"hello","managerNodeExecId":null,"attachmentRevision":null}}}`
	fake := Manager_Fake{}
	server: Manager_Server
	manager_ready(t, &server, &fake)
	testing.expect_value(t, manager_post(&server, body),
		`{"data":{"sendManagerMessage":{"workflowId":"` + MANAGER_ZEROS + `","workflowExecutionId":"7","managerSessionId":"m","parsedIntent":[],"createdCommunicationIds":["comm-7-1"],"queuedNodeIds":[],"rejectionReason":null}}}`)
	testing.expect_value(t, fake.calls, 1)
}

@(test)
manager_admission_refuses_terminal_replays_on_graphql_only :: proc(t: ^testing.T) {
	request := mp.Request{op = .Send, run_id = 7, workflow = MANAGER_ZEROS, manager = "m", revision = 3, key = "k", body = "hello"}
	for hit in ([]mp.Hit{.Same, .Changed}) {
		facts := mp.Facts{claim = .Same, hit = hit, head_revision = 3, terminal = true, workflow_ok = true, node_ok = true, attachment_ok = true}
		testing.expect_value(t, mp.admit(.Command, request, facts), mp.decide(request, facts))
		testing.expect_value(t, mp.admit(.GraphQL, request, facts), mp.Decision{code = .Session_Terminal})
		facts.claim = .Other
		testing.expect_value(t, mp.admit(.GraphQL, request, facts).code, mp.Code.Manager_Session_Mismatch)
		facts.claim, facts.terminal = .Same, false
		testing.expect_value(t, mp.admit(.GraphQL, request, facts), mp.decide(request, facts))
	}
}

@(test)
manager_parsers_accept_only_exact_forms :: proc(t: ^testing.T) {
	call, root, ok := manager_parse({"retry-communication", "--store", "/s", "--run-id", "7", "--manager-session-id", "m", "--workflow", MANAGER_ZEROS, "--if-revision", "3", "--idempotency-key", "k", "--communication-id", "comm-7-1"})
	testing.expect(t, ok && root == "/s" && call.allow == .Retry && mp.shape(call.req) == .None)
	_, _, ok = manager_parse({"manager-session", "--store", "/s", "--run-id", "7", "--manager-session-id", "m", "--message", "x"})
	testing.expect(t, !ok)
	_, _, ok = manager_parse({"send-manager-message", "--store", "/s", "--run-id", "7", "--manager-session-id", "m", "--message-file", "x"})
	testing.expect(t, !ok)
	opts, _, served := manager_serve_parse({"--manager", "7", "--store", "/s", "--once", "--allow", "read"})
	testing.expect(t, served && opts.allow == .Read)
	_, _, served = manager_serve_parse({"--manager", "7", "--store", "/s", "--once", "--allow", "send"})
	testing.expect(t, !served)
}

// A real private ledger under synthetic run evidence. Only the run store borrow
// is replaced. The execute procedure and the journal are production code.
Manager_World :: struct {
	root_fd:       i32,
	device, inode: u64,
	terminal:      bool,
	binding:       [7]u8,
	digests:       [4][32]u8,
}

manager_world_evidence :: proc(world: ^Manager_World, root: string) -> mj.Evidence {
	return {
		root = root, root_fd = world.root_fd, root_device = world.device, root_inode = world.inode,
		run_id = 7, revision = 3, definition = MANAGER_ZEROS, binding = world.binding[:],
		terminal = world.terminal, digests = world.digests[:],
	}
}

manager_world_perform :: proc(ctx: rawptr, root: string, call: ^Manager_Call) {
	evidence := manager_world_evidence(cast(^Manager_World)ctx, root)
	call.reply = mj.execute(&evidence, call.req, call.faults, call.allocator, call.channel)
}

// One in-process GraphQL request through a fresh one-shot server.
@(private = "file")
manager_world_ask :: proc(
	t: ^testing.T, world: ^Manager_World, root: string, allow: Manager_Allow, document, fields: string, refuse := false,
) -> string {
	server: Manager_Server
	testing.expect(t, manager_server_init(&server, allow, root, 7, 3, manager_world_perform, world))
	testing.expect(t, manager_server_mount_ok(&server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
	server.faults.refuse = refuse
	body := strings.concatenate({
		`{"query":"`, document, `","variables":{"i":{"workflowId":"`, MANAGER_ZEROS,
		`","workflowExecutionId":"7","managerSessionId":"m","ifRevision":"3",`, fields, `}}}`,
	}, context.temp_allocator)
	return manager_post(&server, body)
}

@(test)
manager_in_process_terminal_repeats_keep_the_real_ledger :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	parent := posix.realpath(".raven", raw_data(buf[:]))
	if parent == nil { testing.fail_now(t, "cannot resolve the Raven fixture directory") }
	n := len(string(parent))
	suffix := "/manager-world-XXXXXX"
	if n + len(suffix) >= len(buf) { testing.fail_now(t, "fixture path too long") }
	copy(buf[n:], suffix)
	buf[n + len(suffix)] = 0
	if posix.mkdtemp(raw_data(buf[:])) == nil { testing.fail_now(t, "cannot create the fixture store") }
	root := string(buf[:n + len(suffix)])
	ledger_dir := strings.concatenate({root, "/noko-manager"}, context.temp_allocator)
	ledger := strings.concatenate({ledger_dir, "/ledger.db"}, context.temp_allocator)
	// Only what this fixture and its journal created.
	defer {
		_ = posix.unlink(strings.clone_to_cstring(ledger, context.temp_allocator))
		_ = posix.rmdir(strings.clone_to_cstring(ledger_dir, context.temp_allocator))
		_ = posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator))
	}
	fd := posix.open(strings.clone_to_cstring(root, context.temp_allocator), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 { testing.fail_now(t, "cannot open the fixture store") }
	defer posix.close(fd)
	meta: posix.stat_t
	if posix.fstat(fd, &meta) != .OK { testing.fail_now(t, "cannot inspect the fixture store") }
	world := Manager_World{root_fd = i32(fd), device = u64(u32(meta.st_dev)), inode = u64(meta.st_ino)}
	copy(world.binding[:], "binding")
	world.digests[3] = 3

	send :: `mutation($i: SendManagerMessageInput!) { r: sendManagerMessage(input: $i) { managerMessageId status } }`
	replay :: `mutation($i: ReplayCommunicationInput!) { r: replayCommunication(input: $i) { replayedCommunicationId status } }`
	retry :: `mutation($i: RetryCommunicationDeliveryInput!) { r: retryCommunicationDelivery(input: $i) { activeDeliveryAttemptId status } }`
	hello :: `"idempotencyKey":"s1","message":"hello"`
	again :: `"idempotencyKey":"r1","communicationId":"comm-7-1"`
	redo :: `"idempotencyKey":"t1","communicationId":"comm-7-3"`

	testing.expect_value(t, manager_world_ask(t, &world, root, .Send, send, hello),
		`{"data":{"r":{"managerMessageId":"comm-7-1","status":"delivered"}}}`)
	testing.expect_value(t, manager_world_ask(t, &world, root, .Replay, replay, again),
		`{"data":{"r":{"replayedCommunicationId":"comm-7-2","status":"delivered"}}}`)
	failed := manager_world_ask(t, &world, root, .Send, send, `"idempotencyKey":"s2","message":"two"`, refuse = true)
	testing.expect(t, strings.contains(failed, `"code":"CONTINUATION_FAILED","communicationId":"comm-7-3"`), failed)
	testing.expect_value(t, manager_world_ask(t, &world, root, .Retry, retry, redo),
		`{"data":{"r":{"activeDeliveryAttemptId":"comm-7-4","status":"delivered"}}}`)

	world.terminal = true
	before, before_err := os.read_entire_file(ledger, context.temp_allocator)
	testing.expect(t, before_err == nil && len(before) > 0)
	repeats := [?]struct {
		allow:            Manager_Allow,
		document, fields: string,
	}{
		{.Send, send, hello},
		{.Send, send, `"idempotencyKey":"s1","message":"changed"`},
		{.Replay, replay, again},
		{.Retry, retry, redo},
	}
	for repeat in repeats {
		text := manager_world_ask(t, &world, root, repeat.allow, repeat.document, repeat.fields)
		testing.expect(t, strings.contains(text, `"code":"SESSION_TERMINAL"`) && !strings.contains(text, "comm-7-"), text)
	}
	after, after_err := os.read_entire_file(ledger, context.temp_allocator)
	testing.expect(t, after_err == nil && string(after) == string(before), "a terminal repeat changed the ledger")

	// The command channel keeps the historical send receipt over the same rows.
	evidence := manager_world_evidence(&world, root)
	request := mp.Request{op = .Send, run_id = 7, workflow = MANAGER_ZEROS, manager = "m", revision = 3, key = "s1", body = "hello"}
	receipt := mj.execute(&evidence, request, {}, context.allocator, .Command)
	defer mj.destroy(&receipt, context.allocator)
	testing.expect(t, receipt.code == .None && receipt.duplicate && receipt.message.id == "comm-7-1")
}
