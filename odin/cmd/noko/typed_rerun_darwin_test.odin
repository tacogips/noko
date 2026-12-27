#+test
#+build darwin
package main

// Host tests of rerunSession with the counting owner of the --rerun tests. The
// store root does not exist, so no confirmed read can succeed.

import "core:mem"
import "core:strings"
import "core:testing"
import cs "../../controlsession"
import runhost "../../runhost"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
TYPED_RERUN_OK :: `mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}, options: {preserveHistory: false, maxSteps: 4}) { sessionId status } }`

@(private = "file")
typed_rerun_host :: proc(t: ^testing.T, host: ^Session_Rerun, fake: ^Fake_Rerun) {
	tail := []string{"--rerun-session", "--workflow-id", "wf-1", "--once", "--allow", "rerun", "--if-revision", "12", "--store", "/CANARY-ROOT-SENTINEL/store",
		"--run-id", "8", "--from-run", "7", "--from-step", "end", "--max-steps", "4", "--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home"}
	opts, help, ok := session_rerun_parse(tail)
	testing.expect(t, ok && !help)
	identity: runhost.Identity_Record
	testing.expect(t, session_rerun_init(host, opts, identity, 7, fake_rerun, fake))
	testing.expect(t, session_rerun_mount_ok(rawptr(host)), "the pinned engine must accept the schema")
	session := &host.server.session
	testing.expect(t, rs.rs_prepare(session, true) && rs.rs_bind(session, true))
	testing.expect(t, rs.rs_begin(session) && rs.rs_identify(session, true))
}

@(private = "file")
typed_rerun :: proc(host: ^Session_Rerun, document: string, principal: rawptr, limits: gql.Limits) -> (string, gql.Outcome) {
	body := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	response, err := session_rerun_dispatch(host, principal, transmute([]byte)body, limits, context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

// Each allocation of one request fails in turn. None of those reaches the owner.
@(private = "file")
typed_rerun_sweep :: proc(t: ^testing.T, document: string, calls: int) {
	body := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	for fail_at in 0 ..< 4096 {
		host := new(Session_Rerun)
		defer free(host)
		fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
		typed_rerun_host(t, host, &fake)
		fail := Typed_Fail{backing = context.allocator, fail_at = fail_at}
		allocator := mem.Allocator{procedure = typed_fail_proc, data = &fail}
		response, _ := session_rerun_dispatch(host, rerun_principal(&host.server), transmute([]byte)body, rerun_limits(), allocator)
		if response.body != nil { gql.destroy_response(&response, allocator) }
		if fail.seen <= fail_at {
			testing.expect_value(t, fake.calls, calls)
			return
		}
		testing.expectf(t, fake.calls == 0, "allocation %d: the owner was entered", fail_at)
	}
	testing.expect(t, false, "the sweep did not reach a clean run")
}

@(test)
typed_rerun_refusals_never_enter_the_owner :: proc(t: ^testing.T) {
	cases := [?][2]string {
		{`mutation { rerunSession(input: {workflowId: \"x\", sessionId: \"7\", stepId: \"end\"}, options: {maxSteps: 4}) { sessionId } }`, "RESOLVER"},
		{`mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"07\", stepId: \"end\"}, options: {maxSteps: 4}) { sessionId } }`, "RESOLVER"},
		{`mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"start\"}, options: {maxSteps: 4}) { sessionId } }`, "RESOLVER"},
		{`mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}) { sessionId } }`, "RESOLVER"},
		{`mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}, options: {maxSteps: 3}) { sessionId } }`, "RESOLVER"},
		{`mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}, options: {maxSteps: 0}) { sessionId } }`, "VALIDATION"},
		{`mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\", managerSessionId: \"m\"}, options: {maxSteps: 4}) { sessionId } }`, "UNSUPPORTED"},
		{`mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}, options: {preserveHistory: true, maxSteps: 4}) { sessionId } }`, "UNSUPPORTED"},
		{`mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}, options: {maxSteps: 4}) @skip(if: true) { sessionId } }`, "VALIDATION"},
		{`mutation { a: rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}) { sessionId } b: rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}) { sessionId } }`, "RESOURCE_LIMIT"},
		{`mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}) { sessionId } rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}) { status } }`, "RESOURCE_LIMIT"},
		{`query { rerunSessionUnavailable }`, "errors"},
	}
	for c in cases {
		host := new(Session_Rerun)
		defer free(host)
		fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
		typed_rerun_host(t, host, &fake)
		wide := rerun_limits()
		wide.root_fields = 8
		text, outcome := typed_rerun(host, c[0], rerun_principal(&host.server), wide)
		testing.expectf(t, outcome != .Data && strings.contains(text, c[1]), "%s: %s", c[0], text)
		testing.expectf(t, fake.calls == 0 && host.server.dispatches == 0, "%s: owner entered", c[0])
	}
}

@(test)
typed_rerun_sends_nil_and_foreign_principals_nowhere :: proc(t: ^testing.T) {
	host := new(Session_Rerun)
	defer free(host)
	fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
	typed_rerun_host(t, host, &fake)
	other: u8
	for principal in ([]rawptr{nil, rawptr(&other)}) {
		text, outcome := typed_rerun(host, TYPED_RERUN_OK, principal, rerun_limits())
		testing.expectf(t, outcome != .Data && strings.contains(text, "UNAUTHENTICATED"), "%s", text)
	}
	testing.expect_value(t, fake.calls, 0)
}

// The owner confirms, but no durable record backs it. No data is published.
@(test)
typed_rerun_enters_the_owner_once_and_never_infers_success :: proc(t: ^testing.T) {
	host := new(Session_Rerun)
	defer free(host)
	fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
	typed_rerun_host(t, host, &fake)
	who := rerun_principal(&host.server)
	text, outcome := typed_rerun(host, TYPED_RERUN_OK, who, rerun_limits())
	testing.expectf(t, outcome != .Data && strings.contains(text, "RESOLVER"), "%s", text)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.req.max_steps, u32(4))
	testing.expect_value(t, host.server.admissions, 1)
	_, outcome = typed_rerun(host, TYPED_RERUN_OK, who, rerun_limits())
	testing.expect(t, outcome != .Data)
	testing.expect_value(t, fake.calls, 1)
}

@(test)
typed_rerun_retired_host_never_enters_the_owner :: proc(t: ^testing.T) {
	host := new(Session_Rerun)
	defer free(host)
	fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
	typed_rerun_host(t, host, &fake)
	_ = cs.cs_retire(&host.server.ctl)
	text, outcome := typed_rerun(host, TYPED_RERUN_OK, rerun_principal(&host.server), rerun_limits())
	testing.expectf(t, outcome != .Data && strings.contains(text, "INTERNAL"), "%s", text)
	testing.expect_value(t, fake.calls, 0)
}

@(test)
typed_rerun_reserves_within_the_response_budget_before_derive :: proc(t: ^testing.T) {
	host := new(Session_Rerun)
	defer free(host)
	fake := Fake_Rerun{outcome = .Confirmed, published = true, admit = true}
	typed_rerun_host(t, host, &fake)
	small := rerun_limits()
	small.response_bytes = gql.MIN_RESPONSE_BYTES
	long := strings.repeat("x", 30, context.temp_allocator)
	fields := make([dynamic]string, context.temp_allocator)
	append(&fields, `mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}, options: {maxSteps: 4}) {`)
	for suffix in ([]string{"a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l"}) {
		append(&fields, strings.concatenate({" ", long, suffix, ": status"}, context.temp_allocator))
	}
	append(&fields, ` } }`)
	text, outcome := typed_rerun(host, strings.concatenate(fields[:], context.temp_allocator), rerun_principal(&host.server), small)
	testing.expectf(t, outcome != .Data && strings.contains(text, "RESOURCE_LIMIT"), "%s", text)
	testing.expect_value(t, fake.calls, 0)
	typed_rerun_sweep(t, TYPED_RERUN_OK, 1)
	typed_rerun_sweep(t, `mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\", managerSessionId: \"m\"}, options: {maxSteps: 4}) { sessionId } }`, 0)
	typed_rerun_sweep(t, `mutation { rerunSession(input: {workflowId: \"wf-1\", sessionId: \"7\", stepId: \"end\"}, options: {preserveHistory: true, maxSteps: 4}) { sessionId } }`, 0)

}
