#+test
#+build darwin
package main

// Host tests of executeWorkflow and rerunSession with a counting owner. The
// real derive and launch paths are covered by tests/graphql_operations.

import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import lg "../../launchgate"
import runhost "../../runhost"
import rs "../../runtimesession"
import tr "../../typedrun"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
Typed_Calls :: struct {
	launches: int,
	commits:  int,
}

// A stop after bind still reaches the owner call, where the gate refuses the
// commit even when every measured fact is true.
@(private = "file")
typed_stopped_launch :: proc(ctx: rawptr, intent: ^runhost.Launch_Intent, gate: ^lg.Gate, live: runhost.Launch_Live_Proc, live_ctx: rawptr) -> runhost.Launch_Report {
	calls := cast(^Typed_Calls)ctx
	calls.launches += 1
	if lg.lg_commit(gate, {intent = true, owner = true, unused = true, live = true}) { calls.commits += 1 }
	return {}
}

// A report that claims success with no durable identity record behind it.
@(private = "file")
typed_claimed_launch :: proc(ctx: rawptr, intent: ^runhost.Launch_Intent, gate: ^lg.Gate, live: runhost.Launch_Live_Proc, live_ctx: rawptr) -> runhost.Launch_Report {
	(cast(^Typed_Calls)ctx).launches += 1
	return {ok = true, session_id = 7, revision = 1, terminal = true, cause = "succeeded"}
}

@(private = "file")
typed_fake_launch :: proc(ctx: rawptr, intent: ^runhost.Launch_Intent, gate: ^lg.Gate, live: runhost.Launch_Live_Proc, live_ctx: rawptr) -> runhost.Launch_Report {
	(cast(^Typed_Calls)ctx).launches += 1
	return {}
}

@(private = "file")
typed_execute_host :: proc(t: ^testing.T, host: ^Execute_Host) {
	host^ = {}
	execute_host_init(host, {req = {run_id = 7, max_steps = 5}, name = "wf", id = "wf-1", has_local_max = true}, time.tick_now())
	host.server.intent.entry_len = copy(host.server.intent.entry[:], "start")
	testing.expect(t, execute_mount_ok(rawptr(host)), "the pinned engine must accept the schema")
	testing.expect(t, lg.lg_prepare(&host.server.gate, true) && lg.lg_publish(&host.server.gate, true))
	testing.expect(t, rs.rs_prepare(&host.server.session, true) && rs.rs_bind(&host.server.session, true))
	testing.expect(t, rs.rs_begin(&host.server.session) && lg.lg_begin(&host.server.gate))
	testing.expect(t, rs.rs_identify(&host.server.session, true) && lg.lg_identify(&host.server.gate, true))
}

@(private = "file")
typed_execute :: proc(host: ^Execute_Host, calls: ^Typed_Calls, document: string, principal: rawptr, limits: gql.Limits) -> (string, gql.Outcome) {
	body := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	response, err := execute_dispatch(host, principal, transmute([]byte)body, limits, context.allocator, typed_fake_launch, calls)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

EXECUTE_OK_DOC :: `mutation { a: executeWorkflow(input: {workflowName: \"wf\", maxSteps: 5}, options: {entryStep: \"start\"}) { ...F } } fragment F on ExecuteWorkflowPayload { sessionId status exitCode }`

@(test)
typed_execute_refusals_never_enter_the_owner :: proc(t: ^testing.T) {
	cases := [?][2]string {
		{`mutation { executeWorkflow(input: {workflowName: \"other\"}) { sessionId } }`, "RESOLVER"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\", topic: \"x\"}) { sessionId } }`, "UNSUPPORTED"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\", botId: \" \"}) { sessionId } }`, "VALIDATION"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\", runtimeVariables: 3}) { sessionId } }`, "COERCION"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\", nodePatch: []}) { sessionId } }`, "COERCION"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\", runtimeVariables: {k: null}}) { sessionId } }`, "UNSUPPORTED"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\", runtimeVariables: {}, nodePatch: {start: {}}}) { sessionId } }`, "UNSUPPORTED"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\", runtimeVariables: {a: 1, a: 2}}) { sessionId } }`, "VALIDATION"},
		{`mutation($v: JSON) { executeWorkflow(input: {workflowName: \"wf\", runtimeVariables: $v}) { sessionId } }`, "VALIDATION"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\", maxSteps: 0}) { sessionId } }`, "VALIDATION"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\", maxSteps: 4}) { sessionId } }`, "RESOLVER"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\", stallRecovery: {strategy: NUDGE}}) { sessionId } }`, "UNSUPPORTED"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\"}, options: {entryStep: \"end\"}) { sessionId } }`, "RESOLVER"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\"}) @skip(if: true) { sessionId } }`, "VALIDATION"},
		{`mutation { a: executeWorkflow(input: {workflowName: \"wf\"}) { sessionId } b: executeWorkflow(input: {workflowName: \"wf\"}) { sessionId } }`, "RESOURCE_LIMIT"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\"}) { sessionId } executeWorkflow(input: {workflowName: \"wf\"}) { status } }`, "RESOURCE_LIMIT"},
		{`mutation { executeWorkflow(input: {workflowName: \"wf\", path: \"/x\"}) { sessionId } }`, "errors"},
	}
	for c in cases {
		host := new(Execute_Host)
		defer free(host)
		calls: Typed_Calls
		typed_execute_host(t, host)
		wide := launch_limits()
		wide.root_fields = 8
		text, outcome := typed_execute(host, &calls, c[0], launch_principal(&host.server), wide)
		testing.expectf(t, outcome != .Data && strings.contains(text, c[1]), "%s: %s", c[0], text)
		testing.expectf(t, calls.launches == 0 && host.server.launches == 0, "%s: owner entered", c[0])
		testing.expect_value(t, host.server.gate.starts, 0)
	}
	// Empty objects and nulls reach the owner with the same facts as omission.
	defaults := [?]string {
		`mutation { executeWorkflow(input: {workflowName: \"wf\"}) { sessionId } }`,
		`mutation { executeWorkflow(input: {workflowName: \"wf\", runtimeVariables: {}, nodePatch: {}}) { sessionId } }`,
		`mutation { executeWorkflow(input: {workflowName: \"wf\", runtimeVariables: null, nodePatch: null}) { sessionId } }`,
		`mutation($v: JSONObject = {}, $p: JSONObject = {}) { executeWorkflow(input: {workflowName: \"wf\", runtimeVariables: $v, nodePatch: $p}) { sessionId } }`,
	}
	for document in defaults {
		host := new(Execute_Host)
		defer free(host)
		calls: Typed_Calls
		typed_execute_host(t, host)
		_, _ = typed_execute(host, &calls, document, launch_principal(&host.server), launch_limits())
		testing.expectf(t, calls.launches == 1, "%s: the owner was not entered once", document)
		facts := host.facts
		testing.expectf(t, facts.runtime_variables.members == 0 && facts.node_patch.members == 0, "%s: members", document)
		facts.runtime_variables, facts.node_patch = {}, {}
		testing.expectf(t, facts == (tr.Execute_Facts{name_equal = true}), "%s: a default changed another fact", document)
	}
}

// Fails one allocation by ordinal and forwards everything else.
@(private)
Typed_Fail :: struct {
	backing: mem.Allocator,
	seen:    int,
	fail_at: int,
}

@(private)
typed_fail_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Typed_Fail)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		ordinal := f.seen
		f.seen += 1
		if ordinal == f.fail_at { return nil, .Out_Of_Memory }
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Each allocation of one request fails in turn. None of those reaches the owner.
@(private = "file")
typed_execute_sweep :: proc(t: ^testing.T, document: string, launches: int) {
	body := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	for fail_at in 0 ..< 4096 {
		host := new(Execute_Host)
		defer free(host)
		calls: Typed_Calls
		typed_execute_host(t, host)
		fail := Typed_Fail{backing = context.allocator, fail_at = fail_at}
		allocator := mem.Allocator{procedure = typed_fail_proc, data = &fail}
		response, _ := execute_dispatch(host, launch_principal(&host.server), transmute([]byte)body, launch_limits(), allocator, typed_fake_launch, &calls)
		if response.body != nil { gql.destroy_response(&response, allocator) }
		if fail.seen <= fail_at {
			testing.expect_value(t, calls.launches, launches)
			return
		}
		testing.expectf(t, calls.launches == 0, "allocation %d: the owner was entered", fail_at)
	}
	testing.expect(t, false, "the sweep did not reach a clean run")
}

@(test)
typed_execute_sends_nil_and_foreign_principals_nowhere :: proc(t: ^testing.T) {
	host := new(Execute_Host)
	defer free(host)
	calls: Typed_Calls
	typed_execute_host(t, host)
	other: u8
	for principal in ([]rawptr{nil, rawptr(&other)}) {
		text, outcome := typed_execute(host, &calls, EXECUTE_OK_DOC, principal, launch_limits())
		testing.expectf(t, outcome != .Data && strings.contains(text, "UNAUTHENTICATED"), "%s", text)
	}
	testing.expect_value(t, calls.launches, 0)
}

@(test)
typed_execute_enters_the_owner_once_and_fails_closed :: proc(t: ^testing.T) {
	host := new(Execute_Host)
	defer free(host)
	calls: Typed_Calls
	typed_execute_host(t, host)
	who := launch_principal(&host.server)
	text, outcome := typed_execute(host, &calls, EXECUTE_OK_DOC, who, launch_limits())
	testing.expectf(t, outcome != .Data && strings.contains(text, "RESOLVER"), "%s", text)
	testing.expect_value(t, calls.launches, 1)
	_, outcome = typed_execute(host, &calls, EXECUTE_OK_DOC, who, launch_limits())
	testing.expect(t, outcome != .Data)
	testing.expect_value(t, calls.launches, 1)
}

@(test)
typed_execute_reserves_within_the_response_budget_before_launch :: proc(t: ^testing.T) {
	host := new(Execute_Host)
	defer free(host)
	calls: Typed_Calls
	typed_execute_host(t, host)
	small := launch_limits()
	small.response_bytes = gql.MIN_RESPONSE_BYTES
	long := strings.repeat("x", 30, context.temp_allocator)
	fields := make([dynamic]string, context.temp_allocator)
	append(&fields, `mutation { executeWorkflow(input: {workflowName: \"wf\"}) {`)
	for suffix in ([]string{"a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l"}) {
		append(&fields, strings.concatenate({" ", long, suffix, ": status"}, context.temp_allocator))
	}
	append(&fields, ` } }`)
	text, outcome := typed_execute(host, &calls, strings.concatenate(fields[:], context.temp_allocator), launch_principal(&host.server), small)
	testing.expectf(t, outcome != .Data && strings.contains(text, "RESOURCE_LIMIT"), "%s", text)
	testing.expect_value(t, calls.launches, 0)
	typed_execute_sweep(t, EXECUTE_OK_DOC, 1)
	typed_execute_sweep(t, `mutation { executeWorkflow(input: {workflowName: \"wf\", nodePatch: {k: 1}}) { sessionId } }`, 0)
}

@(private = "file")
typed_execute_with :: proc(t: ^testing.T, host: ^Execute_Host, calls: ^Typed_Calls, run: Execute_Run_Proc, want: string) {
	body := strings.concatenate({`{"query":"`, EXECUTE_OK_DOC, `"}`}, context.temp_allocator)
	response, err := execute_dispatch(host, launch_principal(&host.server), transmute([]byte)body, launch_limits(), context.allocator, run, calls)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	testing.expect(t, response.outcome != .Data)
	testing.expectf(t, strings.contains(string(response.body), want), "%s", string(response.body))
}

@(test)
typed_execute_stop_after_bind_never_commits :: proc(t: ^testing.T) {
	host := new(Execute_Host)
	defer free(host)
	calls: Typed_Calls
	typed_execute_host(t, host)
	testing.expect(t, lg.lg_stop(&host.server.gate))
	typed_execute_with(t, host, &calls, typed_stopped_launch, "RESOLVER")
	testing.expect_value(t, calls.commits, 0)
	testing.expect_value(t, host.server.gate.starts, 0)
}

@(test)
typed_execute_spent_lifetime_never_enters_the_owner :: proc(t: ^testing.T) {
	host := new(Execute_Host)
	defer free(host)
	calls: Typed_Calls
	typed_execute_host(t, host)
	// The zero tick is more than one lifetime in the past on a booted machine.
	host.server.start = {}
	typed_execute_with(t, host, &calls, typed_fake_launch, "INTERNAL")
	testing.expect_value(t, calls.launches, 0)
}

@(test)
typed_execute_never_infers_success_without_identity :: proc(t: ^testing.T) {
	host := new(Execute_Host)
	defer free(host)
	calls: Typed_Calls
	typed_execute_host(t, host)
	typed_execute_with(t, host, &calls, typed_claimed_launch, "INTERNAL")
	testing.expect_value(t, calls.launches, 1)
}

@(test)
typed_parsers_accept_only_the_exact_forms :: proc(t: ^testing.T) {
	execute := []string{"--execute-workflow", "7", "--workflow-name", "wf", "--workflow-id", "wf-1", "--store", "/s", "--once", "--max-steps", "5", "/f.json"}
	opts, help, ok := execute_serve_parse(execute)
	testing.expect(t, ok && !help && opts.has_local_max)
	testing.expect_value(t, opts.req.max_steps, u32(5))
	testing.expect_value(t, opts.id, "wf-1")
	_, _, ok = execute_serve_parse([]string{"--execute-workflow", "7", "--workflow-id", "wf-1", "--workflow-name", "wf", "--store", "/s", "--once", "/f.json"})
	testing.expect(t, !ok)
	rerun := []string{"--rerun-session", "--workflow-id", "wf-1", "--once", "--allow", "rerun", "--if-revision", "12", "--store", "/s", "--run-id", "8",
		"--from-run", "7", "--from-step", "end", "--max-steps", "4", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h"}
	parsed, rhelp, rok := session_rerun_parse(rerun)
	testing.expect(t, rok && !rhelp && parsed.has_local_max)
	testing.expect_value(t, parsed.legacy.req.max_steps, u32(4))
	testing.expect_value(t, parsed.legacy.parent_text, "7")
	rerun[17] = "0"
	_, _, rok = session_rerun_parse(rerun)
	testing.expect(t, !rok)
}
