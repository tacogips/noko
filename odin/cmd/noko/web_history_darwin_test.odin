#+test
#+build darwin
package main

// Public /graphql history over a real private Hako SQLite store. Events are
// written through the public contract of the dedicated host.

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import catalog "../../catalog"
import dg "../../definitiongraphql"
import lw "../../localweb"
import "../../webhost"

@(private = "file")
SOURCE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"first"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
QUERY :: `{"query":"{ h: workflowDefinitionHistory(workflowName: \"demo\") { versionId operation actor reason retained } }"}`

@(private = "file")
ROWS :: `{"data":{"h":[{"versionId":"2","operation":"edit","actor":"graphql","reason":"definition mutation","retained":true},{"versionId":"1","operation":"seed","actor":"graphql","reason":"definition mutation","retained":true}]}}`

@(private = "file")
Fixture :: struct {
	path:   [1024]u8,
	dir:    string,
	fd:     i32,
	arena:  virtual.Arena,
	config: webhost.Graphql_Config,
}

// One canonical private directory holding the catalog and its configuration.
@(private = "file")
open_fixture :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	temporary := os.get_env("TMPDIR", context.temp_allocator)
	name := strings.clone_to_cstring(temporary, context.temp_allocator)
	resolved: [1024]u8
	if posix.realpath(name, raw_data(resolved[:])) == nil {return false}
	n := copy(f.path[:], string(cstring(raw_data(resolved[:]))))
	n += copy(f.path[n:], "/web-history.XXXXXX")
	if posix.mkdtemp(raw_data(f.path[:])) == nil {return false}
	f.dir = string(f.path[:n])
	f.fd = i32(posix.open(cstring(raw_data(f.path[:])), {}))
	info: posix.stat_t
	if f.fd < 0 || posix.fstat(posix.FD(f.fd), &info) != .OK {return false}
	root := catalog.Verified_Root{store_fd = f.fd, config_fd = f.fd, device = u64(info.st_dev), inode = u64(info.st_ino), config_device = u64(info.st_dev), config_inode = u64(info.st_ino)}
	owner, err := catalog.open(root, .Init, context.allocator)
	if err != .None || catalog.close(&owner) != .None {return false}
	if virtual.arena_init_growing(&f.arena) != nil {return false}
	source := strings.concatenate({f.dir, "/source.json"}, context.temp_allocator)
	if os.write_entire_file(source, transmute([]u8)string(SOURCE)) != nil {return false}

	host := new(Definition_Host)
	defer free(host)
	definition_host_init(host, root, {principal = "local", read = true, source = true, author = true}, false, context.allocator)
	defer definition_host_destroy(host)
	if !definition_host_bind(host, f.fd, "demo=source.json") {return false}
	for document in ([2]string{
		`{"query":"mutation { importWorkflowDefinition(input: {workflowName: \"demo\"}) { outcome } }"}`,
		`{"query":"mutation { updateWorkflowDefinitionPrompt(input: {workflowName: \"demo\", expectedVersionId: \"1\", expectedRevision: 1, nodeId: \"n\", field: \"prompt\", text: \"second\"}) { version { revision } } }"}`,
	}) {
		a := virtual.arena_allocator(&f.arena)
		response, _ := dg.execute(&host.api, dg.principal(&host.api), transmute([]u8)document, a)
		if !testing.expect(t, strings.has_prefix(string(response.body), `{"data":`), string(response.body)) {return false}
	}

	f.config = {profile = "default", grants = {public = true, scope = .Read}, catalog_config = f.dir}
	f.config.services.roots[.Catalog] = f.dir
	return true
}

@(private = "file")
close_fixture :: proc(f: ^Fixture) {
	virtual.arena_destroy(&f.arena)
	_ = posix.close(posix.FD(f.fd))
	_ = os.remove_all(f.dir)
}

@(private = "file")
always_live :: proc(ctx: rawptr) -> bool {
	return true
}

// The caller deletes the returned text.
@(private = "file")
ask :: proc(t: ^testing.T, w: ^Web_Public, config: ^webhost.Graphql_Config, body: string, loc := #caller_location) -> string {
	attempt: lw.Graphql_Attempt
	_ = lw.graphql_head(&attempt, true, 0, 8)
	_ = lw.graphql_dispatch(&attempt, true, true)
	request := webhost.Graphql_Request {
		body = transmute([]u8)body, port = 4100, profile = config.profile, attempt = &attempt, ctx = w,
		services = &config.services, grants = config.grants, live = always_live, catalog_config = config.catalog_config,
	}
	reply, ok := web_public_answer(&request, context.allocator)
	testing.expect(t, ok, loc = loc)
	return string(reply)
}

@(private = "file")
expect_reply :: proc(t: ^testing.T, w: ^Web_Public, config: ^webhost.Graphql_Config, body, want: string, loc := #caller_location) {
	reply := ask(t, w, config, body, loc)
	defer delete(reply)
	testing.expect_value(t, reply, want, loc = loc)
}

@(private = "file")
failure :: proc(message: string) -> string {
	return strings.concatenate({`{"data":null,"errors":[{"message":"`, message, `","extensions":{"code":"RESOLVER"}}]}`}, context.temp_allocator)
}

@(test)
web_history_public_reads_one_granted_catalog :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	if !open_fixture(t, f) {
		testing.expect(t, false, "cannot create the private fixture")
		return
	}
	defer close_fixture(f)
	w, ok := web_public_open_with(&f.config, {}, context.allocator)
	if !testing.expect(t, ok) {return}
	defer web_public_close(w, context.allocator)

	expect_reply(t, w, &f.config, QUERY, ROWS)
	expect_reply(t, w, &f.config, `{"query":"{ workflowDefinitionHistory(workflowName: \"demo\", limit: 0) { auditId } }"}`, `{"data":{"workflowDefinitionHistory":[]}}`)
	expect_reply(t, w, &f.config, `{"query":"{ workflowDefinitionHistory(workflowName: \"demo\", limit: 1001) { auditId } }"}`, failure("invalid_limit"))
	expect_reply(t, w, &f.config, `{"query":"{ workflowDefinitionHistory(workflowName: \"demo\", nodeId: \"\") { auditId } }"}`, failure("definition_unavailable"))
	expect_reply(t, w, &f.config, `{"query":"{ workflowDefinitionHistory(workflowName: \"bad name\") { auditId } }"}`, failure("workflow_not_found"))
	combined := ask(t, w, &f.config, `{"query":"{ webProbe { port } h: workflowDefinitionHistory(workflowName: \"demo\", limit: 1) { versionId createdAt } }"}`)
	defer delete(combined)
	testing.expect(t, strings.contains(combined, `"webProbe":{"port":4100}`) && strings.contains(combined, `"versionId":"2","createdAt":"2`), combined)

	// A request built for another configuration directory is not answered.
	attempt: lw.Graphql_Attempt
	_ = lw.graphql_head(&attempt, true, 0, 8)
	_ = lw.graphql_dispatch(&attempt, true, true)
	request := webhost.Graphql_Request {
		profile = f.config.profile, attempt = &attempt, ctx = w, services = &f.config.services,
		grants = f.config.grants, live = always_live, catalog_config = "/private/another-root",
	}
	body, answered := web_public_answer(&request, context.allocator)
	testing.expect(t, !answered && body == nil)

	// A damaged store is never an empty history.
	database := strings.concatenate({f.dir, "/catalog.sqlite"}, context.temp_allocator)
	healthy, read_error := os.read_entire_file_from_path(database, context.temp_allocator)
	if !testing.expect(t, read_error == nil) {return}
	damaged, changed := strings.replace_all(string(healthy), "graphql", "graph\x01l", context.temp_allocator)
	testing.expect(t, changed)
	testing.expect(t, os.write_entire_file(database, transmute([]u8)damaged) == nil)
	expect_reply(t, w, &f.config, QUERY, failure("definition_unavailable"))
}

@(private = "file")
hide_labels :: proc(_: rawptr, _: dg.Principal, _, _: string) -> (string, string, bool) {
	return "hidden-actor", "hidden-reason", true
}

@(private = "file")
refuse_labels :: proc(_: rawptr, _: dg.Principal, actor, reason: string) -> (string, string, bool) {
	return actor, reason, false
}

@(private = "file")
unprintable_labels :: proc(_: rawptr, _: dg.Principal, _, reason: string) -> (string, string, bool) {
	return "bad\x01actor", reason, true
}

// Admits the newest row and refuses the next one.
@(private = "file")
refuse_late_labels :: proc(ctx: rawptr, _: dg.Principal, actor, reason: string) -> (string, string, bool) {
	seen := cast(^int)ctx
	seen^ += 1
	return actor, reason, seen^ < 2
}

@(test)
web_history_projection_follows_the_principal_policy :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	if !open_fixture(t, f) {
		testing.expect(t, false, "cannot create the private fixture")
		return
	}
	defer close_fixture(f)
	w, ok := web_public_open_with(&f.config, {}, context.allocator)
	if !testing.expect(t, ok) {return}
	defer web_public_close(w, context.allocator)

	w.history.host.audit_policy = hide_labels
	hidden := ask(t, w, &f.config, QUERY)
	defer delete(hidden)
	testing.expect(t, strings.contains(hidden, `"actor":"hidden-actor","reason":"hidden-reason"`) && !strings.contains(hidden, "graphql"), hidden)
	for policy in ([2]Definition_Audit_Policy{refuse_labels, unprintable_labels}) {
		w.history.host.audit_policy = policy
		expect_reply(t, w, &f.config, QUERY, failure("projection_failed"))
	}
	// A refusal after an admitted row still returns no row.
	seen := 0
	w.history.host.audit_policy, w.history.host.audit_ctx = refuse_late_labels, &seen
	expect_reply(t, w, &f.config, QUERY, failure("projection_failed"))
	testing.expect_value(t, seen, 2)
	w.history.host.audit_policy, w.history.host.audit_ctx = nil, nil

	a := virtual.arena_allocator(&f.arena)
	host := &w.history.host
	_, _, own := definition_hook_project_audit(host, {id = "local", grants = {.Read}}, "cli", "move", a)
	_, _, other := definition_hook_project_audit(host, {id = "mallory", grants = {.Read}}, "cli", "move", a)
	_, _, unread := definition_hook_project_audit(host, {id = "local"}, "cli", "move", a)
	_, _, control := definition_hook_project_audit(host, {id = "local", grants = {.Read}}, "cli", "mo\x01ve", a)
	testing.expect(t, own && !other && !unread && !control)
}

@(test)
web_history_grant_refuses_unsafe_roots :: proc(t: ^testing.T) {
	f := new(Fixture)
	defer free(f)
	if !open_fixture(t, f) {
		testing.expect(t, false, "cannot create the private fixture")
		return
	}
	defer close_fixture(f)
	refused :: proc(t: ^testing.T, config: webhost.Graphql_Config, loc := #caller_location) {
		config := config
		w, ok := web_public_open_with(&config, {}, context.allocator)
		testing.expect(t, !ok && w == nil, loc = loc)
		if ok {web_public_close(w, context.allocator)}
	}
	nested := strings.concatenate({f.dir, "/nested"}, context.temp_allocator)
	nested_name := strings.clone_to_cstring(nested, context.temp_allocator)
	testing.expect(t, posix.mkdir(nested_name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	link := strings.concatenate({nested, "/link"}, context.temp_allocator)
	link_name := strings.clone_to_cstring(link, context.temp_allocator)
	testing.expect(t, posix.symlink("..", link_name) == .OK)

	overlap := f.config
	overlap.services.roots[.Runs] = nested
	refused(t, overlap)
	writer := f.config
	writer.services.roots[.Definitions] = strings.concatenate({f.dir, "/source.json"}, context.temp_allocator)
	refused(t, writer)
	linked := f.config
	linked.services.roots[.Catalog] = link
	refused(t, linked)
	unpaired := f.config
	unpaired.catalog_config = ""
	refused(t, unpaired)

	// Without the grant the field does not exist.
	plain := f.config
	plain.services.roots[.Catalog], plain.catalog_config = "", ""
	w, ok := web_public_open_with(&plain, {}, context.allocator)
	if !testing.expect(t, ok) {return}
	defer web_public_close(w, context.allocator)
	reply := ask(t, w, &plain, QUERY)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"errors"`) && !strings.contains(reply, `"data":{`), reply)
}
