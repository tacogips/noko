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

// Synthetic snapshot read: counts calls at the resolver boundary and records the
// operands the host passed, which come from launch arguments only.
Views_Fake :: struct {
	calls:      int,
	root_seen:  string,
	id_seen:    u64,
	grant_seen: sv.Grant,
	view:       runhost.Session_View,
	code:       sv.Code,
}

views_fake_read :: proc(ctx: rawptr, root: string, id: u64, grant: sv.Grant) -> (runhost.Session_View, sv.Code) {
	fake := cast(^Views_Fake)ctx
	fake.calls += 1
	fake.root_seen, fake.id_seen, fake.grant_seen = root, id, grant
	return fake.view, fake.code
}

VIEWS_ROOT_SENTINEL :: "/CANARY-VIEWS-ROOT/store"

@(private = "file")
views_request :: proc(t: ^testing.T, server: ^Views_Server, fake: ^Views_Fake, grant: sv.Grant, identified := true) {
	testing.expect(t, views_server_init(server, VIEWS_ROOT_SENTINEL, 7, grant, views_fake_read, fake))
	testing.expect(t, views_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	if identified { testing.expect(t, rs.rs_identify(&server.session, true)) }
}

@(private = "file")
views_body :: proc(document: string) -> []byte {
	text := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	return transmute([]byte)text
}

@(private = "file")
views_run :: proc(server: ^Views_Server, body: []byte, principal: rawptr = nil) -> (text: string, outcome: gql.Outcome) {
	who := principal if principal != nil else views_principal(server)
	response, err := views_server_execute_proc(rawptr(server), who, body, runtime_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

FAMILY_VIEW_QUERY :: `{ sessionFamily { code view { sessionId revision terminal link child { ordinal attempt phase terminal } } } }`
RESULT_VIEW_QUERY :: `{ sessionResult { code view { sessionId revision terminal status } } }`
PROGRESS_VIEW_QUERY :: `{ sessionProgress { code view { sessionId revision terminal engine { engineRevision attempts receipts allowanceUsed allowanceLeft } } } }`

@(test)
views_parse_accepts_only_the_exact_forms :: proc(t: ^testing.T) {
	opts, help, ok := views_serve_parse({"--session-views", "7", "--store", "/s", "--once", "--allow", "family"})
	testing.expect(t, ok && !help && opts.run_id == 7 && opts.root == "/s" && opts.grant == .Family)
	for g, want in ([]string{"result", "progress"}) {
		o, _, good := views_serve_parse({"--session-views", "18446744073709551615", "--store", "/s", "--once", "--allow", g})
		testing.expect(t, good && o.run_id == max(u64) && o.grant == (sv.Grant.Result if want == 0 else sv.Grant.Progress))
	}
	_, help_only, help_ok := views_serve_parse({"--session-views", "--help"})
	testing.expect(t, help_ok && help_only)
	bad := [][]string {
		{}, {"--session-views"}, {"--session-views", "--help", "x"},
		{"--session-views", "7", "--store", "/s", "--once"},
		{"--session-views", "7", "--store", "/s", "--allow", "family", "--once"},
		{"--session-views", "7", "--once", "--store", "/s", "--allow", "family"},
		{"--session-views", "7", "--store", "/s", "--once", "--allow", "all"},
		{"--session-views", "7", "--store", "/s", "--once", "--allow", "family", "--allow", "result"},
		{"--session-views", "7", "--store", "/s", "--once", "--allow", "Family"},
		{"--session-views", "0", "--store", "/s", "--once", "--allow", "family"},
		{"--session-views", "07", "--store", "/s", "--once", "--allow", "family"},
		{"--session-views", "18446744073709551616", "--store", "/s", "--once", "--allow", "family"},
		{"--session-views", "7", "--store", "relative", "--once", "--allow", "family"},
		{"--session-views", "7", "--store", "/s", "--once", "--allow", "family", "--events"},
		{"--runtime", "7", "--store", "/s", "--once", "--allow", "family"},
	}
	for tail in bad {
		_, _, good := views_serve_parse(tail)
		testing.expectf(t, !good, "%v accepted", tail)
	}
}

@(test)
views_help_matches_the_independent_oracle :: proc(t: ^testing.T) {
	// The oracle lists each grant, its field and every public code once.
	for needle in ([]string{
		"--session-views N --store ROOT --once --allow family|result|progress",
		"sessionFamily", "sessionResult", "sessionProgress",
		"MISSING", "CORRUPT", "MIXED", "STALE", "UNMONITORED", "POLICY", "UNSUPPORTED", "LIMIT", "IO",
		"Authorization: Bearer", "64 KiB", "60 seconds",
	}) {
		testing.expectf(t, strings.contains(VIEWS_SERVE_HELP, needle), "help lacks %q", needle)
	}
	testing.expect(t, !strings.contains(VIEWS_SERVE_HELP, ";"))
}

@(test)
views_family_projects_singleton_and_child_rows :: proc(t: ^testing.T) {
	fake := Views_Fake{view = {id = 7, revision = 3, family = false}, code = .Ok}
	server: Views_Server
	views_request(t, &server, &fake, .Family)
	text, outcome := views_run(&server, views_body(FAMILY_VIEW_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"code":"OK"`) && strings.contains(text, `"sessionId":"7"`) && strings.contains(text, `"link":null`) && strings.contains(text, `"child":null`) && strings.contains(text, `"terminal":null`), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.root_seen, VIEWS_ROOT_SENTINEL)
	testing.expect_value(t, fake.id_seen, u64(7))
	testing.expect_value(t, fake.grant_seen, sv.Grant.Family)

	fake = Views_Fake{code = .Ok, view = {
		id = 7, revision = 12, terminal = "failed", family = true, link = "settled", has_child = true,
		child_ordinal = 1, child_attempt = 18446744073709551615, child_phase = "settled", child_terminal = "cancelled",
	}}
	server = {}
	views_request(t, &server, &fake, .Family)
	text, outcome = views_run(&server, views_body(FAMILY_VIEW_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"link":"settled"`) && strings.contains(text, `"ordinal":"1"`) && strings.contains(text, `"attempt":"18446744073709551615"`) && strings.contains(text, `"phase":"settled"`), text)
	testing.expect(t, strings.contains(text, `"child":{"ordinal":"1","attempt":"18446744073709551615","phase":"settled","terminal":"cancelled"}`), text)
}

@(test)
views_result_status_is_receipt_only :: proc(t: ^testing.T) {
	cases := [?]struct{terminal, status: string}{{"", "pending"}, {"succeeded", "succeeded"}, {"cancelled", "failed"}, {"timeout", "failed"}}
	for c in cases {
		fake := Views_Fake{view = {id = 7, revision = 4, terminal = c.terminal}, code = .Ok}
		server: Views_Server
		views_request(t, &server, &fake, .Result)
		text, outcome := views_run(&server, views_body(RESULT_VIEW_QUERY))
		testing.expect_value(t, outcome, gql.Outcome.Data)
		testing.expectf(t, strings.contains(text, `"status":"`) && strings.contains(text, c.status), "%s", text)
		// No export, blob or digest field exists in the mounted schema.
		testing.expect(t, !strings.contains(text, "digest") && !strings.contains(text, "blob") && !strings.contains(text, "export"), text)
	}
}

@(test)
views_progress_reports_engine_only_when_present :: proc(t: ^testing.T) {
	fake := Views_Fake{view = {id = 7, revision = 2}, code = .Ok}
	server: Views_Server
	views_request(t, &server, &fake, .Progress)
	text, outcome := views_run(&server, views_body(PROGRESS_VIEW_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"engine":null`), text)

	fake = Views_Fake{code = .Ok, view = {id = 7, revision = 9, has_engine = true, engine_revision = 4, attempts = 2, receipts = 1, allowance_used = 1, allowance_left = 2}}
	server = {}
	views_request(t, &server, &fake, .Progress)
	text, outcome = views_run(&server, views_body(PROGRESS_VIEW_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"engine":{"engineRevision":"4","attempts":"2","receipts":"1","allowanceUsed":"1","allowanceLeft":"2"}`), text)
}

@(test)
views_typed_refusals_publish_only_code_and_null_view :: proc(t: ^testing.T) {
	codes := [?]sv.Code{.Missing, .Corrupt, .Mixed, .Stale, .Unmonitored, .Policy, .Unsupported, .Limit, .IO}
	for code in codes {
		// A reader that wrongly filled a view must not leak it with a refusal.
		fake := Views_Fake{view = {id = 7, revision = 3, terminal = "failed"}, code = code}
		server: Views_Server
		views_request(t, &server, &fake, .Result)
		text, outcome := views_run(&server, views_body(RESULT_VIEW_QUERY))
		testing.expect_value(t, outcome, gql.Outcome.Data)
		testing.expectf(t, strings.contains(text, `"code":"`) && strings.contains(text, sv.code_name(code)) && strings.contains(text, `"view":null`), "%s", text)
		testing.expect(t, !strings.contains(text, "sessionId") || strings.contains(text, `"view":null`), text)
		testing.expect_value(t, fake.calls, 1)
		testing.expect_value(t, server.session.read, rs.Read_State.Succeeded)
	}
}

// Each refused request reads nothing: zero reader calls for every rejection.
@(test)
views_rejected_requests_perform_no_read :: proc(t: ^testing.T) {
	documents := [?]string {
		`mutation { sessionFamily { code } }`,
		`subscription { sessionFamily { code } }`,
		`{ sessionResult { code } }`,
		`{ sessionProgress { code } }`,
		`{ sessionStatus { sessionId } }`,
		`{ sessionFamily(id: 8) { code } }`,
		`{ sessionFamily(path: \"/x\") { code } }`,
		`{ sessionFamily { code view { digest } } }`,
		`{ sessionFamily { code view { prompt } } }`,
		`{ sessionFamily { code } sessionResult { code } }`,
		`{ sessionResult { code } sessionFamily { code } }`,
		`{ a: sessionFamily { code } b: sessionFamily { code } }`,
		`{ sessionFamily { code } sessionFamily { code } }`,
		`{ sessionFamily }`,
		`{ sessionFamily { code }`,
		`query A { sessionFamily { code } } query B { sessionFamily { code } }`,
		`{ __schema { types { name } } }`,
		``,
	}
	for document in documents {
		fake := Views_Fake{view = {id = 7, revision = 3}, code = .Ok}
		server: Views_Server
		views_request(t, &server, &fake, .Family)
		text, outcome := views_run(&server, views_body(document))
		testing.expectf(t, outcome != .Data, "%q returned data: %s", document, text)
		testing.expectf(t, fake.calls == 0, "%q read %d times", document, fake.calls)
		testing.expectf(t, server.session.read == .Idle && server.session.base.dispatches == 0, "%q moved the read state", document)
	}
}

@(test)
views_aliases_convey_no_rights_and_variables_are_refused :: proc(t: ^testing.T) {
	// An alias of the granted field is the same field and reads once.
	fake := Views_Fake{view = {id = 7, revision = 3}, code = .Ok}
	server: Views_Server
	views_request(t, &server, &fake, .Family)
	text, outcome := views_run(&server, views_body(`{ x: sessionFamily { code } }`))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"x":`), text)
	testing.expect_value(t, fake.calls, 1)
	// An alias that renames another root into the granted name does not grant it.
	fake2 := Views_Fake{view = {id = 7, revision = 3}, code = .Ok}
	other: Views_Server
	views_request(t, &other, &fake2, .Family)
	text, outcome = views_run(&other, views_body(`{ sessionFamily: sessionResult { code } }`))
	testing.expectf(t, outcome != .Data && fake2.calls == 0, "%s", text)
}

@(test)
views_foreign_principal_and_missing_identity_perform_no_read :: proc(t: ^testing.T) {
	fake := Views_Fake{view = {id = 7, revision = 3}, code = .Ok}
	server: Views_Server
	views_request(t, &server, &fake, .Family)
	other: u8
	text, outcome := views_run(&server, views_body(FAMILY_VIEW_QUERY), rawptr(&other))
	testing.expect(t, outcome != .Data && strings.contains(text, "UNAUTHENTICATED"), text)
	testing.expect_value(t, fake.calls, 0)
	// A principal of another server with an equal tuple is still foreign.
	fake_b := Views_Fake{view = {id = 7, revision = 3}, code = .Ok}
	twin: Views_Server
	views_request(t, &twin, &fake_b, .Family)
	text, outcome = views_run(&server, views_body(FAMILY_VIEW_QUERY), views_principal(&twin))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, fake.calls, 0)
	testing.expect_value(t, fake_b.calls, 0)
	// A request the wrapper never identified cannot be admitted or dispatched.
	fake_c := Views_Fake{view = {id = 7, revision = 3}, code = .Ok}
	unidentified: Views_Server
	views_request(t, &unidentified, &fake_c, .Family, identified = false)
	text, outcome = views_run(&unidentified, views_body(FAMILY_VIEW_QUERY))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, fake_c.calls, 0)
	testing.expect_value(t, unidentified.session.base.dispatches, 0)
}

@(test)
views_altered_tuple_is_refused_before_any_read :: proc(t: ^testing.T) {
	fake := Views_Fake{view = {id = 7, revision = 3}, code = .Ok}
	server: Views_Server
	views_request(t, &server, &fake, .Family)
	server.run_id = 8
	text, outcome := views_run(&server, views_body(FAMILY_VIEW_QUERY))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, fake.calls, 0)
	fake2 := Views_Fake{view = {id = 7, revision = 3}, code = .Ok}
	widened: Views_Server
	views_request(t, &widened, &fake2, .Family)
	widened.grant = .Result
	text, outcome = views_run(&widened, views_body(RESULT_VIEW_QUERY))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, fake2.calls, 0)
}

@(test)
views_at_most_one_read_per_session :: proc(t: ^testing.T) {
	fake := Views_Fake{view = {id = 7, revision = 3}, code = .Ok}
	server: Views_Server
	views_request(t, &server, &fake, .Family)
	_, first := views_run(&server, views_body(FAMILY_VIEW_QUERY))
	testing.expect_value(t, first, gql.Outcome.Data)
	text, second := views_run(&server, views_body(FAMILY_VIEW_QUERY))
	testing.expect_value(t, fake.calls, 1)
	testing.expect(t, second != .Data, text)
	testing.expect_value(t, server.session.base.dispatches, 1)
	testing.expect(t, rs.rs_finish(&server.session, true))
	third_text, third := views_run(&server, views_body(FAMILY_VIEW_QUERY))
	testing.expect_value(t, fake.calls, 1)
	testing.expect(t, third != .Data, third_text)
	testing.expect(t, !rs.rs_begin(&server.session))
}

// Spends the settlement during the read, so the host's own settlement is refused.
views_settling_read :: proc(ctx: rawptr, root: string, id: u64, grant: sv.Grant) -> (runhost.Session_View, sv.Code) {
	server := cast(^Views_Server)ctx
	_ = rs.rs_settle(&server.session, false)
	return {id = id, revision = 3}, .Ok
}

@(test)
views_failed_settlement_publishes_nothing :: proc(t: ^testing.T) {
	server: Views_Server
	testing.expect(t, views_server_init(&server, VIEWS_ROOT_SENTINEL, 7, .Family, views_settling_read, &server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
	text, _ := views_run(&server, views_body(FAMILY_VIEW_QUERY))
	testing.expect_value(t, server.reads, 1)
	testing.expect(t, !strings.contains(text, "sessionId") && !strings.contains(text, `"code":"OK"`), text)
	testing.expect(t, strings.contains(text, `"errors"`), text)
}

// Fails only the allocation of one projected field array of the given count.
// The pinned parser does not tolerate a failed token buffer, so a blanket
// failing allocator would crash inside vendor code.
Views_Failer :: struct {
	backing: mem.Allocator,
	fields:  int,
	hits:    int,
}

views_failer_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Views_Failer)data
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == f.fields * size_of(gql.Field_Value) {
		f.hits += 1
		return nil, .Out_Of_Memory
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
views_allocation_failure_never_publishes_a_view :: proc(t: ^testing.T) {
	// The five field family view and the two field envelope are projection only.
	for fields in ([]int{5, 2}) {
		fake := Views_Fake{view = {id = 7, revision = 3}, code = .Ok}
		server: Views_Server
		views_request(t, &server, &fake, .Family)
		failer := Views_Failer{backing = context.allocator, fields = fields}
		allocator := mem.Allocator{procedure = views_failer_proc, data = &failer}
		response, err := views_server_execute_proc(rawptr(&server), views_principal(&server), views_body(FAMILY_VIEW_QUERY), runtime_limits(), allocator)
		defer gql.destroy_response(&response, allocator)
		testing.expect(t, failer.hits > 0)
		testing.expect(t, err != .None || response.outcome != .Data)
		testing.expect(t, !strings.contains(string(response.body), "sessionId") && !strings.contains(string(response.body), `"code":"OK"`))
		testing.expect_value(t, fake.calls, 1)
		testing.expect_value(t, server.session.read, rs.Read_State.Unavailable)
	}
}

@(test)
views_limits_allow_exactly_one_root_field :: proc(t: ^testing.T) {
	testing.expect_value(t, runtime_limits().root_fields, 1)
}
