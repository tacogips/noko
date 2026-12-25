#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

// Counting inspect read. A second call would answer a different revision, so
// any request that observed two snapshots would show it.
Fake_Models :: struct {
	calls:   int,
	ok:      bool,
	root:    string,
	run_id:  u64,
	journal: u64,
}

@(private = "file")
fake_choice :: proc(model: string, arena: mem.Allocator) -> gql.Value {
	fields := make([]gql.Field_Value, 4, arena)
	fields[0] = {name = "adapter", value = gql.v_str("claude_code")}
	fields[1] = {name = "model", value = gql.v_str(model)}
	fields[2] = {name = "profile", value = gql.v_null()}
	fields[3] = {name = "effort", value = gql.v_null()}
	return gql.v_obj(fields)
}

@(private = "file")
fake_step :: proc(name, desired: string, last: string, dispatches: string, arena: mem.Allocator) -> gql.Value {
	row := make([]gql.Field_Value, 4, arena)
	row[0] = {name = "step", value = gql.v_str(name)}
	row[1] = {name = "desired", value = fake_choice(desired, arena)}
	row[2] = {name = "lastDispatched", value = gql.v_null() if len(last) == 0 else fake_choice(last, arena)}
	row[3] = {name = "dispatches", value = gql.v_str(dispatches)}
	return gql.v_obj(row)
}

fake_models :: proc(ctx: rawptr, root: string, id: u64, arena: mem.Allocator) -> (gql.Value, bool) {
	fake := cast(^Fake_Models)ctx
	fake.calls += 1
	fake.root, fake.run_id = root, id
	if !fake.ok { return {}, false }
	journal := "5" if fake.calls == 1 else "99"
	fields := make([]gql.Field_Value, 8, arena)
	choices := make([]gql.Value, 2, arena)
	choices[0] = fake_choice("m-base", arena)
	choices[1] = fake_choice("m-alt", arena)
	steps := make([]gql.Value, 2, arena)
	steps[0] = fake_step("a", "m-alt", "m-base", "1", arena)
	steps[1] = fake_step("b", "m-alt", "", "0", arena)
	fields[0] = {name = "sessionId", value = gql.v_str("7")}
	fields[1] = {name = "journalRevision", value = gql.v_str(journal)}
	fields[2] = {name = "modelRevision", value = gql.v_str("1")}
	fields[3] = {name = "terminal", value = gql.v_bool(false)}
	fields[4] = {name = "mode", value = gql.v_str("models")}
	fields[5] = {name = "default", value = fake_choice("m-base", arena)}
	fields[6] = {name = "choices", value = gql.v_list(choices)}
	fields[7] = {name = "steps", value = gql.v_list(steps)}
	return gql.v_obj(fields), true
}

MODELS_FIELDS :: `sessionId journalRevision modelRevision terminal mode default { adapter model profile effort } choices { adapter model profile effort } steps { step desired { adapter model profile effort } lastDispatched { adapter model profile effort } dispatches }`

@(private = "file")
models_request_server :: proc(t: ^testing.T, server: ^Models_Server, fake: ^Fake_Models) {
	testing.expect(t, models_server_init(server, ROOT_SENTINEL, 7, fake_models, fake))
	testing.expect(t, models_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	testing.expect(t, rs.rs_identify(&server.session, true))
}

@(private = "file")
models_run :: proc(server: ^Models_Server, document: string, variables := "", operation := "") -> (text: string, outcome: gql.Outcome) {
	name := "" if len(operation) == 0 else strings.concatenate({`,"operationName":"`, operation, `"`}, context.temp_allocator)
	body := strings.concatenate({`{"query":"`, document, `"`, variables, name, `}`}, context.temp_allocator)
	response, err := models_server_execute_proc(rawptr(server), models_principal(server), transmute([]byte)body, runtime_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

@(test)
models_projects_the_exact_public_shape :: proc(t: ^testing.T) {
	fake := Fake_Models{ok = true}
	server: Models_Server
	models_request_server(t, &server, &fake)
	text, outcome := models_run(&server, "{ sessionModels { " + MODELS_FIELDS + " } }")
	testing.expect_value(t, outcome, gql.Outcome.Data)
	base := `{"adapter":"claude_code","model":"m-base","profile":null,"effort":null}`
	alt := `{"adapter":"claude_code","model":"m-alt","profile":null,"effort":null}`
	want := strings.concatenate({
		`{"data":{"sessionModels":{"sessionId":"7","journalRevision":"5","modelRevision":"1","terminal":false,"mode":"models","default":`, base,
		`,"choices":[`, base, `,`, alt, `],"steps":[{"step":"a","desired":`, alt, `,"lastDispatched":`, base,
		`,"dispatches":"1"},{"step":"b","desired":`, alt, `,"lastDispatched":null,"dispatches":"0"}]}}}`,
	}, context.temp_allocator)
	testing.expect_value(t, text, want)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.run_id, u64(7))
	testing.expect_value(t, fake.root, ROOT_SENTINEL)
	testing.expect_value(t, server.session.read, rs.Read_State.Succeeded)
}

@(test)
aliases_fragments_and_variables_use_one_read :: proc(t: ^testing.T) {
	documents := [?]string {
		`{ a: sessionModels { x: sessionId y: sessionId steps { s: step s2: step } } }`,
		`{ ...F } fragment F on Query { sessionModels { sessionId ...G } } fragment G on SessionModels { terminal }`,
		`{ ... on Query { sessionModels { sessionId } } }`,
		`query($s: Boolean! = false) { sessionModels @skip(if: $s) { sessionId } }`,
		`query Named { sessionModels { sessionId } }`,
	}
	for document in documents {
		fake := Fake_Models{ok = true}
		server: Models_Server
		models_request_server(t, &server, &fake)
		text, outcome := models_run(&server, document, "", "Named" if strings.contains(document, "Named") else "")
		testing.expectf(t, outcome == .Data, "%s answered %s", document, text)
		testing.expectf(t, fake.calls == 1, "%s read %d times", document, fake.calls)
		testing.expectf(t, !strings.contains(text, `"99"`), "%s observed a second snapshot", document)
	}
}

@(test)
skipped_sole_root_reads_nothing :: proc(t: ^testing.T) {
	fake := Fake_Models{ok = true}
	server: Models_Server
	models_request_server(t, &server, &fake)
	text, outcome := models_run(&server, `query($s: Boolean!) { sessionModels @skip(if: $s) { sessionId } }`, `,"variables":{"s":true}`)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, `{"data":{}}`)
	testing.expect_value(t, fake.calls, 0)
}

@(test)
invalid_shapes_and_foreign_roots_perform_no_read :: proc(t: ^testing.T) {
	documents := [?]string {
		`{ sessionModels(id: 8) { sessionId } }`,
		`{ sessionModels { path } }`,
		`{ sessionModels { journalDigest } }`,
		`{ sessionModels { steps { prompt } } }`,
		`{ sessionModels { requests } }`,
		`{ sessionStatus { sessionId } }`,
		`{ sessionEvents { headRevision } }`,
		`{ providers { id } }`,
		`{ modelCatalog { id } }`,
		`mutation { sessionModels { sessionId } }`,
		`subscription { sessionModels { sessionId } }`,
		`{ a: sessionModels { sessionId } b: sessionModels { sessionId } }`,
		`{ sessionModels { sessionId } sessionModels { terminal } }`,
		`{ sessionModels { sessionId } sessionStatus { sessionId } }`,
		`{ sessionStatus { sessionId } sessionModels { sessionId } }`,
		`{ ...F } fragment F on Query { ...F }`,
		`query($s: Boolean!) { sessionModels @skip(if: $s) { sessionId } }`,
		`query A { sessionModels { sessionId } } query B { sessionModels { terminal } }`,
		`query A { sessionModels { sessionId } } query B { sessionStatus { sessionId } }`,
	}
	for document in documents {
		fake := Fake_Models{ok = true}
		server: Models_Server
		models_request_server(t, &server, &fake)
		text, outcome := models_run(&server, document)
		testing.expectf(t, outcome != .Data, "%s answered %s", document, text)
		testing.expectf(t, fake.calls == 0, "%s read %d times", document, fake.calls)
	}
}

@(test)
failed_read_is_a_resolver_error_with_null_data :: proc(t: ^testing.T) {
	fake := Fake_Models{ok = false}
	server: Models_Server
	models_request_server(t, &server, &fake)
	text, outcome := models_run(&server, `{ sessionModels { sessionId } }`)
	testing.expect(t, outcome != .Data, text)
	testing.expect(t, strings.contains(text, "RESOLVER") && strings.contains(text, `"data":null`), text)
	testing.expect(t, !strings.contains(text, ROOT_SENTINEL) && !strings.contains(text, "claude_code"), text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.session.read, rs.Read_State.Unavailable)
}

@(test)
foreign_principal_and_missing_identity_perform_no_models_read :: proc(t: ^testing.T) {
	fake := Fake_Models{ok = true}
	server: Models_Server
	models_request_server(t, &server, &fake)
	other: u8
	body := `{"query":"{ sessionModels { sessionId } }"}`
	response, err := models_server_execute_proc(rawptr(&server), rawptr(&other), transmute([]byte)body, runtime_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect(t, err != .None || response.outcome != .Data)
	testing.expect_value(t, fake.calls, 0)
	// Without identification the wrapper refuses the dispatch.
	fake2 := Fake_Models{ok = true}
	server2: Models_Server
	testing.expect(t, models_server_init(&server2, ROOT_SENTINEL, 7, fake_models, &fake2))
	testing.expect(t, rs.rs_prepare(&server2.session, true) && rs.rs_bind(&server2.session, true) && rs.rs_begin(&server2.session))
	_, outcome := models_run(&server2, `{ sessionModels { sessionId } }`)
	testing.expect(t, outcome != .Data)
	testing.expect_value(t, fake2.calls, 0)
}

@(test)
models_parse_accepts_only_the_exact_opt_in :: proc(t: ^testing.T) {
	opts, help, ok := runtime_serve_parse([]string{"--runtime", "7", "--store", "/r", "--once", "--models"})
	testing.expect(t, ok && !help && opts.models && !opts.events && opts.run_id == 7 && opts.root == "/r")
	opts, _, ok = runtime_serve_parse([]string{"--runtime", "7", "--store", "/r", "--once"})
	testing.expect(t, ok && !opts.models)
	opts, _, ok = runtime_serve_parse([]string{"--runtime", "7", "--store", "/r", "--once", "--events"})
	testing.expect(t, ok && opts.events && !opts.models)
	invalid := [?][]string {
		{"--runtime", "7", "--store", "/r", "--once", "--models", "--models"},
		{"--runtime", "7", "--store", "/r", "--once", "--models", "--events"},
		{"--runtime", "7", "--store", "/r", "--once", "--events", "--models"},
		{"--runtime", "7", "--store", "/r", "--models", "--once"},
		{"--runtime", "7", "--store", "/r", "--once", "--model"},
		{"--runtime", "7", "--models", "--store", "/r", "--once"},
		{"--runtime", "7", "--store", "rel", "--once", "--models"},
		{"--runtime", "0", "--store", "/r", "--once", "--models"},
	}
	for form in invalid {
		_, _, valid := runtime_serve_parse(form)
		testing.expectf(t, !valid, "%v parsed", form)
	}
}
