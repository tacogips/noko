#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import runhost "../../runhost"
import rs "../../runtimesession"
import sv "../../sessionview"
import gql "../../../vendor/odin-graphql/graphql"

// Synthetic report read: counts calls at the resolver boundary.
Activity_Fake :: struct {
	calls:  int,
	id:     u64,
	report: runhost.Activity_Report,
}

activity_fake_read :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Activity_Report {
	fake := cast(^Activity_Fake)ctx
	fake.calls += 1
	fake.id = id
	return fake.report
}

ACTIVITY_ROOT_SENTINEL :: "/CANARY-ACTIVITY-ROOT/store"

// The independent expected progress object of the synthetic report.
ACTIVITY_PROGRESS_ORACLE :: `{"sessionId":"9","revision":"4","terminal":"succeeded","status":"succeeded","engine":{"engineRevision":"2","attempts":"1","receipts":"1","allowanceUsed":"0","allowanceLeft":"1"},"latestBackendEventAgeMs":2147483648,"parentSessionId":null,"workflowId":null,"previousStatus":null,"failureKind":null,"currentStep":null,"currentStage":null,"newExecutionCount":null,"effectiveStepBudget":null,"gateVisitCounts":null,"activeBackend":null,"createdAt":null,"updatedAt":null}`

activity_sample :: proc() -> runhost.Activity_Report {
	return {
		code = .Ok, age_known = true, age_ms = 2147483648, activity = .Stalled_Suspect,
		view = {
			id = 9, revision = 4, terminal = "succeeded", has_engine = true, engine_revision = 2,
			attempts = 1, receipts = 1, allowance_used = 0, allowance_left = 1,
		},
	}
}

@(private = "file")
activity_request :: proc(t: ^testing.T, server: ^Activity_Server, fake: ^Activity_Fake, grant: sv.Activity_Grant) {
	testing.expect(t, activity_server_init(server, ACTIVITY_ROOT_SENTINEL, 9, grant, activity_fake_read, fake))
	testing.expect(t, activity_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
}

@(private = "file")
activity_run :: proc(server: ^Activity_Server, body: string, principal: rawptr = nil, allocator := context.allocator) -> (text: string, outcome: gql.Outcome, code: gql.Error_Code) {
	who := principal if principal != nil else activity_principal(server)
	response, err := activity_server_execute_proc(rawptr(server), who, transmute([]byte)body, runtime_limits(), allocator)
	defer gql.destroy_response(&response, allocator)
	if err != .None { return "", .Rejected, .Internal }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome, response.code
}

@(private = "file")
health_body :: proc(document: string, id := "9") -> string {
	return strings.concatenate({`{"query":"`, document, `","variables":{"id":"`, id, `"}}`}, context.temp_allocator)
}

@(private = "file")
plain_body :: proc(document: string) -> string {
	return strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
}

@(test)
activity_parse_accepts_only_the_exact_forms :: proc(t: ^testing.T) {
	opts, help, ok := activity_parse({"9", "--store", "/s"})
	testing.expect(t, ok && !help && opts.run_id == 9 && opts.root == "/s" && !opts.text)
	opts, _, ok = activity_parse({"18446744073709551615", "--store", "/s", "--output", "text"})
	testing.expect(t, ok && opts.run_id == max(u64) && opts.text)
	_, help, ok = activity_parse({"--help"})
	testing.expect(t, ok && help)
	bad := [][]string {
		{}, {"9"}, {"9", "--store"}, {"0", "--store", "/s"}, {"09", "--store", "/s"}, {"+9", "--store", "/s"},
		{"-9", "--store", "/s"}, {"18446744073709551616", "--store", "/s"}, {"owner-a", "--store", "/s"},
		{"9", "--store", "relative"}, {"9", "--store", "/s", "--output"}, {"9", "--store", "/s", "--output", "yaml"},
		{"9", "--store", "/s", "--include-children"}, {"9", "--store", "/s", "--output", "json", "extra"},
		{"--store", "/s", "9"}, {"--help", "9"},
	}
	for tail in bad {
		_, _, good := activity_parse(tail)
		testing.expectf(t, !good, "%v accepted", tail)
	}
	serve, _, served := activity_serve_parse({"--session-activity", "9", "--store", "/s", "--once", "--allow", "health"})
	testing.expect(t, served && serve.run_id == 9 && serve.grant == .Health)
	for tail in ([][]string{
		{"--session-activity", "9", "--store", "/s", "--once", "--allow", "family"},
		{"--session-activity", "9", "--store", "/s", "--once", "--allow", "health", "--allow", "progress"},
		{"--session-activity", "9", "--store", "/s", "--allow", "health", "--once"},
		{"--session-views", "9", "--store", "/s", "--once", "--allow", "health"},
	}) {
		_, _, good := activity_serve_parse(tail)
		testing.expectf(t, !good, "%v accepted", tail)
	}
}

@(test)
activity_health_and_progress_share_the_eighteen_keys :: proc(t: ^testing.T) {
	fake := Activity_Fake{report = activity_sample()}
	server: Activity_Server
	activity_request(t, &server, &fake, .Health)
	text, outcome, _ := activity_run(&server, health_body(ACTIVITY_HEALTH_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	want := strings.concatenate({`{"data":{"sessionHealth":{"sessionId":"9","backendActivity":"stalled-suspect","progress":`, ACTIVITY_PROGRESS_ORACLE, `}}}`}, context.temp_allocator)
	testing.expect_value(t, text, want)
	testing.expect(t, fake.calls == 1 && fake.id == 9 && server.reads == 1)

	server = {}
	fake.calls = 0
	activity_request(t, &server, &fake, .Progress)
	text, outcome, _ = activity_run(&server, plain_body(ACTIVITY_PROGRESS_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	value, found := activity_field_value(.Progress, text)
	testing.expect(t, found, text)
	testing.expect_value(t, value, ACTIVITY_PROGRESS_ORACLE)
	testing.expect_value(t, fake.calls, 1)
}

@(test)
activity_literal_and_aliased_health_arguments :: proc(t: ^testing.T) {
	fake := Activity_Fake{report = activity_sample()}
	server: Activity_Server
	activity_request(t, &server, &fake, .Health)
	text, outcome, _ := activity_run(&server, plain_body(`{ h: sessionHealth(sessionId: \"9\") }`))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.has_prefix(text, `{"data":{"h":{"sessionId":"9"`), text)
	testing.expect_value(t, fake.calls, 1)
}

@(test)
activity_denials_perform_no_read :: proc(t: ^testing.T) {
	// Every other string is the same FORBIDDEN answer and discloses nothing.
	first := ""
	for id in ([]string{"8", "10", "09", "0", "owner-a", "", "18446744073709551616"}) {
		fake := Activity_Fake{report = activity_sample()}
		server: Activity_Server
		activity_request(t, &server, &fake, .Health)
		text, _, code := activity_run(&server, health_body(ACTIVITY_HEALTH_QUERY, id))
		testing.expect_value(t, code, gql.Error_Code.Forbidden)
		testing.expect_value(t, fake.calls, 0)
		if first == "" { first = text }
		testing.expect_value(t, text, first)
	}
	Case :: struct {
		grant: sv.Activity_Grant,
		body:  string,
	}
	cases := [?]Case{
		{.Health, plain_body(ACTIVITY_PROGRESS_QUERY)},
		{.Progress, health_body(ACTIVITY_HEALTH_QUERY)},
		{.Health, plain_body(`{ sessionHealth }`)},
		{.Health, plain_body(`{ sessionHealth(sessionId: 9) }`)},
		{.Health, plain_body(`{ sessionHealth(sessionId: \"9\", other: 1) }`)},
		{.Health, plain_body(`{ a: sessionHealth(sessionId: \"9\") b: sessionHealth(sessionId: \"9\") }`)},
		{.Health, plain_body(`mutation { sessionHealth(sessionId: \"9\") }`)},
		{.Progress, plain_body(`{ sessionProgress(sessionId: \"9\") { code } }`)},
		{.Progress, plain_body(`{ sessionProgress { code view { digest } } }`)},
		{.Progress, plain_body(`{ sessionFamily { code } }`)},
		{.Health, health_body(`query($id: String!) { sessionHealth(sessionId: $id) @skip(if: true) }`)},
	}
	for c in cases {
		fake := Activity_Fake{report = activity_sample()}
		server: Activity_Server
		activity_request(t, &server, &fake, c.grant)
		text, _, _ := activity_run(&server, c.body)
		testing.expectf(t, !strings.contains(text, `"sessionId":"`), "%s: %s", c.body, text)
		testing.expect_value(t, fake.calls, 0)
	}
	// A foreign principal is unauthenticated and reads nothing.
	fake := Activity_Fake{report = activity_sample()}
	server: Activity_Server
	activity_request(t, &server, &fake, .Health)
	other: u8
	_, _, code := activity_run(&server, health_body(ACTIVITY_HEALTH_QUERY), rawptr(&other))
	testing.expect_value(t, code, gql.Error_Code.Unauthenticated)
	testing.expect_value(t, fake.calls, 0)
}

@(test)
activity_altered_tuple_is_refused_before_any_read :: proc(t: ^testing.T) {
	for change in 0 ..< 3 {
		fake := Activity_Fake{report = activity_sample()}
		server: Activity_Server
		activity_request(t, &server, &fake, .Health)
		switch change {
		case 0: server.run_id = 10
		case 1: server.root = "/elsewhere"
		case 2: server.grant = .Progress
		}
		text, _, _ := activity_run(&server, health_body(ACTIVITY_HEALTH_QUERY))
		testing.expect(t, !strings.contains(text, `"backendActivity"`), text)
		testing.expect_value(t, fake.calls, 0)
	}
}

@(test)
activity_refused_reads_publish_only_typed_outcomes :: proc(t: ^testing.T) {
	for code in ([]sv.Code{.Missing, .Corrupt, .Mixed, .Stale, .Unmonitored, .Policy, .Unsupported, .Limit, .IO}) {
		fake := Activity_Fake{report = {code = code}}
		server: Activity_Server
		activity_request(t, &server, &fake, .Health)
		text, _, wire := activity_run(&server, health_body(ACTIVITY_HEALTH_QUERY))
		testing.expect_value(t, wire, gql.Error_Code.Resolver)
		testing.expect(t, strings.contains(text, `"data":null`) && !strings.contains(text, sv.code_name(code) if code != .IO else "CANARY"), text)
		testing.expect_value(t, fake.calls, 1)

		server = {}
		fake.calls = 0
		activity_request(t, &server, &fake, .Progress)
		text, _, _ = activity_run(&server, plain_body(`{ sessionProgress { code view { sessionId } } }`))
		want := strings.concatenate({`{"data":{"sessionProgress":{"code":"`, sv.code_name(code), `","view":null}}}`}, context.temp_allocator)
		testing.expect_value(t, text, want)
		testing.expect_value(t, fake.calls, 1)
	}
	head, detail := activity_category({code = .Missing, absent = true})
	testing.expect(t, head == "SESSION_NOT_FOUND" && detail == "")
	head, detail = activity_category({code = .Unmonitored})
	testing.expect(t, head == "SESSION_STORE_ERROR" && detail == "UNMONITORED")
}

@(test)
activity_absent_run_is_not_found_only_after_a_live_settlement :: proc(t: ^testing.T) {
	bare := health_body(ACTIVITY_HEALTH_QUERY)
	typed := health_body(`query($id: String!) { sessionHealth(sessionId: $id) { sessionId } }`)
	for body in ([]string{bare, typed}) {
		fake := Activity_Fake{report = {code = .Missing, absent = true}}
		server: Activity_Server
		activity_request(t, &server, &fake, .Health)
		text, _, _ := activity_run(&server, body)
		testing.expect_value(t, text, ACTIVITY_NOT_FOUND)
		testing.expect_value(t, fake.calls, 1)
	}
	// The same report on a session that ends during the read stays unavailable.
	server: Activity_Server
	activity_request(t, &server, nil, .Health)
	server.read, server.read_ctx = activity_revoking_absent_read, rawptr(&server)
	text, _, code := activity_run(&server, bare)
	testing.expect_value(t, server.reads, 1)
	testing.expect_value(t, code, gql.Error_Code.Resolver)
	testing.expect(t, !strings.contains(text, "SESSION_NOT_FOUND"), text)
}

activity_revoking_absent_read :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Activity_Report {
	server := cast(^Activity_Server)ctx
	_ = rs.rs_hard_exit(&server.session)
	return {code = .Missing, absent = true}
}

// The typed object holds the six durable keys and rejects the other twelve
// before any read. The bare document keeps all eighteen.
@(test)
activity_typed_health_selects_only_durable_keys :: proc(t: ^testing.T) {
	fake := Activity_Fake{report = activity_sample()}
	server: Activity_Server
	activity_request(t, &server, &fake, .Health)
	text, outcome, _ := activity_run(&server, health_body(
		`query($id: String!) { sessionHealth(sessionId: $id) { backendActivity progress { sessionId revision terminal status engine { attempts } latestBackendEventAgeMs } } }`,
	))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text,
		`{"data":{"sessionHealth":{"backendActivity":"stalled-suspect","progress":{"sessionId":"9","revision":"4","terminal":"succeeded","status":"succeeded","engine":{"attempts":"1"},"latestBackendEventAgeMs":2147483648}}}}`)
	testing.expect_value(t, fake.calls, 1)
	for key, i in progress_keys {
		if i < PROGRESS_DURABLE_KEYS { continue }
		refused := Activity_Fake{report = activity_sample()}
		other: Activity_Server
		activity_request(t, &other, &refused, .Health)
		query := strings.concatenate({`query($id: String!) { sessionHealth(sessionId: $id) { progress { `, key, ` } } }`}, context.temp_allocator)
		_, _, code := activity_run(&other, health_body(query))
		testing.expectf(t, code == .Validation, "%s was selectable", key)
		testing.expect_value(t, refused.calls, 0)
	}
}

// The engine names an unknown key differently from a scalar with a selection.
// This counts authorization on the typed schema alone.
activity_counting_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	(cast(^int)host)^ += 1
	return .Deny
}

@(test)
activity_typed_refusals_stop_before_authorization :: proc(t: ^testing.T) {
	typed :: `query($id: String!) { sessionHealth(sessionId: $id) { progress { `
	fake := Activity_Fake{report = activity_sample()}
	server: Activity_Server
	for key, i in progress_keys {
		if i < PROGRESS_DURABLE_KEYS { continue }
		for query in ([]string {
			strings.concatenate({typed, key, ` } } }`}, context.temp_allocator),
			strings.concatenate({typed, `sessionId `, key, ` } } }`}, context.temp_allocator),
			strings.concatenate({typed, `...F } } } fragment F on SessionProgressView { `, key, ` }`}, context.temp_allocator),
		}) {
			activity_request(t, &server, &fake, .Health)
			authorized := 0
			mounted, mount_err := gql.mount(server.schema.schema, activity_counting_authorize, rawptr(&authorized), runtime_limits())
			testing.expect_value(t, mount_err, gql.Config_Error.None)
			body := health_body(query)
			raw, raw_err := gql.execute_json(&mounted, activity_principal(&server), transmute([]byte)body, runtime_limits())
			testing.expect_value(t, raw_err, gql.Exec_Error.None)
			testing.expect_value(t, raw.code, gql.Error_Code.Unknown_Field)
			gql.destroy_response(&raw, context.allocator)
			testing.expect_value(t, authorized, 0)

			text, outcome, code := activity_run(&server, body)
			testing.expectf(t, code == .Validation && outcome == .Rejected, "%s: %v", query, code)
			// The translated refusal carries the matching wire body, not the engine's.
			want := gql.error_response(.Validation)
			testing.expect_value(t, text, string(want.body))
			gql.destroy_response(&want, context.allocator)
			testing.expect(t, !server.session.base.admitted)
			testing.expect_value(t, server.reads, 0)
			testing.expect_value(t, fake.calls, 0)
		}
	}

	activity_request(t, &server, &fake, .Health)
	text, outcome, _ := activity_run(&server, health_body(typed + `...F } } } fragment F on SessionProgressView { revision }`))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, `{"data":{"sessionHealth":{"progress":{"revision":"4"}}}}`)
	testing.expect_value(t, fake.calls, 1)

	// Every allocation cut of the replaced responses reads and publishes nothing.
	body := health_body(typed + `workflowId } } }`)
	refused := false
	for budget in 0 ..< 800 {
		activity_request(t, &server, &fake, .Health)
		fake.calls = 0
		counter := Activity_Failing{backing = context.allocator, left = budget}
		cut, _, code := activity_run(&server, body, allocator = activity_failing_allocator(&counter))
		testing.expect(t, !strings.contains(cut, `"data":{`), cut)
		testing.expect_value(t, fake.calls, 0)
		if code == .Validation {
			refused = true
			break
		}
	}
	testing.expect(t, refused)
}

// An age above the JSON bound fails the resolver instead of wrapping, and an
// unknown age is null with unknown activity.
@(test)
activity_age_bound_and_unknown_projection :: proc(t: ^testing.T) {
	report := activity_sample()
	report.age_ms = 9223372036854775808
	fake := Activity_Fake{report = report}
	server: Activity_Server
	activity_request(t, &server, &fake, .Health)
	text, _, wire := activity_run(&server, health_body(ACTIVITY_HEALTH_QUERY))
	testing.expect_value(t, wire, gql.Error_Code.Resolver)
	testing.expect(t, strings.contains(text, `"data":null`), text)

	fake = {report = activity_sample()}
	fake.report.age_known, fake.report.age_ms, fake.report.activity = false, 0, .Unknown
	server = {}
	activity_request(t, &server, &fake, .Health)
	text, _, _ = activity_run(&server, health_body(ACTIVITY_HEALTH_QUERY))
	testing.expect(t, strings.contains(text, `"backendActivity":"unknown"`) && strings.contains(text, `"latestBackendEventAgeMs":null`), text)

	fake.report.age_known, fake.report.age_ms = true, 9223372036854775807
	server = {}
	activity_request(t, &server, &fake, .Health)
	text, _, _ = activity_run(&server, health_body(ACTIVITY_HEALTH_QUERY))
	testing.expect(t, strings.contains(text, `"latestBackendEventAgeMs":9223372036854775807`), text)
}

@(test)
activity_allocation_failure_and_failed_settlement_publish_nothing :: proc(t: ^testing.T) {
	published := 0
	refused := 0
	for budget in 0 ..< 400 {
		fake := Activity_Fake{report = activity_sample()}
		server: Activity_Server
		activity_request(t, &server, &fake, .Health)
		counter := Activity_Failing{backing = context.allocator, left = budget}
		text, outcome, _ := activity_run(&server, health_body(ACTIVITY_HEALTH_QUERY), allocator = activity_failing_allocator(&counter))
		if outcome == .Data && strings.contains(text, `"backendActivity"`) {
			published += 1
			break
		}
		refused += 1
		testing.expect(t, !strings.contains(text, `"backendActivity"`), text)
		testing.expect(t, fake.calls <= 1)
	}
	testing.expect(t, published == 1 && refused > 0)

	// A session that ends during the read never settles live.
	server: Activity_Server
	activity_request(t, &server, nil, .Health)
	server.read, server.read_ctx = activity_revoking_read, rawptr(&server)
	text, _, code := activity_run(&server, health_body(ACTIVITY_HEALTH_QUERY))
	testing.expect_value(t, server.reads, 1)
	testing.expect_value(t, code, gql.Error_Code.Resolver)
	testing.expect(t, !strings.contains(text, `"backendActivity"`), text)
}

activity_revoking_read :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Activity_Report {
	server := cast(^Activity_Server)ctx
	_ = rs.rs_hard_exit(&server.session)
	return activity_sample()
}

// Fails every allocation after the first `left` ones.
Activity_Failing :: struct {
	backing: mem.Allocator,
	left:    int,
}

activity_failing_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Activity_Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left <= 0 { return nil, .Out_Of_Memory }
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

activity_failing_allocator :: proc(f: ^Activity_Failing) -> mem.Allocator {
	return {procedure = activity_failing_proc, data = f}
}

@(test)
activity_text_and_json_render_the_same_values :: proc(t: ^testing.T) {
	buf: [16384]u8
	arena: mem.Arena
	mem.arena_init(&arena, buf[:])
	a := mem.arena_allocator(&arena)
	value, ok := activity_project_health(activity_sample(), a)
	testing.expect(t, ok)
	json := strings.builder_make(a)
	testing.expect(t, activity_json(&json, value))
	testing.expect(t, strings.has_suffix(strings.to_string(json), strings.concatenate({ACTIVITY_PROGRESS_ORACLE, "}"}, a)))
	lines := strings.builder_make(a)
	testing.expect(t, activity_lines(&lines, value, "", a))
	text := strings.to_string(lines)
	testing.expect(t, strings.has_prefix(text, "sessionId: 9\nbackendActivity: stalled-suspect\nprogress.sessionId: 9\n"), text)
	testing.expect(t, strings.contains(text, "progress.engine.allowanceLeft: 1\nprogress.latestBackendEventAgeMs: 2147483648\nprogress.parentSessionId: null\n"), text)
	testing.expect(t, !activity_json(&json, gql.v_str(`a"b`)))
}
