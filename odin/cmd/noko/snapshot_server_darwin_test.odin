#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import runhost "../../runhost"
import rs "../../runtimesession"
import ss "../../sessionsnapshot"
import gql "../../../vendor/odin-graphql/graphql"

// Synthetic confirmed read. It counts calls and records the frozen operands.
Snapshot_Fake :: struct {
	calls:     int,
	root_seen: string,
	id_seen:   u64,
	answer:    runhost.Snapshot_Read,
	hard_exit: ^rs.Runtime_Session, // ends the session during the read when set
}

snapshot_fake_read :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Snapshot_Read {
	fake := cast(^Snapshot_Fake)ctx
	fake.calls += 1
	fake.root_seen, fake.id_seen = root, id
	if fake.hard_exit != nil { _ = rs.rs_hard_exit(fake.hard_exit) }
	return fake.answer
}

SNAPSHOT_ROOT_SENTINEL :: "/CANARY-SNAPSHOT-ROOT/store"
SNAPSHOT_QUERY_BODY :: `{"query":"query($id: String!) { workflowSession(sessionId: $id) }","variables":{"id":"7"}}`
SNAPSHOT_DONE :: `{"parentSessionId":null,"rootSessionId":"7","sessionId":"7","status":"completed"}`

@(private = "file")
snapshot_answer :: proc(cause: ss.Cause = .Succeeded) -> runhost.Snapshot_Read {
	return {outcome = .Confirmed, id = 7, cause = cause}
}

@(private = "file")
snapshot_ready :: proc(t: ^testing.T, server: ^Snapshot_Server, fake: ^Snapshot_Fake, identified := true) {
	testing.expect(t, snapshot_server_init(server, SNAPSHOT_ROOT_SENTINEL, "7", snapshot_fake_read, fake))
	testing.expect(t, snapshot_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	if identified { testing.expect(t, rs.rs_identify(&server.session, true)) }
}

@(private = "file")
snapshot_body :: proc(document: string) -> []byte {
	text := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	return transmute([]byte)text
}

@(private = "file")
Snapshot_Reply :: struct {
	text:    string,
	outcome: gql.Outcome,
	code:    gql.Error_Code,
}

@(private = "file")
snapshot_run :: proc(server: ^Snapshot_Server, body: []byte, limits: gql.Limits, principal: rawptr = nil) -> Snapshot_Reply {
	who := principal if principal != nil else snapshot_principal(server)
	response, err := snapshot_server_execute_proc(rawptr(server), who, body, limits, context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return {outcome = .Rejected} }
	return {strings.clone(string(response.body), context.temp_allocator), response.outcome, response.code}
}

@(test)
snapshot_parsers_accept_only_the_exact_forms :: proc(t: ^testing.T) {
	good := [][]string{
		{"7", "--store", "/s"},
		{"--store", "/s", "7"},
		{"--output", "json", "7", "--store", "/s"},
		{"7", "--output", "jsonl", "--store", "/s"},
		{"--store", "/s", "--output", "json", "7"},
	}
	for tail in good {
		opts, help, ok := snapshot_cli_parse(tail)
		testing.expectf(t, ok && !help && opts.id_text == "7" && opts.root == "/s" && !opts.text, "%v", tail)
	}
	opts, _, ok := snapshot_cli_parse({"18446744073709551615", "--store", "/s", "--output", "text"})
	testing.expect(t, ok && opts.text && opts.id_text == "18446744073709551615")
	for flag in ([]string{"-h", "--help"}) {
		_, help, help_ok := snapshot_cli_parse({flag})
		testing.expect(t, help_ok && help)
		_, serve_help, serve_ok := snapshot_serve_parse({"--session-snapshot", flag})
		testing.expect(t, serve_ok && serve_help)
	}
	bad := [][]string{
		{}, {"7"}, {"--store", "/s"}, {"7", "--store"}, {"7", "7", "--store", "/s"},
		{"0", "--store", "/s"}, {"07", "--store", "/s"}, {"+7", "--store", "/s"}, {" 7", "--store", "/s"},
		{"18446744073709551616", "--store", "/s"}, {"../7", "--store", "/s"}, {"run-7", "--store", "/s"},
		{"7", "--store", "relative"}, {"7", "--store", "/s/"},
		{"7", "--store", "/s", "--store", "/s"},
		{"7", "--store", "/s", "--output"},
		{"7", "--store", "/s", "--output", "yaml"},
		{"--output", "json", "--output", "json", "7"},
		{"7", "--store", "/s", "extra"},
		{"7", "--session-store", "/s"},
		{"7", "--store", "/s", "--include-children"},
		{"--help", "7"},
	}
	for tail in bad {
		_, _, accepted := snapshot_cli_parse(tail)
		testing.expectf(t, !accepted, "%v accepted", tail)
	}
	served, _, served_ok := snapshot_serve_parse({"--session-snapshot", "7", "--store", "/s", "--once", "--allow", "snapshot"})
	testing.expect(t, served_ok && served.id_text == "7" && served.root == "/s")
	serve_bad := [][]string{
		{"--session-snapshot"},
		{"--session-snapshot", "7", "--store", "/s", "--once"},
		{"--session-snapshot", "7", "--store", "/s", "--allow", "snapshot", "--once"},
		{"--session-snapshot", "7", "--once", "--store", "/s", "--allow", "snapshot"},
		{"--session-snapshot", "7", "--store", "/s", "--once", "--allow", "family"},
		{"--session-snapshot", "0", "--store", "/s", "--once", "--allow", "snapshot"},
		{"--session-snapshot", "07", "--store", "/s", "--once", "--allow", "snapshot"},
		{"--session-snapshot", "7", "--store", "s", "--once", "--allow", "snapshot"},
		{"--session-snapshot", "7", "--store", "/s", "--once", "--allow", "snapshot", "--once"},
	}
	for tail in serve_bad {
		_, _, accepted := snapshot_serve_parse(tail)
		testing.expectf(t, !accepted, "%v accepted", tail)
	}
}

@(test)
snapshot_cli_output_bytes_are_exact :: proc(t: ^testing.T) {
	causes := [?]struct{cause: ss.Cause, status: string}{
		{.None, "null"}, {.Succeeded, `"completed"`}, {.Cancelled, `"cancelled"`}, {.Failed, `"failed"`},
		{.Step_Limit, `"failed"`}, {.Timeout, `"failed"`}, {.Stalled, `"failed"`}, {.Ambiguous, `"failed"`},
		{.Exhausted, `"failed"`}, {.Internal, `"failed"`}, {.Out_Of_Memory, `"failed"`},
	}
	for c in causes {
		for text_mode in ([]bool{false, true}) {
			fake := Snapshot_Fake{answer = snapshot_answer(c.cause)}
			server: Snapshot_Server
			testing.expect(t, snapshot_server_init(&server, SNAPSHOT_ROOT_SENTINEL, "7", snapshot_fake_read, &fake))
			out: [SNAPSHOT_OUTPUT_BYTES]u8
			result := snapshot_cli_render(&server, text_mode, out[:], context.allocator)
			want: string
			if text_mode {
				want = strings.concatenate({"parentSessionId: null\nrootSessionId: \"7\"\nsessionId: \"7\"\nstatus: ", c.status, "\n"}, context.temp_allocator)
			} else {
				want = strings.concatenate({`{"parentSessionId":null,"rootSessionId":"7","sessionId":"7","status":`, c.status, "}\n"}, context.temp_allocator)
			}
			testing.expect_value(t, result.code, 0)
			testing.expect(t, !result.to_stderr)
			testing.expect_value(t, string(out[:result.n]), want)
			testing.expect_value(t, fake.calls, 1)
			testing.expect_value(t, fake.root_seen, SNAPSHOT_ROOT_SENTINEL)
			testing.expect_value(t, fake.id_seen, u64(7))
		}
	}
}

@(test)
snapshot_cli_failures_are_fixed_and_typed :: proc(t: ^testing.T) {
	unknown := u8(200)
	cases := [?]struct{answer: runhost.Snapshot_Read, to_stderr: bool, want: string}{
		{{outcome = .Missing}, false, "{\"data\":null,\"errors\":[{\"message\":\"workflowSession failed\",\"extensions\":{\"code\":\"SESSION_NOT_FOUND\"}}]}\n"},
		{{outcome = .Failed}, false, "{\"data\":null,\"errors\":[{\"message\":\"workflowSession failed\",\"extensions\":{\"code\":\"SESSION_STORE_ERROR\"}}]}\n"},
		// A confirmed answer for another run is never published.
		{{outcome = .Confirmed, id = 8, cause = .Succeeded}, true, "snapshot unavailable\n"},
		{{outcome = .Confirmed, id = 7, cause = ss.Cause(unknown)}, true, "snapshot unavailable\n"},
	}
	for c in cases {
		for text_mode in ([]bool{false, true}) {
			fake := Snapshot_Fake{answer = c.answer}
			server: Snapshot_Server
			testing.expect(t, snapshot_server_init(&server, SNAPSHOT_ROOT_SENTINEL, "7", snapshot_fake_read, &fake))
			out: [SNAPSHOT_OUTPUT_BYTES]u8
			result := snapshot_cli_render(&server, text_mode, out[:], context.allocator)
			testing.expect_value(t, result.code, 1)
			testing.expect_value(t, result.to_stderr, c.to_stderr)
			testing.expect_value(t, string(out[:result.n]), c.want)
			testing.expect_value(t, fake.calls, 1)
		}
	}
}

@(test)
snapshot_rejected_requests_perform_no_read :: proc(t: ^testing.T) {
	cases := [?]struct{document: string, code: gql.Error_Code}{
		{`{ workflowSession(sessionId: \"8\") }`, .Forbidden},
		{`{ workflowSession(sessionId: \"07\") }`, .Forbidden},
		{`{ workflowSession(sessionId: \"7 \") }`, .Forbidden},
		{`{ workflowSession(sessionId: \"8\") @skip(if: true) }`, .Forbidden},
		{`{ a: workflowSession(sessionId: \"7\") b: workflowSession(sessionId: \"7\") }`, .Resource_Limit},
		{`{ workflowSession(sessionId: \"7\") workflowSession(sessionId: \"7\") }`, .Resource_Limit},
		{`{ sessionStatus { sessionId } }`, .Unknown_Field},
		{`{ workflowSessions }`, .Unknown_Field},
		{`{ workflowSession(sessionId: \"7\") { status } }`, .Validation},
		{`mutation { workflowSession(sessionId: \"7\") }`, .Unknown_Field},
		{`query A { workflowSession(sessionId: \"7\") } query B { workflowSession(sessionId: \"7\") }`, .Operation_Selection},
	}
	for c in cases {
		fake := Snapshot_Fake{answer = snapshot_answer()}
		server: Snapshot_Server
		snapshot_ready(t, &server, &fake)
		reply := snapshot_run(&server, snapshot_body(c.document), runtime_limits())
		testing.expectf(t, reply.outcome != .Data && reply.code == c.code, "%s: %v %s", c.document, reply.code, reply.text)
		testing.expect_value(t, fake.calls, 0)
		testing.expect(t, !strings.contains(reply.text, "CANARY") && !strings.contains(reply.text, "rootSessionId"), reply.text)
	}
	// Shapes whose exact engine code is not part of this contract still read nothing.
	documents := [?]string{
		`{ workflowSession }`,
		`{ workflowSession(sessionId: 7) }`,
		`{ workflowSession(sessionId: null) }`,
		`{ workflowSession(sessionId: \"7\", sessionId: \"7\") }`,
		`{ workflowSession(sessionId: \"7\", owner: \"x\") }`,
		`{ ...F } fragment F on Query { ...F }`,
		`query($id: String!) { workflowSession(sessionId: $id) }`,
		`{ __schema { types { name } } }`,
		`subscription { workflowSession(sessionId: \"7\") }`,
		`{ workflowSession(sessionId: \"7\")`,
		``,
		`{ a: workflowSession(sessionId: \"7\") b: sessionStatus { sessionId } }`,
		`{ b: sessionStatus { sessionId } a: workflowSession(sessionId: \"7\") }`,
		`{ a: workflowSession(sessionId: \"7\") b: workflowSessions }`,
		`{ b: workflowSessions a: workflowSession(sessionId: \"7\") }`,
	}
	for document in documents {
		fake := Snapshot_Fake{answer = snapshot_answer()}
		server: Snapshot_Server
		snapshot_ready(t, &server, &fake)
		reply := snapshot_run(&server, snapshot_body(document), runtime_limits())
		testing.expectf(t, reply.outcome != .Data, "%s: %s", document, reply.text)
		testing.expect_value(t, fake.calls, 0)
		testing.expect(t, !strings.contains(reply.text, "CANARY") && !strings.contains(reply.text, "rootSessionId"), reply.text)
	}
	// Wrong variables and a wrong operation name read nothing.
	bodies := [?]string{
		`{"query":"query($id: String!) { workflowSession(sessionId: $id) }","variables":{"id":"8"}}`,
		`{"query":"query($id: String!) { workflowSession(sessionId: $id) }","variables":{"id":7}}`,
		`{"query":"query($id: String!) { workflowSession(sessionId: $id) }","variables":{"id":null}}`,
		`{"query":"query($id: String!) { workflowSession(sessionId: $id) }","variables":{"other":"7"}}`,
		`{"query":"query($id: String!) { workflowSession(sessionId: $id) }","variables":{}}`,
		`{"query":"query A { workflowSession(sessionId: \"7\") }","operationName":"B"}`,
	}
	for body in bodies {
		fake := Snapshot_Fake{answer = snapshot_answer()}
		server: Snapshot_Server
		snapshot_ready(t, &server, &fake)
		reply := snapshot_run(&server, transmute([]byte)string(body), runtime_limits())
		testing.expectf(t, reply.outcome != .Data, "%s: %s", body, reply.text)
		testing.expect_value(t, fake.calls, 0)
		testing.expect(t, !strings.contains(reply.text, "rootSessionId"), reply.text)
	}
}

@(test)
snapshot_admitted_shapes_read_once_and_skips_read_nothing :: proc(t: ^testing.T) {
	cases := [?]struct{body, want: string, reads: int}{
		{SNAPSHOT_QUERY_BODY, `{"data":{"workflowSession":{"parentSessionId":null,"rootSessionId":"7","sessionId":"7","status":"completed"}}}`, 1},
		{`{"query":"{ a: workflowSession(sessionId: \"7\") }"}`, `{"data":{"a":` + SNAPSHOT_DONE + `}}`, 1},
		{`{"query":"{ ...F } fragment F on Query { workflowSession(sessionId: \"7\") }"}`, `{"data":{"workflowSession":` + SNAPSHOT_DONE + `}}`, 1},
		{`{"query":"query($id: String = \"7\") { workflowSession(sessionId: $id) }"}`, `{"data":{"workflowSession":` + SNAPSHOT_DONE + `}}`, 1},
		{`{"query":"{ workflowSession(sessionId: \"7\") @skip(if: true) }"}`, `{"data":{}}`, 0},
	}
	for c in cases {
		fake := Snapshot_Fake{answer = snapshot_answer()}
		server: Snapshot_Server
		snapshot_ready(t, &server, &fake)
		reply := snapshot_run(&server, transmute([]byte)string(c.body), runtime_limits())
		testing.expect_value(t, reply.outcome, gql.Outcome.Data)
		testing.expect_value(t, reply.text, c.want)
		testing.expect_value(t, fake.calls, c.reads)
		// A replay on the same reservation never reads again.
		_ = snapshot_run(&server, transmute([]byte)string(SNAPSHOT_QUERY_BODY), runtime_limits())
		testing.expect_value(t, fake.calls, 1)
	}
}

@(test)
snapshot_foreign_or_altered_authority_performs_no_read :: proc(t: ^testing.T) {
	Change :: enum {Principal, Identity, Root, Id, Id_Text, Owner, Grant, Session, Retired}
	for change in Change {
		fake := Snapshot_Fake{answer = snapshot_answer()}
		server, other: Snapshot_Server
		snapshot_ready(t, &server, &fake, change != .Identity)
		principal := snapshot_principal(&server)
		switch change {
		case .Principal: principal = rawptr(&other.principal)
		case .Identity:
		case .Root: server.root = "/another"
		case .Id: server.id = 8
		case .Id_Text: server.id_text = "8"
		case .Owner: server.owner += 1
		case .Grant: server.granted = false
		case .Session: server.tuple.session = &other.session
		case .Retired: testing.expect(t, rs.rs_finish(&server.session, true))
		}
		reply := snapshot_run(&server, transmute([]byte)string(SNAPSHOT_QUERY_BODY), runtime_limits(), principal)
		testing.expectf(t, reply.outcome != .Data, "%v: %s", change, reply.text)
		testing.expectf(t, fake.calls == 0, "%v read %d times", change, fake.calls)
		want := gql.Error_Code.Unauthenticated if change == .Principal else gql.Error_Code.Forbidden
		testing.expect_value(t, reply.code, want)
	}
}

@(test)
snapshot_limits_are_exact :: proc(t: ^testing.T) {
	testing.expect_value(t, runtime_limits().root_fields, 1)
	body := string(SNAPSHOT_QUERY_BODY)
	document := "query($id: String!) { workflowSession(sessionId: $id) }"
	Bound :: enum {Body, Document, Tokens, Projected}
	for bound in Bound {
		least := 0
		for n in 1 ..= 256 {
			limits := runtime_limits()
			switch bound {
			case .Body: limits.body_bytes = n
			case .Document: limits.document_bytes = n
			case .Tokens: limits.tokens = n
			case .Projected: limits.projected_nodes = n
			}
			fake := Snapshot_Fake{answer = snapshot_answer()}
			server: Snapshot_Server
			snapshot_ready(t, &server, &fake)
			reply := snapshot_run(&server, transmute([]byte)body, limits)
			if reply.outcome == .Data {
				least = n
				break
			}
			testing.expectf(t, !strings.contains(reply.text, "rootSessionId"), "%v %d: %s", bound, n, reply.text)
			if bound != .Projected { testing.expect_value(t, fake.calls, 0) }
		}
		testing.expectf(t, least > 1, "%v bound %d", bound, least)
		if bound == .Body { testing.expect_value(t, least, len(body)) }
		if bound == .Document { testing.expect_value(t, least, len(document)) }
	}

	// Reduced budgets, one at a time. The root count is raised so it cannot
	// be the reason for a refusal.
	Shape :: enum {Depth, Selections, Aliases, Fragments}
	shapes := [Shape]string{
		.Depth = `{ workflowSession(sessionId: \"7\") { a { b } } }`,
		.Selections = `{ workflowSession(sessionId: \"7\") workflowSession(sessionId: \"7\") }`,
		.Aliases = `{ a: workflowSession(sessionId: \"7\") b: workflowSession(sessionId: \"7\") }`,
		.Fragments = `{ ...F ...G } fragment F on Query { workflowSession(sessionId: \"7\") } fragment G on Query { workflowSession(sessionId: \"7\") }`,
	}
	for text, shape in shapes {
		limits := runtime_limits()
		limits.root_fields = 8
		switch shape {
		case .Depth: limits.depth = 1
		case .Selections: limits.selections = 1
		case .Aliases: limits.aliases = 1
		case .Fragments: limits.fragment_expansions = 1
		}
		fake := Snapshot_Fake{answer = snapshot_answer()}
		server: Snapshot_Server
		snapshot_ready(t, &server, &fake)
		reply := snapshot_run(&server, snapshot_body(text), limits)
		testing.expectf(t, reply.outcome != .Data && reply.code == .Resource_Limit, "%v: %v %s", shape, reply.code, reply.text)
		testing.expect_value(t, fake.calls, 0)
	}

	// A result budget can only fail after the one read. Nothing is released.
	limits := runtime_limits()
	limits.result_nodes = 1
	fake := Snapshot_Fake{answer = snapshot_answer()}
	server: Snapshot_Server
	snapshot_ready(t, &server, &fake)
	reply := snapshot_run(&server, transmute([]byte)body, limits)
	testing.expectf(t, reply.outcome != .Data && reply.code == .Resource_Limit, "result nodes: %v %s", reply.code, reply.text)
	testing.expect(t, !strings.contains(reply.text, "rootSessionId"), reply.text)
	testing.expect_value(t, fake.calls, 1)
}

// Fails the nth allocation made through it, or every allocation of one size.
// Zero disables either rule.
@(private = "file")
Snapshot_Failer :: struct {
	backing:   mem.Allocator,
	fail_at:   int,
	fail_size: int,
	requests:  int,
	hits:      int,
}

@(private = "file")
snapshot_failer_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Snapshot_Failer)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		f.requests += 1
		if f.requests == f.fail_at || size == f.fail_size {
			f.hits += 1
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

// The resolver is called with its own arena, so every allocation this feature
// owns is counted and failed in turn. The pinned parser does not tolerate a
// failed token buffer, so engine allocations are not injected.
@(test)
snapshot_allocation_failure_publishes_nothing :: proc(t: ^testing.T) {
	OWNED :: 2 // the decimal ID and the field array
	for fail_at in 0 ..= OWNED {
		fake := Snapshot_Fake{answer = snapshot_answer()}
		server: Snapshot_Server
		snapshot_ready(t, &server, &fake)
		testing.expect(t, rs.rs_check(&server.session, true))
		arguments := [1]gql.Field_Value{{name = ss.ARGUMENT, value = gql.v_str("7")}}
		failer := Snapshot_Failer{backing = context.temp_allocator, fail_at = fail_at}
		arena := mem.Allocator{procedure = snapshot_failer_proc, data = &failer}
		value, err := server.schema.queries[0].resolve(rawptr(&server), snapshot_principal(&server), .Query, ss.FIELD, gql.v_obj(arguments[:]), arena)
		testing.expect_value(t, fake.calls, 1)
		if fail_at == 0 {
			testing.expect_value(t, failer.requests, OWNED)
			testing.expect_value(t, err, gql.Resolver_Error.None)
			testing.expect_value(t, value.kind, gql.Value_Kind.Object)
			testing.expect_value(t, len(value.fields), 4)
		} else {
			testing.expect_value(t, err, gql.Resolver_Error.Failed)
			testing.expect_value(t, value.kind, gql.Value_Kind.Absent)
			testing.expect_value(t, len(value.fields), 0)
			testing.expect_value(t, server.session.read, rs.Read_State.Unavailable)
		}
	}

	// Through the engine the field array is large enough to reach the backing
	// allocator. The command then publishes nothing.
	fake := Snapshot_Fake{answer = snapshot_answer()}
	server: Snapshot_Server
	testing.expect(t, snapshot_server_init(&server, SNAPSHOT_ROOT_SENTINEL, "7", snapshot_fake_read, &fake))
	failer := Snapshot_Failer{backing = context.allocator, fail_size = 4 * size_of(gql.Field_Value)}
	out: [SNAPSHOT_OUTPUT_BYTES]u8
	result := snapshot_cli_render(&server, false, out[:], mem.Allocator{procedure = snapshot_failer_proc, data = &failer})
	testing.expect(t, failer.hits > 0)
	testing.expect_value(t, result.code, 1)
	testing.expect(t, result.to_stderr)
	testing.expect_value(t, string(out[:result.n]), "snapshot unavailable\n")
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.session.read, rs.Read_State.Unavailable)
}

@(test)
snapshot_failed_settlement_publishes_nothing :: proc(t: ^testing.T) {
	fake := Snapshot_Fake{answer = snapshot_answer()}
	server: Snapshot_Server
	snapshot_ready(t, &server, &fake)
	fake.hard_exit = &server.session
	reply := snapshot_run(&server, transmute([]byte)string(SNAPSHOT_QUERY_BODY), runtime_limits())
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, reply.code, gql.Error_Code.Resolver)
	testing.expect(t, reply.outcome != .Data && !strings.contains(reply.text, "rootSessionId"), reply.text)
}
