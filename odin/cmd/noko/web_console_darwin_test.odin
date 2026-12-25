#+test
#+build darwin
package main

// The console roots of the public profile. Instance rows come from a counting
// double or a real private store. Sources are real private files.

import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fp "../../flowplan"
import ins "../../instances"
import idec "../../instances/decision"
import lw "../../localweb"
import pc "../../publicconsole"
import "../../webhost"
import wr "../../webreads"

@(private = "file")
SOURCE :: `{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
ROWS :: 40

@(private = "file")
SECRET :: "synthetic-secret-91ac"

@(private = "file", thread_local)
listed_calls: int
@(private = "file", thread_local)
list_error: ins.Error
@(private = "file", thread_local)
top_revision: u64
@(private = "file", thread_local)
receipt_definition: [32]u8
@(private = "file", thread_local)
receipt_unreadable: bool

@(private = "file")
forty_instances :: proc(target: ins.Target, op: ins.Operation, allocator: mem.Allocator) -> (result: ins.Result) {
	result.allocator = allocator
	listed_calls += 1
	if list_error != .None {
		result.error = list_error
		return
	}
	count := ROWS if op.all else ins.PAGE_LIMIT
	items, err := make([]ins.Instance, count, allocator)
	if err != nil {
		result.error = .Resource
		return
	}
	empty: idec.Env
	for &item, i in items {
		digits: [8]u8
		name := strings.concatenate({"row-", strconv.write_int(digits[:], i64(100 + i), 10)}, context.temp_allocator)
		item.identity, _ = ins.text_make(name)
		item.binding.workflow, _ = ins.text_make("report")
		item.revision = u64(i + 1)
		_ = idec.env_merge(&empty, {{"SYNTH_NAME", SECRET}}, &item.env)
	}
	if top_revision != 0 {items[0].revision = top_revision}
	result.items = items
	return
}

@(private = "file")
fake_receipt :: proc(root: i32, number: u64) -> (receipt: wr.Receipt, ok: bool) {
	if receipt_unreadable {return}
	return {run = number, definition = receipt_definition, revision = 1, status = .Succeeded}, true
}

@(private = "file")
Fixture :: struct {
	dir, store, runs, source: string, // owned by the temporary allocator
}

@(private = "file")
private_mode :: proc(path: string, mode: posix.mode_t) -> bool {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	return posix.chmod(name, mode) == .OK
}

@(private = "file")
open_fixture :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	temporary := os.get_env("TMPDIR", context.temp_allocator)
	resolved: [1024]u8
	if posix.realpath(strings.clone_to_cstring(temporary, context.temp_allocator), raw_data(resolved[:])) == nil {return false}
	path: [1024]u8
	n := copy(path[:], string(cstring(raw_data(resolved[:]))))
	n += copy(path[n:], "/web-console.XXXXXX")
	if posix.mkdtemp(raw_data(path[:])) == nil {return false}
	f.dir = strings.clone(string(path[:n]), context.temp_allocator)
	f.store = strings.concatenate({f.dir, "/store"}, context.temp_allocator)
	f.runs = strings.concatenate({f.dir, "/runs"}, context.temp_allocator)
	flows := strings.concatenate({f.dir, "/flows"}, context.temp_allocator)
	for sub in ([]string{f.store, f.runs, flows}) {
		if posix.mkdir(strings.clone_to_cstring(sub, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) != .OK {return false}
	}
	f.source = strings.concatenate({flows, "/report.json"}, context.temp_allocator)
	if os.write_entire_file(f.source, transmute([]u8)string(SOURCE)) != nil {return false}
	return private_mode(f.source, {.IRUSR, .IWUSR})
}

@(private = "file")
close_fixture :: proc(f: ^Fixture) {
	_ = os.remove_all(f.dir)
}

@(private = "file")
config_of :: proc(store: string, sources: ..string) -> webhost.Graphql_Config {
	config := webhost.Graphql_Config {
		profile = "default",
		store = {root = store, scope = .User},
		grants = {public = true, scope = .Read, console = true},
	}
	config.services.roots[.Instances] = store
	for source in sources {
		config.console.sources[config.console.source_count] = source
		config.console.source_count += 1
	}
	return config
}

@(private = "file")
open_console :: proc(t: ^testing.T, config: ^webhost.Graphql_Config, instance: Instance_Execute_Proc) -> ^Web_Public {
	listed_calls, list_error, top_revision, receipt_unreadable = 0, .None, 0, false
	w, ok := web_public_open_with(config, {instance = instance, sessions = web_session_reads_native()}, context.allocator)
	testing.expect(t, ok)
	return w
}

@(private = "file")
alive :: proc(ctx: rawptr) -> bool {
	return true
}

@(private = "file")
stale :: proc(ctx: rawptr) -> bool {
	return false
}

// The caller deletes the returned text.
@(private = "file")
console_ask :: proc(t: ^testing.T, w: ^Web_Public, config: ^webhost.Graphql_Config, document: string, used: ^u8 = nil, live: proc(rawptr) -> bool = alive) -> string {
	attempt: lw.Graphql_Attempt
	_ = lw.graphql_head(&attempt, true, 0, 8)
	_ = lw.graphql_dispatch(&attempt, true, true)
	body := strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
	request := webhost.Graphql_Request {
		body     = transmute([]u8)body,
		port     = 4100,
		store    = config.store,
		profile  = config.profile,
		attempt  = &attempt,
		ctx      = w,
		services = &config.services,
		grants   = config.grants,
		live     = live,
		console  = config.console,
	}
	reply, ok := web_public_answer(&request, context.allocator)
	testing.expect(t, ok)
	if used != nil {used^ = attempt.used}
	return string(reply)
}

@(private = "file")
expect_reply :: proc(t: ^testing.T, w: ^Web_Public, config: ^webhost.Graphql_Config, document, want: string, loc := #caller_location) {
	text := console_ask(t, w, config, document)
	defer delete(text)
	testing.expect_value(t, text, want, loc = loc)
}

@(private = "file")
CONSOLE_LIST :: `{ consoleInstances { profile revision items { id workflowId sourceId status statusDetail active generation admissionOpen running queued environmentVariables { name isSet masked } requiredEnvironment { name } } } }`

@(test)
web_console_lists_every_row_past_the_launch_cap :: proc(t: ^testing.T) {
	config := config_of("/private/synthetic-store")
	w := open_console(t, &config, forty_instances)
	defer web_public_close(w, context.allocator)
	used: u8
	text := console_ask(t, w, &config, CONSOLE_LIST, &used)
	defer delete(text)
	testing.expect_value(t, strings.count(text, `"id":"row-`), ROWS)
	testing.expect(t, strings.has_prefix(text, `{"data":{"consoleInstances":{"profile":"default","revision":40,`), text)
	testing.expect(t, strings.contains(text, `"sourceId":null,"status":"stopped","statusDetail":"no active generation","active":false,"generation":null,"admissionOpen":null,"running":0,"queued":0,"environmentVariables":[{"name":"SYNTH_NAME","isSet":true,"masked":"********"}],"requiredEnvironment":[]`), text)
	testing.expect(t, !strings.contains(text, SECRET))
	testing.expect_value(t, listed_calls, 1)
	testing.expect_value(t, used, u8(1))

	expect_reply(t, w, &config, `{ consoleInstance(identity: \"row-139\") { revision item { id } } }`, `{"data":{"consoleInstance":{"revision":40,"item":{"id":"row-139"}}}}`)
	expect_reply(t, w, &config, `{ consoleInstance(identity: \"absent\") { revision item { id } } }`, `{"data":{"consoleInstance":{"revision":40,"item":null}}}`)
	testing.expect_value(t, listed_calls, 3)
}

@(test)
web_console_store_failures_are_unavailable :: proc(t: ^testing.T) {
	config := config_of("/private/synthetic-store")
	w := open_console(t, &config, forty_instances)
	defer web_public_close(w, context.allocator)
	for error in ([]ins.Error{.IO, .Corrupt, .Unsafe, .Busy}) {
		list_error = error
		expect_reply(t, w, &config, `{ consoleInstances { revision } }`, pc.UNAVAILABLE_REPLY)
	}
	list_error = .None
	top_revision = u64(max(i32)) + 1
	expect_reply(t, w, &config, `{ consoleInstances { revision } }`, pc.UNAVAILABLE_REPLY)
	// The next healthy read recovers.
	top_revision = 0
	expect_reply(t, w, &config, `{ consoleInstances { revision } }`, `{"data":{"consoleInstances":{"revision":40}}}`)
}

@(test)
web_console_overview_needs_a_source_and_projects_it :: proc(t: ^testing.T) {
	f: Fixture
	if !testing.expect(t, open_fixture(t, &f)) {return}
	defer close_fixture(&f)
	OVERVIEW :: `{ opsOverview { instances { sourceId } workflows { sourceId workflowId scope sourceKind entryStepId managerStepId stepsTruncated steps { id nodeId role transitions { toStepId } } nodes { id kind role addon } } workflowsTruncated runs { sessionId } runsTruncated } }`

	bare := config_of("/private/synthetic-store")
	without := open_console(t, &bare, forty_instances)
	expect_reply(t, without, &bare, OVERVIEW, pc.UNAVAILABLE_REPLY)
	web_public_close(without, context.allocator)

	config := config_of("/private/synthetic-store", f.source)
	w := open_console(t, &config, forty_instances)
	defer web_public_close(w, context.allocator)
	text := console_ask(t, w, &config, OVERVIEW)
	defer delete(text)
	testing.expect_value(t, strings.count(text, `"sourceId":"report"`), ROWS + 1)
	testing.expect(t, strings.contains(text, `"workflows":[{"sourceId":"report","workflowId":"report","scope":"user","sourceKind":"directory","entryStepId":"s","managerStepId":null,"stepsTruncated":false,"steps":[{"id":"s","nodeId":"n","role":null,"transitions":[]}],"nodes":[{"id":"n","kind":"literal","role":"compute","addon":null}]}],"workflowsTruncated":false,"runs":[],"runsTruncated":false`), text)
}

@(test)
web_console_is_off_without_its_grant_and_bound_to_it :: proc(t: ^testing.T) {
	config := config_of("/private/synthetic-store")
	config.grants.console = false
	w := open_console(t, &config, forty_instances)
	text := console_ask(t, w, &config, `{ consoleInstances { revision } }`)
	testing.expect(t, strings.contains(text, `"errors"`) && !strings.contains(text, `"revision"`), text)
	testing.expect_value(t, listed_calls, 0)
	delete(text)
	web_public_close(w, context.allocator)

	granted := config_of("/private/synthetic-store")
	bound := open_console(t, &granted, forty_instances)
	defer web_public_close(bound, context.allocator)
	// Each request differs from the mounted launch in exactly one console grant.
	others: [5]webhost.Graphql_Config
	for &other in others {other = granted}
	others[0].console.runs_root = "/private/another-root"
	others[1].console.source_count = 1
	others[2].console.run_count = 1
	others[3].console.runs[0] = {7, "alpha"}
	others[4].grants.console = false
	for &other, i in others {
		attempt: lw.Graphql_Attempt
		_ = lw.graphql_head(&attempt, true, 0, 8)
		_ = lw.graphql_dispatch(&attempt, true, true)
		request := webhost.Graphql_Request {
			profile = other.profile, store = other.store, attempt = &attempt, ctx = bound,
			services = &other.services, grants = other.grants, live = alive, console = other.console,
		}
		body, answered := web_public_answer(&request, context.allocator)
		testing.expectf(t, !answered && body == nil, "answered mismatch %d", i)
	}
	testing.expect_value(t, listed_calls, 0)
}

@(test)
web_console_reads_only_for_an_entered_field :: proc(t: ^testing.T) {
	config := config_of("/private/synthetic-store")
	w := open_console(t, &config, forty_instances)
	defer web_public_close(w, context.allocator)
	// A stale publication, a skipped root, a missing argument and an unknown sibling.
	Refusal :: struct {
		document: string,
		live:     proc(rawptr) -> bool,
	}
	refusals := []Refusal {
		{`{ consoleInstances { revision } }`, stale},
		{`{ consoleInstances @skip(if: true) { revision } }`, alive},
		{`{ consoleInstance { revision } }`, alive},
		{`{ consoleInstances { revision } missing }`, alive},
	}
	for refusal in refusals {
		used: u8
		text := console_ask(t, w, &config, refusal.document, &used, refusal.live)
		defer delete(text)
		testing.expectf(t, !strings.contains(text, `"revision"`), "answered %s with %s", refusal.document, text)
		testing.expectf(t, used == 0, "%s spent %d read slots", refusal.document, used)
	}
	testing.expect_value(t, listed_calls, 0)

	// Each selected root reads once and spends one slot.
	used: u8
	text := console_ask(t, w, &config, `{ a: consoleInstances { revision } b: consoleInstance(identity: \"absent\") { revision } }`, &used)
	defer delete(text)
	testing.expect_value(t, text, `{"data":{"a":{"revision":40},"b":{"revision":40}}}`)
	testing.expect_value(t, listed_calls, 2)
	testing.expect_value(t, used, u8(2))
}

@(test)
web_console_refuses_unsafe_sources :: proc(t: ^testing.T) {
	f: Fixture
	if !testing.expect(t, open_fixture(t, &f)) {return}
	defer close_fixture(&f)
	refused :: proc(t: ^testing.T, config: webhost.Graphql_Config, loc := #caller_location) {
		config := config
		w, ok := web_public_open_with(&config, {instance = forty_instances, sessions = web_session_reads_native()}, context.allocator)
		testing.expect(t, !ok && w == nil, loc = loc)
		if ok {web_public_close(w, context.allocator)}
	}
	// Two grants of one workflow, then a source others can read.
	refused(t, config_of("/private/synthetic-store", f.source, f.source))
	testing.expect(t, private_mode(f.source, {.IRUSR, .IWUSR, .IRGRP}))
	refused(t, config_of("/private/synthetic-store", f.source))
}

@(private = "file")
create_console_row :: proc(t: ^testing.T, f: ^Fixture, identity: string) -> bool {
	result := ins.execute({f.store, "default", .User}, {verb = .Create, identity = identity, workflow = "report", display_name = "Synthetic", definition = f.source})
	defer ins.result_release(&result)
	return testing.expect_value(t, result.error, ins.Error.None)
}

@(test)
web_console_confirms_runs_and_fails_on_drift :: proc(t: ^testing.T) {
	f: Fixture
	if !testing.expect(t, open_fixture(t, &f)) {return}
	defer close_fixture(&f)
	if !create_console_row(t, &f, "alpha") || !create_console_row(t, &f, "beta") {return}
	plan, _ := fp.compile(transmute([]u8)string(SOURCE), nil, context.allocator)
	summary, compiled := fp.summary(&plan)
	receipt_definition = summary.revision
	fp.release(&plan)
	if !testing.expect(t, compiled) {return}

	config := config_of(f.store, f.source)
	config.console.runs_root = f.runs
	config.console.runs[0], config.console.runs[1] = {7, "alpha"}, {9, "beta"}
	config.console.run_count = 2
	config.console.read_receipt = fake_receipt
	receipt_unreadable = false
	w, ok := web_public_open_with(&config, {instance = instance_execute_native, sessions = web_session_reads_native()}, context.allocator)
	if !testing.expect(t, ok) {return}
	defer web_public_close(w, context.allocator)
	RUNS :: `{ opsOverview { revision runs { instanceId sessionId workflowId status currentStepId activeStepIds updatedAt } } }`
	ROW :: `","workflowId":"report","status":"succeeded","currentStepId":null,"activeStepIds":[],"updatedAt":"1970-01-01T00:00:00Z"}`
	healthy := `{"data":{"opsOverview":{"revision":1,"runs":[{"instanceId":"beta","sessionId":"9` + ROW + `,{"instanceId":"alpha","sessionId":"7` + ROW + `]}}}`
	expect_reply(t, w, &config, RUNS, healthy)

	receipt_unreadable = true
	expect_reply(t, w, &config, RUNS, pc.UNAVAILABLE_REPLY)
	receipt_unreadable = false
	expect_reply(t, w, &config, RUNS, healthy)

	updated := ins.execute({f.store, "default", .User}, {verb = .Update, identity = "alpha", display_name = "Renamed", expected = 1})
	defer ins.result_release(&updated)
	if !testing.expect_value(t, updated.error, ins.Error.None) {return}
	expect_reply(t, w, &config, RUNS, pc.UNAVAILABLE_REPLY)
	expect_reply(t, w, &config, `{ consoleInstances { revision } }`, `{"data":{"consoleInstances":{"revision":2}}}`)
}
