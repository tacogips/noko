#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import runhost "../../runhost"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

// Counting page read. A second call would answer a different head, so any
// request that observed two snapshots would show it.
Fake_Events :: struct {
	calls:      int,
	after_seen: u64,
	limit_seen: u64,
	ok:         bool,
	page:       runhost.Event_Page,
	second:     runhost.Event_Page,
}

fake_events :: proc(ctx: rawptr, root: string, id, after, limit: u64) -> (runhost.Event_Page, bool) {
	fake := cast(^Fake_Events)ctx
	fake.calls += 1
	fake.after_seen, fake.limit_seen = after, limit
	if fake.calls > 1 { return fake.second, fake.ok }
	return fake.page, fake.ok
}

@(private = "file")
two_row_page :: proc() -> runhost.Event_Page {
	page := runhost.Event_Page{session_id = 7, head_revision = 5, next_after = 3, has_more = true, count = 2}
	page.rows[0] = {revision = 2, kind = .Dispatch, has_key = true, serial = 4, attempt = 9}
	page.rows[1] = {revision = 3, kind = .Stop, outcome = .Failed, cause = .None}
	return page
}

@(private = "file")
events_request_server :: proc(t: ^testing.T, server: ^Events_Server, fake: ^Fake_Events) {
	testing.expect(t, events_server_init(server, ROOT_SENTINEL, 7, fake_events, fake))
	testing.expect(t, events_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	testing.expect(t, rs.rs_identify(&server.session, true))
}

@(private = "file")
events_run :: proc(server: ^Events_Server, document: string, variables := "") -> (text: string, outcome: gql.Outcome) {
	body := strings.concatenate({`{"query":"`, document, `"`, variables, `}`}, context.temp_allocator)
	response, err := events_server_execute_proc(rawptr(server), events_principal(server), transmute([]byte)body, runtime_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

@(test)
events_page_projects_exact_cli_fields :: proc(t: ^testing.T) {
	fake := Fake_Events{ok = true, page = two_row_page()}
	server: Events_Server
	events_request_server(t, &server, &fake)
	text, outcome := events_run(&server, `{ sessionEvents(after: 1, limit: 2) { sessionId headRevision nextAfter hasMore events { revision kind serial attempt outcome cause } } }`)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	want := `{"data":{"sessionEvents":{"sessionId":"7","headRevision":"5","nextAfter":"3","hasMore":true,"events":[{"revision":"2","kind":"dispatch","serial":"4","attempt":"9","outcome":null,"cause":null},{"revision":"3","kind":"stop","serial":null,"attempt":null,"outcome":"failed","cause":null}]}}}`
	testing.expect_value(t, text, want)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.after_seen, u64(1))
	testing.expect_value(t, fake.limit_seen, u64(2))
	testing.expect_value(t, server.session.read, rs.Read_State.Succeeded)
}

@(test)
events_defaults_and_variables_follow_the_schema :: proc(t: ^testing.T) {
	fake := Fake_Events{ok = true, page = two_row_page()}
	server: Events_Server
	events_request_server(t, &server, &fake)
	_, outcome := events_run(&server, `{ sessionEvents { headRevision } }`)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, fake.after_seen, u64(0))
	testing.expect_value(t, fake.limit_seen, u64(32))
	fake2 := Fake_Events{ok = true, page = two_row_page()}
	server2: Events_Server
	events_request_server(t, &server2, &fake2)
	_, outcome = events_run(&server2, `query($a: Int! = 4, $l: Int) { sessionEvents(after: $a, limit: $l) { headRevision } }`, `,"variables":{"a":6,"l":9}`)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, fake2.after_seen, u64(6))
	testing.expect_value(t, fake2.limit_seen, u64(9))
}

@(test)
invalid_bounds_and_shapes_perform_no_read :: proc(t: ^testing.T) {
	documents := [?]string {
		`{ sessionEvents(after: -1) { headRevision } }`,
		`{ sessionEvents(after: 4097) { headRevision } }`,
		`{ sessionEvents(limit: 0) { headRevision } }`,
		`{ sessionEvents(limit: 65) { headRevision } }`,
		`{ sessionEvents(limit: null) { headRevision } }`,
		`{ sessionEvents(limit: 1.5) { headRevision } }`,
		`{ sessionEvents(limit: \"2\") { headRevision } }`,
		`{ sessionEvents(limit: 99999999999999999999) { headRevision } }`,
		`{ sessionEvents(id: 8) { headRevision } }`,
		`{ sessionEvents { path } }`,
		`{ sessionStatus { sessionId } }`,
		`mutation { sessionEvents { headRevision } }`,
		`subscription { sessionEvents { headRevision } }`,
		`{ a: sessionEvents { headRevision } b: sessionEvents { headRevision } }`,
		`{ sessionEvents { headRevision } sessionEvents { headRevision } }`,
		`{ ...F sessionEvents { headRevision } } fragment F on Query { sessionEvents(after: 1) { headRevision } }`,
		`query A { sessionEvents { headRevision } } query B { sessionStatus { sessionId } }`,
	}
	for document in documents {
		fake := Fake_Events{ok = true, page = two_row_page()}
		server: Events_Server
		events_request_server(t, &server, &fake)
		text, outcome := events_run(&server, document)
		testing.expectf(t, outcome != .Data, "%s answered %s", document, text)
		testing.expectf(t, fake.calls == 0, "%s read %d times", document, fake.calls)
	}
}

@(test)
single_root_alias_and_nested_aliases_use_one_page :: proc(t: ^testing.T) {
	fake := Fake_Events{ok = true, page = two_row_page(), second = {session_id = 7, head_revision = 99}}
	server: Events_Server
	events_request_server(t, &server, &fake)
	text, outcome := events_run(&server, `{ page: sessionEvents(limit: 2) { head: headRevision again: headRevision events { r: revision r2: revision } } }`)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"head":"5"`) && strings.contains(text, `"again":"5"`), text)
	testing.expect_value(t, fake.calls, 1)
}

@(test)
unconfirmed_page_is_a_resolver_error_with_null_data :: proc(t: ^testing.T) {
	fake := Fake_Events{ok = false, page = two_row_page()}
	server: Events_Server
	events_request_server(t, &server, &fake)
	text, outcome := events_run(&server, `{ sessionEvents { headRevision } }`)
	testing.expect(t, outcome != .Data, text)
	testing.expect(t, strings.contains(text, "RESOLVER") && strings.contains(text, `"data":null`), text)
	testing.expect(t, !strings.contains(text, "CANARY") && !strings.contains(text, "store") && !strings.contains(text, "headRevision\":\"5"), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.session.read, rs.Read_State.Unavailable)

	// Exercise the mounted resolver directly. Transport discards error values.
	direct_fake := Fake_Events{page = two_row_page()}
	direct: Events_Server
	events_request_server(t, &direct, &direct_fake)
	projections := 0
	direct.projection = mem.Allocator{refusing_projection, &projections}
	args := [2]gql.Field_Value{{"after", gql.v_int(0)}, {"limit", gql.v_int(2)}}
	resolve := direct.schema.schema.queries[0].resolve
	testing.expect(t, rs.rs_check(&direct.session, true))
	value, error := resolve(&direct, events_principal(&direct), .Query, "sessionEvents", gql.v_obj(args[:]), context.allocator)
	testing.expect_value(t, projections, 0)
	testing.expect_value(t, error, gql.Resolver_Error.Failed)
	testing.expect(t, value.kind == .Absent && value.s == "" && value.items == nil && value.fields == nil)
	testing.expect_value(t, direct_fake.calls, 1)
	testing.expect_value(t, direct.reads, 1)
	testing.expect_value(t, direct.session.read, rs.Read_State.Unavailable)
}

// Refuses every allocation and counts the refusals.
refusing_projection :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		(cast(^int)data)^ += 1
		return nil, .Out_Of_Memory
	}
	return nil, .None
}

@(test)
failed_projection_of_a_read_page_is_a_resolver_error_with_null_data :: proc(t: ^testing.T) {
	fake := Fake_Events{ok = true, page = two_row_page()}
	server: Events_Server
	events_request_server(t, &server, &fake)
	refused := 0
	server.projection = mem.Allocator{refusing_projection, &refused}
	text, outcome := events_run(&server, `{ sessionEvents { headRevision } }`)
	testing.expect(t, refused > 0, "the projection did not fail")
	testing.expect(t, outcome != .Data, text)
	testing.expect(t, strings.contains(text, "RESOLVER") && strings.contains(text, `"data":null`), text)
	testing.expect(t, !strings.contains(text, `"headRevision":`), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.session.read, rs.Read_State.Unavailable)
}

@(test)
foreign_principal_and_missing_identity_perform_no_events_read :: proc(t: ^testing.T) {
	fake := Fake_Events{ok = true, page = two_row_page()}
	server: Events_Server
	events_request_server(t, &server, &fake)
	other: u8
	body := `{"query":"{ sessionEvents { headRevision } }"}`
	response, err := events_server_execute_proc(rawptr(&server), rawptr(&other), transmute([]byte)body, runtime_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect(t, err != .None || response.outcome != .Data)
	testing.expect_value(t, fake.calls, 0)
	// Without identification the wrapper refuses the dispatch.
	fake2 := Fake_Events{ok = true, page = two_row_page()}
	server2: Events_Server
	testing.expect(t, events_server_init(&server2, ROOT_SENTINEL, 7, fake_events, &fake2))
	testing.expect(t, rs.rs_prepare(&server2.session, true) && rs.rs_bind(&server2.session, true) && rs.rs_begin(&server2.session))
	_, outcome := events_run(&server2, `{ sessionEvents { headRevision } }`)
	testing.expect(t, outcome != .Data)
	testing.expect_value(t, fake2.calls, 0)
}

@(test)
events_parse_accepts_only_the_exact_opt_in :: proc(t: ^testing.T) {
	opts, help, ok := runtime_serve_parse([]string{"--runtime", "7", "--store", "/r", "--once", "--events"})
	testing.expect(t, ok && !help && opts.events && opts.run_id == 7 && opts.root == "/r")
	opts, _, ok = runtime_serve_parse([]string{"--runtime", "7", "--store", "/r", "--once"})
	testing.expect(t, ok && !opts.events)
	invalid := [?][]string {
		{"--runtime", "7", "--store", "/r", "--once", "--events", "--events"},
		{"--runtime", "7", "--store", "/r", "--events", "--once"},
		{"--runtime", "7", "--store", "/r", "--once", "--event"},
		{"--runtime", "7", "--events", "--store", "/r", "--once"},
		{"--runtime", "7", "--store", "rel", "--once", "--events"},
		{"--runtime", "0", "--store", "/r", "--once", "--events"},
	}
	for form in invalid {
		_, _, valid := runtime_serve_parse(form)
		testing.expectf(t, !valid, "%v parsed", form)
	}
}
