#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import rs "../../runtimesession"
import wb "../../workboard"
import wv "../../workview"
import gql "../../../vendor/odin-graphql/graphql"

WORK_ROOT_SENTINEL :: "/CANARY-WORK-ROOT/store"
WORK_TOPIC_TEXT :: "topic:ops"

// Synthetic store read. It counts calls at the resolver boundary, records the
// launch operands the host passed and projects a synthetic view with the
// production consumer, so the response shape is the real one.
Fake_Work_Read :: struct {
	calls:      int,
	root_seen:  string,
	topic_seen: wb.Topic_ID,
	ok:         bool,
	rows:       int,
	title:      string,
	version:    u64,
}

// A view of n rows. Row 1 is the anchor and the others are tasks.
@(private = "file")
synthetic_view :: proc(n: int, title: string) -> wv.View {
	rows := make([]wb.Row, n, context.temp_allocator)
	for i in 0 ..< n {
		rows[i] = wb.Row {
			id       = wb.Task_ID(i + 1),
			kind     = .Topic if i == 0 else .Task,
			status   = wb.Status(i % len(wb.Status)),
			revision = u64(i + 10),
			title    = title if len(title) > 0 else "synthetic title",
		}
	}
	return wv.View{rows = rows, status = .Ok}
}

fake_work_read :: proc(ctx: rawptr, root: string, topic: wb.Topic_ID, arena: mem.Allocator) -> (gql.Value, bool) {
	fake := cast(^Fake_Work_Read)ctx
	fake.calls += 1
	fake.root_seen, fake.topic_seen = root, topic
	if !fake.ok { return {}, false }
	view := synthetic_view(fake.rows, fake.title)
	copy_to := Work_Copy{arena = arena, topic = topic}
	if !work_copy_view(&copy_to, &view, fake.version) { return {}, false }
	return copy_to.out, true
}

work_topic :: proc() -> wb.Topic_ID {
	topic, _ := wb.topic_make(WORK_TOPIC_TEXT)
	return topic
}

// A server driven to the point where the transport has authenticated a request:
// begin and identify happened, admission is up to the engine.
@(private = "file")
request_server :: proc(t: ^testing.T, server: ^Work_Server, fake: ^Fake_Work_Read, identified := true) {
	testing.expect(t, work_server_init(server, WORK_ROOT_SENTINEL, work_topic(), fake_work_read, fake))
	testing.expect(t, work_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	if identified { testing.expect(t, rs.rs_identify(&server.session, true)) }
}

@(private = "file")
query_body :: proc(document: string) -> []byte {
	text := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	return transmute([]byte)text
}

@(private = "file")
run :: proc(server: ^Work_Server, body: []byte, principal: rawptr = nil) -> (text: string, outcome: gql.Outcome) {
	who := principal if principal != nil else work_principal(server)
	response, err := work_server_execute_proc(rawptr(server), who, body, work_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

LIST_QUERY :: `{ workList { topic storeVersion totalRows truncated rows { id anchor title status revision } } }`

@(test)
work_list_projects_the_prefix_of_the_view :: proc(t: ^testing.T) {
	cases := [?]struct {
		n, shown: int,
		truncated: bool,
	}{{0, 0, false}, {1, 1, false}, {5, 5, false}, {6, 6, false}, {7, 6, true}, {100, 6, true}}
	for c in cases {
		view := synthetic_view(c.n, "")
		copy_to := Work_Copy{arena = context.temp_allocator, topic = work_topic()}
		testing.expect(t, work_copy_view(&copy_to, &view, max(u64)))
		top := copy_to.out
		testing.expect_value(t, top.kind, gql.Value_Kind.Object)
		topic, _ := gql.value_get(top, "topic")
		version, _ := gql.value_get(top, "storeVersion")
		total, _ := gql.value_get(top, "totalRows")
		truncated, _ := gql.value_get(top, "truncated")
		rows, _ := gql.value_get(top, "rows")
		testing.expect_value(t, topic.s, WORK_TOPIC_TEXT)
		testing.expect_value(t, version.s, "18446744073709551615")
		testing.expect_value(t, int(total.i), c.n)
		testing.expect_value(t, truncated.b, c.truncated)
		testing.expect_value(t, len(rows.items), c.shown)
		for row, i in rows.items {
			id, _ := gql.value_get(row, "id")
			anchor, _ := gql.value_get(row, "anchor")
			revision, _ := gql.value_get(row, "revision")
			status, _ := gql.value_get(row, "status")
			expected_id, _ := runtime_decimal(u64(i + 1), context.temp_allocator)
			expected_rev, _ := runtime_decimal(u64(i + 10), context.temp_allocator)
			testing.expect_value(t, id.s, expected_id)
			testing.expect_value(t, anchor.b, i == 0)
			testing.expect_value(t, revision.s, expected_rev)
			testing.expect_value(t, status.s, wb.status_names[wb.Status(i % len(wb.Status))])
		}
	}
}

// Counts allocations and fails exactly the one numbered fail_at.
Nth_Failer :: struct {
	backing: mem.Allocator,
	seen:    int,
	fail_at: int,
}

nth_failer_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Nth_Failer)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		index := f.seen
		f.seen += 1
		if index == f.fail_at { return nil, .Out_Of_Memory }
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
every_allocation_failure_fails_the_whole_copy :: proc(t: ^testing.T) {
	view := synthetic_view(7, "")
	counter := Nth_Failer{backing = context.temp_allocator, fail_at = -1}
	copy_to := Work_Copy{arena = mem.Allocator{procedure = nth_failer_proc, data = &counter}, topic = work_topic()}
	testing.expect(t, work_copy_view(&copy_to, &view, 5))
	total := counter.seen
	testing.expect(t, total > 6)
	for fail_at in 0 ..< total {
		failer := Nth_Failer{backing = context.temp_allocator, fail_at = fail_at}
		attempt := Work_Copy{arena = mem.Allocator{procedure = nth_failer_proc, data = &failer}, topic = work_topic()}
		testing.expectf(t, !work_copy_view(&attempt, &view, 5), "allocation %d of %d failed but the copy succeeded", fail_at, total)
	}
}

@(test)
valid_query_reads_once_with_the_launch_operands :: proc(t: ^testing.T) {
	fake := Fake_Work_Read{ok = true, rows = 8, version = 41}
	server: Work_Server
	request_server(t, &server, &fake)
	text, outcome := run(&server, query_body(LIST_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"topic":"topic:ops"`) && strings.contains(text, `"storeVersion":"41"`), text)
	testing.expect(t, strings.contains(text, `"totalRows":8`) && strings.contains(text, `"truncated":true`), text)
	testing.expect(t, strings.contains(text, `"anchor":true`) && strings.contains(text, `"status":"proposed"`), text)
	testing.expect(t, !strings.contains(text, "errors"), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.root_seen, WORK_ROOT_SENTINEL)
	testing.expect_value(t, fake.topic_seen, work_topic())
	testing.expect_value(t, server.session.read, rs.Read_State.Succeeded)
	testing.expect(t, rs.rs_finish(&server.session, true))
}

@(test)
valid_subsets_answer_exactly_what_was_selected :: proc(t: ^testing.T) {
	fake := Fake_Work_Read{ok = true, rows = 2, version = 3, title = "café ✓ \"quoted\""}
	server: Work_Server
	request_server(t, &server, &fake)
	text, outcome := run(&server, query_body(`{ workList { totalRows rows { id title } } }`))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"totalRows":2`), text)
	testing.expect(t, strings.contains(text, `"title":"café ✓ \"quoted\""`) || strings.contains(text, "café"), text)
	testing.expect(t, !strings.contains(text, "storeVersion") && !strings.contains(text, "revision"), text)
	testing.expect_value(t, fake.calls, 1)
}

// The pinned single-operation engine refuses every alias before any resolver.
@(test)
aliases_are_refused_with_zero_reads :: proc(t: ^testing.T) {
	fake := Fake_Work_Read{ok = true, rows = 2, version = 3}
	server: Work_Server
	request_server(t, &server, &fake)
	text, outcome := run(&server, query_body(`{ w: workList { n: totalRows } }`))
	testing.expect_value(t, outcome, gql.Outcome.Rejected)
	testing.expect(t, strings.contains(text, "VALIDATION"), text)
	testing.expect_value(t, fake.calls, 0)
}

@(test)
unavailable_board_is_a_resolver_error_with_null_data :: proc(t: ^testing.T) {
	fake := Fake_Work_Read{ok = false}
	server: Work_Server
	request_server(t, &server, &fake)
	text, outcome := run(&server, query_body(LIST_QUERY))
	testing.expect(t, outcome != .Data, text)
	testing.expect(t, strings.contains(text, "RESOLVER") && strings.contains(text, `"data":null`), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.session.read, rs.Read_State.Unavailable)
	// No store, topic or path bytes in the diagnostic.
	testing.expect(t, !strings.contains(text, "CANARY") && !strings.contains(text, "topic:") && !strings.contains(text, "store"), text)
}

// Each refused request reads nothing: zero resolver reads for every rejection.
@(test)
rejected_work_requests_perform_no_read :: proc(t: ^testing.T) {
	documents := [?]string {
		`mutation { workList { totalRows } }`,
		`{ sessionStatus { sessionId } }`,
		`{ workList(topic: \"topic:other\") { totalRows } }`,
		`{ workList(store: \"/x\") { totalRows } }`,
		`{ workList(version: 3) { totalRows } }`,
		`{ workList(cursor: \"a\", limit: 9) { totalRows } }`,
		`{ workList { details } }`,
		`{ workList { rows { comments } } }`,
		`{ workList { rows { path } } }`,
		`{ a: workList { totalRows } b: workList { truncated } }`,
		`{ workList { totalRows } workList { truncated } }`,
		`{ workList }`,
		`{ workList { rows } }`,
		`{ workList { totalRows }`,
		`query A { workList { totalRows } } query B { workList { totalRows } }`,
		`{ __schema { types { name } } }`,
		`subscription { workList { totalRows } }`,
		`{ ...Missing } fragment Other on Query { workList { totalRows } }`,
		``,
	}
	for document in documents {
		fake := Fake_Work_Read{ok = true, rows = 3}
		server: Work_Server
		request_server(t, &server, &fake)
		text, outcome := run(&server, query_body(document))
		testing.expectf(t, outcome != .Data, "%q returned data: %s", document, text)
		testing.expectf(t, fake.calls == 0, "%q read the store %d times", document, fake.calls)
		testing.expectf(t, server.session.read == .Idle && server.session.base.dispatches == 0, "%q moved the read state", document)
		testing.expectf(t, !strings.contains(text, "synthetic title"), "%q leaked task text", document)
	}
}

@(test)
malformed_work_bodies_perform_no_read :: proc(t: ^testing.T) {
	bodies := [6][]byte {
		transmute([]byte)string(`not json`),
		transmute([]byte)string(`{"query":42}`),
		transmute([]byte)string(`{"query":"{ workList { totalRows } }","variables":{"x":1},"extra":true}`),
		transmute([]byte)string(`{"query":"query Q($t: String) { workList { totalRows } }","variables":{"t":"topic:other"}}`),
		query_body(strings.concatenate({LIST_QUERY, strings.repeat(" ", 8200, context.temp_allocator)}, context.temp_allocator)),
		transmute([]byte)string(`[{"query":"{ workList { totalRows } }"}]`),
	}
	for body in bodies {
		fake := Fake_Work_Read{ok = true, rows = 3}
		server: Work_Server
		request_server(t, &server, &fake)
		text, outcome := run(&server, body)
		testing.expectf(t, outcome != .Data && fake.calls == 0, "body read the store or answered data: %s", text)
	}
}

@(test)
foreign_work_principal_and_missing_identity_perform_no_read :: proc(t: ^testing.T) {
	fake := Fake_Work_Read{ok = true, rows = 3}
	server: Work_Server
	request_server(t, &server, &fake)
	other: u8
	text, outcome := run(&server, query_body(LIST_QUERY), rawptr(&other))
	testing.expect(t, outcome != .Data && strings.contains(text, "UNAUTHENTICATED"), text)
	testing.expect_value(t, fake.calls, 0)
	// The runtime host's principal type is no stand-in either: only this host's own pointer is.
	fake2 := Fake_Work_Read{ok = true, rows = 3}
	unidentified: Work_Server
	request_server(t, &unidentified, &fake2, identified = false)
	text, outcome = run(&unidentified, query_body(LIST_QUERY))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, fake2.calls, 0)
	testing.expect_value(t, unidentified.session.base.dispatches, 0)
}

@(test)
at_most_one_work_read_per_session :: proc(t: ^testing.T) {
	fake := Fake_Work_Read{ok = true, rows = 3}
	server: Work_Server
	request_server(t, &server, &fake)
	_, first := run(&server, query_body(LIST_QUERY))
	testing.expect_value(t, first, gql.Outcome.Data)
	text, second := run(&server, query_body(LIST_QUERY))
	testing.expect_value(t, fake.calls, 1)
	testing.expect(t, second != .Data, text)
	testing.expect_value(t, server.session.base.dispatches, 1)
	testing.expect(t, rs.rs_finish(&server.session, true))
	third_text, third := run(&server, query_body(LIST_QUERY))
	testing.expect_value(t, fake.calls, 1)
	testing.expect(t, third != .Data, third_text)
	testing.expect(t, !rs.rs_begin(&server.session))
}

@(test)
repeated_nested_selections_never_exceed_the_response_cap :: proc(t: ^testing.T) {
	fake := Fake_Work_Read{ok = true, rows = 6, title = strings.repeat("x", 4096, context.temp_allocator)}
	server: Work_Server
	request_server(t, &server, &fake)
	document := `{ workList { a: rows { title } b: rows { title } c: rows { title } } }`
	response, err := work_server_execute_proc(rawptr(&server), work_principal(&server), query_body(document), work_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect(t, err != .None || response.outcome != .Data)
	testing.expect(t, len(response.body) <= work_limits().response_bytes)
	// No clipped text and no partial data in the failure.
	testing.expect(t, !strings.contains(string(response.body), "xxxx"))
}

@(test)
work_limits_allow_exactly_one_root_field :: proc(t: ^testing.T) {
	limits := work_limits()
	testing.expect_value(t, limits.root_fields, 1)
	testing.expect_value(t, limits.body_bytes, 32768)
	testing.expect_value(t, limits.document_bytes, 8192)
	testing.expect_value(t, limits.response_bytes, 65536)
}
