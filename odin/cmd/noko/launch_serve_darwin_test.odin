#+test
#+build darwin
package main

import "core:strings"
import "core:testing"
import lg "../../launchgate"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

// The byte oracle for `noko workflow serve --launch --help`, written here
// independently of LAUNCH_SERVE_HELP. tests/graphql_launch/check.py carries a
// second, separate copy and compares it with the built executable.
LAUNCH_HELP_ORACLE :: "usage: noko workflow serve --launch N --store ROOT --once [--max-steps K] [--deadline-ms D] [GRANT] FILE\n" +
	"Serve one authenticated launch of the saved workflow FILE on 127.0.0.1 over\n" +
	"GraphQL. This writes a new durable run N under the private store ROOT and, with\n" +
	"a grant, may run a local agent. N is a positive decimal that was never used.\n" +
	"ROOT and FILE are absolute private paths. A grant is a durable run grant exactly\n" +
	"as noko workflow run accepts it and is the launcher's consent. Nothing else\n" +
	"selects a path, budget, route, model or identity. stdin carries exactly 64\n" +
	"lowercase hex characters and one LF, then EOF. The request sends it as\n" +
	"\"Authorization: Bearer <secret>\". On success stdout receives one line,\n" +
	"http://127.0.0.1:PORT/graphql. Exactly one request is served, the server stops\n" +
	"after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.\n" +
	"Mutation: mutation { launchWorkflow(runId: \"N\") { sessionId revision waiting cause } }\n" +
	"runId must equal N. The reply holds decimal strings, a waiting flag and the CLI\n" +
	"cause when the run ended. A failed launch answers with the RESOLVER error and\n" +
	"null data. After any doubt do not retry. Inspect with noko workflow status and\n" +
	"noko session status --output json.\n"

@(test)
launch_help_matches_the_independent_oracle :: proc(t: ^testing.T) {
	testing.expect_value(t, LAUNCH_SERVE_HELP, LAUNCH_HELP_ORACLE)
	// The operator help never names the sentinel query root.
	testing.expect(t, !strings.contains(LAUNCH_SERVE_HELP, LAUNCH_SENTINEL_FIELD))
	testing.expect(t, !strings.contains(LAUNCH_SERVE_USAGE, LAUNCH_SENTINEL_FIELD))
}

@(test)
launch_parse_accepts_only_the_exact_form :: proc(t: ^testing.T) {
	req, help, ok := launch_serve_parse([]string{"--launch", "7", "--store", "/p/store", "--once", "/p/src/wf.json"})
	testing.expect(t, ok && !help)
	testing.expect_value(t, req.run_id, u64(7))
	testing.expect_value(t, req.root, "/p/store")
	testing.expect_value(t, req.file, "/p/src/wf.json")
	req, help, ok = launch_serve_parse([]string{"--launch", "7", "--store", "/p/s", "--once", "--max-steps", "3", "--deadline-ms", "500", "/p/w.json"})
	testing.expect(t, ok && !help)
	testing.expect_value(t, req.max_steps, u32(3))
	testing.expect_value(t, req.deadline_ms, u64(500))
	_, help, ok = launch_serve_parse([]string{"--launch", "--help"})
	testing.expect(t, ok && help)
	invalid := [?][]string {
		{}, {"--launch"}, {"--launch", "7"}, {"--launch", "7", "--store", "/s"},
		{"--launch", "7", "--store", "/s", "--once"},
		{"--launch", "7", "--store", "/s", "/f.json"},
		{"--launch", "7", "--once", "--store", "/s", "/f.json"},
		{"--launch", "7", "--store", "/s", "--once", "--once", "/f.json"},
		{"--launch", "7", "--store", "/s", "--once", "/f.json", "/g.json"},
		{"--launch", "7", "--store", "/s", "--once", "--help", "/f.json"},
		{"--launch", "7", "--store", "/s", "--once", "--allow-model", "m", "/f.json"},
		{"--launch", "7", "--store", "/s", "--once", "--max-steps", "0", "/f.json"},
		{"--launch", "7", "--store", "/s", "--once", "--max-steps", "1", "--max-steps", "2", "/f.json"},
		{"--launch", "0", "--store", "/s", "--once", "/f.json"},
		{"--launch", "07", "--store", "/s", "--once", "/f.json"},
		{"--launch", "+7", "--store", "/s", "--once", "/f.json"},
		{"--launch", "18446744073709551616", "--store", "/s", "--once", "/f.json"},
		{"--launch", "7", "--store", "rel", "--once", "/f.json"},
		{"--launch", "7", "--store", "/s/", "--once", "/f.json"},
		{"--launch", "7", "--store", "/s", "--once", "--launch", "8", "/f.json"},
		{"--launch", "7", "--store", "/s", "--once", "--store", "/t", "/f.json"},
		{"--launch", "7", "--store", "/s", "--once", "--run-id", "8", "/f.json"},
		{"--launch", "--help", "--once"},
	}
	for tail in invalid {
		_, _, ok = launch_serve_parse(tail)
		testing.expectf(t, !ok, "accepted %v", tail)
	}
}

// A host with the gate and wrapper driven to an authenticated, admitted
// request, with no runhost behind it. Every launch resolver entry is counted.
@(private = "file")
request_server :: proc(t: ^testing.T, server: ^Launch_Server) {
	server^ = {}
	server.req.run_id = 7
	lg.lg_init(&server.gate)
	rs.rs_init(&server.session)
	launch_schema_init(&server.schema)
	testing.expect(t, launch_mount_ok(rawptr(server)), "the pinned engine must accept the schema")
	testing.expect(t, lg.lg_prepare(&server.gate, true) && lg.lg_publish(&server.gate, true))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session) && lg.lg_begin(&server.gate))
	testing.expect(t, rs.rs_identify(&server.session, true) && lg.lg_identify(&server.gate, true))
}

@(private = "file")
exec :: proc(server: ^Launch_Server, document: string) -> (text: string, outcome: gql.Outcome) {
	body := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	response, err := launch_server_execute_proc(rawptr(server), launch_principal(server), transmute([]byte)body, launch_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

@(test)
mount_requires_exactly_the_sentinel_and_the_launch_root :: proc(t: ^testing.T) {
	server: Launch_Server
	request_server(t, &server)
	testing.expect_value(t, len(server.schema.schema.queries), 1)
	testing.expect_value(t, server.schema.schema.queries[0].name, LAUNCH_SENTINEL_FIELD)
	testing.expect_value(t, len(server.schema.schema.mutations), 1)
	testing.expect_value(t, server.schema.schema.mutations[0].name, LAUNCH_ROOT_FIELD)
	// A schema with an extra root or a different sentinel is refused by the mount check.
	server.schema.queries[0].name = "other"
	server.schema.schema.queries = server.schema.queries[:]
	testing.expect(t, !launch_mount_ok(rawptr(&server)))
}

// The sentinel query root is never callable: every spelling is rejected with
// zero resolver entries, no right spent and no launch attempted.
@(test)
sentinel_query_is_rejected_before_resolution :: proc(t: ^testing.T) {
	documents := [?]string {
		`{ launchUnavailable }`,
		`query { launchUnavailable }`,
		`{ a: launchUnavailable }`,
		`query { ...F } fragment F on Query { launchUnavailable }`,
		`mutation { launchWorkflow(runId: \"7\") { sessionId } launchUnavailable }`,
		`{ launchUnavailable launchUnavailable }`,
	}
	for document in documents {
		server: Launch_Server
		request_server(t, &server)
		text, outcome := exec(&server, document)
		testing.expectf(t, outcome != .Data, "%s: %s", document, text)
		testing.expect(t, !strings.contains(text, `"data":{`), text)
		testing.expectf(t, server.entries == 0 && server.launches == 0, "%s: resolver entered", document)
		testing.expect_value(t, server.session.base.dispatches, 0)
		testing.expect_value(t, server.gate.rights, 1)
		testing.expect_value(t, server.gate.phase, lg.Phase.Published)
		testing.expect_value(t, server.gate.starts, 0)
	}
}

@(test)
wrong_or_missing_id_never_reaches_runhost :: proc(t: ^testing.T) {
	documents := [?]string {
		`mutation { launchWorkflow(runId: \"8\") { sessionId } }`,
		`mutation { launchWorkflow(runId: \"07\") { sessionId } }`,
		`mutation { launchWorkflow(runId: \"\") { sessionId } }`,
		`mutation { launchWorkflow { sessionId } }`,
		`mutation { launchWorkflow(runId: 7) { sessionId } }`,
		`mutation { launchWorkflow(runId: \"7\", path: \"/x\") { sessionId } }`,
		`mutation { launchWorkflow(runId: \"7\", budget: 3) { sessionId } }`,
		`mutation { a: launchWorkflow(runId: \"7\") { sessionId } }`,
		`mutation { launchWorkflow(runId: \"7\") { sessionId } launchWorkflow(runId: \"7\") { revision } }`,
		`mutation { launchWorkflow(runId: \"7\") { path } }`,
		`{ sessionStatus { sessionId } }`,
	}
	for document in documents {
		server: Launch_Server
		request_server(t, &server)
		text, outcome := exec(&server, document)
		testing.expectf(t, outcome != .Data, "%s: %s", document, text)
		testing.expectf(t, server.launches == 0, "%s: runhost was entered", document)
		testing.expect_value(t, server.gate.starts, 0)
		testing.expect_value(t, server.gate.ever_committed, false)
	}
}

@(test)
foreign_principal_and_missing_identity_never_enter_the_resolver :: proc(t: ^testing.T) {
	server: Launch_Server
	request_server(t, &server)
	other: u8
	body := `{"query":"mutation { launchWorkflow(runId: \"7\") { sessionId } }"}`
	response, err := launch_server_execute_proc(rawptr(&server), rawptr(&other), transmute([]byte)body, launch_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect(t, err != .None || response.outcome != .Data)
	response2, err2 := launch_server_execute_proc(rawptr(&server), nil, transmute([]byte)body, launch_limits(), context.allocator)
	defer gql.destroy_response(&response2, context.allocator)
	testing.expect(t, err2 != .None || response2.outcome != .Data)
	testing.expect_value(t, server.entries, 0)
	testing.expect_value(t, server.launches, 0)
}

@(test)
launch_projection_has_only_the_allowed_fields :: proc(t: ^testing.T) {
	arena := context.temp_allocator
	value, ok := launch_project({ok = true, session_id = 7, revision = 3, waiting = true}, arena)
	testing.expect(t, ok)
	testing.expect_value(t, len(value.fields), 4)
	cause, _ := gql.value_get(value, "cause")
	testing.expect_value(t, cause.kind, gql.Value_Kind.Null)
	waiting, _ := gql.value_get(value, "waiting")
	testing.expect(t, waiting.b)
	value, ok = launch_project({ok = true, session_id = 18446744073709551615, revision = 12, terminal = true, cause = "failed"}, arena)
	testing.expect(t, ok)
	cause, _ = gql.value_get(value, "cause")
	testing.expect_value(t, cause.s, "failed")
	id, _ := gql.value_get(value, "sessionId")
	testing.expect_value(t, id.s, "18446744073709551615")
}
