#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import ins "../../instances"
import lw "../../localweb"
import runhost "../../runhost"
import sd "../../sessiondirectory"
import sv "../../sessionview"
import wg "../../webgraphql"
import "../../webhost"

@(private = "file")
Calls :: struct {
	list, show, create, update, remove:    int,
	directory, snapshot, activity, family: int,
	create_workflow:                       bool,
	error:                                 ins.Error,
}

@(private = "file", thread_local)
calls: Calls

@(private = "file")
MISSING_RUN :: 99

@(private = "file")
fake_instance :: proc(target: ins.Target, op: ins.Operation, allocator: mem.Allocator) -> (result: ins.Result) {
	result.allocator = allocator
	switch op.verb {
	case .List: calls.list += 1
	case .Show: calls.show += 1
	case .Create:
		calls.create += 1
		calls.create_workflow = op.workflow == "report"
	case .Update: calls.update += 1
	case .Remove: calls.remove += 1
	}
	if calls.error != .None {
		result.error = calls.error
		return
	}
	if op.verb == .Remove {
		result.identity, _ = ins.text_make(op.identity)
		result.removed = true
		return
	}
	items, err := make([]ins.Instance, 1, allocator)
	if err != nil {
		result.error = .Resource
		return
	}
	items[0].identity, _ = ins.text_make("nightly")
	items[0].revision = 3
	result.items = items
	return
}

@(private = "file")
fake_directory :: proc(ctx: rawptr, root: string, request: sd.Request) -> (page: sd.Page, ok: bool) {
	calls.directory += 1
	return page, true
}

@(private = "file")
fake_snapshot :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Snapshot_Read {
	calls.snapshot += 1
	if id == MISSING_RUN { return {outcome = .Missing} }
	return {outcome = .Confirmed, id = id, cause = .Succeeded}
}

@(private = "file")
fake_activity :: proc(ctx: rawptr, root: string, id: u64) -> runhost.Activity_Report {
	calls.activity += 1
	return {view = {id = id, revision = 2}, code = .Ok}
}

@(private = "file")
fake_family :: proc(ctx: rawptr, root: string, id: u64) -> (runhost.Session_View, sv.Code) {
	calls.family += 1
	// Run 7 is a family, which cannot be rolled up.
	return {id = id, family = id == 7}, .Ok
}

@(private = "file")
always_live :: proc(ctx: rawptr) -> bool {
	return true
}

@(private = "file")
config_of :: proc(write: bool) -> webhost.Graphql_Config {
	config := webhost.Graphql_Config {
		profile = "default",
		store = {root = "/private/synthetic-store", scope = .User},
		grants = {public = true, scope = .Operate if write else .Read, write = write},
	}
	config.services.roots[.Instances] = config.store.root
	config.services.roots[.Runs] = "/private/synthetic-runs"
	config.services.roots[.Definitions] = "/private/synthetic-definition.json"
	return config
}

@(private = "file")
open_public :: proc(t: ^testing.T, config: ^webhost.Graphql_Config) -> ^Web_Public {
	calls = {}
	reads := Web_Public_Reads {
		instance = fake_instance,
		sessions = {directory = fake_directory, snapshot = fake_snapshot, activity = fake_activity, family = fake_family},
	}
	w, ok := web_public_open_with(config, reads, context.allocator)
	testing.expect(t, ok)
	return w
}

// The caller deletes the returned text.
@(private = "file")
public_ask :: proc(t: ^testing.T, w: ^Web_Public, config: ^webhost.Graphql_Config, body: string, used: ^u8 = nil) -> string {
	attempt: lw.Graphql_Attempt
	_ = lw.graphql_head(&attempt, true, 0, 8)
	_ = lw.graphql_dispatch(&attempt, true, true)
	request := webhost.Graphql_Request {
		body     = transmute([]u8)body,
		port     = 4100,
		store    = config.store,
		profile  = config.profile,
		attempt  = &attempt,
		ctx      = w,
		services = &config.services,
		grants   = config.grants,
		live     = always_live,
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
web_public_combines_families_with_one_entry_per_read :: proc(t: ^testing.T) {
	config := config_of(false)
	w := open_public(t, &config)
	defer web_public_close(w, context.allocator)
	body := `{"query":"query($a: String!, $b: String!) { webProbe { port instanceStore instances { identity revision } } list: workflowInstances one: workflowInstance(identity: \"nightly\") workflowSessions x: workflowSession(sessionId: $a) y: workflowSession(sessionId: $b) h: sessionHealth(sessionId: $a) p: sessionProgress(sessionId: $b, includeChildren: true) }","variables":{"a":"5","b":"6"}}`
	used: u8
	text := public_ask(t, w, &config, body, &used)
	defer delete(text)
	expect_contains(t, text, {
		`{"data":{"webProbe":{"port":4100,"instanceStore":true,"instances":[{"identity":"nightly","revision":"3"}]}`,
		`"list":[{"identity":"nightly",`,
		`"one":{"identity":"nightly",`,
		`"workflowSessions":[]`,
		`"x":{"parentSessionId":null,"rootSessionId":"5","sessionId":"5",`,
		`"y":{"parentSessionId":null,"rootSessionId":"6","sessionId":"6",`,
		`"h":{"sessionId":"5","backendActivity":`,
		`"p":{"sessionId":"6",`,
		`"children":[],"truncated":false}`,
	})
	testing.expect(t, !strings.contains(text, `"errors"`))
	testing.expect_value(t, calls, Calls{list = 2, show = 1, directory = 1, snapshot = 2, activity = 2, family = 1})
	testing.expect_value(t, used, u8(8))
}

@(test)
web_public_probe_without_a_store_enters_no_service :: proc(t: ^testing.T) {
	config := config_of(false)
	config.store = {}
	config.services.roots[.Instances] = ""
	w := open_public(t, &config)
	defer web_public_close(w, context.allocator)
	used: u8
	text := public_ask(t, w, &config, wg.PROBE_REQUEST, &used)
	defer delete(text)
	testing.expect_value(t, text, `{"data":{"webProbe":{"port":4100,"instanceStore":false,"instances":null}}}`)
	testing.expect_value(t, calls, Calls{})
	testing.expect_value(t, used, u8(0))
}

@(test)
web_public_refusals_enter_no_service :: proc(t: ^testing.T) {
	config := config_of(false)
	w := open_public(t, &config)
	defer web_public_close(w, context.allocator)
	documents := []string {
		`{"query":"mutation { deleteWorkflowInstance(identity: \"nightly\", ifRevision: \"3\") }"}`,
		`{"query":"{ workflowInstances missing }"}`,
		`{"query":"{ workflowInstances workflowSession }"}`,
		`{"query":"query($a: String!) { workflowSession(sessionId: $a) }","variables":{"a":5}}`,
		`{"query":"query Q { workflowSessions }","operationName":"Other"}`,
		`{"query":"{ sessionProgress(sessionId: \"5\", includeChildren: null) }"}`,
		`{"query":"{ workflowSession(sessionId: \"05\") }"}`,
		`{"query":"{ workflowSessions(limit: 65) }"}`,
		`{"query":`,
	}
	for document in documents {
		text := public_ask(t, w, &config, document)
		defer delete(text)
		testing.expectf(t, strings.contains(text, `"errors"`) && !strings.contains(text, `"data":{`), "answered %s", document)
	}
	testing.expect_value(t, calls, Calls{})

	missing := public_ask(t, w, &config, `{"query":"{ workflowSession(sessionId: \"99\") }"}`)
	defer delete(missing)
	testing.expect_value(t, missing, ACTIVITY_NOT_FOUND)
	family := public_ask(t, w, &config, `{"query":"{ sessionProgress(sessionId: \"7\", includeChildren: true) }"}`)
	defer delete(family)
	testing.expect(t, strings.contains(family, `"data":null`) && !strings.contains(family, "children"))
}

@(test)
web_public_writes_need_the_grant_and_a_revision :: proc(t: ^testing.T) {
	config := config_of(true)
	w := open_public(t, &config)
	defer web_public_close(w, context.allocator)
	refused := []string {
		`{"query":"mutation { createWorkflowInstance(input: {identity: \"n\", workflow: \"report\", workflowId: \"report\", ifRevision: \"0\"}) }"}`,
		`{"query":"mutation { createWorkflowInstance(input: {identity: \"n\", workflow: \"report\"}) }"}`,
		`{"query":"mutation { deleteWorkflowInstance(identity: \"nightly\") }"}`,
		`{"query":"mutation { a: deleteWorkflowInstance(identity: \"a\", ifRevision: \"1\") b: deleteWorkflowInstance(identity: \"b\", ifRevision: \"1\") }"}`,
	}
	for document in refused {
		text := public_ask(t, w, &config, document)
		defer delete(text)
		testing.expectf(t, strings.contains(text, `"data":null`), "answered %s", document)
	}
	testing.expect_value(t, calls, Calls{})

	created := public_ask(t, w, &config, `{"query":"mutation { createWorkflowInstance(input: {identity: \"n\", workflow: \"report\", ifRevision: \"0\"}) }"}`)
	defer delete(created)
	expect_contains(t, created, {`{"data":{"createWorkflowInstance":{"identity":"nightly",`})
	updated := public_ask(t, w, &config, `{"query":"mutation($i: JSON!) { updateWorkflowInstance(input: $i) }","variables":{"i":{"identity":"nightly","displayName":"Renamed","ifRevision":"3"}}}`)
	defer delete(updated)
	expect_contains(t, updated, {`{"data":{"updateWorkflowInstance":{"identity":"nightly",`})
	removed := public_ask(t, w, &config, `{"query":"mutation { deleteWorkflowInstance(identity: \"nightly\", ifRevision: \"3\") }"}`)
	defer delete(removed)
	testing.expect_value(t, removed, `{"data":{"deleteWorkflowInstance":{"identity":"nightly","removed":true}}}`)
	testing.expect_value(t, calls, Calls{create = 1, update = 1, remove = 1, create_workflow = true})

	calls.error = .Stale
	stale := public_ask(t, w, &config, `{"query":"mutation { deleteWorkflowInstance(identity: \"nightly\", ifRevision: \"1\") }"}`)
	defer delete(stale)
	expect_contains(t, stale, {`"data":null`, `"reason":"Stale"`})
}

@(test)
web_public_context_is_bound_to_its_resources :: proc(t: ^testing.T) {
	config := config_of(false)
	w := open_public(t, &config)
	defer web_public_close(w, context.allocator)
	attempt: lw.Graphql_Attempt
	_ = lw.graphql_head(&attempt, true, 0, 8)
	_ = lw.graphql_dispatch(&attempt, true, true)
	other := config
	other.services.roots[.Runs] = "/private/another-root"
	request := webhost.Graphql_Request {
		store = config.store, profile = config.profile, attempt = &attempt, ctx = w,
		services = &other.services, grants = config.grants, live = always_live,
	}
	body, ok := web_public_answer(&request, context.allocator)
	testing.expect(t, !ok && body == nil)
	testing.expect_value(t, calls, Calls{})

	// The default profile builds no context at all.
	plain := webhost.Graphql_Config{profile = "default"}
	ctx, opened := web_public_open(&plain, context.allocator)
	testing.expect(t, opened && ctx == nil)
}
