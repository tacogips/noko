#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import mj "../../managerjournal"
import mp "../../managerpolicy"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

// The historical client documents, verbatim.
@(private = "file")
LEGACY_SEND :: "mutation($input: SendManagerMessageInput!) { sendManagerMessage(input: $input) { accepted managerMessageId parsedIntent { kind } createdCommunicationIds queuedNodeIds rejectionReason workflowId workflowExecutionId managerSessionId } }"
@(private = "file")
LEGACY_REPLAY :: "mutation($input: ReplayCommunicationInput!) { replayCommunication(input: $input) { sourceCommunicationId workflowExecutionId replayedCommunicationId status } }"
@(private = "file")
LEGACY_RETRY :: "mutation($input: RetryCommunicationDeliveryInput!) { retryCommunicationDelivery(input: $input) { communicationId activeDeliveryAttemptId status } }"

// Synthetic owner that records the policy request it was given.
@(private = "file")
Legacy_Fake :: struct {
	calls:   int,
	request: mp.Request,
	wire:    mp.Wire,
}

@(private = "file")
legacy_fake_perform :: proc(ctx: rawptr, root: string, call: ^Manager_Call) {
	f := cast(^Legacy_Fake)ctx
	f.calls += 1
	f.request = call.req
	f.wire = call.req.wire.? or_else mp.Wire{}
	call.reply.message.id, _ = strings.clone("comm-7-1", call.allocator)
}

@(private = "file")
legacy_ready :: proc(t: ^testing.T, server: ^Manager_Legacy, allow: Manager_Allow, fake: ^Legacy_Fake) {
	testing.expect(t, manager_legacy_init(server, allow, "/CANARY-ROOT-SENTINEL", 7, 3, legacy_fake_perform, fake))
	testing.expect(t, manager_legacy_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	testing.expect(t, rs.rs_identify(&server.session, true))
}

@(private = "file")
legacy_post :: proc(server: ^Manager_Legacy, document, input: string) -> string {
	body := strings.concatenate({`{"query":"`, document, `","variables":{"input":`, input, `}}`}, context.temp_allocator)
	response, err := manager_legacy_execute_proc(rawptr(server), manager_legacy_principal(server), transmute([]byte)body, manager_legacy_limits(), context.allocator)
	if err != .None { return "" }
	defer gql.destroy_response(&response, context.allocator)
	text, _ := strings.clone(string(response.body), context.temp_allocator)
	return text
}

@(private = "file")
TARGET :: `"workflowId":"` + MANAGER_ZEROS + `","workflowExecutionId":"7"`

@(test)
manager_legacy_send_projects_the_historical_payload :: proc(t: ^testing.T) {
	fake: Legacy_Fake
	server: Manager_Legacy
	legacy_ready(t, &server, .Send, &fake)
	text := legacy_post(&server, LEGACY_SEND, `{` + TARGET + `,"message":null,"actions":[],"attachments":null}`)
	testing.expect_value(t, text, `{"data":{"sendManagerMessage":{"accepted":true,"managerMessageId":"comm-7-1","parsedIntent":[],"createdCommunicationIds":["comm-7-1"],"queuedNodeIds":[],"rejectionReason":null,"workflowId":"` + MANAGER_ZEROS + `","workflowExecutionId":"7","managerSessionId":""}}}`)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.wire, mp.Wire{actions = true})
	testing.expect_value(t, fake.request.revision, u64(3))
}

@(test)
manager_legacy_requeues_report_queued :: proc(t: ^testing.T) {
	cases := [?]struct {
		allow:          Manager_Allow,
		document, want: string,
	}{
		{.Replay, LEGACY_REPLAY, `{"data":{"replayCommunication":{"sourceCommunicationId":"comm-7-9","workflowExecutionId":"7","replayedCommunicationId":"comm-7-1","status":"queued"}}}`},
		{.Retry, LEGACY_RETRY, `{"data":{"retryCommunicationDelivery":{"communicationId":"comm-7-9","activeDeliveryAttemptId":"comm-7-1","status":"queued"}}}`},
	}
	for c in cases {
		fake: Legacy_Fake
		server: Manager_Legacy
		legacy_ready(t, &server, c.allow, &fake)
		text := legacy_post(&server, c.document, `{` + TARGET + `,"communicationId":"comm-7-9","managerSessionId":"m"}`)
		testing.expect_value(t, text, c.want)
		testing.expect_value(t, fake.calls, 1)
		testing.expect_value(t, fake.wire, mp.Wire{named = true})
	}
}

@(test)
manager_legacy_refuses_unsupported_json_without_an_owner_call :: proc(t: ^testing.T) {
	refused := [?]struct {
		input, code: string,
	}{
		{`{` + TARGET + `,"actions":[1]}`, "INVALID_INPUT"},
		{`{` + TARGET + `,"attachments":{}}`, "INVALID_INPUT"},
		{`{` + TARGET + `,"actions":"x"}`, "INVALID_INPUT"},
		{`{` + TARGET + `,"message":""}`, "INVALID_INPUT"},
		{`{` + TARGET + `,"managerSessionId":""}`, "INVALID_INPUT"},
		{`{"workflowId":"` + MANAGER_ZEROS + `","workflowExecutionId":"8"}`, "SESSION_NOT_FOUND"},
		{`{` + TARGET + `,"ifRevision":"3"}`, "COERCION"},
	}
	for c in refused {
		fake: Legacy_Fake
		server: Manager_Legacy
		legacy_ready(t, &server, .Send, &fake)
		text := legacy_post(&server, LEGACY_SEND, c.input)
		testing.expect(t, strings.contains(text, c.code) && !strings.contains(text, "comm-7-1"), text)
		testing.expect_value(t, fake.calls, 0)
	}
	// A skipped root makes no call and returns no data.
	fake: Legacy_Fake
	server: Manager_Legacy
	legacy_ready(t, &server, .Send, &fake)
	text := legacy_post(&server, "mutation($input: SendManagerMessageInput!) { sendManagerMessage(input: $input) @skip(if: true) { accepted } }", `{` + TARGET + `}`)
	testing.expect(t, strings.contains(text, "INVALID_INPUT"), text)
	testing.expect_value(t, fake.calls, 0)
}

@(test)
manager_legacy_launch_forms_are_exact :: proc(t: ^testing.T) {
	opts, _, ok := manager_serve_parse({"--manager", "lookup", "--store", "/s", "--once", "--allow", "read", "--legacy"})
	testing.expect(t, ok && opts.legacy && opts.run_id == 0)
	opts, _, ok = manager_serve_parse({"--manager", "7", "--store", "/s", "--once", "--allow", "send", "--if-revision", "3", "--legacy"})
	testing.expect(t, ok && opts.legacy && opts.run_id == 7 && opts.revision == 3)
	refused := [?][]string{
		{"--manager", "lookup", "--store", "/s", "--once", "--allow", "read"},
		{"--manager", "lookup", "--store", "/s", "--once", "--allow", "send", "--if-revision", "3", "--legacy"},
		{"--manager", "7", "--store", "/s", "--once", "--allow", "send", "--legacy"},
		{"--manager", "7", "--store", "/s", "--legacy", "--once", "--allow", "read"},
		{"--manager", "7", "--store", "/s", "--once", "--allow", "read", "--legacy", "--legacy"},
	}
	for tail in refused {
		_, _, accepted := manager_serve_parse(tail)
		testing.expect(t, !accepted)
	}
	server: Manager_Legacy
	fake: Legacy_Fake
	testing.expect(t, !manager_legacy_init(&server, .Send, "/s", 0, 3, legacy_fake_perform, &fake))
}

@(test)
manager_legacy_typed_projection_refuses_a_null_body :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	call := Manager_Call{allow = .Read, manager = "m", run_id = 7, reply = {found = true, count = 1}}
	call.reply.messages[0] = mj.Message{id = "comm-7-1", order = 1, revision = 3}
	_, ok := manager_value(&call, mem.dynamic_arena_allocator(&arena))
	testing.expect(t, !ok)
	call.reply.messages[0].body = "text"
	_, ok = manager_value(&call, mem.dynamic_arena_allocator(&arena))
	testing.expect(t, ok)
}
