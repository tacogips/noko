#+test
#+build darwin
package main

import "core:encoding/json"
import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import ins "../../instances"
import lw "../../localweb"
import ps "../../publicsessions"
import runhost "../../runhost"
import sd "../../sessiondirectory"
import sv "../../sessionview"
import "../../webhost"
import gql "../../../vendor/odin-graphql/graphql"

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

@(private = "file")
Descendant_Read :: enum { Session, Tree, Activity, List, Instance }

@(private = "file")
Descendant_Call :: struct {
	read: Descendant_Read,
	id: u64,
}

@(private = "file")
Descendant_Fixture :: struct {
	root: string,
	edges: int,
	cut: bool,
	unconfirmed: bool,
	bad_tree_id: bool,
	monitored: u64,
	bad_report_id, bad_report_revision: bool,
	calls: [16]Descendant_Call,
	count: int,
	wrong_binding: bool,
}

@(private = "file")
descendant_record :: proc(f: ^Descendant_Fixture, root: string, call: Descendant_Call) {
	if root != f.root { f.wrong_binding = true }
	if f.count < len(f.calls) { f.calls[f.count] = call }
	f.count += 1
}

@(private = "file")
descendant_session_value :: proc(id, parent, root, revision: u64, workflow: string, monitored: bool, a: mem.Allocator) -> runhost.Public_Session {
	name, err := strings.clone(workflow, a)
	if err != nil { return {} }
	return {
		outcome = .Confirmed, id = id, parent = parent, root = root, revision = revision,
		cause = .Succeeded, workflow_id = name, step_limit = 4, monitored = monitored, allocator = a,
	}
}

@(private = "file")
descendant_session :: proc(ctx: rawptr, root: string, id: u64, a: mem.Allocator) -> runhost.Public_Session {
	f := cast(^Descendant_Fixture)ctx
	descendant_record(f, root, {.Session, id})
	if id == MISSING_RUN { return {outcome = .Missing} }
	return descendant_session_value(id, 0, id, 3, "read-flow", id == f.monitored, a)
}

@(private = "file")
descendant_tree :: proc(ctx: rawptr, root: string, id: u64, limit: int, a: mem.Allocator) -> runhost.Public_Tree {
	f := cast(^Descendant_Fixture)ctx
	descendant_record(f, root, {.Tree, id})
	if limit != 1000 || limit != ps.ROLLUP_DEFAULT_LIMIT { f.wrong_binding = true }
	if f.unconfirmed { return {} }
	n := f.edges + 1
	entries, entry_err := make([]ps.Entry, n, a)
	if entry_err != nil { return {} }
	sessions, session_err := make([]runhost.Public_Session, n, a)
	if session_err != nil {
		delete(entries, a)
		return {}
	}
	tree := runhost.Public_Tree{outcome = .Confirmed, entries = entries, sessions = sessions, allocator = a, truncated = f.cut}
	for i in 0 ..< n {
		child := id + u64(i)
		parent: u64 = 0 if i == 0 else child - 1
		entries[i] = {id = child, above = i - 1, depth = i, truncated_children = f.cut && i == n - 1}
		sessions[i] = descendant_session_value(child, parent, id, 4, "tree-flow", child == f.monitored, a)
		if sessions[i].outcome != .Confirmed {
			runhost.public_tree_release(&tree)
			return {}
		}
	}
	if f.bad_tree_id { entries[0].id += 1 }
	return tree
}

@(private = "file")
descendant_activity :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Activity_Report {
	f := cast(^Descendant_Fixture)ctx
	descendant_record(f, root, {.Activity, id})
	return {
		code = .Ok, age_known = true, age_ms = 12,
		view = {
			id = id + (1 if f.bad_report_id else 0),
			revision = 3 if f.bad_report_revision else 4,
			has_engine = true, engine_revision = 7, attempts = 2, receipts = 1, allowance_used = 2, allowance_left = 2,
		},
	}
}

@(private = "file")
descendant_list :: proc(ctx: rawptr, root: string, request: ps.List_Request, a: mem.Allocator) -> (ps.Page, bool) {
	descendant_record(cast(^Descendant_Fixture)ctx, root, {.List, 0})
	return {}, true
}

// The instance executor has no context operand. Its fixture is borrowed only
// by the synchronous request on this test thread.
@(private = "file", thread_local)
descendant_instance_fixture: ^Descendant_Fixture

@(private = "file")
descendant_instance :: proc(target: ins.Target, op: ins.Operation, a: mem.Allocator) -> ins.Result {
	f := descendant_instance_fixture
	if f == nil { return {error = .Corrupt} }
	descendant_record(f, f.root, {.Instance, 0})
	if target.root != "/private/descendant-instances" || op.verb != .List { f.wrong_binding = true }
	return {allocator = a}
}

@(private = "file")
descendant_open :: proc(t: ^testing.T, config: ^webhost.Graphql_Config, fixture: ^Descendant_Fixture, rules: int, loc := #caller_location) -> ^Web_Public {
	w, ok := web_public_open_with(config, {
		instance = descendant_instance,
		sessions = {
			ctx = fixture, directory = fake_directory, snapshot = fake_snapshot, family = fake_family,
			session = descendant_session, tree = descendant_tree, list = descendant_list, activity = descendant_activity,
		},
	}, context.allocator)
	if !testing.expect(t, ok && w != nil, "public mount failed", loc = loc) { return nil }
	d := &w.dispatcher
	testing.expect(t, d.frozen && d.active == nil, loc = loc)
	testing.expect_value(t, d.rule_count, rules, loc = loc)
	testing.expect_value(t, len(d.server.rules), rules, loc = loc)
	if rules == 1 && len(d.server.rules) == 1 {
		testing.expect_value(t, d.server.rules[0], gql.Root_Result_Depth{"sessionProgress", "includeChildren", 131}, loc = loc)
		testing.expect(t, raw_data(d.server.rules) == &d.rules[0], loc = loc)
	}
	return w
}

@(private = "file")
Descendant_Live :: struct {
	w: ^Web_Public,
	checks, stop_at: int,
	revoke_at: int,
}

@(private = "file")
descendant_live :: proc(ctx: rawptr) -> bool {
	guard := cast(^Descendant_Live)ctx
	guard.checks += 1
	if guard.checks == guard.revoke_at { guard.w.sessions.root = "" }
	return guard.stop_at == 0 || guard.checks < guard.stop_at
}

// The caller deletes the reply. The fixture and all admission operands are
// borrowed for this call, and the two slot counters are checked independently.
@(private = "file")
descendant_answer :: proc(
	t: ^testing.T, w: ^Web_Public, cfg: ^webhost.Graphql_Config, fixture: ^Descendant_Fixture,
	body: string, used: u8, calls: []Descendant_Call, accepted := true,
	guard: ^Descendant_Live = nil, loc := #caller_location,
) -> string {
	seen = {}
	fixture.count, fixture.wrong_binding = 0, false
	descendant_instance_fixture = fixture
	defer descendant_instance_fixture = nil

	size := u64(len(body))
	attempt: lw.Graphql_Attempt
	if !testing.expect(t,
		lw.graphql_head(&attempt, true, size, lw.graphql_cap(w.dispatcher.limits.body_bytes)) &&
		lw.graphql_receive(&attempt, size) &&
		lw.graphql_dispatch(&attempt, true, true), loc = loc) { return "" }
	request := webhost.Graphql_Request{
		body = transmute([]u8)body, port = 4100, profile = cfg.profile, store = cfg.store,
		attempt = &attempt, ctx = w, services = &cfg.services, grants = cfg.grants,
		catalog_config = cfg.catalog_config, live = always_live,
	}
	if guard != nil { request.live, request.live_ctx = descendant_live, guard }
	reply, ok := web_public_answer(&request, context.allocator)
	testing.expect_value(t, ok, accepted, loc = loc)
	testing.expect(t, (len(reply) > 0) if accepted else (reply == nil), body, loc = loc)
	testing.expect_value(t, attempt.used, used, loc = loc)
	testing.expect_value(t, attempt.slots, used, loc = loc)
	testing.expect(t, attempt.reads == 0 && attempt.writes == 0, loc = loc)
	testing.expect(t, !fixture.wrong_binding && seen == (Seen{}), loc = loc)
	if testing.expect_value(t, fixture.count, len(calls), loc = loc) {
		for call, i in calls { testing.expect_value(t, fixture.calls[i], call, loc = loc) }
	}
	testing.expect(t, w.dispatcher.active == nil, loc = loc)
	return string(reply)
}

@(private = "file")
descendant_error :: proc(
	t: ^testing.T, w: ^Web_Public, cfg: ^webhost.Graphql_Config, f: ^Descendant_Fixture,
	body: string, code: gql.Error_Code, used: u8 = 0, calls: []Descendant_Call = nil,
	limit: gql.Limit_Kind = .None, path := "", guard: ^Descendant_Live = nil, loc := #caller_location,
) {
	reply := descendant_answer(t, w, cfg, f, body, used, calls, guard = guard, loc = loc)
	defer delete(reply)
	// An input rejection has no data member. A post-dispatch terminal limit
	// has null data and no path. Ordinary resolver errors retain the alias.
	prefix := `{"errors":[{"message":"` if used == 0 && path == "" else `{"data":null,"errors":[{"message":"`
	path_json := [3]string{`,"path":["`, path, `"]`} if path != "" else [3]string{}
	limit_json := [3]string{`,"limit":"`, gql.limit_name(limit), `"`} if limit != .None else [3]string{}
	want, err := strings.concatenate({
		prefix, gql.error_message(code), `"`, path_json[0], path_json[1], path_json[2], `,"extensions":{"code":"`,
		gql.error_code_name(code), `"`, limit_json[0], limit_json[1], limit_json[2], `}}]}`,
	}, context.allocator)
	if !testing.expect(t, err == nil, loc = loc) { return }
	defer delete(want)
	testing.expect_value(t, reply, want, loc = loc)
}

@(private = "file")
Descendant_Field :: struct {
	key: string,
	kind: enum { Tree, Digest, List, Probe },
	id: u64,
}

@(private = "file")
descendant_value :: proc(t: ^testing.T, object: json.Object, key: string, want: $T, loc := #caller_location) {
	value, found := object[key].(T)
	if testing.expect(t, found, key, loc = loc) {
		testing.expect_value(t, value, want, loc = loc)
	}
}

@(private = "file")
descendant_null :: proc(t: ^testing.T, object: json.Object, key: string, loc := #caller_location) {
	_, is_null := object[key].(json.Null)
	testing.expect(t, is_null, key, loc = loc)
}

@(private = "file")
descendant_digest :: proc(t: ^testing.T, digest: json.Object, id, parent: u64, from_tree: bool, extra: int, monitored: bool, loc := #caller_location) {
	testing.expect_value(t, len(digest), 18 + extra, loc = loc)
	id_text, parent_text: [32]u8
	descendant_value(t, digest, "sessionId", strconv.write_uint(id_text[:], id, 10), loc)
	if parent != 0 {
		descendant_value(t, digest, "parentSessionId", strconv.write_uint(parent_text[:], parent, 10), loc)
	} else {
		descendant_null(t, digest, "parentSessionId", loc)
	}
	descendant_value(t, digest, "revision", string("4" if from_tree else "3"), loc)
	descendant_value(t, digest, "workflowId", string("tree-flow" if from_tree else "read-flow"), loc)
	descendant_value(t, digest, "terminal", string("succeeded"), loc)
	descendant_value(t, digest, "status", string("completed"), loc)
	descendant_value(t, digest, "effectiveStepBudget", json.Integer(4), loc)
	descendant_value(t, digest, "newExecutionCount", json.Integer(0), loc)
	counts, is_object := digest["gateVisitCounts"].(json.Object)
	testing.expect(t, is_object && len(counts) == 0, loc = loc)
	for key in ([?]string{"previousStatus", "failureKind", "currentStep", "currentStage", "activeBackend", "createdAt", "updatedAt"}) {
		descendant_null(t, digest, key, loc)
	}
	if monitored {
		engine, present := digest["engine"].(json.Object)
		testing.expect(t, present && len(engine) == 5, loc = loc)
		descendant_value(t, engine, "engineRevision", string("7"), loc)
		descendant_value(t, engine, "attempts", string("2"), loc)
		descendant_value(t, engine, "receipts", string("1"), loc)
		descendant_value(t, engine, "allowanceUsed", string("2"), loc)
		descendant_value(t, engine, "allowanceLeft", string("2"), loc)
		descendant_value(t, digest, "latestBackendEventAgeMs", json.Integer(12), loc)
	} else {
		for key in ([?]string{"engine", "latestBackendEventAgeMs"}) {
			descendant_null(t, digest, key, loc)
		}
	}
}

@(private = "file")
descendant_success :: proc(
	t: ^testing.T, w: ^Web_Public, cfg: ^webhost.Graphql_Config, f: ^Descendant_Fixture,
	body: string, used: u8, calls: []Descendant_Call, fields: []Descendant_Field, loc := #caller_location,
) {
	reply := descendant_answer(t, w, cfg, f, body, used, calls, loc = loc)
	defer delete(reply)
	testing.expect(t, len(reply) <= w.dispatcher.limits.response_bytes, loc = loc)
	if f.edges == 64 && len(fields) == 1 && fields[0].kind == .Tree {
		testing.expect(t, len(reply) <= 45532, "single-field chain exceeded its compact wire bound", loc = loc)
	}
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil, loc = loc) { return }
	defer virtual.arena_destroy(&arena)
	value, err := descendant_parse_reply(reply, f.edges, fields, virtual.arena_allocator(&arena))
	if !testing.expect(t, err == .None, "invalid JSON reply", loc = loc) { return }
	envelope, is_object := value.(json.Object)
	if !testing.expect(t, is_object && len(envelope) == 1, "expected data only", loc = loc) { return }
	data, has_data := envelope["data"].(json.Object)
	if !testing.expect(t, has_data && len(data) == len(fields), body, loc = loc) { return }
	for field in fields {
		if field.kind == .List {
			items, is_list := data[field.key].(json.Array)
			testing.expect(t, is_list && len(items) == 0, field.key, loc = loc)
			continue
		}
		result, is_result := data[field.key].(json.Object)
		if !testing.expect(t, is_result, field.key, loc = loc) { return }
		switch field.kind {
		case .List: // handled above
		case .Probe:
			testing.expect_value(t, len(result), 1, loc = loc)
			descendant_value(t, result, "port", json.Integer(4100), loc)
		case .Digest:
			descendant_digest(t, result, field.id, 0, false, 0, false, loc)
		case .Tree:
			descendant_digest(t, result, field.id, 0, true, 2, field.id == f.monitored, loc)
			cut, has_cut := result["truncated"].(bool)
			testing.expect(t, has_cut && cut == f.cut, loc = loc)
			children := result["children"]
			for edge in 1 ..= f.edges {
				list, is_list := children.(json.Array)
				if !testing.expect(t, is_list && len(list) == 1, "one child at each interior edge", loc = loc) { return }
				wrapper, is_wrapper := list[0].(json.Object)
				if !testing.expect(t, is_wrapper && len(wrapper) == 3, loc = loc) { return }
				digest, has_digest := wrapper["digest"].(json.Object)
				if !testing.expect(t, has_digest, loc = loc) { return }
				id := field.id + u64(edge)
				descendant_digest(t, digest, id, id - 1, true, 0, id == f.monitored, loc)
				local_cut, has_local_cut := wrapper["truncatedChildren"].(bool)
				testing.expect(t, has_local_cut && local_cut == (f.cut && edge == f.edges), loc = loc)
				children = wrapper["children"]
			}
			tail, is_list := children.(json.Array)
			testing.expect(t, is_list && len(tail) == 0, loc = loc)
		}
	}
}

@(private = "file")
DESCENDANT_QUERY :: `{"query":"{ sessionProgress(sessionId: \"10\", includeChildren: true) }"}`

@(private = "file")
descendant_input_depth :: proc(t: ^testing.T, w: ^Web_Public, cfg: ^webhost.Graphql_Config, f: ^Descendant_Fixture) {
	lists := "[[[[[[[[[[[["
	ends := "]]]]]]]]]]]]"
	// Named spreads keep each source selection set shallow. The planner
	// still counts all expanded levels through the selected progress field.
	chain :: " fragment A on Query { ...B } fragment B on Query { ...C } fragment C on Query { ...D } fragment D on Query { ...E } fragment E on Query { ...F } fragment F on Query { ...G } fragment G on Query { ...H } fragment H on Query { ...I } fragment I on Query { ...J } fragment J on Query { ...K }"
	// The existing instance mutation supplies a real JSON argument. The
	// planner must validate it even though only the Runs query is selected.
	selected :: `{"operationName":"Keep","query":"query Keep { sessionProgress(sessionId: \"10\", includeChildren: true) } `
	for depth in 12 ..= 13 {
		for input in ([?]struct{before, after: string}{
			{`{"query":"{ sessionProgress(sessionId: \"10\", includeChildren: true) }","variables":{"unused":`, "}}"},
			{selected + `mutation Extra($i: JSON!) { updateWorkflowInstance(input: $i) }","variables":{"i":`, "}}"},
			{selected + `mutation Extra { updateWorkflowInstance(input: `, `) }"}`},
			{selected + `mutation Extra($i: JSON! = `, `) { updateWorkflowInstance(input: $i) }"}`},
		}) {
			document, err := strings.concatenate({
				input.before, lists[:depth - 1], "0", ends[:depth - 1], input.after,
			}, context.allocator)
			if !testing.expect(t, err == nil) { return }
			defer delete(document)
			if depth == 12 {
				descendant_success(t, w, cfg, f, document, 1, {{.Session, 10}, {.Tree, 10}}, {{"sessionProgress", .Tree, 10}})
			} else {
				descendant_error(t, w, cfg, f, document, .Resource_Limit, limit = .Depth)
			}
		}
		tail := ` fragment K on Query { sessionProgress(sessionId: \"10\", includeChildren: true) }" }`
		if depth == 13 {
			tail = ` fragment K on Query { ...L } fragment L on Query { sessionProgress(sessionId: \"10\", includeChildren: true) }" }`
		}
		expanded, build_err := strings.concatenate({`{"query":"{ ...A }`, chain, tail}, context.allocator)
		if !testing.expect(t, build_err == nil) { return }
		defer delete(expanded)
		if depth == 12 {
			descendant_success(t, w, cfg, f, expanded, 1, {{.Session, 10}, {.Tree, 10}}, {{"sessionProgress", .Tree, 10}})
		} else {
			descendant_error(t, w, cfg, f, expanded, .Resource_Limit, limit = .Depth)
		}
	}
}

@(private = "file")
descendant_grants :: proc(t: ^testing.T, a: ^Web_Public, config_a: ^webhost.Graphql_Config, f: ^Descendant_Fixture) {
	cfg := config_a^
	cfg.services.roots[.Runs] = ""
	empty := descendant_open(t, &cfg, f, 0)
	if empty == nil { return }
	defer web_public_close(empty, context.allocator)
	descendant_success(t, empty, &cfg, f, `{"query":"{ webProbe { port } }"}`, 0, nil, {{"webProbe", .Probe, 0}})
	descendant_error(t, empty, &cfg, f, DESCENDANT_QUERY, .Unknown_Field)

	// Other grants cannot buy a Runs slot even when a valid sibling or
	// another operation appears first.
	cfg.store = {root = "/private/descendant-instances", scope = .User}
	cfg.services.roots[.Instances] = cfg.store.root
	instance := descendant_open(t, &cfg, f, 0)
	if instance == nil { return }
	defer web_public_close(instance, context.allocator)
	descendant_success(t, instance, &cfg, f, `{"query":"{ workflowInstances }"}`, 1, {{.Instance, 0}}, {{"workflowInstances", .List, 0}})
	descendant_error(t, instance, &cfg, f, `{"query":"{ workflowInstances sessionProgress(sessionId: \"10\", includeChildren: true) }"}`, .Unknown_Field)
	descendant_error(t, instance, &cfg, f,
		`{"query":"query Keep { workflowInstances } mutation Other { updateWorkflowInstance(input: {}) @skip(if: true) }","operationName":"Keep"}`,
		.Forbidden)

	mixed := cfg
	mixed.services.roots[.Runs] = f.root
	mixed.services.roots[.Definitions] = "/private/descendant-definition.json"
	mixed.grants.scope, mixed.grants.write = .Operate, true
	with_runs := descendant_open(t, &mixed, f, 1)
	if with_runs == nil { return }
	defer web_public_close(with_runs, context.allocator)
	descendant_success(t, with_runs, &mixed, f,
		`{"query":"{ workflowInstances p: sessionProgress(sessionId: \"10\", includeChildren: true) }"}`, 2,
		{{.Instance, 0}, {.Session, 10}, {.Tree, 10}}, {{"workflowInstances", .List, 0}, {"p", .Tree, 10}})
	descendant_success(t, with_runs, &mixed, f,
		`{"query":"{ p: sessionProgress(sessionId: \"10\", includeChildren: true) workflowInstances }"}`, 2,
		{{.Session, 10}, {.Tree, 10}, {.Instance, 0}}, {{"p", .Tree, 10}, {"workflowInstances", .List, 0}})
	descendant_input_depth(t, with_runs, &mixed, f)
	with_runs.sessions.root = ""
	descendant_error(t, with_runs, &mixed, f,
		`{"query":"{ workflowInstances renamed: sessionProgress(sessionId: \"10\", includeChildren: true) @skip(if: true) }"}`,
		.Forbidden)
	with_runs.sessions.root = f.root
	delete(descendant_answer(t, with_runs, &cfg, f, DESCENDANT_QUERY, 0, nil, accepted = false))
	delete(descendant_answer(t, a, &mixed, f, DESCENDANT_QUERY, 0, nil, accepted = false))

	// Only a private scratch directory is pinned. The skipped registry
	// selection validates the grant without reading or writing a database.
	scratch := posix.getenv("TMPDIR")
	if !testing.expect(t, scratch != nil && len(scratch) > 0, "private TMPDIR is required for the catalog mount") { return }
	resolved, path: [posix.PATH_MAX]u8
	if !testing.expect(t, posix.realpath(scratch, raw_data(resolved[:])) != nil) { return }
	base := string(cstring(raw_data(resolved[:])))
	suffix :: "/web-descendant-catalog.XXXXXX"
	if !testing.expect(t, len(base) + len(suffix) < len(path)) { return }
	n := copy(path[:], base)
	n += copy(path[n:], suffix)
	if !testing.expect(t, posix.mkdtemp(raw_data(path[:])) != nil) { return }
	defer testing.expect(t, posix.rmdir(cstring(raw_data(path[:]))) == .OK)

	catalog := config_a^
	catalog.services.roots[.Runs] = ""
	catalog.services.roots[.Catalog] = string(path[:n])
	catalog.catalog_config = catalog.services.roots[.Catalog]
	catalog.grants.catalog.registry = true
	catalog_only := descendant_open(t, &catalog, f, 0)
	if catalog_only == nil { return }
	defer web_public_close(catalog_only, context.allocator)
	descendant_success(t, catalog_only, &catalog, f,
		`{"query":"{ workflows @skip(if: true) { workflows { workflowId } } webProbe { port } }"}`, 0, nil, {{"webProbe", .Probe, 0}})
	descendant_error(t, catalog_only, &catalog, f,
		`{"query":"{ workflows @skip(if: true) { workflows { workflowId } } sessionProgress(sessionId: \"10\", includeChildren: true) }"}`, .Unknown_Field)
}

@(test)
web_sessions_descendant_wire_policy :: proc(t: ^testing.T) {
	root_a :: "/private/descendant-runs-a"
	root_b :: "/private/descendant-runs-b"
	plain := webhost.Graphql_Config{profile = "default"}
	ctx, plain_ok := web_public_open(&plain, context.allocator)
	testing.expect(t, plain_ok && ctx == nil)
	web_public_close(ctx, context.allocator)
	cfg := webhost.Graphql_Config{profile = "default", grants = {public = true, scope = .Read}}
	cfg.services.roots[.Runs] = root_a
	f := Descendant_Fixture{root = root_a, edges = 4}
	a := descendant_open(t, &cfg, &f, 1)
	if a == nil { return }
	defer web_public_close(a, context.allocator)
	testing.expect_value(t, a.dispatcher.limits, gql.Limits{
		body_bytes = 32768, document_bytes = 8192, tokens = 1024, depth = 12, container_entries = 128,
		input_value_nodes = 512, selections = 128, aliases = 32, root_fields = 16, fragment_expansions = 32,
		result_nodes = 2048, projected_nodes = 4096, response_bytes = 65536,
	})

	other := cfg
	other.services.roots[.Runs] = root_b
	other_fixture := Descendant_Fixture{root = root_b, edges = 5}
	b := descendant_open(t, &other, &other_fixture, 1)
	if b == nil { return }
	{
		defer web_public_close(b, context.allocator)
		testing.expect(t, raw_data(a.dispatcher.server.rules) != raw_data(b.dispatcher.server.rules))
		descendant_success(t, a, &cfg, &f, DESCENDANT_QUERY, 1, {{.Session, 10}, {.Tree, 10}}, {{"sessionProgress", .Tree, 10}})
		descendant_success(t, b, &other, &other_fixture, DESCENDANT_QUERY, 1, {{.Session, 10}, {.Tree, 10}}, {{"sessionProgress", .Tree, 10}})
		delete(descendant_answer(t, a, &other, &f, DESCENDANT_QUERY, 0, nil, accepted = false))
		delete(descendant_answer(t, b, &cfg, &other_fixture, DESCENDANT_QUERY, 0, nil, accepted = false))
	}
	delete(descendant_answer(t, a, &other, &f, DESCENDANT_QUERY, 0, nil, accepted = false))
	mismatch := cfg
	mismatch.services.roots[.Runs] = ""
	delete(descendant_answer(t, a, &mismatch, &f, DESCENDANT_QUERY, 0, nil, accepted = false))
	mismatch = cfg
	mismatch.profile = "elsewhere"
	delete(descendant_answer(t, a, &mismatch, &f, DESCENDANT_QUERY, 0, nil, accepted = false))
	mismatch = cfg
	mismatch.store.scope = .Project
	delete(descendant_answer(t, a, &mismatch, &f, DESCENDANT_QUERY, 0, nil, accepted = false))
	mismatch = cfg
	mismatch.store.root = "/private/descendant-wrong-store"
	delete(descendant_answer(t, a, &mismatch, &f, DESCENDANT_QUERY, 0, nil, accepted = false))

	f.edges = 5
	descendant_grants(t, a, &cfg, &f)
	for document in ([?]string{
		`{"query":"{ renamed: sessionProgress(sessionId: \"10\", includeChildren: true) }"}`,
		`{"query":"query($b: Boolean!) { renamed: sessionProgress(sessionId: \"10\", includeChildren: $b) }","variables":{"b":true}}`,
		`{"query":"query($b: Boolean = true) { renamed: sessionProgress(sessionId: \"10\", includeChildren: $b) }"}`,
		`{"query":"query($b: Boolean = false) { renamed: sessionProgress(sessionId: \"10\", includeChildren: $b) }","variables":{"b":true}}`,
		`{"query":"{ renamed: sessionProgress(sessionId: \"10\", includeChildren: true) ...P } fragment P on Query { renamed: sessionProgress(includeChildren: true, sessionId: \"10\") }"}`,
		`{"query":"query Keep { renamed: sessionProgress(sessionId: \"10\", includeChildren: true) workflowSessions @skip(if: true) } query Other { sessionProgress(sessionId: \"11\", includeChildren: true) }","operationName":"Keep"}`,
	}) {
		descendant_success(t, a, &cfg, &f, document, 1, {{.Session, 10}, {.Tree, 10}}, {{"renamed", .Tree, 10}})
	}
	for document in ([?]string{
		`{"query":"{ p: sessionProgress(sessionId: \"10\", includeChildren: false) }"}`,
		`{"query":"{ p: sessionProgress(sessionId: \"10\") }"}`,
		`{"query":"query($b: Boolean!) { p: sessionProgress(sessionId: \"10\", includeChildren: $b) }","variables":{"b":false}}`,
		`{"query":"query($b: Boolean = false) { p: sessionProgress(sessionId: \"10\", includeChildren: $b) }"}`,
		`{"query":"query($b: Boolean) { p: sessionProgress(sessionId: \"10\", includeChildren: $b) }"}`,
		`{"query":"query($b: Boolean = true) { p: sessionProgress(sessionId: \"10\", includeChildren: $b) }","variables":{"b":false}}`,
	}) {
		descendant_success(t, a, &cfg, &f, document, 1, {{.Session, 10}}, {{"p", .Digest, 10}})
	}
	descendant_success(t, a, &cfg, &f,
		`{"query":"{ sessionProgress: workflowSessions shallow: sessionProgress(sessionId: \"11\", includeChildren: false) deep: sessionProgress(sessionId: \"10\", includeChildren: true) }"}`,
		3, {{.List, 0}, {.Session, 11}, {.Session, 10}, {.Tree, 10}}, {{"sessionProgress", .List, 0}, {"shallow", .Digest, 11}, {"deep", .Tree, 10}})
	descendant_success(t, a, &cfg, &f,
		`{"query":"{ deep: sessionProgress(sessionId: \"10\", includeChildren: true) shallow: sessionProgress(sessionId: \"11\") sessionProgress: workflowSessions }"}`,
		3, {{.Session, 10}, {.Tree, 10}, {.Session, 11}, {.List, 0}}, {{"deep", .Tree, 10}, {"shallow", .Digest, 11}, {"sessionProgress", .List, 0}})
	descendant_success(t, a, &cfg, &f,
		`{"query":"{ sessionProgress(sessionId: \"10\") ...P } fragment P on Query { sessionProgress(sessionId: \"10\", includeChildren: false) }"}`,
		1, {{.Session, 10}}, {{"sessionProgress", .Digest, 10}})
	descendant_success(t, a, &cfg, &f,
		`{"query":"{ sessionProgress(sessionId: \"10\", includeChildren: true) @skip(if: true) workflowSessions }"}`,
		1, {{.List, 0}}, {{"workflowSessions", .List, 0}})

	for c in ([?]struct{body: string, code: gql.Error_Code}{
		{`{"query":"{ workflowSessions sessionProgress(sessionId: \"10\", includeChildren: null) }"}`, .Coercion},
		{`{"query":"{ workflowSessions sessionProgress(sessionId: \"10\", includeChildren: \"true\") }"}`, .Coercion},
		{`{"query":"query($b: Boolean!) { workflowSessions sessionProgress(sessionId: \"10\", includeChildren: $b) }","variables":{"b":1}}`, .Coercion},
		{`{"query":"query($b: Boolean!) { workflowSessions sessionProgress(sessionId: \"10\", includeChildren: $b) }"}`, .Coercion},
		{`{"query":"{ workflowSessions sessionProgress(includeChildren: true) }"}`, .Coercion},
		{`{"query":"{ workflowSessions sessionProgress(sessionId: \"10\", includeChildren: true, includeChildren: true) }"}`, .Validation},
		{`{"query":"{ workflowSessions sessionProgress(sessionId: \"10\", includeChildren: true, limit: 1000) }"}`, .Validation},
		{`{"query":"{ sessionProgress: workflowSessions(includeChildren: true) }"}`, .Validation},
		{`{"query":"{ workflowSessions p: sessionProgress(sessionId: \"10\", includeChildren: true) p: sessionProgress(sessionId: \"10\", includeChildren: false) }"}`, .Validation},
		{`{"query":"{ p: sessionProgress(sessionId: \"10\", includeChildren: true) p: workflowSessions }"}`, .Validation},
		{`{"query":"mutation { sessionProgress(sessionId: \"10\", includeChildren: true) }"}`, .Unknown_Field},
	}) {
		descendant_error(t, a, &cfg, &f, c.body, c.code)
	}
	for document in ([?]string{
		`{"query":"{ p: sessionProgress(sessionId: \"0\", includeChildren: true) }"}`,
		`{"query":"{ p: sessionProgress(sessionId: \"010\", includeChildren: true) }"}`,
		`{"query":"{ p: sessionProgress(sessionId: \"18446744073709551616\", includeChildren: true) }"}`,
	}) {
		descendant_error(t, a, &cfg, &f, document, .Resolver, path = "p")
	}
	// All planned roots are authorized before a grant can be spent.
	a.sessions.root = ""
	descendant_error(t, a, &cfg, &f, DESCENDANT_QUERY, .Forbidden)
	descendant_error(t, a, &cfg, &f,
		`{"query":"{ webProbe { port } renamed: sessionProgress(sessionId: \"10\", includeChildren: true) @skip(if: true) }"}`, .Forbidden)
	descendant_error(t, a, &cfg, &f,
		`{"query":"query Keep { webProbe { port } } query Other { sessionProgress(sessionId: \"10\", includeChildren: true) }","operationName":"Keep"}`, .Forbidden)
	a.sessions.root = root_a
	for stop_at in 1 ..= 2 {
		guard := Descendant_Live{w = a, stop_at = stop_at}
		descendant_error(t, a, &cfg, &f, DESCENDANT_QUERY, .Resolver, path = "sessionProgress", guard = &guard)
		testing.expect_value(t, guard.checks, stop_at)
	}

	// The first liveness sample occurs after the dispatch grant check;
	// enter must see the revocation before it issues a slot.
	guard := Descendant_Live{w = a, revoke_at = 1}
	descendant_error(t, a, &cfg, &f, DESCENDANT_QUERY, .Resolver, path = "sessionProgress", guard = &guard)
	testing.expect_value(t, guard.checks, 2)
	a.sessions.root = root_a

	// The compatibility digest comes from the tree at revision 4. The
	// preliminary session is revision 3, and neither read buys another slot.
	f.edges, f.monitored = 5, 10
	descendant_success(t, a, &cfg, &f, DESCENDANT_QUERY, 1,
		{{.Session, 10}, {.Tree, 10}, {.Activity, 10}}, {{"sessionProgress", .Tree, 10}})
	f.bad_report_id = true
	descendant_error(t, a, &cfg, &f, DESCENDANT_QUERY, .Resolver, 1,
		{{.Session, 10}, {.Tree, 10}, {.Activity, 10}}, path = "sessionProgress")
	f.bad_report_id, f.bad_report_revision = false, true
	descendant_error(t, a, &cfg, &f, DESCENDANT_QUERY, .Resolver, 1,
		{{.Session, 10}, {.Tree, 10}, {.Activity, 10}}, path = "sessionProgress")
	f.bad_report_revision, f.monitored = false, 0
	f.unconfirmed = true
	descendant_error(t, a, &cfg, &f, DESCENDANT_QUERY, .Resolver, 1, {{.Session, 10}, {.Tree, 10}}, path = "sessionProgress")
	f.unconfirmed, f.bad_tree_id = false, true
	descendant_error(t, a, &cfg, &f, DESCENDANT_QUERY, .Resolver, 1, {{.Session, 10}, {.Tree, 10}}, path = "sessionProgress")
	f.bad_tree_id = false
	missing := descendant_answer(t, a, &cfg, &f,
		`{"query":"{ sessionProgress(sessionId: \"99\", includeChildren: true) }"}`, 1, {{.Session, 99}})
	defer delete(missing)
	testing.expect_value(t, missing, ACTIVITY_NOT_FOUND)

	f.edges = 64
	for cut in ([2]bool{false, true}) {
		f.cut = cut
		descendant_success(t, a, &cfg, &f, DESCENDANT_QUERY, 1, {{.Session, 10}, {.Tree, 10}}, {{"sessionProgress", .Tree, 10}})
	}
	descendant_error(t, a, &cfg, &f,
		`{"query":"{ one: sessionProgress(sessionId: \"10\", includeChildren: true) two: sessionProgress(sessionId: \"10\", includeChildren: true) workflowSessions }"}`,
		.Resource_Limit, 2, {{.Session, 10}, {.Tree, 10}, {.Session, 10}, {.Tree, 10}}, limit = .Result_Nodes)

	// A synthetic engine at the leaf adds one raw level (132). A real
	// derived leaf cannot be monitored. This probes the mounted ceiling.
	f.monitored = 74
	descendant_error(t, a, &cfg, &f, DESCENDANT_QUERY, .Resource_Limit, 1,
		{{.Session, 10}, {.Tree, 10}, {.Activity, 74}}, limit = .Depth)
	f.monitored = 0

	// Reopen B while A remains mounted, then confirm both still work.
	reopened := descendant_open(t, &other, &other_fixture, 1)
	if reopened == nil { return }
	defer web_public_close(reopened, context.allocator)
	descendant_success(t, reopened, &other, &other_fixture, DESCENDANT_QUERY, 1,
		{{.Session, 10}, {.Tree, 10}}, {{"sessionProgress", .Tree, 10}})
	descendant_success(t, a, &cfg, &f, DESCENDANT_QUERY, 1, {{.Session, 10}, {.Tree, 10}}, {{"sessionProgress", .Tree, 10}})
}

// Parsed values live in the caller's arena. Reply and fields are borrowed for this call.
@(private = "file")
descendant_parse_reply :: proc(reply: string, edges: int, fields: []Descendant_Field, a: mem.Allocator) -> (json.Value, json.Error) {
	for b in transmute([]u8)reply {
		if b == 0 { return nil, .Unexpected_Token }
	}
	value, err := json.parse(reply, .JSON, true, a)
	if err != .Max_Depth_Exceeded || edges != 64 || len(fields) != 1 || fields[0].kind != .Tree ||
	   len(reply) == 0 || len(reply) > 45532 {
		return value, err
	}

	// The bracket subsequence identifies one matched pair even when keys are reordered.
	tok := json.make_tokenizer(reply, .JSON, true)
	opens, closes := 0, 0
	lo, hi := -1, -1
	for count in 0 ..= len(reply) {
		previous := tok.offset
		token, token_err := json.get_token(&tok)
		if token.kind == .EOF {
			if token_err != .EOF || token.offset != len(reply) || tok.offset != len(reply) {
				return nil, .Unexpected_Token
			}
			break
		}
		if token_err != .None { return nil, token_err }
		if token.kind == .Invalid || count == len(reply) || tok.offset <= previous || tok.offset > len(reply) {
			return nil, .Unexpected_Token
		}
		#partial switch token.kind {
		case .Open_Bracket:
			if opens == 65 || closes != 0 { return nil, .Unexpected_Token }
			opens += 1
			if opens == 33 { lo = token.offset }
		case .Close_Bracket:
			if opens != 65 || closes == 65 { return nil, .Unexpected_Token }
			closes += 1
			if closes == 33 { hi = token.offset }
		}
	}
	if opens != 65 || closes != 65 || lo < 0 || lo >= hi || hi >= len(reply) ||
	   reply[lo] != '[' || reply[hi] != ']' {
		return nil, .Unexpected_Token
	}

	inner, inner_err := json.parse(reply[lo:hi+1], .JSON, true, a)
	if inner_err != .None { return nil, inner_err }
	inner_storage: uintptr
	{
		items, is_array := inner.(json.Array)
		if !is_array || len(items) != 1 { return nil, .Unexpected_Token }
		inner_storage = uintptr(raw_data(items[:]))
	}
	outer_text, alloc_err := strings.concatenate({reply[:lo+1], reply[hi:]}, a)
	if alloc_err != nil {
		return nil, .Out_Of_Memory if alloc_err == .Out_Of_Memory else .Invalid_Allocator
	}
	outer, outer_err := json.parse(outer_text, .JSON, true, a)
	if outer_err != .None { return nil, outer_err }

	envelope, is_object := outer.(json.Object)
	if !is_object { return nil, .Unexpected_Token }
	data, has_data := envelope["data"].(json.Object)
	if !has_data { return nil, .Unexpected_Token }
	wrapper, has_result := data[fields[0].key].(json.Object)
	if !has_result { return nil, .Unexpected_Token }
	for _ in 0 ..< 32 {
		children, is_array := wrapper["children"].(json.Array)
		if !is_array || len(children) != 1 { return nil, .Unexpected_Token }
		child, is_wrapper := children[0].(json.Object)
		if !is_wrapper { return nil, .Unexpected_Token }
		wrapper = child
	}
	// This path consumes all 33 outer arrays, including the retained pair here.
	empty, is_array := wrapper["children"].(json.Array)
	if !is_array || len(empty) != 0 { return nil, .Unexpected_Token }
	wrapper["children"] = inner
	inner = nil
	restored, is_restored := wrapper["children"].(json.Array)
	if !is_restored || len(restored) != 1 || uintptr(raw_data(restored[:])) != inner_storage {
		return nil, .Unexpected_Token
	}
	return outer, .None
}
