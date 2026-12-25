#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import runhost "../../runhost"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

// Synthetic store read: counts calls at the resolver boundary and records the
// operands the host passed, which come from launch arguments only.
Fake_Read :: struct {
	calls:     int,
	root_seen: string,
	id_seen:   u64,
	status:    runhost.Session_Status,
	ok:        bool,
}

fake_read :: proc(ctx: rawptr, root: string, id: u64) -> (runhost.Session_Status, bool) {
	fake := cast(^Fake_Read)ctx
	fake.calls += 1
	fake.root_seen, fake.id_seen = root, id
	return fake.status, fake.ok
}

ROOT_SENTINEL :: "/CANARY-ROOT-SENTINEL/store"

// A server driven to the point where the transport has authenticated a
// request: begin and identify happened, admission is up to the engine.
@(private = "file")
request_server :: proc(t: ^testing.T, server: ^Runtime_Server, fake: ^Fake_Read, identified := true) {
	testing.expect(t, runtime_server_init(server, ROOT_SENTINEL, 7, fake_read, fake))
	testing.expect(t, runtime_server_mount_ok(server))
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
run :: proc(server: ^Runtime_Server, body: []byte, principal: rawptr = nil) -> (text: string, outcome: gql.Outcome) {
	who := principal if principal != nil else runtime_principal(server)
	response, err := runtime_server_execute_proc(rawptr(server), who, body, runtime_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

STATUS_QUERY :: `{ sessionStatus { sessionId revision terminal { cause } } }`

@(test)
confirmed_nonterminal_receipt_has_null_terminal :: proc(t: ^testing.T) {
	fake := Fake_Read{status = {session_id = 7, revision = 3}, ok = true}
	server: Runtime_Server
	request_server(t, &server, &fake)
	text, outcome := run(&server, query_body(STATUS_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"sessionId":"7"`) && strings.contains(text, `"revision":"3"`) && strings.contains(text, `"terminal":null`), text)
	testing.expect(t, !strings.contains(text, "errors"), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.root_seen, ROOT_SENTINEL)
	testing.expect_value(t, fake.id_seen, u64(7))
	testing.expect_value(t, server.session.read, rs.Read_State.Succeeded)
	testing.expect(t, rs.rs_finish(&server.session, true))
}

@(test)
confirmed_terminal_receipt_exposes_only_the_cause :: proc(t: ^testing.T) {
	fake := Fake_Read{status = {session_id = 18446744073709551615, revision = 12, terminal = true, cause = "step_limit"}, ok = true}
	server: Runtime_Server
	request_server(t, &server, &fake)
	text, outcome := run(&server, query_body(STATUS_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"sessionId":"18446744073709551615"`) && strings.contains(text, `"terminal":{"cause":"step_limit"}`), text)
	testing.expect_value(t, fake.calls, 1)
}

@(test)
unavailable_receipt_is_a_resolver_error_with_null_data :: proc(t: ^testing.T) {
	fake := Fake_Read{ok = false}
	server: Runtime_Server
	request_server(t, &server, &fake)
	text, outcome := run(&server, query_body(STATUS_QUERY))
	testing.expect(t, outcome != .Data, text)
	testing.expect(t, strings.contains(text, "RESOLVER") && strings.contains(text, `"data":null`), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.session.read, rs.Read_State.Unavailable)
	// No store, request or path bytes in the diagnostic.
	testing.expect(t, !strings.contains(text, "CANARY") && !strings.contains(text, "store"), text)
}

// Each refused request reads nothing: zero resolver reads for every rejection.
@(test)
rejected_requests_perform_no_read :: proc(t: ^testing.T) {
	documents := [?]string {
		`mutation { sessionStatus { sessionId } }`,
		`{ sessions { sessionId } }`,
		`{ sessionStatus(id: 8) { sessionId } }`,
		`{ sessionStatus(runId: \"9\") { sessionId } }`,
		`{ sessionStatus { sessionId steps } }`,
		`{ sessionStatus { terminal { decisive } } }`,
		`{ a: sessionStatus { sessionId } b: sessionStatus { revision } }`,
		`{ sessionStatus { sessionId } sessionStatus { revision } }`,
		`{ sessionStatus }`,
		`{ sessionStatus { sessionId }`,
		`query A { sessionStatus { sessionId } } query B { sessionStatus { sessionId } }`,
		`{ __schema { types { name } } }`,
		`subscription { sessionStatus { sessionId } }`,
		``,
	}
	for document in documents {
		fake := Fake_Read{status = {session_id = 7, revision = 3}, ok = true}
		server: Runtime_Server
		request_server(t, &server, &fake)
		text, outcome := run(&server, query_body(document))
		testing.expectf(t, outcome != .Data, "%q returned data: %s", document, text)
		testing.expectf(t, fake.calls == 0, "%q read the store %d times", document, fake.calls)
		testing.expectf(t, server.session.read == .Idle && server.session.base.dispatches == 0, "%q moved the read state", document)
	}
}

@(test)
malformed_oversized_and_variable_bodies_perform_no_read :: proc(t: ^testing.T) {
	bodies := [4][]byte{
		transmute([]byte)string(`not json`),
		transmute([]byte)string(`{"query":42}`),
		transmute([]byte)string(`{"query":"{ sessionStatus { sessionId } }","variables":{"x":1},"extra":true}`),
		query_body(strings.concatenate({STATUS_QUERY, strings.repeat(" ", 8200, context.temp_allocator)}, context.temp_allocator)),
	}
	for body in bodies {
		fake := Fake_Read{status = {session_id = 7, revision = 3}, ok = true}
		server: Runtime_Server
		request_server(t, &server, &fake)
		text, outcome := run(&server, body)
		testing.expectf(t, outcome != .Data && fake.calls == 0, "body read the store or answered data: %s", text)
	}
}

@(test)
foreign_principal_and_missing_identity_perform_no_read :: proc(t: ^testing.T) {
	fake := Fake_Read{status = {session_id = 7, revision = 3}, ok = true}
	server: Runtime_Server
	request_server(t, &server, &fake)
	other: u8
	text, outcome := run(&server, query_body(STATUS_QUERY), rawptr(&other))
	testing.expect(t, outcome != .Data && strings.contains(text, "UNAUTHENTICATED"), text)
	testing.expect_value(t, fake.calls, 0)
	// A request the wrapper never identified cannot be admitted or dispatched.
	fake2 := Fake_Read{status = {session_id = 7, revision = 3}, ok = true}
	unidentified: Runtime_Server
	request_server(t, &unidentified, &fake2, identified = false)
	text, outcome = run(&unidentified, query_body(STATUS_QUERY))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, fake2.calls, 0)
	testing.expect_value(t, unidentified.session.base.dispatches, 0)
}

@(test)
at_most_one_read_per_session :: proc(t: ^testing.T) {
	fake := Fake_Read{status = {session_id = 7, revision = 3}, ok = true}
	server: Runtime_Server
	request_server(t, &server, &fake)
	_, first := run(&server, query_body(STATUS_QUERY))
	testing.expect_value(t, first, gql.Outcome.Data)
	// Same session, same borrow: admission is already used and dispatch is refused.
	text, second := run(&server, query_body(STATUS_QUERY))
	testing.expect_value(t, fake.calls, 1)
	testing.expect(t, second != .Data, text)
	testing.expect_value(t, server.session.base.dispatches, 1)
	testing.expect(t, rs.rs_finish(&server.session, true))
	// After finish the single attempt is spent; nothing reads again.
	third_text, third := run(&server, query_body(STATUS_QUERY))
	testing.expect_value(t, fake.calls, 1)
	testing.expect(t, third != .Data, third_text)
	testing.expect(t, !rs.rs_begin(&server.session))
}

// Fails only the projection's field-array allocation. The pinned parser does
// not tolerate a failed token buffer, so a blanket failing allocator would
// crash inside vendor code instead of exercising the receipt projection.
Projection_Failer :: struct {
	backing: mem.Allocator,
	hits:    int,
}

projection_failer_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Projection_Failer)data
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == 3 * size_of(gql.Field_Value) {
		f.hits += 1
		return nil, .Out_Of_Memory
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
allocation_failure_never_reports_a_receipt :: proc(t: ^testing.T) {
	fake := Fake_Read{status = {session_id = 7, revision = 3}, ok = true}
	server: Runtime_Server
	request_server(t, &server, &fake)
	failer := Projection_Failer{backing = context.allocator}
	allocator := mem.Allocator{procedure = projection_failer_proc, data = &failer}
	response, err := runtime_server_execute_proc(rawptr(&server), runtime_principal(&server), query_body(STATUS_QUERY), runtime_limits(), allocator)
	defer gql.destroy_response(&response, allocator)
	testing.expect(t, failer.hits > 0)
	testing.expect(t, err != .None || response.outcome != .Data)
	testing.expect(t, !strings.contains(string(response.body), "sessionId"))
	testing.expect(t, fake.calls <= 1)
}

@(test)
limits_allow_exactly_one_root_field :: proc(t: ^testing.T) {
	limits := runtime_limits()
	testing.expect_value(t, limits.root_fields, 1)
	testing.expect_value(t, limits.body_bytes, 32768)
	testing.expect_value(t, limits.document_bytes, 8192)
	testing.expect_value(t, limits.response_bytes, 65536)
}
