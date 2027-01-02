#+test
#+build darwin
package main

import "core:strings"
import "core:testing"
import rs "../../runtimesession"
import sd "../../sessiondirectory"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
Fake_Directory :: struct {
	calls:   int,
	ok:      bool,
	request: sd.Request,
	// The request strings are borrowed for the call only.
	workflow: [sd.MAX_WORKFLOW]u8,
	workflow_len: int,
}

@(private = "file")
fake_directory :: proc(ctx: rawptr, root: string, request: sd.Request) -> (page: sd.Page, ok: bool) {
	fake := cast(^Fake_Directory)ctx
	fake.calls += 1
	fake.request = request
	if name, has := request.workflow.?; has { fake.workflow_len = copy(fake.workflow[:], name) }
	if !fake.ok { return {}, false }
	row := sd.Row{run_id = 18446744073709551615, status = .Cancelled}
	_ = sd.row_set_workflow(&row, "flow")
	rows := []sd.Row{row}
	selected, reason := sd.select(rows, {op = .List, limit = 1})
	return selected, reason == .None
}

@(private = "file")
directory_request_server :: proc(t: ^testing.T, server: ^Directory_Server, fake: ^Fake_Directory) {
	testing.expect(t, directory_server_init(server, "/synthetic/root", fake_directory, fake))
	testing.expect(t, directory_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	testing.expect(t, rs.rs_identify(&server.session, true))
}

@(private = "file")
directory_answer :: proc(t: ^testing.T, fake: ^Fake_Directory, document: string, variables := "") -> (text: string, reads: int) {
	server: Directory_Server
	directory_request_server(t, &server, fake)
	body := strings.concatenate({`{"query":"`, document, `"`, variables, `}`}, context.temp_allocator)
	response, err := directory_server_execute_proc(rawptr(&server), directory_principal(&server), transmute([]byte)body, runtime_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	return strings.clone(string(response.body), context.temp_allocator), server.reads
}

@(test)
session_directory_query_projects_three_fields_after_one_read :: proc(t: ^testing.T) {
	fake := Fake_Directory{ok = true}
	text, reads := directory_answer(t, &fake, "{ workflowSessions { sessionId workflowId status } }")
	testing.expect_value(t, text, `{"data":{"workflowSessions":[{"sessionId":"18446744073709551615","workflowId":"flow","status":"cancelled"}]}}`)
	testing.expect_value(t, reads, 1)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.request.limit, sd.DEFAULT_LIMIT)
}

@(test)
session_directory_query_coerces_every_argument :: proc(t: ^testing.T) {
	fake := Fake_Directory{ok = true}
	_, reads := directory_answer(t, &fake,
		"query($w: String, $n: Int) { s: workflowSessions(workflow: $w, status: \\\"failed\\\", limit: $n, after: \\\"9\\\") { ...F } } fragment F on SessionSummary { sessionId }",
		`,"variables":{"w":"a.b","n":0}`)
	testing.expect_value(t, reads, 1)
	testing.expect_value(t, string(fake.workflow[:fake.workflow_len]), "a.b")
	testing.expect_value(t, fake.request.limit, 0)
	testing.expect_value(t, fake.request.after, u64(9))
	status, has := fake.request.status.?
	testing.expect(t, has && status == .Failed)
}

@(test)
session_directory_query_refuses_bad_input_and_foreign_roots_without_a_read :: proc(t: ^testing.T) {
	documents := []string {
		"{ workflowSessions(limit: 65) { sessionId } }",
		"{ workflowSessions(limit: -1) { sessionId } }",
		"{ workflowSessions(status: \\\"running\\\") { sessionId } }",
		"{ workflowSessions(after: \\\"0\\\") { sessionId } }",
		"{ workflowSessions(after: \\\"01\\\") { sessionId } }",
		"{ workflowSessions(after: \\\"18446744073709551616\\\") { sessionId } }",
		"{ workflowSessions(workflow: \\\"a/b\\\") { sessionId } }",
		"{ workflowSessions(store: \\\"/x\\\") { sessionId } }",
		"{ workflowSessions { path } }",
		"{ sessionStatus { sessionId } }",
		"mutation { workflowSessions { sessionId } }",
		"{ a: workflowSessions { sessionId } b: workflowSessions { sessionId } }",
		"{ workflowSessions @skip(if: true) { sessionId } }",
	}
	for document in documents {
		fake := Fake_Directory{ok = true}
		text, reads := directory_answer(t, &fake, document)
		testing.expectf(t, reads == 0 && fake.calls == 0, "%s read the store", document)
		testing.expectf(t, !strings.contains(text, "sessionId\""), "%s published %s", document, text)
	}
}

@(test)
session_directory_wider_caller_limits_keep_one_root :: proc(t: ^testing.T) {
	fake := Fake_Directory{ok = true}
	server: Directory_Server
	directory_request_server(t, &server, &fake)
	wide := runtime_limits()
	wide.root_fields = 8
	body := `{"query":"{ a: workflowSessions { sessionId } b: workflowSessions { sessionId } }"}`
	response, err := directory_server_execute_proc(rawptr(&server), directory_principal(&server), transmute([]byte)body, wide, context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect(t, strings.contains(string(response.body), `"limit":"root_fields"`))
	testing.expect(t, server.reads == 0 && fake.calls == 0)
}

@(test)
session_directory_failed_read_is_a_resolver_error_with_null_data :: proc(t: ^testing.T) {
	fake := Fake_Directory{}
	text, reads := directory_answer(t, &fake, "{ workflowSessions { sessionId } }")
	testing.expect_value(t, reads, 1)
	testing.expect(t, strings.contains(text, `"data":null`) && strings.contains(text, "RESOLVER"))
	testing.expect(t, !strings.contains(text, "synthetic"))
}

@(test)
session_directory_serve_parse_accepts_only_the_exact_profile :: proc(t: ^testing.T) {
	root, ok := directory_serve_parse({"--session-directory", "--store", "/r", "--once"})
	testing.expect(t, ok && root == "/r")
	bad := [][]string {
		{"--session-directory", "--store", "/r"},
		{"--session-directory", "--store", "relative", "--once"},
		{"--session-directory", "--store", "/r", "--once", "--models"},
		{"--runtime", "1", "--store", "/r", "--once", "--session-directory"},
		{"--store", "/r", "--session-directory", "--once"},
		{"--catalog", "--session-directory", "--store", "/r"},
		{"--session-directory", "--views", "--store", "/r", "--once"},
	}
	for tail in bad {
		_, accepted := directory_serve_parse(tail)
		testing.expectf(t, !accepted, "accepted %v", tail)
	}
}
