#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import lw "../../localweb"
import ps "../../publicsessions"
import runhost "../../runhost"
import sd "../../sessiondirectory"
import sv "../../sessionview"
import "../../webhost"

@(private = "file")
Seen :: struct {
	list, session, tree, activity, base: int,
	filter:                              ps.Filter,
}

@(private = "file", thread_local)
seen: Seen

@(private = "file")
MISSING_RUN :: 99

@(private = "file")
fake_directory :: proc(ctx: rawptr, root: string, request: sd.Request) -> (page: sd.Page, ok: bool) {
	seen.base += 1
	return page, true
}

@(private = "file")
fake_snapshot :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Snapshot_Read {
	seen.base += 1
	return {outcome = .Confirmed, id = id, cause = .Succeeded}
}

@(private = "file")
fake_activity :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Activity_Report {
	seen.activity += 1
	return {view = {id = id, revision = 3}, code = .Unmonitored}
}

@(private = "file")
fake_family :: proc(ctx: rawptr, root: string, id: u64) -> (runhost.Session_View, sv.Code) {
	seen.base += 1
	return {id = id}, .Ok
}

@(private = "file")
owned :: proc(text: string, a: mem.Allocator) -> string {
	copied, _ := strings.clone(text, a)
	return copied
}

// Run 1 is a completed root and run 2 its paused derived child.
@(private = "file")
synthetic :: proc(id: u64, a: mem.Allocator) -> runhost.Public_Session {
	s := runhost.Public_Session {
		outcome = .Confirmed, id = id, root = 1, revision = 3, step_limit = 4, allocator = a,
		workflow_id = owned("flow", a),
	}
	if id == 1 {
		s.cause = .Succeeded
		s.executions = make([]runhost.Public_Execution, 1, a)
		s.executions[0] = {step = owned("start", a), serial = 1, attempt = 1, status = .Completed}
	} else {
		s.parent, s.wait_pending, s.lineage_revision = 1, true, 2
		s.current_step = owned("ask", a)
	}
	return s
}

@(private = "file")
fake_session :: proc(ctx: rawptr, root: string, id: u64, a: mem.Allocator) -> runhost.Public_Session {
	seen.session += 1
	if id == MISSING_RUN { return {outcome = .Missing} }
	return synthetic(id, a)
}

@(private = "file")
fake_list :: proc(ctx: rawptr, root: string, request: ps.List_Request, a: mem.Allocator) -> (page: ps.Page, ok: bool) {
	seen.list += 1
	seen.filter, _ = request.filter.?
	page.count = 1
	page.items[0] = {run_id = 2, status = .Paused}
	ps.row_set_workflow(&page.items[0], "flow")
	return page, true
}

@(private = "file")
fake_tree :: proc(ctx: rawptr, root: string, id: u64, limit: int, a: mem.Allocator) -> runhost.Public_Tree {
	seen.tree += 1
	entries := make([]ps.Entry, 2, a)
	entries[0] = {id = 1, above = -1}
	entries[1] = {id = 2, above = 0, depth = 1, truncated_children = true}
	sessions := make([]runhost.Public_Session, 2, a)
	sessions[0], sessions[1] = synthetic(1, a), synthetic(2, a)
	return {outcome = .Confirmed, truncated = true, entries = entries, sessions = sessions, allocator = a}
}

@(private = "file")
always_live :: proc(ctx: rawptr) -> bool {
	return true
}

// The caller deletes the returned text.
@(private = "file")
ask :: proc(t: ^testing.T, document: string, used: ^u8 = nil) -> string {
	config := webhost.Graphql_Config {
		profile = "default",
		grants = {public = true, scope = .Read},
	}
	config.services.roots[.Runs] = "/private/synthetic-runs"
	reads := Web_Public_Reads {
		sessions = {
			directory = fake_directory, snapshot = fake_snapshot, activity = fake_activity, family = fake_family,
			session = fake_session, list = fake_list, tree = fake_tree,
		},
	}
	w, opened := web_public_open_with(&config, reads, context.allocator)
	testing.expect(t, opened)
	defer web_public_close(w, context.allocator)
	attempt: lw.Graphql_Attempt
	_ = lw.graphql_head(&attempt, true, 0, 8)
	_ = lw.graphql_dispatch(&attempt, true, true)
	body := strings.concatenate({`{"query":"`, document, `"}`}, context.allocator)
	defer delete(body)
	request := webhost.Graphql_Request {
		body = transmute([]u8)body, port = 4100, profile = config.profile, attempt = &attempt, ctx = w,
		services = &config.services, grants = config.grants, live = always_live,
	}
	reply, ok := web_public_answer(&request, context.allocator)
	testing.expect(t, ok)
	if used != nil { used^ = attempt.used }
	return string(reply)
}

@(private = "file")
expect_contains :: proc(t: ^testing.T, text: string, parts: []string, loc := #caller_location) {
	for part in parts {
		testing.expectf(t, strings.contains(text, part), "%s lacks %s", text, part, loc = loc)
	}
}

@(test)
web_sessions_filters_by_the_legacy_grammar_before_any_read :: proc(t: ^testing.T) {
	seen = {}
	refused := []string {
		`{ workflowSessions(status: \"Running\") }`,
		`{ workflowSessions(status: \"\") }`,
		`{ workflowSessions(limit: 65) }`,
		`{ workflowSessions(workflow: \"a/b\") }`,
	}
	for document in refused {
		used: u8
		text := ask(t, document, &used)
		defer delete(text)
		testing.expectf(t, strings.contains(text, `"errors"`), "answered %s", document)
		testing.expect_value(t, used, u8(0))
	}
	testing.expect_value(t, seen, Seen{})

	text := ask(t, `{ workflowSessions(status: \"suspended\") }`)
	defer delete(text)
	testing.expect_value(t, text, `{"data":{"workflowSessions":[{"sessionId":"2","workflowId":"flow","status":"paused"}]}}`)
	testing.expect_value(t, seen, Seen{list = 1, filter = {.Paused}})
}

@(test)
web_sessions_project_the_confirmed_snapshot_and_progress :: proc(t: ^testing.T) {
	seen = {}
	used: u8
	text := ask(t, `{ s: workflowSession(sessionId: \"2\") p: sessionProgress(sessionId: \"1\") }`, &used)
	defer delete(text)
	expect_contains(t, text, {
		`"s":{"parentSessionId":"1","rootSessionId":"1","sessionId":"2","workflowId":"flow","status":"paused","failureKind":null,"currentStepId":"ask"`,
		`"executions":[]`,
		`"lineageRevision":"2"`,
		`"p":{"sessionId":"1","revision":"3","terminal":"succeeded","status":"completed","engine":null,"latestBackendEventAgeMs":null,"parentSessionId":null,"workflowId":"flow","previousStatus":null,"failureKind":null,"currentStep":null,"currentStage":null,"newExecutionCount":1,"effectiveStepBudget":4,"gateVisitCounts":{},"activeBackend":null,"createdAt":null,"updatedAt":null}`,
	})
	testing.expect_value(t, used, u8(2))
	// An unmonitored run never reads an activity report.
	testing.expect_value(t, seen, Seen{session = 2})

	seen = {}
	missing := ask(t, `{ workflowSession(sessionId: \"99\") }`)
	defer delete(missing)
	testing.expect_value(t, missing, ACTIVITY_NOT_FOUND)
}

@(test)
web_sessions_keep_health_refusal_and_list_bounds :: proc(t: ^testing.T) {
	seen = {}
	used: u8
	health := ask(t, `{ sessionHealth(sessionId: \"1\") }`, &used)
	defer delete(health)
	testing.expectf(t, strings.contains(health, `"errors"`), "answered %s", health)
	testing.expect_value(t, used, u8(1))
	testing.expect_value(t, seen, Seen{session = 1, activity = 1})

	Case :: struct {
		document: string,
		filter:   ps.Filter,
	}
	cases := []Case {
		{`{ workflowSessions(status: \"running\") }`, {.Running}},
		{`{ workflowSessions(status: \"created\") }`, {.Created}},
		{`{ workflowSessions(limit: 0) }`, {}},
		{`{ workflowSessions(limit: 64) }`, {}},
	}
	for c in cases {
		seen = {}
		text := ask(t, c.document)
		defer delete(text)
		testing.expectf(t, !strings.contains(text, `"errors"`), "refused %s: %s", c.document, text)
		testing.expect_value(t, seen, Seen{list = 1, filter = c.filter})
	}
}

@(test)
web_sessions_roll_up_children_in_one_slot :: proc(t: ^testing.T) {
	seen = {}
	used: u8
	text := ask(t, `{ sessionProgress(sessionId: \"1\", includeChildren: true) }`, &used)
	defer delete(text)
	expect_contains(t, text, {
		`"children":[{"digest":{"sessionId":"2",`,
		`"children":[],"truncatedChildren":true}],"truncated":true}`,
	})
	testing.expect_value(t, used, u8(1))
	testing.expect_value(t, seen, Seen{session = 1, tree = 1})
}
