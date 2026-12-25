#+test
package webreads

import "core:testing"
import "../envlive"

@(private = "file")
identifier :: proc(s: string) -> Id {
	id, _ := id_make(s)
	return id
}

// alpha owns runs 7 and 11, beta owns run 9.
@(private = "file")
sample :: proc() -> (g: Grant) {
	g.instances = true
	grant_add_source(&g, {workflow = identifier("report"), nodes = 2, steps = 3, edges = 1})
	grant_add_source(&g, {workflow = identifier("audit"), nodes = 1, steps = 1})
	grant_add_run(&g, {number = 11, identity = identifier("alpha"), session_revision = 4, status = .Failed, pin = {revision = 3, workflow = identifier("report")}})
	grant_add_run(&g, {number = 9, identity = identifier("beta"), session_revision = 2, status = .Pending, pin = {revision = 5, workflow = identifier("audit")}})
	grant_add_run(&g, {number = 7, identity = identifier("alpha"), session_revision = 6, status = .Succeeded, pin = {revision = 3, workflow = identifier("report")}})
	return
}

@(private = "file")
reply :: proc(g: ^Grant, target: string, seen: Observed, buf: []u8) -> (string, int) {
	scratch: [1024]u8
	op, syntax := recognize("GET", target, scratch[:])
	if syntax != .Read {return "", 0}
	observed := seen
	a := answer(g, &op, &observed)
	return encode(g, "default", &op, &a, buf)
}

@(private = "file")
row :: proc(revision: u64, workflow: string) -> Observed {
	return {state = .Found, row = {revision = revision, workflow = identifier(workflow)}}
}

@(test)
bound_guard_covers_the_u64_extremes :: proc(t: ^testing.T) {
	top := max(u64)
	testing.expect(t, fits(0, 0, 0, 0))
	testing.expect(t, fits(512, 1, BODY_MAX, RESPONSE_MAX))
	testing.expect(t, !fits(512, 1, BODY_MAX + 1, RESPONSE_MAX))
	testing.expect(t, !fits(RESPONSE_MAX + 1, 0, 0, RESPONSE_MAX))
	testing.expect(t, fits(0, top, 1, top))
	testing.expect(t, !fits(1, top, 1, top))
	testing.expect(t, !fits(0, top, top, top))
}

@(test)
only_the_canonical_spelling_is_recognized :: proc(t: ^testing.T) {
	scratch: [1024]u8
	routes := []struct {
		target: string,
		route:  Route,
	} {
		{"/api/v1/workflows/sources", .Sources},
		{"/api/v1/workflows/sources/report/definition", .Definition},
		{"/api/v1/instances/alpha/executions", .Executions},
		{"/api/v1/instances/alpha/executions/7", .Execution_Detail},
		{"/api/v1/executions/7", .Global_Detail},
		{"/api/v1/instances/alpha/environment", .Environment},
	}
	for entry in routes {
		op, syntax := recognize("GET", entry.target, scratch[:])
		testing.expectf(t, syntax == .Read && op.route == entry.route, "route %v", entry.target)
		for method in ([]string{"HEAD", "POST", "DELETE"}) {
			_, other := recognize(method, entry.target, scratch[:])
			testing.expect(t, other == .Other)
		}
	}
	invalid := []string {
		"/api/v1/workflows/sources?x=1",
		"/api/v1/workflows/sources?",
		"/api/v1/%77orkflows/sources",
		"/api/v1/instances/a%20b/executions",
		"/api/v1/instances/a+b/environment",
		"/api/v1/executions/0123456789012345678901234567890123456789012345678901234567890123",
	}
	for target in invalid {
		_, syntax := recognize("GET", target, scratch[:])
		testing.expectf(t, syntax == .Invalid, "accepted %v", target)
	}
	near := []string {
		"/api/v1/workflows",
		"/api/v1/instances",
		"/api/v1/instances/alpha",
		"/api/v1/instances/alpha/reload",
		"/api/v1/executions",
		"/api/v1/executions/7/cancel",
		"/api/v1/workflows/sources/report",
		"/api/v2/workflows/sources",
	}
	for target in near {
		_, syntax := recognize("GET", target, scratch[:])
		testing.expectf(t, syntax == .Other, "recognized %v", target)
	}
}

@(test)
refusals_follow_one_order :: proc(t: ^testing.T) {
	testing.expect(t, gate(.Other, false, 5) == .Pass)
	testing.expect(t, gate(.Invalid, false, 0) == .Invalid)
	testing.expect(t, gate(.Read, false, 1) == .Invalid)
	testing.expect(t, gate(.Read, false, 0) == .Conflict)
	testing.expect(t, gate(.Read, true, 0) == .Proceed)
}

@(test)
grant_order_and_duplicates_are_enforced :: proc(t: ^testing.T) {
	g := sample()
	testing.expect(t, id_string(&g.sources[0].workflow) == "audit" && id_string(&g.sources[1].workflow) == "report")
	testing.expect(t, g.runs[0].number == 7 && g.runs[1].number == 9 && g.runs[2].number == 11)
	testing.expect(t, !grant_add_source(&g, {workflow = identifier("audit")}))
	testing.expect(t, !grant_add_run(&g, {number = 9, identity = identifier("alpha")}))
	testing.expect(t, !grant_add_run(&g, {number = 0, identity = identifier("alpha")}))
	before := Receipt{run = 7, revision = 3}
	after := before
	testing.expect(t, receipts_agree(before, after))
	after.revision = 4
	testing.expect(t, !receipts_agree(before, after))
	after = before
	after.digest[31] = 1
	testing.expect(t, !receipts_agree(before, after))
	after = before
	after.policy[0] = 1
	testing.expect(t, !receipts_agree(before, after))
}

@(test)
joins_select_only_granted_current_records :: proc(t: ^testing.T) {
	g := sample()
	buf: [BODY_MAX]u8
	body, status := reply(&g, "/api/v1/instances/alpha/executions", row(3, "report"), buf[:])
	testing.expect(t, status == 200 && body == `{"executions":[{"sessionId":"7","sessionRevision":"6","status":"succeeded"},{"sessionId":"11","sessionRevision":"4","status":"failed"}],"identity":"alpha","profile":"default","revision":2}`)
	body, status = reply(&g, "/api/v1/executions/9", row(5, "audit"), buf[:])
	testing.expect(t, status == 200 && body == `{"identity":"beta","profile":"default","revision":2,"sessionId":"9","sessionRevision":"2","status":"pending","workflowId":"audit"}`)
	body, status = reply(&g, "/api/v1/instances/gamma/executions", row(1, "report"), buf[:])
	testing.expect(t, status == 200 && body == `{"executions":[],"identity":"gamma","profile":"default","revision":2}`)
	_, status = reply(&g, "/api/v1/instances/alpha/executions", row(4, "report"), buf[:])
	testing.expect(t, status == 409)
	_, status = reply(&g, "/api/v1/instances/alpha/executions/7", row(3, "audit"), buf[:])
	testing.expect(t, status == 409)
	body, status = reply(&g, "/api/v1/instances/alpha/executions/9", row(3, "report"), buf[:])
	testing.expect(t, status == 404 && body == `{"error":{"code":"session_not_found","message":"Workflow session was not found"},"revision":2}`)
	body, status = reply(&g, "/api/v1/instances/alpha/executions/7", {state = .Missing}, buf[:])
	testing.expect(t, status == 404 && body == `{"error":{"code":"instance_not_found","message":"Workflow instance was not found"},"revision":2}`)
	_, status = reply(&g, "/api/v1/executions/7", {state = .Missing}, buf[:])
	testing.expect(t, status == 404)
	body, status = reply(&g, "/api/v1/executions/7", {state = .Failed}, buf[:])
	testing.expect(t, status == 503 && body == `{"error":"unavailable"}`)
}

@(test)
projections_carry_only_defined_members :: proc(t: ^testing.T) {
	g := sample()
	buf: [BODY_MAX]u8
	body, status := reply(&g, "/api/v1/workflows/sources", {}, buf[:])
	testing.expect(t, status == 200 && body == `{"directories":[],"discovered":[{"sourceId":"audit","workflowId":"audit"},{"sourceId":"report","workflowId":"report"}],"profile":"default","projectDirectories":[],"repositories":[],"revision":2}`)
	body, status = reply(&g, "/api/v1/workflows/sources/report/definition", {}, buf[:])
	testing.expect(t, status == 200 && body == `{"edges":1,"nodes":2,"profile":"default","revision":2,"sourceId":"report","steps":3,"workflowId":"report"}`)
	seen := row(8, "report")
	envlive.names_add(&seen.names, "A_KEY")
	envlive.names_add(&seen.names, "B_KEY")
	body, status = reply(&g, "/api/v1/instances/alpha/environment", seen, buf[:])
	testing.expect(t, status == 200 && body == `{"environmentVariables":[{"isSet":true,"masked":"********","name":"A_KEY"},{"isSet":true,"masked":"********","name":"B_KEY"}],"identity":"alpha","instanceRevision":"8","profile":"default","revision":2}`)
	body, status = reply(&g, "/api/v1/instances/alpha/environment", {state = .Missing}, buf[:])
	testing.expect(t, status == 409 && body == `{"error":{"code":"profile_or_instance_conflict","message":"Select the current profile and instance."}}`)
}

@(test)
an_empty_grant_answers_the_defaults_without_reads :: proc(t: ^testing.T) {
	g: Grant
	buf: [BODY_MAX]u8
	scratch: [1024]u8
	cases := []struct {
		target: string,
		status: int,
	} {
		{"/api/v1/workflows/sources", 200},
		{"/api/v1/workflows/sources/nonexistent-source/definition", 404},
		{"/api/v1/instances/nonexistent-instance/executions", 404},
		{"/api/v1/instances/nonexistent-instance/executions/nonexistent-session", 404},
		{"/api/v1/executions/nonexistent-session", 404},
		{"/api/v1/instances/nonexistent-instance/environment", 409},
	}
	for entry in cases {
		op, _ := recognize("GET", entry.target, scratch[:])
		_, read := need(&g, &op)
		testing.expect(t, !read)
		_, status := reply(&g, entry.target, {}, buf[:])
		testing.expectf(t, status == entry.status, "%v: %v", entry.target, status)
	}
}

@(test)
a_full_buffer_publishes_nothing_partial :: proc(t: ^testing.T) {
	g := sample()
	whole: [BODY_MAX]u8
	body, _ := reply(&g, "/api/v1/workflows/sources/report/definition", {}, whole[:])
	exact, status := reply(&g, "/api/v1/workflows/sources/report/definition", {}, whole[:len(body)])
	testing.expect(t, status == 200 && len(exact) == len(body))
	short, refused := reply(&g, "/api/v1/workflows/sources/report/definition", {}, whole[:len(body) - 1])
	testing.expect(t, refused == 503 && short == `{"error":"unavailable"}`)
}
