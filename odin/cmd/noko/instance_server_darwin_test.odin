#+test
#+build darwin
package main

// Admission and dispatch counts of the instance host over a synthetic domain
// call, so zero entries means zero store access.

import "core:mem"
import "core:strings"
import "core:testing"
import ins "../../instances"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
Fake_Domain :: struct {
	calls:   int,
	verb:    ins.Verb,
	failure: ins.Error,
	// Members of the last decoded operation that do not borrow the request.
	selector:     ins.Workflow_Scope,
	has_selector: bool,
	keep_name:    bool,
	all:          bool,
	variables:    int,
}

// The injected procedure has no context pointer, so the single test thread
// shares one recorder.
@(private = "file")
fake_domain: Fake_Domain

@(private = "file")
fake_execute :: proc(target: ins.Target, op: ins.Operation, allocator: mem.Allocator) -> (r: ins.Result) {
	fake_domain.calls += 1
	fake_domain.verb = op.verb
	fake_domain.selector, fake_domain.has_selector = op.workflow_scope, op.has_workflow_scope
	fake_domain.keep_name, fake_domain.all, fake_domain.variables = op.keep_name, op.all, len(op.env)
	r.allocator = allocator
	if fake_domain.failure != .None {
		r.error = fake_domain.failure
		if op.verb == .Show { r.revision = 3 }
		return
	}
	if op.verb == .Remove {
		r.removed, r.revision = true, 2
		r.identity, _ = ins.text_make("nightly")
		return
	}
	if op.verb == .List { return }
	r.items = make([]ins.Instance, 1, allocator)
	r.items[0].identity, _ = ins.text_make("nightly")
	r.items[0].revision = 1
	return
}

@(private = "file")
send :: proc(t: ^testing.T, mode: Instance_Mode, definition, document: string, failure := ins.Error.None, historical := false) -> (text: string, calls: int) {
	fake_domain = {failure = failure}
	server: Instance_Server
	testing.expect(t, instance_server_init(&server, {"/CANARY-INSTANCE-ROOT", "local", .User}, mode, definition, fake_execute, historical))
	testing.expect(t, instance_server_mount_ok(&server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
	body := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	response, err := instance_server_execute_proc(rawptr(&server), instance_principal(&server), transmute([]u8)body, instance_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect(t, err == .None)
	text = strings.clone(string(response.body), context.temp_allocator)
	testing.expect(t, !strings.contains(text, "CANARY"))
	return text, fake_domain.calls
}

@(test)
instance_admitted_requests_dispatch_once :: proc(t: ^testing.T) {
	text, calls := send(t, .Read, "", `{ workflowInstance(identity: \"nightly\") { identity revision } }`)
	testing.expect(t, calls == 1 && strings.contains(text, `"identity":"nightly"`))
	text, calls = send(t, .Read, "", `{ workflowInstances(limit: 32) { hasMore instances { identity } } }`)
	testing.expect(t, calls == 1 && strings.contains(text, `"hasMore":false`))
	text, calls = send(t, .Write, "/private/plan.json", `mutation { createWorkflowInstance(identity: \"nightly\", workflow: \"report\", displayName: \"N\", ifRevision: \"0\") { revision } }`)
	testing.expect(t, calls == 1 && fake_domain.verb == .Create && strings.contains(text, `"revision":"1"`))
	text, calls = send(t, .Write, "", `mutation { updateWorkflowInstance(identity: \"nightly\", displayName: \"N\", ifRevision: \"1\") { revision } }`)
	testing.expect(t, calls == 1 && fake_domain.verb == .Update)
	text, calls = send(t, .Write, "", `mutation { deleteWorkflowInstance(identity: \"nightly\", ifRevision: \"1\") { removed revision } }`)
	testing.expect(t, calls == 1 && strings.contains(text, `"removed":true`))
}

@(test)
instance_domain_failures_carry_a_stable_reason :: proc(t: ^testing.T) {
	text, calls := send(t, .Read, "", `{ workflowInstance(identity: \"nightly\") { identity } }`, .Not_Found)
	testing.expect_value(t, calls, 1)
	testing.expect_value(t, text, `{"data":null,"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER","reason":"NotFound","revision":"3"}}]}`)
	text, calls = send(t, .Write, "", `mutation { deleteWorkflowInstance(identity: \"nightly\", ifRevision: \"1\") { removed } }`, .Stale)
	testing.expect_value(t, calls, 1)
	testing.expect_value(t, text, `{"data":null,"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER","reason":"Stale"}}]}`)
}

@(test)
instance_rejected_requests_never_enter_the_domain :: proc(t: ^testing.T) {
	create := `mutation { createWorkflowInstance(identity: \"a\", workflow: \"w\", displayName: \"N\", ifRevision: \"0\") { revision } }`
	show := `{ workflowInstance(identity: \"a\") { identity } }`
	remove := `mutation { deleteWorkflowInstance(identity: \"a\", ifRevision: \"1\") { removed } }`
	cases := []struct {
		mode:     Instance_Mode,
		document: string,
	} {
		{.Read, remove},
		{.Read, create},
		{.Write, show},
		{.Write, create}, // create is not mounted without a definition
		{.Read, `{ workflowInstance(identity: \"a\") { identity configuration } }`},
		{.Read, `{ x: workflowInstance(identity: \"a\") { identity } }`},
		{.Read, `{ workflowInstance(identity: \"a\") { alias: identity } }`},
		{.Read, `{ workflowInstance(identity: \"a\") { identity } workflowInstances { hasMore } }`},
		{.Read, `{ workflowInstance { identity } }`},
		{.Read, `{ workflowInstance(identity: null) { identity } }`},
		{.Read, `{ workflowInstance(identity: 7) { identity } }`},
		{.Read, `{ workflowInstance(identity: \"a\", store: \"/x\") { identity } }`},
		{.Read, `{ workflowInstance(identity: \"..\") { identity } }`},
		{.Read, `{ workflowInstances(limit: 33) { hasMore } }`},
		{.Read, `{ workflowInstances(limit: 0) { hasMore } }`},
		{.Write, `mutation { deleteWorkflowInstance(identity: \"a\", ifRevision: \"01\") { removed } }`},
		{.Write, `mutation { updateWorkflowInstance(identity: \"a\", displayName: \" N\", ifRevision: \"1\") { revision } }`},
		{.Write, `mutation { deleteWorkflowInstance(identity: \"a\", ifRevision: \"1\") { unknown } }`},
	}
	for item in cases {
		text, calls := send(t, item.mode, "", item.document)
		testing.expectf(t, calls == 0 && strings.contains(text, `"errors"`), "%s: %d calls, %s", item.document, calls, text)
	}
	// With create mounted, no caller can add configuration, a source, a digest,
	// a grant or a store to the request.
	for extra in ([]string{
		`configuration: {}`,
		`sourceIdentity: \"x\"`,
		`definition: \"/x\"`,
		`workflowRevision: \"x\"`,
		`planInstance: \"x\"`,
		`grants: []`,
		`profile: \"other\"`,
		`scope: \"project\"`,
	}) {
		document := strings.concatenate({
			`mutation { createWorkflowInstance(identity: \"a\", workflow: \"w\", displayName: \"N\", ifRevision: \"0\", `,
			extra, `) { revision } }`,
		}, context.temp_allocator)
		text, calls := send(t, .Write, "/private/plan.json", document)
		testing.expectf(t, calls == 0 && strings.contains(text, `"errors"`), "%s: %d calls, %s", extra, calls, text)
	}
}

@(test)
instance_optional_null_arguments_are_omitted :: proc(t: ^testing.T) {
	text, calls := send(t, .Read, "", `{ workflowInstances(workflow: null, after: null, limit: null) { hasMore } }`)
	testing.expectf(t, calls == 1 && strings.contains(text, `"hasMore":false`), "%s", text)
	testing.expect(t, !fake_domain.all && !fake_domain.has_selector)
}

@(test)
instance_historical_inputs_share_the_decoder :: proc(t: ^testing.T) {
	text, calls := send(t, .Write, "/private/plan.json", `mutation { createWorkflowInstance(input: {identity: \"a\", workflowId: \"w\", ifRevision: \"0\", displayName: null, configuration: {environmentVariables: {_A: \"CANARY-VALUE\", B: \"\"}}}) }`, historical = true)
	testing.expectf(t, calls == 1 && fake_domain.verb == .Create && strings.contains(text, `"identity":"nightly"`), "%s", text)
	testing.expect(t, fake_domain.has_selector && fake_domain.selector == .Auto && fake_domain.keep_name && fake_domain.variables == 2)
	text, calls = send(t, .Write, "", `mutation { updateWorkflowInstance(input: {identity: \"a\", ifRevision: \"1\", scope: \"user\", configuration: null}) }`, historical = true)
	testing.expectf(t, calls == 1 && fake_domain.verb == .Update && !fake_domain.has_selector && fake_domain.keep_name, "%s", text)
	text, calls = send(t, .Read, "", `{ workflowInstances(scope: null, workflowScope: \"project\") }`, historical = true)
	testing.expectf(t, calls == 1 && text == `{"data":{"workflowInstances":[]}}`, "%s", text)
	testing.expect(t, fake_domain.all && fake_domain.has_selector && fake_domain.selector == .Project)

	for document in ([]string{
		`mutation { updateWorkflowInstance(input: {identity: \"a\"}) }`,
		`mutation { updateWorkflowInstance(input: {identity: \"a\", ifRevision: \"1\", scope: \"project\"}) }`,
		`mutation { updateWorkflowInstance(input: {identity: \"a\", ifRevision: \"1\", profile: \"other\"}) }`,
		`mutation { updateWorkflowInstance(input: {identity: \"a\", ifRevision: \"1\", configuration: {workingDirectory: \"/x\"}}) }`,
		`mutation { updateWorkflowInstance(input: {identity: \"a\", ifRevision: \"1\", configuration: {environmentVariables: {A: 7}}}) }`,
		`mutation { updateWorkflowInstance(input: {identity: \"a\", ifRevision: \"1\", configuration: {environmentVariables: {A_B: \"v\"}, defaultVariables: {}}}) }`,
		`mutation { updateWorkflowInstance(input: \"a\") }`,
		`mutation { deleteWorkflowInstance(identity: \"a\") }`,
	}) {
		text, calls = send(t, .Write, "", document, historical = true)
		testing.expectf(t, calls == 0 && strings.contains(text, `"errors"`), "%s: %d calls, %s", document, calls, text)
	}
	// Names that a literal cannot spell arrive as variables in the loopback gate.
	text, calls = send(t, .Read, "", `mutation { deleteWorkflowInstance(identity: \"a\", ifRevision: \"1\") }`, historical = true)
	testing.expectf(t, calls == 0 && strings.contains(text, `"errors"`), "%s", text)
}

@(test)
instance_parse_accepts_only_the_documented_order :: proc(t: ^testing.T) {
	base := []string{"show", "--store", "/s", "--profile", "p", "--scope", "user", "--identity", "i"}
	cmd, help, ok := instance_parse(base)
	testing.expect(t, ok && help == "" && cmd.op.verb == .Show && cmd.target.root == "/s")
	for bad in ([][]string{
		{},
		{"show"},
		{"show", "--profile", "p", "--store", "/s", "--scope", "user", "--identity", "i"},
		{"show", "--store", "s", "--profile", "p", "--scope", "user", "--identity", "i"},
		{"show", "--store", "/s", "--profile", "p", "--scope", "global", "--identity", "i"},
		{"show", "--store", "/s", "--profile", "p", "--scope", "user", "--identity", "i", "--identity", "i"},
		{"remove", "--store", "/s", "--profile", "p", "--scope", "user", "--identity", "i", "--if-revision", "01"},
		{"list", "--store", "/s", "--profile", "p", "--scope", "user", "--limit", "33"},
		{"list", "--store", "/s", "--profile", "p", "--scope", "user", "--after", "a", "--workflow", "w"},
		{"serve", "--store", "/s", "--profile", "p", "--scope", "user", "--once", "--allow", "read", "--definition", "/f"},
		{"serve", "--store", "/s", "--profile", "p", "--scope", "user", "--once", "--allow", "admin"},
	}) {
		_, _, accepted := instance_parse(bad)
		testing.expectf(t, !accepted, "%v", bad)
	}
}
