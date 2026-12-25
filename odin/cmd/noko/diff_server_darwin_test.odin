#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import diffgraph "../../diffgraph"
import rs "../../runtimesession"
import rst "../../runstate"
import sd "../../sessiondiff"
import gql "../../../vendor/odin-graphql/graphql"

DIFF_ROOT_SENTINEL :: "/CANARY-DIFF-ROOT/store"

// Synthetic read. It counts calls at the resolver boundary, records the launch
// operands the host passed and projects a synthetic report with the production
// consumer, so the response shape is the real one. got_left and got_right
// override the IDs the read reports, to model a mismatched owner.
Fake_Diff_Read :: struct {
	calls:        int,
	root_seen:    string,
	left_seen:    u64,
	right_seen:   u64,
	ok:           bool,
	entries:      int,
	wide:         bool,
	compatible:   bool,
	override:     bool,
	got_left:     u64,
	got_right:    u64,
	left_rev:     u64,
	right_rev:    u64,
	revs_set:     bool, // keep left_rev and right_rev, even zero
	force_broken: bool, // an unknown label makes the projection incomplete
}

// Entries of a synthetic report. A wide entry carries the largest values.
@(private = "file")
synthetic_entries :: proc(n: int, wide: bool) -> []sd.Entry {
	entries := make([]sd.Entry, n, context.temp_allocator)
	for i in 0 ..< n {
		if wide {
			entries[i] = sd.Entry {
				kind = .Removed, step = 2147483647, wave = 2147483647, item = 2147483647, occurrence = 2147483647,
				left = .Uncertain, right = .Unlaunched, left_failure = .Out_Of_Memory, right_failure = .Step_Limit,
				left_attempt = max(u64), right_attempt = max(u64), left_issuances = 2147483647, right_issuances = 2147483647,
				result_changed = true,
			}
		} else {
			entries[i] = sd.Entry {
				kind = sd.Entry_Kind(i % 5), step = u32(i), wave = u32(i % 3), item = u32(i % 7), occurrence = u32(i % 2),
				left = sd.State(i % 7), right = sd.State((i + 3) % 7), left_failure = rst.Cause(i % 11),
				right_failure = rst.Cause((i + 5) % 11), left_attempt = u64(i + 1), right_attempt = u64(i), left_issuances = u32(i),
				right_issuances = u32(i + 1), result_changed = i % 2 == 0,
			}
		}
	}
	return entries
}

@(private = "file")
synthetic_report :: proc(f: ^Fake_Diff_Read, left, right: u64) -> sd.Report {
	rows := u32(f.entries)
	return sd.Report {
		left = {run_id = left, revision = f.left_rev, cause = .Succeeded, rows = rows},
		right = {run_id = right, revision = f.right_rev, cause = .Failed, rows = rows},
		compatible = f.compatible,
		equal = f.entries == 0,
		definition_changed = !f.compatible,
		policy_changed = true,
		terminal_changed = true,
		added = 1, removed = 2, changed = 3, unchanged = 4,
		entries = synthetic_entries(f.entries, f.wide),
	}
}

fake_diff_read :: proc(ctx: rawptr, root: string, left, right: u64, arena: mem.Allocator) -> Diff_Read_Result {
	f := cast(^Fake_Diff_Read)ctx
	f.calls += 1
	f.root_seen, f.left_seen, f.right_seen = root, left, right
	if !f.ok { return {} }
	got_left, got_right := left, right
	if f.override { got_left, got_right = f.got_left, f.got_right }
	if !f.revs_set { f.left_rev, f.right_rev = 5, 6 }
	report := synthetic_report(f, got_left, got_right)
	if f.force_broken && len(report.entries) > 0 { report.entries[0].left = sd.State(200) }
	result := Diff_Read_Result{ok = true, left_id = got_left, right_id = got_right, left_rev = f.left_rev, right_rev = f.right_rev}
	result.value, result.complete = diff_project(&report, arena)
	return result
}

// A server driven to the point where the transport has authenticated a request.
@(private = "file")
diff_request_server :: proc(t: ^testing.T, server: ^Diff_Server, fake: ^Fake_Diff_Read, identified := true) {
	testing.expect(t, diff_server_init(server, DIFF_ROOT_SENTINEL, 7, 9, fake_diff_read, fake))
	testing.expect(t, diff_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	if identified { testing.expect(t, rs.rs_identify(&server.session, true)) }
}

@(private = "file")
diff_query_body :: proc(document: string) -> []byte {
	text := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	return transmute([]byte)text
}

@(private = "file")
diff_run :: proc(server: ^Diff_Server, body: []byte, principal: rawptr = nil) -> (text: string, outcome: gql.Outcome) {
	who := principal if principal != nil else diff_principal(server)
	response, err := diff_server_execute_proc(rawptr(server), who, body, diff_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

DIFF_QUERY :: `{ sessionDiff { left { sessionId revision terminal rows } right { sessionId revision terminal rows } compatible equal definitionChanged policyChanged terminalChanged added removed changed unchanged entries { kind step wave item occurrence left right leftFailure rightFailure leftAttempt rightAttempt leftIssuances rightIssuances resultChanged } } }`

@(test)
diff_valid_query_reads_once_and_projects_every_field :: proc(t: ^testing.T) {
	fake := Fake_Diff_Read{ok = true, entries = 3, compatible = true}
	server: Diff_Server
	diff_request_server(t, &server, &fake)
	text, outcome := diff_run(&server, diff_query_body(DIFF_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, !strings.contains(text, "errors"), text)
	testing.expect(t, strings.has_prefix(text, `{"data":{"sessionDiff":{"left":{"sessionId":"7","revision":"5","terminal":"succeeded","rows":3},"right":{"sessionId":"9","revision":"6","terminal":"failed","rows":3},"compatible":true,"equal":false,"definitionChanged":false,"policyChanged":true,"terminalChanged":true,"added":1,"removed":2,"changed":3,"unchanged":4,"entries":[`), text)
	// The first entry is kind 0 with every other field in GraphQL selection order.
	testing.expect(t, strings.contains(text, `{"kind":"added","step":0,"wave":0,"item":0,"occurrence":0,"left":"absent","right":"success","leftFailure":"none","rightFailure":"cancelled","leftAttempt":"1","rightAttempt":"0","leftIssuances":0,"rightIssuances":1,"resultChanged":true}`), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.root_seen, DIFF_ROOT_SENTINEL)
	testing.expect_value(t, fake.left_seen, u64(7))
	testing.expect_value(t, fake.right_seen, u64(9))
	testing.expect_value(t, server.session.read, rs.Read_State.Succeeded)
	testing.expect(t, rs.rs_finish(&server.session, true))
}

@(test)
diff_incompatible_projects_null_counts :: proc(t: ^testing.T) {
	fake := Fake_Diff_Read{ok = true, entries = 2, compatible = false}
	server: Diff_Server
	diff_request_server(t, &server, &fake)
	text, outcome := diff_run(&server, diff_query_body(`{ sessionDiff { compatible added removed changed unchanged entries { kind } } }`))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"compatible":false,"added":null,"removed":null,"changed":null,"unchanged":null`), text)
	testing.expect(t, !strings.contains(text, "sessionId") && !strings.contains(text, "leftAttempt"), text)
	testing.expect_value(t, fake.calls, 1)
}

@(test)
diff_rejected_requests_perform_no_read :: proc(t: ^testing.T) {
	documents := [?]string {
		`{ sessionDiff }`,
		`{ sessionDiff(left: 1) { equal } }`,
		`{ sessionDiff(store: \"/\") { equal } }`,
		`{ sessionDiff { equal nope } }`,
		`mutation { sessionDiff { equal } }`,
		`{ sessionStatus { sessionId } }`,
		`{ workList { totalRows } }`,
		`{ __schema { types { name } } }`,
		`{ sessionDiff { equal } `,
		`{ sessionDiff { equal } } { sessionDiff { equal } }`,
		`{ sessionDiff { equal } sessionDiff { compatible } }`,
		`query A { sessionDiff { equal } } query B { sessionDiff { equal } }`,
		`{ sessionDiff @skip(if: true) { equal } }`,
		`{ sessionDiff @include(if: false) { equal } }`,
		`{ sessionDiff @unknown { equal } }`,
		`{ ...F } fragment F on Query { ...F }`,
		`{ ...A } fragment A on Query { ...B } fragment B on Query { ...A }`,
		`{ ...Missing }`,
	}
	for document in documents {
		fake := Fake_Diff_Read{ok = true, entries = 2, compatible = true}
		server: Diff_Server
		diff_request_server(t, &server, &fake)
		text, outcome := diff_run(&server, diff_query_body(document))
		testing.expectf(t, outcome != .Data, "%s was answered: %s", document, text)
		testing.expectf(t, fake.calls == 0, "%s read the store", document)
		testing.expect(t, !strings.contains(text, DIFF_ROOT_SENTINEL), text)
	}
}

@(test)
diff_aliases_directives_and_other_operations_perform_no_read :: proc(t: ^testing.T) {
	rejected := [?]string {
		`{ d: sessionDiff { equal } }`,
		`{ sessionDiff { e: equal } }`,
		`{ sessionDiff { left { id: sessionId } } }`,
		`{ ...F } fragment F on Query { d: sessionDiff { equal } }`,
		`query Q { sessionDiff { equal } } query R { sessionStatus { sessionId } }`,
		`{ sessionDiff { equal } ...G } fragment G on Query { sessionDiff { compatible } }`,
	}
	for document in rejected {
		fake := Fake_Diff_Read{ok = true, entries = 1, compatible = true}
		server: Diff_Server
		diff_request_server(t, &server, &fake)
		text, outcome := diff_run(&server, diff_query_body(document))
		testing.expectf(t, outcome != .Data && fake.calls == 0, "%s reached the store: %s", document, text)
	}
	// A valid fragment and a conditional child selection are answered with one read.
	fake := Fake_Diff_Read{ok = true, entries = 1, compatible = true}
	server: Diff_Server
	diff_request_server(t, &server, &fake)
	text, outcome := diff_run(&server, diff_query_body(`{ ...F } fragment F on Query { sessionDiff { equal compatible @include(if: false) left @include(if: true) { sessionId } } }`))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect(t, strings.contains(text, `"equal":false`) && strings.contains(text, `"sessionId":"7"`) && !strings.contains(text, "compatible"), text)
	testing.expect_value(t, fake.calls, 1)
}

@(test)
diff_foreign_principal_and_missing_identity_perform_no_read :: proc(t: ^testing.T) {
	other_owner: u8
	fake :=Fake_Diff_Read{ok = true, entries = 1, compatible = true}
	server: Diff_Server
	diff_request_server(t, &server, &fake)
	text, outcome := diff_run(&server, diff_query_body(`{ sessionDiff { equal } }`), rawptr(&other_owner))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, fake.calls, 0)
	// No transport identification, so the wrapper refuses admission.
	fake2 := Fake_Diff_Read{ok = true, entries = 1, compatible = true}
	server2: Diff_Server
	diff_request_server(t, &server2, &fake2, identified = false)
	text, outcome = diff_run(&server2, diff_query_body(`{ sessionDiff { equal } }`))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, fake2.calls, 0)
	// A nil server and a nil principal are refused before parsing.
	response, err := diff_server_execute_proc(nil, rawptr(&other_owner),diff_query_body(`{ sessionDiff { equal } }`), diff_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect(t, err == .None && response.outcome != .Data)
	testing.expect(t, !diff_server_init(&server, "", 1, 2, fake_diff_read, &fake))
	testing.expect(t, !diff_server_init(&server, "/r", 0, 2, fake_diff_read, &fake))
	testing.expect(t, !diff_server_init(&server, "/r", 1, 0, fake_diff_read, &fake))
	testing.expect(t, !diff_server_init(&server, "/r", 1, 2, nil, &fake))
}

// A mismatched owner is never published. A reversed pair, a foreign side and a
// zero revision each settle as unavailable and return the resolver failure.
@(test)
diff_mismatched_owner_never_publishes :: proc(t: ^testing.T) {
	Case :: struct {
		got_left, got_right, left_rev, right_rev: u64,
	}
	cases := [?]Case{{9, 7, 5, 6}, {7, 8, 5, 6}, {8, 9, 5, 6}, {0, 9, 5, 6}, {7, 9, 0, 6}, {7, 9, 5, 0}}
	for c in cases {
		fake := Fake_Diff_Read {
			ok = true, entries = 1, compatible = true, override = true, got_left = c.got_left, got_right = c.got_right,
			revs_set = true, left_rev = c.left_rev, right_rev = c.right_rev,
		}
		server: Diff_Server
		diff_request_server(t, &server, &fake)
		text, outcome := diff_run(&server, diff_query_body(DIFF_QUERY))
		testing.expectf(t, outcome != .Data, "mismatch %v was published: %s", c, text)
		testing.expect(t, strings.contains(text, "RESOLVER") && strings.contains(text, `"data":null`), text)
		testing.expect_value(t, fake.calls, 1)
		testing.expect_value(t, server.session.read, rs.Read_State.Unavailable)
		testing.expect(t, !server.published)
	}
}

@(test)
diff_unavailable_read_is_a_resolver_error_with_null_data :: proc(t: ^testing.T) {
	fake := Fake_Diff_Read{ok = false}
	server: Diff_Server
	diff_request_server(t, &server, &fake)
	text, outcome := diff_run(&server, diff_query_body(DIFF_QUERY))
	testing.expect(t, outcome != .Data, text)
	testing.expect(t, strings.contains(text, "RESOLVER") && strings.contains(text, `"data":null`), text)
	testing.expect(t, !strings.contains(text, DIFF_ROOT_SENTINEL) && !strings.contains(text, "sessionId"), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.session.read, rs.Read_State.Unavailable)
	testing.expect(t, rs.rs_finish(&server.session, true))
	// An incomplete projection is also unavailable and never partial.
	broken := Fake_Diff_Read{ok = true, entries = 2, compatible = true, force_broken = true}
	server2: Diff_Server
	diff_request_server(t, &server2, &broken)
	text, outcome = diff_run(&server2, diff_query_body(DIFF_QUERY))
	testing.expect(t, outcome != .Data && strings.contains(text, "RESOLVER") && !strings.contains(text, "entries\":["), text)
	testing.expect_value(t, server2.session.read, rs.Read_State.Unavailable)
}

@(test)
diff_at_most_one_read_per_session :: proc(t: ^testing.T) {
	fake := Fake_Diff_Read{ok = true, entries = 1, compatible = true}
	server: Diff_Server
	diff_request_server(t, &server, &fake)
	_, outcome := diff_run(&server, diff_query_body(DIFF_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	// The second request on the same session is refused with no second read.
	_, outcome = diff_run(&server, diff_query_body(DIFF_QUERY))
	testing.expect(t, outcome != .Data)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.reads, 1)
	testing.expect(t, !rs.rs_dispatch(&server.session))
	testing.expect(t, rs.rs_finish(&server.session, true))
	testing.expect(t, !rs.rs_begin(&server.session))
}

@(test)
diff_allocation_failure_never_publishes :: proc(t: ^testing.T) {
	report_fake := Fake_Diff_Read{entries = 3, compatible = true, left_rev = 5, right_rev = 6}
	report := synthetic_report(&report_fake, 7, 9)
	counter := Nth_Failer{backing = context.temp_allocator, fail_at = -1}
	_, ok := diff_project(&report, mem.Allocator{procedure = nth_failer_proc, data = &counter})
	testing.expect(t, ok)
	total := counter.seen
	testing.expect(t, total > 6)
	for fail_at in 0 ..< total {
		failer := Nth_Failer{backing = context.temp_allocator, fail_at = fail_at}
		_, projected := diff_project(&report, mem.Allocator{procedure = nth_failer_proc, data = &failer})
		testing.expectf(t, !projected, "allocation %d of %d failed but the projection succeeded", fail_at, total)
	}
}

// The full selection at the largest cardinality fits every budget, and one more
// entry is refused before any allocation.
@(test)
diff_maximum_response_fits_every_budget :: proc(t: ^testing.T) {
	fake := Fake_Diff_Read{ok = true, entries = diffgraph.MAX_ENTRIES, compatible = true, wide = true}
	server: Diff_Server
	diff_request_server(t, &server, &fake)
	text, outcome := diff_run(&server, diff_query_body(DIFF_QUERY))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	bound, bound_ok := diffgraph.response_bound(diffgraph.MAX_ENTRIES)
	testing.expect(t, bound_ok)
	testing.expectf(t, len(text) <= bound, "response %d exceeds the bound %d", len(text), bound)
	testing.expect(t, len(text) <= diffgraph.RESPONSE_CAP)
	testing.expect_value(t, strings.count(text, `"resultChanged":true`), diffgraph.MAX_ENTRIES)
	testing.expect_value(t, fake.calls, 1)
	// Beyond the bound the projection fails with no partial answer.
	big_fake := Fake_Diff_Read{entries = diffgraph.MAX_ENTRIES + 1, compatible = true, left_rev = 5, right_rev = 6}
	report := synthetic_report(&big_fake, 7, 9)
	_, projected := diff_project(&report, context.temp_allocator)
	testing.expect(t, !projected)
	// The mount carries the larger limits for this mount alone.
	limits := diff_limits()
	testing.expect_value(t, limits.root_fields, 1)
	testing.expect_value(t, limits.container_entries, 512)
	testing.expect_value(t, limits.response_bytes, 512 * 1024)
	testing.expect_value(t, limits.result_nodes, 16384)
	testing.expect_value(t, limits.projected_nodes, 16384)
}

@(test)
diff_unrepresentable_counts_fail_the_projection :: proc(t: ^testing.T) {
	fake := Fake_Diff_Read{entries = 1, compatible = true, left_rev = 5, right_rev = 6}
	report := synthetic_report(&fake, 7, 9)
	_, ok := diff_project(&report, context.temp_allocator)
	testing.expect(t, ok)
	report.entries[0].step = 2147483648
	_, ok = diff_project(&report, context.temp_allocator)
	testing.expect(t, !ok)
	report.entries[0].step = 0
	report.added = 4294967295
	_, ok = diff_project(&report, context.temp_allocator)
	testing.expect(t, !ok)
	// Incompatible definitions carry no count, so the same value is not read.
	report.compatible = false
	_, ok = diff_project(&report, context.temp_allocator)
	testing.expect(t, ok)
	report.compatible = true
	report.added = 0
	report.left.rows = 2147483648
	_, ok = diff_project(&report, context.temp_allocator)
	testing.expect(t, !ok)
	report.left.rows = 1
	report.right.cause = rst.Cause(200)
	_, ok = diff_project(&report, context.temp_allocator)
	testing.expect(t, !ok)
}

// The cause spellings are checked for every value against an oracle that is
// written here, independently of the production switch. The CLI check in
// tests/graphql_diff/check.py compares them with real `session diff` output.
@(test)
diff_cause_spellings_match_the_cli :: proc(t: ^testing.T) {
	oracle := [?]string {
		"none", "succeeded", "failed", "step_limit", "timeout", "cancelled", "stalled", "ambiguous", "exhausted",
		"internal", "out_of_memory",
	}
	for want, i in oracle {
		name, ok := diff_cause_name(rst.Cause(i))
		testing.expect(t, ok)
		testing.expect_value(t, name, want)
	}
	_, ok := diff_cause_name(rst.Cause(len(oracle)))
	testing.expect(t, !ok)
	_, ok = diff_cause_name(rst.Cause(255))
	testing.expect(t, !ok)
}

@(test)
diff_limits_allow_exactly_one_root_field :: proc(t: ^testing.T) {
	fake := Fake_Diff_Read{ok = true, entries = 1, compatible = true}
	server: Diff_Server
	diff_request_server(t, &server, &fake)
	limits := diff_limits()
	testing.expect_value(t, limits.root_fields, 1)
	testing.expect_value(t, limits.body_bytes, 32768)
	testing.expect_value(t, limits.document_bytes, 8192)
	testing.expect_value(t, limits.tokens, 1024)
	testing.expect_value(t, limits.depth, 12)
	testing.expect_value(t, limits.input_value_nodes, 512)
	testing.expect_value(t, limits.selections, 128)
	testing.expect_value(t, limits.fragment_expansions, 32)
	// The query kind alone is the only operation kind this mount admits.
	text, outcome := diff_run(&server, diff_query_body(`{ sessionDiff { equal } sessionStatus { sessionId } }`))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, fake.calls, 0)
}

// The projection keeps report order and refuses unknown entry labels.
@(test)
diff_projection_keeps_order_and_refuses_unknown_labels :: proc(t: ^testing.T) {
	fake := Fake_Diff_Read{entries = 3, compatible = true, left_rev = 5, right_rev = 6}
	report := synthetic_report(&fake, 7, 9)
	value, ok := diff_project(&report, context.temp_allocator)
	testing.expect(t, ok)
	entries: []gql.Value
	for f in value.fields {
		if f.name == "entries" { entries = f.value.items }
	}
	testing.expect_value(t, len(entries), 3)
	for e, i in entries {
		for f in e.fields {
			if f.name == "step" { testing.expect_value(t, f.value.i, i64(i)) }
		}
	}
	report.entries[1].kind = sd.Entry_Kind(200)
	_, ok = diff_project(&report, context.temp_allocator)
	testing.expect(t, !ok)
	report.entries[1].kind = .Removed
	report.entries[2].right = sd.State(200)
	_, ok = diff_project(&report, context.temp_allocator)
	testing.expect(t, !ok)
}
