#+test
#+build darwin
package main

import "core:strings"
import "core:sys/posix"
import "core:testing"
import rs "../../runtimesession"
import th "../../taskhandover"
import gql "../../../vendor/odin-graphql/graphql"

// No refused request reaches a store operation. The root does not exist, so an
// accidental call would also fail.
@(private = "file")
TASK_ROOT_SENTINEL :: "/CANARY-TASK-ROOT/store"

@(private = "file")
refused :: proc(t: ^testing.T, options: th.Profile, document: string, identified := true, foreign_principal := false) -> string {
	server := new(Task_Server)
	defer free(server)
	task_server_init(server, {profile = options, root = TASK_ROOT_SENTINEL, topic = "topic:demo", task = "t-a", generation = 1})
	testing.expect(t, task_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	if identified { testing.expect(t, rs.rs_identify(&server.session, true)) }
	body := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	other: u8
	who := rawptr(&other) if foreign_principal else task_server_principal(server)
	response, err := task_server_execute_proc(rawptr(server), who, transmute([]byte)body, work_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, server.calls, 0)
	text := strings.clone(string(response.body), context.temp_allocator)
	testing.expect(t, !strings.contains(text, "CANARY"), text)
	return text
}

@(test)
task_serve_refusals_perform_no_store_call :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	lookup := `{ taskHandover(taskId: \"t-a\") { errors { code } } }`
	aliased := refused(t, .Packet, `{ x: taskHandover(taskId: \"t-a\") { errors { code } } }`)
	testing.expect(t, strings.contains(aliased, "VALIDATION"), aliased)
	refused(t, .Packet, `{ taskHandover(taskId: \"t-a\") { errors { code } } tasksAwaitingHandover { errors { code } } }`)
	refused(t, .Awaiting, lookup)
	refused(t, .Request, lookup)
	refused(t, .Packet, `mutation { requestTaskHandover(input: {taskId: \"t-a\", reason: \"manual\"}) { requestId } }`)
	refused(t, .Packet, lookup, foreign_principal = true)
	refused(t, .Packet, lookup, identified = false)
	other := refused(t, .Packet, `{ taskHandover(taskId: \"t-b\") { errors { code } } }`)
	testing.expect(t, strings.contains(other, "unauthorized"), other)
	for input in ([]string {
		`{taskId: \"t-a\", reason: \"other\"}`,
		`{taskId: \"t-a\", reason: \"manual\", immediate: true}`,
		`{taskId: \"t-a\", reason: \"manual\", target: \"peer\"}`,
		`{taskId: \"t-a\", reason: \"manual\", sinks: [\"file\"]}`,
		`{taskId: \"t-a\", reason: \"manual\", sinks: [\"store\", \"store\"]}`,
	}) {
		document := strings.concatenate({`mutation { requestTaskHandover(input: `, input, `) { errors { code } } }`}, context.temp_allocator)
		text := refused(t, .Request, document)
		testing.expect(t, strings.contains(text, "invalid_input"), text)
	}
	extra := refused(t, .Request, `mutation { requestTaskHandover(input: {taskId: \"t-a\", reason: \"manual\", principal: \"x\"}) { requestId } }`)
	testing.expect(t, !strings.contains(extra, `"data":{`), extra)
}

@(test)
task_serve_refuses_every_alias_and_repeated_root :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Same-name, nested, skipped and fragment aliases.
	for document in ([]string {
		`{ taskHandover: taskHandover(taskId: \"t-a\") { errors { code } } }`,
		`{ taskHandover(taskId: \"t-a\") { x: errors { code } } }`,
		`{ taskHandover(taskId: \"t-a\") { errors { x: code } } }`,
		`{ taskHandover(taskId: \"t-a\") { errors { code } x: errors @skip(if: true) { code } } }`,
		`{ taskHandover(taskId: \"t-a\") { ...F } } fragment F on TaskHandoverPayload { x: errors { code } }`,
	}) {
		text := refused(t, .Packet, document)
		testing.expectf(t, strings.contains(text, "VALIDATION"), "%s: %s", document, text)
	}
	// The one-root limit of the host stops a repeated root during planning, before
	// the single-root shape check.
	repeated := refused(t, .Packet, `{ taskHandover(taskId: \"t-a\") { errors { code } } taskHandover(taskId: \"t-a\") { errors { code } } }`)
	testing.expect(t, strings.contains(repeated, `"code":"RESOURCE_LIMIT","limit":"root_fields"`), repeated)
	testing.expect(t, !strings.contains(repeated, `"data":{`), repeated)
	// Missing, duplicate and mistyped arguments publish no data.
	for document in ([]string {
		`{ taskHandover { errors { code } } }`,
		`{ taskHandover(taskId: \"t-a\", taskId: \"t-a\") { errors { code } } }`,
		`{ taskHandover(taskId: 1) { errors { code } } }`,
	}) {
		text := refused(t, .Packet, document)
		testing.expectf(t, !strings.contains(text, `"data":{`), "%s: %s", document, text)
	}
}

// The valid control of the refusals above, over a real private store that holds
// no packet. The sealed packet bytes belong to tests/task_handover_packets.
@(test)
task_serve_single_root_lookup_reaches_the_store_once :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	parent := posix.realpath(".raven", raw_data(buf[:]))
	if parent == nil { testing.fail_now(t, "cannot resolve the Raven fixture directory") }
	n := len(string(parent))
	suffix := "/task-serve-XXXXXX"
	if n + len(suffix) >= len(buf) { testing.fail_now(t, "fixture path too long") }
	copy(buf[n:], suffix)
	// realpath may leave bytes of the longer symlink spelling after its result.
	buf[n + len(suffix)] = 0
	if posix.mkdtemp(raw_data(buf[:])) == nil { testing.fail_now(t, "cannot create the fixture store") }
	defer posix.rmdir(cstring(raw_data(buf[:])))
	root := string(buf[:n + len(suffix)])

	for body in ([]string {
		`{"query":"{ taskHandover(taskId: \"t-a\") { handover { handoverId } errors { code } } }"}`,
		`{"query":"# x: taskHandover\n{ taskHandover(taskId: \"t-a\") { handover { handoverId } errors { code } } }"}`,
		`{"query":"query($id: String!) { taskHandover(taskId: $id) { handover { handoverId } errors { code } } }","variables":{"id":"t-a"}}`,
	}) {
		server := new(Task_Server)
		defer free(server)
		task_server_init(server, {profile = .Packet, root = root, topic = "topic:demo", task = "t-a"})
		testing.expect(t, task_server_mount_ok(server))
		testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
		testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
		response, err := task_server_execute_proc(rawptr(server), task_server_principal(server), transmute([]byte)body, work_limits(), context.allocator)
		defer gql.destroy_response(&response, context.allocator)
		testing.expect_value(t, err, gql.Exec_Error.None)
		testing.expect_value(t, string(response.body), `{"data":{"taskHandover":{"handover":null,"errors":[]}}}`)
		testing.expect_value(t, server.calls, 1)
	}
}

@(test)
task_serve_parse_accepts_only_the_exact_grants :: proc(t: ^testing.T) {
	good := [][]string {
		{"--profile", "request", "--task", "t-a", "--generation", "1", "--allow", "handover", "--once"},
		{"--profile", "packet", "--task", "t-a", "--once"},
		{"--profile", "awaiting", "--once"},
	}
	for tail in good {
		_, ok := task_serve_parse(tail)
		testing.expect(t, ok)
	}
	bad := [][]string {
		{"--profile", "request", "--task", "t-a", "--generation", "1", "--once"},
		{"--profile", "request", "--task", "t-a", "--generation", "0", "--allow", "handover", "--once"},
		{"--profile", "request", "--generation", "1", "--task", "t-a", "--allow", "handover", "--once"},
		{"--profile", "packet", "--task", "t-a", "--allow", "handover", "--once"},
		{"--profile", "awaiting", "--task", "t-a", "--once"},
		{"--profile", "awaiting", "--once", "--once"},
	}
	for tail in bad {
		_, ok := task_serve_parse(tail)
		testing.expect(t, !ok)
	}
}
