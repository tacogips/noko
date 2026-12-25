#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import cs "../../controlsession"
import runhost "../../runhost"
import rs "../../runtimesession"
import tr "../../typedrun"
import gql "../../../vendor/odin-graphql/graphql"

// Synthetic owner: counts entries at the typed boundary and plays the observed
// tuple the real owner would pass to the admission callback.
Fake_Rerun :: struct {
	calls:     int,
	outcome:   runhost.Rerun_Outcome,
	published: bool,
	admit:     bool, // call the admission callback like the real owner does
	revision:  u64, // observed revision, zero means the launch one
	parent:    u64, // observed parent, zero means the launch one
	step:      string, // observed step, empty means the launch one
	req:       runhost.Derive_Request,
	asked:     int,
	terminal:  tr.Terminal, // zero means a succeeded child when confirmed
	accepted_unsuccessful: bool, // what the host asked the owner to accept
}

fake_rerun :: proc(ctx: rawptr, req: runhost.Derive_Request, guard: ^runhost.Rerun_Guard) -> runhost.Rerun_Result {
	f := cast(^Fake_Rerun)ctx
	f.calls += 1
	f.req = req
	f.accepted_unsuccessful = guard.accept_unsuccessful
	if f.admit {
		f.asked += 1
		o := runhost.Rerun_Observed{
			parent = req.parent, child = req.child, revision = 12,
			step = f.step if len(f.step) > 0 else req.step_id,
			grant = runhost.grant_fingerprint(req.has_grant, req.grant), source_verified = true, child_free = true,
		}
		if f.parent != 0 { o.parent = f.parent }
		if f.revision != 0 { o.revision = f.revision }
		if !guard.admit(guard.admit_ctx, o) { return {outcome = .Refused} }
		guard.admissions += 1
	}
	terminal := f.terminal
	if terminal == .Missing && f.outcome == .Confirmed { terminal = .Succeeded }
	return {outcome = f.outcome, published = f.published, child = req.child, revision = 12, terminal = terminal}
}

Fake_Lineage_Read :: struct {
	calls: int,
	body:  string,
	ok:    bool,
	id:    u64,
	root:  string,
}

fake_lineage_read :: proc(ctx: rawptr, root: string, id: u64, a: mem.Allocator) -> ([]u8, bool) {
	f := cast(^Fake_Lineage_Read)ctx
	f.calls += 1
	f.id, f.root = id, root
	if !f.ok { return nil, false }
	out, err := make([]u8, len(f.body), a)
	if err != nil { return nil, false }
	copy(out, f.body)
	return out, true
}

RERUN_ROOT :: "/CANARY-ROOT-SENTINEL/store"
// The whole body of every owner refusal. It carries no blocker detail.
RERUN_REFUSAL :: `{"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER"}}]}`
RERUN_GRANT :: [?]string{"--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home"}
RERUN_DOC :: `mutation { workflowRerun(parentId: \"7\", childId: \"8\", fromStep: \"review\", ifRevision: \"12\") }`
LINEAGE_DOC :: `query { sessionLineage(childId: \"8\") }`

@(private = "file")
rerun_test_server :: proc(t: ^testing.T, server: ^Rerun_Server, fake: ^Fake_Rerun, identified := true) {
	grant := RERUN_GRANT
	req, ok := runhost.rerun_request("7", "8", RERUN_ROOT, "review", grant[:])
	testing.expect(t, ok)
	testing.expect(t, rerun_server_init(server, req, "7", "8", "12", fake_rerun, fake))
	testing.expect(t, rerun_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	if identified { testing.expect(t, rs.rs_identify(&server.session, true)) }
}

@(private = "file")
lineage_test_server :: proc(t: ^testing.T, server: ^Rerun_Server, read: ^Fake_Lineage_Read) {
	testing.expect(t, lineage_server_init(server, RERUN_ROOT, "8", 8, fake_lineage_read, read))
	testing.expect(t, rerun_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
}

@(private = "file")
rerun_body :: proc(document: string, variables := "") -> []byte {
	text := strings.concatenate({`{"query":"`, document, `"`, `,"variables":` if len(variables) > 0 else "", variables, `}`}, context.temp_allocator)
	return transmute([]byte)text
}

@(private = "file")
rerun_exec :: proc(server: ^Rerun_Server, body: []byte, principal: rawptr = nil) -> (text: string, outcome: gql.Outcome) {
	who := principal if principal != nil else rerun_principal(server)
	response, err := rerun_server_execute_proc(rawptr(server), who, body, rerun_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

@(private = "file")
rerun_expected :: proc(id: string) -> string {
	pad := strings.repeat(" ", cs.RERUN_ID_SLOT - len(id) - 2, context.temp_allocator)
	return strings.concatenate({`{"data":{"workflowRerun":"`, id, `"`, pad, `}}`}, context.temp_allocator)
}

@(test)
rerun_parse_accepts_only_the_exact_forms :: proc(t: ^testing.T) {
	grant := RERUN_GRANT
	prefix := [?]string{"--rerun", "--once", "--allow", "rerun", "--if-revision", "12", "--store", RERUN_ROOT, "--run-id", "8", "--from-run", "7", "--from-step", "review"}
	good := make([dynamic]string, 0, len(prefix) + len(grant))
	defer delete(good)
	testing.expect(t, cap(good) == len(prefix) + len(grant))
	_, perr := append(&good, ..prefix[:])
	testing.expect_value(t, perr, mem.Allocator_Error.None)
	_, gerr := append(&good, ..grant[:])
	testing.expect_value(t, gerr, mem.Allocator_Error.None)
	if perr != .None || gerr != .None { return }
	opts, help, ok := rerun_serve_parse(good[:])
	testing.expect(t, ok && !help)
	testing.expect_value(t, opts.mode, Rerun_Mode.Rerun)
	testing.expect_value(t, opts.req.parent, u64(7))
	testing.expect_value(t, opts.req.child, u64(8))
	lin, lhelp, lok := rerun_serve_parse({"--lineage", "8", "--store", RERUN_ROOT, "--once"})
	testing.expect(t, lok && !lhelp)
	testing.expect_value(t, lin.mode, Rerun_Mode.Lineage)
	testing.expect_value(t, lin.lineage_id, u64(8))
	_, h1, ok1 := rerun_serve_parse({"--rerun", "--help"})
	testing.expect(t, ok1 && h1)
	_, h2, ok2 := rerun_serve_parse({"--lineage", "--help"})
	testing.expect(t, ok2 && h2)
	mutate :: proc(base: []string, at: int, value: string) -> []string {
		out := make([]string, len(base), context.temp_allocator)
		copy(out, base)
		out[at] = value
		return out
	}
	// The revision is any positive u32. The discovery text's 4096 is not a bound here.
	for revision in ([?]string{"4096", "4097", "4294967295"}) {
		_, _, wide := rerun_serve_parse(mutate(good[:], 5, revision))
		testing.expect(t, wide, revision)
	}
	bad := [][]string{
		good[:14], // no grant
		good[:len(good) - 1], // incomplete grant
		append_extra(good[:], "--once"),
		append_extra(good[:], "--max-steps"),
		append_extra(good[:], "--rerun"),
		mutate(good[:], 1, "--allow"), mutate(good[:], 3, "resume"), mutate(good[:], 5, "0"), mutate(good[:], 5, "012"),
		mutate(good[:], 5, "4294967296"), mutate(good[:], 7, "relative"), mutate(good[:], 9, "08"), mutate(good[:], 11, "8"),
		mutate(good[:], 13, ""), mutate(good[:], 4, "--if-run"),
		{"--lineage", "0", "--store", RERUN_ROOT, "--once"}, {"--lineage", "8", "--store", "rel", "--once"},
		{"--lineage", "8", "--store", RERUN_ROOT}, {"--lineage", "8", "--store", RERUN_ROOT, "--once", "--once"},
		{"--lineage", "8", "--once", "--store", RERUN_ROOT}, {"--lineage", "08", "--store", RERUN_ROOT, "--once"},
	}
	for tail in bad {
		_, _, accepted := rerun_serve_parse(tail)
		testing.expect(t, !accepted, strings.join(tail, " ", context.temp_allocator))
	}
	lineage := []string{"--lineage", "8", "--store", RERUN_ROOT, "--once"}
	competing := [?]string{"--managed", "--catalog", "--runtime", "--launch", "--execute-workflow", "--generation",
		"--session-diff", "--control", "--rerun-session", "--session-views", "--rerun", "--lineage"}
	for selector in competing {
		for selected in ([][]string{good[:], lineage}) {
			after := append_extra(selected, selector)
			testing.expect(t, rerun_mode_mixed(after), strings.join(after, " ", context.temp_allocator))
			before := make([]string, len(selected) + 1, context.temp_allocator)
			before[0] = selector
			copy(before[1:], selected)
			testing.expect(t, rerun_mode_mixed(before), strings.join(before, " ", context.temp_allocator))
		}
	}
	for tail in ([][]string{{"workflow.json", "--rerun"}, {"--control", "1", "--store", "--lineage"}}) {
		testing.expect(t, rerun_mode_mixed(tail), strings.join(tail, " ", context.temp_allocator))
	}
	alone := [][]string{
		good[:], lineage, {"--rerun", "--help"}, {"--catalog", "x"}, {"--control", "1"}, {"--rerun-session"}, {},
	}
	for tail in alone {
		testing.expect(t, !rerun_mode_mixed(tail), strings.join(tail, " ", context.temp_allocator))
	}
}

@(private = "file")
append_extra :: proc(base: []string, extra: string) -> []string {
	out := make([]string, len(base) + 1, context.temp_allocator)
	copy(out, base)
	out[len(base)] = extra
	return out
}

@(test)
rerun_success_fills_the_reserved_slot :: proc(t: ^testing.T) {
	fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
	server: Rerun_Server
	rerun_test_server(t, &server, &fake)
	text, outcome := rerun_exec(&server, rerun_body(RERUN_DOC))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, rerun_expected("8"))
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.req.parent, u64(7))
	testing.expect_value(t, fake.req.child, u64(8))
	testing.expect_value(t, fake.req.root, RERUN_ROOT)
	testing.expect_value(t, fake.req.step_id, "review")
	// The retained tuple outlives the request arena, so it must borrow the launch step.
	testing.expect(t, raw_data(server.requested.step) == raw_data(server.step), "requested step borrows the request")
	testing.expect_value(t, server.dispatches, 1)
	testing.expect_value(t, server.admissions, 1)
	testing.expect(t, !fake.accepted_unsuccessful, "workflowRerun accepts only success")
	testing.expect(t, cs.cs_invariant(&server.ctl))
	testing.expect_value(t, server.ctl.replies, u8(1))
	testing.expect_value(t, server.session.read, rs.Read_State.Succeeded)
}

@(test)
rerun_success_accepts_typed_variables :: proc(t: ^testing.T) {
	fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
	server: Rerun_Server
	rerun_test_server(t, &server, &fake)
	document := `mutation($p: String!, $c: String!, $s: String!, $r: String!) { workflowRerun(parentId: $p, childId: $c, fromStep: $s, ifRevision: $r) }`
	text, outcome := rerun_exec(&server, rerun_body(document, `{"p":"7","c":"8","s":"review","r":"12"}`))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, rerun_expected("8"))
	testing.expect_value(t, fake.calls, 1)
	testing.expect(t, raw_data(server.requested.step) == raw_data(server.step), "requested step borrows the request")
}

@(test)
rerun_refused_documents_perform_no_dispatch :: proc(t: ^testing.T) {
	documents := [?]string{
		`mutation { workflowRerun(parentId: \"9\", childId: \"8\", fromStep: \"review\", ifRevision: \"12\") }`, // wrong parent
		`mutation { workflowRerun(parentId: \"7\", childId: \"9\", fromStep: \"review\", ifRevision: \"12\") }`, // foreign child
		`mutation { workflowRerun(parentId: \"7\", childId: \"8\", fromStep: \"other\", ifRevision: \"12\") }`, // wrong step
		`mutation { workflowRerun(parentId: \"7\", childId: \"8\", fromStep: \"review\", ifRevision: \"13\") }`, // stale revision
		`mutation { workflowRerun(parentId: \"7\", childId: \"8\", fromStep: \"review\") }`, // missing argument
		`mutation { workflowRerun(parentId: \"7\", childId: \"8\", fromStep: \"review\", ifRevision: \"12\", home: \"/x\") }`, // extra scope
		`mutation { a: workflowRerun(parentId: \"7\", childId: \"8\", fromStep: \"review\", ifRevision: \"12\") }`, // alias
		`mutation { workflowRerun(parentId: \"7\", childId: \"8\", fromStep: \"review\", ifRevision: \"12\") workflowRerun(parentId: \"7\", childId: \"8\", fromStep: \"review\", ifRevision: \"12\") }`, // duplicate root
		`query { sessionLineage(childId: \"8\") }`, // the other mode's root
		`query { rerunUnavailable }`, // denied placeholder
		`query { workflowRerun(parentId: \"7\", childId: \"8\", fromStep: \"review\", ifRevision: \"12\") }`, // wrong kind
		`mutation { workflowRerun(parentId: 7, childId: \"8\", fromStep: \"review\", ifRevision: \"12\") }`, // wrong type
		`{ __schema { types { name } } }`,
		`mutation { workflowCancel(ifRevision: \"12\") }`,
	}
	for document in documents {
		fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
		server: Rerun_Server
		rerun_test_server(t, &server, &fake)
		text, _ := rerun_exec(&server, rerun_body(document))
		testing.expect_value(t, fake.calls, 0)
		testing.expect_value(t, server.dispatches, 0)
		testing.expect(t, !strings.contains(text, `"workflowRerun":"`), document)
		testing.expect(t, !strings.contains(text, RERUN_ROOT), "no path in a refusal")
	}
	// Malformed and batched bodies.
	for raw in ([?]string{`[]`, `[{"query":"{ x }"}]`, `{"query":`, ``} ) {
		fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
		server: Rerun_Server
		rerun_test_server(t, &server, &fake)
		_, _ = rerun_exec(&server, transmute([]byte)raw)
		testing.expect_value(t, fake.calls, 0)
	}
}

@(test)
rerun_owner_refusals_are_fixed_errors_with_no_success :: proc(t: ^testing.T) {
	cases := [?]struct{ outcome: runhost.Rerun_Outcome, admit: bool, revision: u64, parent: u64, step: string }{
		{.Refused, false, 0, 0, ""}, {.Unavailable, false, 0, 0, ""}, {.Failed, false, 0, 0, ""},
		{.Confirmed, true, 11, 0, ""}, {.Confirmed, true, 0, 9, ""}, {.Confirmed, true, 0, 0, "other"},
	}
	for k, i in cases {
		fake := Fake_Rerun{outcome = k.outcome, published = true, admit = k.admit, revision = k.revision, parent = k.parent, step = k.step}
		server: Rerun_Server
		rerun_test_server(t, &server, &fake)
		text, _ := rerun_exec(&server, rerun_body(RERUN_DOC))
		testing.expect_value(t, fake.calls, 1)
		testing.expect(t, !strings.contains(text, `"data"`), "no success data")
		testing.expect_value(t, text, RERUN_REFUSAL)
		testing.expect_value(t, server.ctl.replies, u8(0))
		testing.expect_value(t, server.ctl.settlements, u8(0))
		testing.expect_value(t, server.admissions, 0)
		testing.expect(t, cs.cs_invariant(&server.ctl))
		_ = i
	}
	// An admitted, published and confirmed child that did not succeed.
	for terminal in ([?]tr.Terminal{.Failed, .Cancelled}) {
		fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true, terminal = terminal}
		server: Rerun_Server
		rerun_test_server(t, &server, &fake)
		text, _ := rerun_exec(&server, rerun_body(RERUN_DOC))
		testing.expect_value(t, text, RERUN_REFUSAL)
		testing.expect_value(t, server.admissions, 1)
		testing.expect_value(t, server.ctl.replies, u8(0))
		testing.expect(t, cs.cs_invariant(&server.ctl))
	}
}

@(test)
rerun_confirmed_without_admission_is_never_success :: proc(t: ^testing.T) {
	// The owner reports a confirmed child but never asked for admission.
	fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = false}
	server: Rerun_Server
	rerun_test_server(t, &server, &fake)
	text, _ := rerun_exec(&server, rerun_body(RERUN_DOC))
	testing.expect(t, !strings.contains(text, `"data"`))
	testing.expect_value(t, server.ctl.replies, u8(0))
}

@(test)
rerun_ambiguous_commit_is_a_failure_and_never_retried :: proc(t: ^testing.T) {
	// Admitted, names may exist, but the owner could not confirm the child.
	fake := Fake_Rerun{outcome = .Failed, published = false, admit = true}
	server: Rerun_Server
	rerun_test_server(t, &server, &fake)
	text, _ := rerun_exec(&server, rerun_body(RERUN_DOC))
	testing.expect(t, !strings.contains(text, `"data"`))
	testing.expect_value(t, server.admissions, 1)
	testing.expect_value(t, server.ctl.settlements, u8(0))
	testing.expect_value(t, server.ctl.replies, u8(0))
	// A duplicate submission after the ambiguity does not call the owner again.
	_, _ = rerun_exec(&server, rerun_body(RERUN_DOC))
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.dispatches, 1)
	testing.expect(t, cs.cs_invariant(&server.ctl))
}

@(test)
rerun_serves_at_most_one_dispatch :: proc(t: ^testing.T) {
	fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
	server: Rerun_Server
	rerun_test_server(t, &server, &fake)
	first, _ := rerun_exec(&server, rerun_body(RERUN_DOC))
	testing.expect_value(t, first, rerun_expected("8"))
	second, _ := rerun_exec(&server, rerun_body(RERUN_DOC))
	testing.expect(t, !strings.contains(second, `"data"`))
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.dispatches, 1)
	testing.expect(t, cs.cs_invariant(&server.ctl))
}

@(test)
rerun_retired_generation_refuses_at_the_owner_admission :: proc(t: ^testing.T) {
	fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
	server: Rerun_Server
	rerun_test_server(t, &server, &fake)
	// Retirement after reservation but before the owner admission.
	testing.expect(t, cs.cs_retire(&server.ctl))
	text, _ := rerun_exec(&server, rerun_body(RERUN_DOC))
	testing.expect(t, !strings.contains(text, `"data"`))
	testing.expect_value(t, server.admissions, 0)
	testing.expect_value(t, server.ctl.replies, u8(0))

	// Retirement after the owner confirmed the child and before the reply.
	owner := Retiring_Owner{fake = {outcome = .Confirmed, published = true, admit = true}}
	confirmed: Rerun_Server
	rerun_test_server(t, &confirmed, &owner.fake)
	owner.server = &confirmed
	confirmed.run, confirmed.ctx = retiring_rerun, rawptr(&owner)
	late, _ := rerun_exec(&confirmed, rerun_body(RERUN_DOC))
	testing.expect_value(t, late, RERUN_REFUSAL)
	testing.expect_value(t, owner.fake.calls, 1)
	testing.expect_value(t, confirmed.admissions, 1)
	testing.expect_value(t, confirmed.ctl.replies, u8(0))
	testing.expect(t, cs.cs_invariant(&confirmed.ctl))
}

@(private = "file")
Retiring_Owner :: struct {
	fake:   Fake_Rerun,
	server: ^Rerun_Server,
}

// Confirms like the real owner, then loses the write authority.
@(private = "file")
retiring_rerun :: proc(ctx: rawptr, req: runhost.Derive_Request, guard: ^runhost.Rerun_Guard) -> runhost.Rerun_Result {
	owner := cast(^Retiring_Owner)ctx
	result := fake_rerun(rawptr(&owner.fake), req, guard)
	_ = cs.cs_retire(&owner.server.ctl)
	return result
}

@(test)
rerun_foreign_principal_dispatches_nothing :: proc(t: ^testing.T) {
	fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
	server: Rerun_Server
	rerun_test_server(t, &server, &fake)
	stranger: u8
	text, _ := rerun_exec(&server, rerun_body(RERUN_DOC), rawptr(&stranger))
	testing.expect(t, !strings.contains(text, `"data"`))
	// rerun_exec reads a nil principal as the launch one, so call the server directly.
	response, err := rerun_server_execute_proc(rawptr(&server), nil, rerun_body(RERUN_DOC), rerun_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect(t, !strings.contains(string(response.body), `"data"`))
	testing.expect_value(t, fake.calls, 0)
	testing.expect_value(t, server.dispatches, 0)
}

@(test)
rerun_response_budget_is_checked_before_dispatch :: proc(t: ^testing.T) {
	fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
	server: Rerun_Server
	rerun_test_server(t, &server, &fake)
	limits := rerun_limits()
	limits.response_bytes = 16
	response, err := rerun_server_execute_proc(rawptr(&server), rerun_principal(&server), rerun_body(RERUN_DOC), limits, context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect_value(t, fake.calls, 0)
	testing.expect(t, !strings.contains(string(response.body), `"workflowRerun":"`))
}

@(test)
lineage_read_encodes_one_json_string :: proc(t: ^testing.T) {
	read := Fake_Lineage_Read{ok = true, body = `{"parent":"7","child":"8","note":"a\"b\\c"}`}
	server: Rerun_Server
	lineage_test_server(t, &server, &read)
	text, outcome := rerun_exec(&server, rerun_body(LINEAGE_DOC))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, `{"data":{"sessionLineage":"{\"parent\":\"7\",\"child\":\"8\",\"note\":\"a\\\"b\\\\c\"}"}}`)
	testing.expect_value(t, read.calls, 1)
	testing.expect_value(t, read.id, u64(8))
	testing.expect_value(t, read.root, RERUN_ROOT)
	testing.expect_value(t, server.session.read, rs.Read_State.Succeeded)
	// A second request in the same generation never reads again.
	again, _ := rerun_exec(&server, rerun_body(LINEAGE_DOC))
	testing.expect(t, !strings.contains(again, `"data"`))
	testing.expect_value(t, read.calls, 1)
}

@(test)
lineage_refusals_and_failures_read_nothing_or_fail_closed :: proc(t: ^testing.T) {
	refused := [?]string{
		`query { sessionLineage(childId: \"9\") }`,
		`query { sessionLineage }`,
		`query { a: sessionLineage(childId: \"8\") }`,
		`query { sessionLineage(childId: \"8\", parentId: \"7\") }`,
		`mutation { sessionLineage(childId: \"8\") }`,
		`mutation { workflowRerun(parentId: \"7\", childId: \"8\", fromStep: \"review\", ifRevision: \"12\") }`,
		`mutation { lineageUnavailable }`,
		`{ __typename }`,
	}
	for document in refused {
		read := Fake_Lineage_Read{ok = true, body = `{}`}
		server: Rerun_Server
		lineage_test_server(t, &server, &read)
		text, _ := rerun_exec(&server, rerun_body(document))
		testing.expect_value(t, read.calls, 0)
		testing.expect(t, !strings.contains(text, `"sessionLineage":"`), document)
	}
	// An unavailable read is a fixed error without payload or path.
	failing := Fake_Lineage_Read{ok = false}
	server: Rerun_Server
	lineage_test_server(t, &server, &failing)
	text, _ := rerun_exec(&server, rerun_body(LINEAGE_DOC))
	testing.expect_value(t, failing.calls, 1)
	testing.expect(t, !strings.contains(text, `"data"`))
	testing.expect(t, !strings.contains(text, RERUN_ROOT))
	testing.expect_value(t, server.session.read, rs.Read_State.Unavailable)
	// A body that cannot be escaped or does not fit fails closed.
	for body in ([?]string{"{\"x\":\"\x01\"}", `{"x":"0123456789012345678901234567890123456789"}`}) {
		bad := Fake_Lineage_Read{ok = true, body = body}
		s2: Rerun_Server
		lineage_test_server(t, &s2, &bad)
		limits := rerun_limits()
		if strings.contains(body, "0123") { limits.response_bytes = 64 }
		response, err := rerun_server_execute_proc(rawptr(&s2), rerun_principal(&s2), rerun_body(LINEAGE_DOC), limits, context.allocator)
		testing.expect_value(t, err, gql.Exec_Error.None)
		testing.expect(t, !strings.contains(string(response.body), `"sessionLineage":"{`), "fail closed")
		gql.destroy_response(&response, context.allocator)
	}
}

// Fails exactly the Nth allocation of one request, then behaves normally.
@(private = "file")
Fail_Alloc :: struct {
	backing: mem.Allocator,
	count:   int,
	fail_at: int,
}

@(private = "file")
fail_alloc_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, align: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Fail_Alloc)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at { return nil, .Out_Of_Memory }
	}
	return f.backing.procedure(f.backing.data, mode, size, align, old, old_size, loc)
}

@(test)
rerun_allocation_failures_fail_closed :: proc(t: ^testing.T) {
	buffer := make([]u8, 1 << 20)
	defer delete(buffer)
	body := `{"parent":"7","child":"8"}`
	expected_read := `{"data":{"sessionLineage":"{\"parent\":\"7\",\"child\":\"8\"}"}}`
	for fail_at in 0 ..< 64 {
		// A rerun with the Nth allocation failing never calls the owner twice and
		// never returns anything but the exact success or no data.
		arena: mem.Arena
		mem.arena_init(&arena, buffer)
		failing := Fail_Alloc{backing = mem.arena_allocator(&arena), fail_at = fail_at}
		allocator := mem.Allocator{procedure = fail_alloc_proc, data = &failing}
		fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
		server: Rerun_Server
		rerun_test_server(t, &server, &fake)
		response, err := rerun_server_execute_proc(rawptr(&server), rerun_principal(&server), rerun_body(RERUN_DOC), rerun_limits(), allocator)
		testing.expect_value(t, err, gql.Exec_Error.None)
		testing.expect(t, fake.calls <= 1)
		text := string(response.body)
		if strings.contains(text, `"data"`) { testing.expect_value(t, text, rerun_expected("8")) }
		if fake.calls == 0 { testing.expect(t, !strings.contains(text, `"data"`)) }

		// The same sweep for the confirmed read.
		mem.arena_init(&arena, buffer)
		failing = Fail_Alloc{backing = mem.arena_allocator(&arena), fail_at = fail_at}
		read := Fake_Lineage_Read{ok = true, body = body}
		lineage: Rerun_Server
		lineage_test_server(t, &lineage, &read)
		response, err = rerun_server_execute_proc(rawptr(&lineage), rerun_principal(&lineage), rerun_body(LINEAGE_DOC), rerun_limits(), allocator)
		testing.expect_value(t, err, gql.Exec_Error.None)
		text = string(response.body)
		if strings.contains(text, `"data"`) { testing.expect_value(t, text, expected_read) }
	}
}
